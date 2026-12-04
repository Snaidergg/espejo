import Foundation
import Network

/// Conecta con el receptor del PC y le envía el vídeo.
///
/// - **Wi-Fi (UDP):** prueba todas las IPs del QR a la vez y se queda con la primera que responde.
/// - **Cable (TCP):** escucha en el puerto 47802. Con el iPhone conectado por USB, el receptor abre
///   un túnel hasta aquí a través del servicio de Apple (usbmuxd). En cuanto el PC contesta por el
///   cable, el emisor se pasa a él; si se desconecta, vuelve a la Wi-Fi sin cortar la sesión.
public final class Emisor {
    public enum Estado: Equatable {
        case buscando
        case conectado(nombrePC: String, host: String)
        case detenido
    }

    public static let puertoUSB: UInt16 = 47802

    public var alCambiarEstado: ((Estado) -> Void)?
    public var alPedirClave: (() -> Void)?
    /// Se llama (en la cola del emisor) cuando el control de tasa cambia el bitrate.
    public var alCambiarBitrate: ((Int) -> Void)?

    public private(set) var estado: Estado = .detenido {
        didSet { if estado != oldValue { alCambiarEstado?(estado) } }
    }

    private let emparejamiento: Emparejamiento
    private let nombreDispositivo: String
    private let usarUSB: Bool
    private let canal: CanalCifrado
    private let cola = DispatchQueue(label: "espejo.emisor", qos: .userInteractive)
    private var candidatas: [String: NWConnection] = [:]
    private var elegida: NWConnection?
    private var oyenteUSB: NWListener?
    private var usb: NWConnection?
    private var temporizador: DispatchSourceTimer?
    private var ultimaRecepcion: UInt64 = 0
    private var idCuadro: UInt32 = 0

    // Control de tasa. Por cable hay mucho más ancho de banda que por Wi-Fi.
    private var control: ControlTasa?
    private var maximoWifi = 16_000_000
    private var inicialWifi = 8_000_000
    private static let maximoUSB = 50_000_000
    private static let inicialUSB = 20_000_000

    // Leídos desde el hilo de ReplayKit: protegidos con cerrojo.
    private let cerrojo = NSLock()
    private var enVuelo = 0
    private var drenando = false

    public init(emparejamiento: Emparejamiento, nombreDispositivo: String, usarUSB: Bool = false) {
        self.emparejamiento = emparejamiento
        self.nombreDispositivo = nombreDispositivo
        self.usarUSB = usarUSB
        self.canal = CanalCifrado(clave: emparejamiento.clave, sesion: UInt32.random(in: 1...UInt32.max), direccion: .telefonoAPC)
    }

    public func iniciar() {
        cola.async { [self] in
            estado = .buscando
            abrirCandidatas()
            if usarUSB { escucharUSB() }
            let t = DispatchSource.makeTimerSource(queue: cola)
            t.schedule(deadline: .now(), repeating: .milliseconds(500))
            t.setEventHandler { [weak self] in self?.tic() }
            t.resume()
            temporizador = t
        }
    }

    public func detener() {
        cola.sync {
            if let c = elegida, let adios = try? canal.sellar(.adios) {
                enviar(adios, por: c, completion: .idempotent)
            }
            temporizador?.cancel()
            temporizador = nil
            cerrarCandidatas()
            elegida?.cancel()
            elegida = nil
            oyenteUSB?.cancel()
            oyenteUSB = nil
            usb?.cancel()
            usb = nil
            estado = .detenido
        }
    }

    /// Fija el bitrate máximo e inicial por Wi-Fi (al conocer la resolución).
    public func configurarTasa(maximo: Int, inicial: Int) {
        cola.async { [self] in
            maximoWifi = maximo
            inicialWifi = inicial
            reiniciarTasa()
        }
    }

    /// ¿Conviene codificar otro cuadro? No, si hay conexión pero la red va atrasada:
    /// es mejor saltarse cuadros (antes de codificarlos) que acumular retraso.
    public var puedeEnviar: Bool {
        cerrojo.lock(); defer { cerrojo.unlock() }
        return enVuelo < 3 && !drenando
    }

    /// Envía un cuadro ya codificado. Se descarta si aún no hay conexión.
    public func enviarCuadro(_ datos: Data, esClave: Bool, orientacion: UInt8, pts: UInt64) {
        cola.async { [self] in
            guard let c = elegida else { return }
            idCuadro &+= 1
            let fragmentos = FragmentoVideo.partir(datos, idCuadro: idCuadro, esClave: esClave, orientacion: orientacion, pts: pts)
            cerrojo.lock(); enVuelo += 1; cerrojo.unlock()
            c.batch {
                for (i, f) in fragmentos.enumerated() {
                    guard let p = try? canal.sellar(.video, f.codificar()) else { continue }
                    if i == fragmentos.count - 1 {
                        enviar(p, por: c, completion: .contentProcessed { [weak self] _ in
                            guard let self else { return }
                            self.cerrojo.lock(); self.enVuelo = max(0, self.enVuelo - 1); self.cerrojo.unlock()
                        })
                    } else {
                        enviar(p, por: c, completion: .idempotent)
                    }
                }
            }
        }
    }

    public enum FuenteAudio: UInt8 { case app = 0, microfono = 1 }

    /// Envía 5 ms de audio (PCM s16le, 48 kHz, estéreo). El audio no se salta por congestión:
    /// pesa poco (~1,5 Mbps) y un corte se nota más que un cuadro de vídeo perdido.
    public func enviarAudio(_ pcm: Data, fuente: FuenteAudio, pts: UInt64) {
        cola.async { [self] in
            guard let c = elegida else { return }
            var e = EscritorBytes()
            e.u8(fuente.rawValue)
            e.u8(UInt8(ProcesadorAudio.canales))
            e.u32(UInt32(ProcesadorAudio.frecuencia))
            e.u64(pts)
            e.bytes(pcm)
            if let p = try? canal.sellar(.audio, e.datos) { enviar(p, por: c, completion: .idempotent) }
        }
    }

    // MARK: - Interno (todo en `cola`)

    private var porUSB: Bool { elegida != nil && elegida === usb }

    /// Por el cable (TCP) cada paquete va precedido de su longitud; por UDP va tal cual.
    private func enviar(_ p: Data, por c: NWConnection, completion: NWConnection.SendCompletion) {
        if c === usb {
            var e = EscritorBytes()
            e.u32(UInt32(p.count))
            e.bytes(p)
            c.send(content: e.datos, completion: completion)
        } else {
            c.send(content: p, completion: completion)
        }
    }

    private func reiniciarTasa() {
        let actual = control?.bitrate
        if porUSB {
            control = ControlTasa(maximo: max(maximoWifi, Self.maximoUSB),
                                  inicial: max(actual ?? 0, Self.inicialUSB))
        } else {
            control = ControlTasa(maximo: maximoWifi, inicial: min(actual ?? inicialWifi, inicialWifi))
        }
        if let control { alCambiarBitrate?(control.bitrate) }
    }

    private func parametrosUDP() -> NWParameters {
        let p = NWParameters.udp
        p.serviceClass = .interactiveVideo
        return p
    }

    private func abrirCandidatas() {
        cerrarCandidatas()
        guard let puerto = NWEndpoint.Port(rawValue: emparejamiento.puerto) else { return }
        for host in emparejamiento.hosts {
            let c = NWConnection(host: NWEndpoint.Host(host), port: puerto, using: parametrosUDP())
            c.start(queue: cola)
            recibirUDP(c, host: host)
            candidatas[host] = c
        }
    }

    private func cerrarCandidatas() {
        for (_, c) in candidatas where c !== elegida { c.cancel() }
        candidatas.removeAll()
    }

    private func hola() -> Data? {
        var e = EscritorBytes()
        e.texto(nombreDispositivo)
        e.u8(Protocolo.codecH264)
        return try? canal.sellar(.hola, e.datos)
    }

    private func tic() {
        switch estado {
        case .buscando:
            guard let hola = hola() else { return }
            for (_, c) in candidatas { c.send(content: hola, completion: .idempotent) }
        case .conectado:
            if ahoraMicros() &- ultimaRecepcion > 3_000_000 {
                // El PC dejó de responder: volver a buscar.
                if porUSB { usb?.cancel(); usb = nil }
                elegida?.cancel()
                elegida = nil
                estado = .buscando
                abrirCandidatas()
                reiniciarTasa()
            }
        case .detenido:
            break
        }
    }

    // MARK: Cable USB

    private func escucharUSB() {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        guard let puerto = NWEndpoint.Port(rawValue: Self.puertoUSB),
              let o = try? NWListener(using: params, on: puerto) else { return }
        o.newConnectionHandler = { [weak self] c in
            guard let self else { c.cancel(); return }
            // Solo un túnel a la vez: el nuevo reemplaza al anterior.
            if let viejo = self.usb, viejo !== c { self.usbCerrada(viejo); viejo.cancel() }
            self.usb = c
            c.stateUpdateHandler = { [weak self, weak c] estado in
                guard let self, let c else { return }
                switch estado {
                case .ready:
                    if let hola = self.hola() { self.enviar(hola, por: c, completion: .idempotent) }
                case .failed, .cancelled:
                    self.usbCerrada(c)
                default:
                    break
                }
            }
            c.start(queue: self.cola)
            self.recibirTCP(c)
        }
        o.start(queue: cola)
        oyenteUSB = o
    }

    private func recibirTCP(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] cab, _, completo, error in
            guard let self else { return }
            guard let cab, cab.count == 4, error == nil, !completo else { self.usbCerrada(c); return }
            var l = LectorBytes(cab)
            let n = Int((try? l.u32()) ?? 0)
            guard n > 0, n < 1 << 20 else { self.usbCerrada(c); c.cancel(); return }
            c.receive(minimumIncompleteLength: n, maximumLength: n) { [weak self] datos, _, completo, error in
                guard let self else { return }
                guard let datos, datos.count == n, error == nil else { self.usbCerrada(c); return }
                self.procesar(datos, desde: c, host: "USB")
                if completo { self.usbCerrada(c) } else { self.recibirTCP(c) }
            }
        }
    }

    private func usbCerrada(_ c: NWConnection) {
        if usb === c { usb = nil }
        if elegida === c {
            // Se quitó el cable: seguir por Wi-Fi con la misma sesión.
            elegida = nil
            estado = .buscando
            abrirCandidatas()
            reiniciarTasa()
        }
    }

    // MARK: Recepción

    private func recibirUDP(_ c: NWConnection, host: String) {
        c.receiveMessage { [weak self] datos, _, _, error in
            guard let self else { return }
            if let datos { self.procesar(datos, desde: c, host: host) }
            if error == nil, c.state != .cancelled { self.recibirUDP(c, host: host) }
        }
    }

    private func procesar(_ datos: Data, desde c: NWConnection, host: String) {
        guard let m = try? CanalCifrado.abrir(datos, clave: canal.clave, direccionEsperada: .pcATelefono),
              m.sesion == canal.sesion else { return }
        if c === elegida || elegida == nil || c === usb { ultimaRecepcion = ahoraMicros() }
        switch m.tipo {
        case .bienvenida:
            let esUSB = c === usb
            // Por Wi-Fi: solo si aún no hay enlace. Por cable: siempre (tiene prioridad).
            guard elegida == nil || (esUSB && elegida !== c) else { return }
            var l = LectorBytes(m.cuerpo)
            let nombre = (try? l.texto()) ?? emparejamiento.nombrePC
            if let vieja = elegida, vieja !== usb { vieja.cancel() }
            elegida = c
            cerrarCandidatas()
            cerrojo.lock(); enVuelo = 0; drenando = false; cerrojo.unlock()
            estado = .conectado(nombrePC: nombre, host: host)
            reiniciarTasa()
            ultimaRecepcion = ahoraMicros()
        case .pedirClave:
            if c === elegida { alPedirClave?() }
        case .ping:
            guard c === elegida else { return }
            var l = LectorBytes(m.cuerpo)
            guard let tPC = try? l.u64() else { return }
            var e = EscritorBytes()
            e.u64(tPC)
            e.u64(ahoraMicros())
            if let p = try? canal.sellar(.pong, e.datos) { enviar(p, por: c, completion: .idempotent) }
        case .reporte:
            guard c === elegida, let control else { return }
            var l = LectorBytes(m.cuerpo)
            guard let rtt = try? l.u32(), let rttMin = try? l.u32(), let perdidos = try? l.u32() else { return }
            if control.reporte(rtt: rtt, rttMinimo: rttMin, perdidos: perdidos) {
                alCambiarBitrate?(control.bitrate)
            }
            cerrojo.lock(); drenando = control.drenando; cerrojo.unlock()
        case .adios:
            if c === elegida {
                if porUSB { usb?.cancel(); usb = nil }
                elegida?.cancel()
                elegida = nil
                estado = .buscando
                abrirCandidatas()
                reiniciarTasa()
            }
        default:
            break
        }
    }
}

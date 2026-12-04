import Foundation
import Network

/// Conecta con el receptor del PC por UDP y le envía el vídeo.
/// Prueba todas las IPs del QR a la vez y se queda con la primera que responde.
public final class Emisor {
    public enum Estado: Equatable {
        case buscando
        case conectado(nombrePC: String, host: String)
        case detenido
    }

    public var alCambiarEstado: ((Estado) -> Void)?
    public var alPedirClave: (() -> Void)?
    /// Se llama (en la cola del emisor) cuando el control de tasa cambia el bitrate.
    public var alCambiarBitrate: ((Int) -> Void)?

    public private(set) var estado: Estado = .detenido {
        didSet { if estado != oldValue { alCambiarEstado?(estado) } }
    }

    private let emparejamiento: Emparejamiento
    private let nombreDispositivo: String
    private let canal: CanalCifrado
    private let cola = DispatchQueue(label: "espejo.emisor", qos: .userInteractive)
    private var candidatas: [String: NWConnection] = [:]
    private var elegida: NWConnection?
    private var temporizador: DispatchSourceTimer?
    private var ultimaRecepcion: UInt64 = 0
    private var idCuadro: UInt32 = 0
    private var control: ControlTasa?

    // Leídos desde el hilo de ReplayKit: protegidos con cerrojo.
    private let cerrojo = NSLock()
    private var enVuelo = 0
    private var drenando = false

    public init(emparejamiento: Emparejamiento, nombreDispositivo: String) {
        self.emparejamiento = emparejamiento
        self.nombreDispositivo = nombreDispositivo
        self.canal = CanalCifrado(clave: emparejamiento.clave, sesion: UInt32.random(in: 1...UInt32.max), direccion: .telefonoAPC)
    }

    public func iniciar() {
        cola.async { [self] in
            estado = .buscando
            abrirCandidatas()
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
                c.send(content: adios, completion: .idempotent)
            }
            temporizador?.cancel()
            temporizador = nil
            cerrarCandidatas()
            elegida?.cancel()
            elegida = nil
            estado = .detenido
        }
    }

    /// Fija el bitrate máximo e inicial del control de tasa (al conocer la resolución).
    public func configurarTasa(maximo: Int, inicial: Int) {
        cola.async { [self] in
            control = ControlTasa(maximo: maximo, inicial: inicial)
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
                        c.send(content: p, completion: .contentProcessed { [weak self] _ in
                            guard let self else { return }
                            self.cerrojo.lock(); self.enVuelo -= 1; self.cerrojo.unlock()
                        })
                    } else {
                        c.send(content: p, completion: .idempotent)
                    }
                }
            }
        }
    }

    // MARK: - Interno (todo en `cola`)

    private func parametros() -> NWParameters {
        let p = NWParameters.udp
        p.serviceClass = .interactiveVideo
        return p
    }

    private func abrirCandidatas() {
        cerrarCandidatas()
        guard let puerto = NWEndpoint.Port(rawValue: emparejamiento.puerto) else { return }
        for host in emparejamiento.hosts {
            let c = NWConnection(host: NWEndpoint.Host(host), port: puerto, using: parametros())
            c.start(queue: cola)
            recibir(c, host: host)
            candidatas[host] = c
        }
    }

    private func cerrarCandidatas() {
        for (_, c) in candidatas where c !== elegida { c.cancel() }
        candidatas.removeAll()
    }

    private func tic() {
        switch estado {
        case .buscando:
            var e = EscritorBytes()
            e.texto(nombreDispositivo)
            e.u8(Protocolo.codecH264)
            guard let hola = try? canal.sellar(.hola, e.datos) else { return }
            for (_, c) in candidatas { c.send(content: hola, completion: .idempotent) }
        case .conectado:
            if ahoraMicros() &- ultimaRecepcion > 3_000_000 {
                // El PC dejó de responder: volver a buscar.
                elegida?.cancel()
                elegida = nil
                estado = .buscando
                abrirCandidatas()
            }
        case .detenido:
            break
        }
    }

    private func recibir(_ c: NWConnection, host: String) {
        c.receiveMessage { [weak self] datos, _, _, error in
            guard let self else { return }
            if let datos { self.procesar(datos, desde: c, host: host) }
            if error == nil, c.state != .cancelled { self.recibir(c, host: host) }
        }
    }

    private func procesar(_ datos: Data, desde c: NWConnection, host: String) {
        guard let m = try? CanalCifrado.abrir(datos, clave: canal.clave, direccionEsperada: .pcATelefono),
              m.sesion == canal.sesion else { return }
        ultimaRecepcion = ahoraMicros()
        switch m.tipo {
        case .bienvenida:
            if elegida == nil {
                var l = LectorBytes(m.cuerpo)
                let nombre = (try? l.texto()) ?? emparejamiento.nombrePC
                elegida = c
                cerrarCandidatas()
                cerrojo.lock(); enVuelo = 0; drenando = false; cerrojo.unlock()
                estado = .conectado(nombrePC: nombre, host: host)
            }
        case .pedirClave:
            if c === elegida { alPedirClave?() }
        case .ping:
            guard c === elegida else { return }
            var l = LectorBytes(m.cuerpo)
            guard let tPC = try? l.u64() else { return }
            var e = EscritorBytes()
            e.u64(tPC)
            e.u64(ahoraMicros())
            if let p = try? canal.sellar(.pong, e.datos) { c.send(content: p, completion: .idempotent) }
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
                elegida?.cancel()
                elegida = nil
                estado = .buscando
                abrirCandidatas()
            }
        default:
            break
        }
    }
}

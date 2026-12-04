import Foundation
import Network

// La extensión de transmisión es otro proceso y no ve los datos de la app.
// Los App Groups no son fiables con un Apple ID gratuito + Sideloadly, así que la app
// sirve su configuración por TCP en 127.0.0.1 mientras está abierta, y la extensión
// guarda una copia propia para cuando se inicia desde el Centro de Control.

/// Lado de la app: entrega el emparejamiento en JSON a quien se conecte por loopback.
public final class ServidorConfigLocal {
    private var oyente: NWListener?
    private let cola = DispatchQueue(label: "espejo.config.servidor")
    public var proveedor: () -> Emparejamiento?

    public init(proveedor: @escaping () -> Emparejamiento?) {
        self.proveedor = proveedor
    }

    public func iniciar() {
        guard oyente == nil else { return }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Protocolo.puertoConfigLocal)!)
        params.allowLocalEndpointReuse = true
        guard let o = try? NWListener(using: params) else { return }
        o.newConnectionHandler = { [weak self] conexion in
            guard let self else { conexion.cancel(); return }
            conexion.start(queue: self.cola)
            let datos = (self.proveedor()).flatMap { try? JSONEncoder().encode($0) } ?? Data()
            conexion.send(content: datos, isComplete: true, completion: .contentProcessed { _ in
                conexion.cancel()
            })
        }
        o.stateUpdateHandler = { [weak self] estado in
            if case .failed = estado { self?.oyente?.cancel(); self?.oyente = nil }
        }
        o.start(queue: cola)
        oyente = o
    }

    public func detener() {
        oyente?.cancel()
        oyente = nil
    }
}

/// Lado de la extensión: pide la configuración a la app (si está abierta).
public enum ClienteConfigLocal {
    public static func obtener(espera: TimeInterval = 1.5) -> Emparejamiento? {
        let cola = DispatchQueue(label: "espejo.config.cliente")
        let listo = DispatchSemaphore(value: 0)
        var acumulado = Data()
        var resultado: Emparejamiento?

        let conexion = NWConnection(host: "127.0.0.1",
                                    port: NWEndpoint.Port(rawValue: Protocolo.puertoConfigLocal)!,
                                    using: .tcp)
        func recibir() {
            conexion.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { datos, _, completo, error in
                if let datos { acumulado.append(datos) }
                if completo || error != nil {
                    resultado = try? JSONDecoder().decode(Emparejamiento.self, from: acumulado)
                    conexion.cancel()
                    listo.signal()
                } else {
                    recibir()
                }
            }
        }
        conexion.stateUpdateHandler = { estado in
            switch estado {
            case .ready: recibir()
            case .failed, .waiting: conexion.cancel(); listo.signal()
            default: break
            }
        }
        conexion.start(queue: cola)
        _ = listo.wait(timeout: .now() + espera)
        conexion.cancel()
        return cola.sync { resultado }
    }
}

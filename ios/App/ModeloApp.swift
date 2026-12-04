import SwiftUI
import UIKit
import EspejoKit

@MainActor
final class ModeloApp: ObservableObject {
    enum EstadoPrueba: Equatable {
        case nada
        case probando
        case ok(String)
        case fallo
    }

    @Published var emparejamiento: Emparejamiento? {
        didSet {
            AlmacenEmparejamiento.guardar(emparejamiento)
            caja.valor = emparejamiento
        }
    }
    @Published var estadoPrueba: EstadoPrueba = .nada

    private let caja: CajaConfig
    private let servidor: ServidorConfigLocal
    private var emisorPrueba: Emisor?

    init() {
        let guardado = AlmacenEmparejamiento.cargar()
        let caja = CajaConfig()
        caja.valor = guardado
        self.caja = caja
        servidor = ServidorConfigLocal { caja.valor }
        emparejamiento = guardado
        servidor.iniciar()
    }

    func reactivar() {
        servidor.iniciar()
    }

    func usarQR(_ texto: String) -> Bool {
        guard var nuevo = Emparejamiento(textoQR: texto) else { return false }
        if let anterior = emparejamiento { nuevo.ajustes = anterior.ajustes }
        emparejamiento = nuevo
        probarConexion()
        return true
    }

    func olvidar() {
        emparejamiento = nil
        estadoPrueba = .nada
    }

    func cambiarAjustes(_ a: AjustesVideo) {
        emparejamiento?.ajustes = a
    }

    /// Hace el saludo con el PC. También dispara el permiso de "red local" de iOS
    /// desde la app, para que la extensión no se quede bloqueada pidiéndolo.
    func probarConexion() {
        guard let e = emparejamiento else { return }
        emisorPrueba?.detener()
        estadoPrueba = .probando
        let emisor = Emisor(emparejamiento: e, nombreDispositivo: UIDevice.current.name)
        emisor.alCambiarEstado = { [weak self] estado in
            DispatchQueue.main.async {
                guard let self else { return }
                if case let .conectado(nombre, host) = estado {
                    self.estadoPrueba = .ok("\(nombre) (\(host))")
                    self.emisorPrueba?.detener()
                    self.emisorPrueba = nil
                }
            }
        }
        emisor.iniciar()
        emisorPrueba = emisor
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, self.estadoPrueba == .probando else { return }
            self.estadoPrueba = .fallo
            self.emisorPrueba?.detener()
            self.emisorPrueba = nil
        }
    }
}

/// Copia de la configuración legible desde el hilo del servidor local.
final class CajaConfig: @unchecked Sendable {
    private let cerrojo = NSLock()
    private var _valor: Emparejamiento?
    var valor: Emparejamiento? {
        get { cerrojo.lock(); defer { cerrojo.unlock() }; return _valor }
        set { cerrojo.lock(); _valor = newValue; cerrojo.unlock() }
    }
}

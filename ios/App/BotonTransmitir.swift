import SwiftUI
import ReplayKit

/// Selector de transmisión del sistema (el mismo del Centro de Control), oculto detrás
/// de un botón propio. Al pulsarlo, iOS muestra "Iniciar transmisión" con nuestra extensión.
struct SelectorTransmision: UIViewRepresentable {
    let controlador: ControladorSelector

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let v = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        v.preferredExtension = Self.idExtension()
        // El botón del micrófono aparece en la hoja "Iniciar transmisión" (apagado por defecto).
        v.showsMicrophoneButton = true
        controlador.selector = v
        return v
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}

    /// El ID se lee del .appex incluido: Sideloadly puede cambiar los bundle IDs al firmar.
    static func idExtension() -> String? {
        guard let carpeta = Bundle.main.builtInPlugInsURL,
              let contenido = try? FileManager.default.contentsOfDirectory(at: carpeta, includingPropertiesForKeys: nil)
        else { return nil }
        for url in contenido where url.pathExtension == "appex" {
            if let b = Bundle(url: url), let id = b.bundleIdentifier { return id }
        }
        return nil
    }
}

final class ControladorSelector {
    weak var selector: RPSystemBroadcastPickerView?

    func abrir() {
        guard let selector else { return }
        for case let boton as UIButton in selector.subviews {
            boton.sendActions(for: .touchUpInside)
            return
        }
    }
}

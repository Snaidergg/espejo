import ReplayKit
import CoreMedia
import UIKit
import EspejoKit

/// Extensión de transmisión: iOS le entrega cada cuadro de la pantalla completa.
/// Memoria disponible: ~50 MB, así que aquí solo se escala, codifica y envía.
final class ManejadorTransmision: RPBroadcastSampleHandler {
    private var emisor: Emisor?
    private let codificador = CodificadorVideo()
    private let audioApp = ProcesadorAudio()
    private let audioMic = ProcesadorAudio()
    private var enviarAudio = true

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        // 1) Pedir la configuración a la app (si está abierta). 2) Si no, usar la copia guardada.
        let config: Emparejamiento
        if let deApp = ClienteConfigLocal.obtener() {
            AlmacenEmparejamiento.guardar(deApp)
            config = deApp
        } else if let guardada = AlmacenEmparejamiento.cargar() {
            config = guardada
        } else {
            let error = NSError(domain: "dev.espejo", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Abre Espejo, escanea el QR del PC y empieza la transmisión desde la app.",
            ])
            finishBroadcastWithError(error)
            return
        }

        codificador.ajustes = config.ajustes
        let emisor = Emisor(emparejamiento: config, nombreDispositivo: UIDevice.current.name, usarUSB: true)
        emisor.alPedirClave = { [weak self] in self?.codificador.pedirClave() }
        // Control de tasa: el PC reporta el RTT y el iPhone ajusta el bitrate en vivo.
        let maximo = config.ajustes.bitrateMbps * 1_000_000
        emisor.alCambiarBitrate = { [weak self] bps in self?.codificador.cambiarBitrate(bps) }
        codificador.alConfigurar = { [weak emisor] _, _, inicial in
            emisor?.configurarTasa(maximo: maximo, inicial: inicial)
        }
        codificador.puedeCodificar = { [weak emisor] in emisor?.puedeEnviar ?? true }
        codificador.alSalir = { [weak emisor] datos, esClave, orientacion, pts in
            emisor?.enviarCuadro(datos, esClave: esClave, orientacion: orientacion, pts: pts)
        }
        enviarAudio = config.ajustes.audio
        audioApp.alSalir = { [weak emisor] pts, pcm in emisor?.enviarAudio(pcm, fuente: .app, pts: pts) }
        audioMic.alSalir = { [weak emisor] pts, pcm in emisor?.enviarAudio(pcm, fuente: .microfono, pts: pts) }
        emisor.iniciar()
        self.emisor = emisor
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        switch sampleBufferType {
        case .audioApp:
            if enviarAudio { audioApp.procesar(sampleBuffer) }
            return
        case .audioMic:
            if enviarAudio { audioMic.procesar(sampleBuffer) }
            return
        default:
            break
        }
        guard sampleBufferType == .video,
              let imagen = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var orientacion: UInt8 = 1
        if let o = CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber {
            orientacion = o.uint8Value
        }
        codificador.codificar(imagen, orientacion: orientacion)
    }

    override func broadcastFinished() {
        emisor?.detener()
        codificador.detener()
        emisor = nil
    }
}

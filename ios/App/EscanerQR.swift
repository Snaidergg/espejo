import SwiftUI
import AVFoundation

/// Cámara que devuelve el primer código QR que ve.
struct EscanerQR: UIViewControllerRepresentable {
    var alLeer: (String) -> Void

    func makeUIViewController(context: Context) -> ControladorEscaner {
        let c = ControladorEscaner()
        c.alLeer = alLeer
        return c
    }

    func updateUIViewController(_ uiViewController: ControladorEscaner, context: Context) {}
}

final class ControladorEscaner: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var alLeer: ((String) -> Void)?
    private let sesion = AVCaptureSession()
    private var capa: AVCaptureVideoPreviewLayer?
    private var leido = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        guard let camara = AVCaptureDevice.default(for: .video),
              let entrada = try? AVCaptureDeviceInput(device: camara),
              sesion.canAddInput(entrada) else { return }
        sesion.addInput(entrada)
        let salida = AVCaptureMetadataOutput()
        guard sesion.canAddOutput(salida) else { return }
        sesion.addOutput(salida)
        salida.setMetadataObjectsDelegate(self, queue: .main)
        salida.metadataObjectTypes = [.qr]

        let capa = AVCaptureVideoPreviewLayer(session: sesion)
        capa.videoGravity = .resizeAspectFill
        view.layer.addSublayer(capa)
        self.capa = capa
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        capa?.frame = view.bounds
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        let s = sesion
        DispatchQueue.global(qos: .userInitiated).async { s.startRunning() }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        let s = sesion
        DispatchQueue.global(qos: .userInitiated).async { s.stopRunning() }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard !leido,
              let codigo = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let texto = codigo.stringValue else { return }
        leido = true
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        alLeer?(texto)
    }

    /// Permite volver a leer si el QR no era válido.
    func reiniciar() { leido = false }
}

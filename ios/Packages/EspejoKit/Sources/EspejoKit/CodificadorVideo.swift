import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo

/// Codifica la pantalla a H.264 por hardware con el modo de baja latencia de VideoToolbox.
/// Escala primero a `ladoMaximo` (menos memoria: la extensión solo tiene ~50 MB) y entrega
/// cada cuadro en Annex-B.
public final class CodificadorVideo {
    public typealias Salida = (_ annexB: Data, _ esClave: Bool, _ orientacion: UInt8, _ pts: UInt64) -> Void

    public var alSalir: Salida?
    public var ajustes = AjustesVideo()
    /// Si devuelve false el cuadro se salta antes de codificarlo (red congestionada).
    public var puedeCodificar: (() -> Bool)?
    /// Se llama al (re)crear el codificador con (ancho, alto, bitrate inicial).
    public var alConfigurar: ((Int, Int, Int) -> Void)?

    private let cola = DispatchQueue(label: "espejo.codificador", qos: .userInteractive)
    private var sesion: VTCompressionSession?
    private var transferencia: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?
    private var anchoFuente = 0, altoFuente = 0
    private var ancho = 0, alto = 0
    private var forzarClave = true
    private var pendientes = 0
    private let cerrojo = NSLock()
    private var ultimoBuffer: CVPixelBuffer?
    private var ultimaOrientacion: UInt8 = 1
    private var ultimoEnvio: UInt64 = 0
    private var bitrate = 0
    private var ultimaClaveForzada: UInt64 = 0
    private var claveProgramada = false
    private var refresco: DispatchSourceTimer?

    public init() {}

    /// Llamar desde el hilo de ReplayKit. Descarta cuadros si el codificador va atrasado.
    public func codificar(_ fuente: CVPixelBuffer, orientacion: UInt8) {
        let ahora = ahoraMicros()
        let intervalo = UInt64(1_000_000 / max(1, ajustes.fps))
        if let puede = puedeCodificar, !puede() { return }
        cerrojo.lock()
        if pendientes >= 2 || (ultimoEnvio != 0 && ahora &- ultimoEnvio < intervalo * 8 / 10) {
            cerrojo.unlock()
            return
        }
        pendientes += 1
        ultimoEnvio = ahora
        cerrojo.unlock()

        cola.async { [self] in
            defer { cerrojo.lock(); pendientes -= 1; cerrojo.unlock() }
            guard let escalado = escalar(fuente) else { return }
            ultimoBuffer = escalado
            ultimaOrientacion = orientacion
            codificarInterno(escalado, orientacion: orientacion, pts: ahora)
        }
    }

    /// Pide un cuadro clave. Si la pantalla está quieta (ReplayKit no manda cuadros),
    /// recodifica el último para que el PC pueda arrancar.
    /// Como mucho un cuadro clave forzado por segundo: son grandes y, si la red ya va
    /// congestionada, pedir uno tras otro empeora la cola.
    public func pedirClave() {
        cola.async { [self] in
            let ahora = ahoraMicros()
            let espera = Int64(ultimaClaveForzada) + 1_000_000 - Int64(ahora)
            if espera > 0 {
                guard !claveProgramada else { return }
                claveProgramada = true
                cola.asyncAfter(deadline: .now() + .microseconds(Int(espera))) { [self] in
                    claveProgramada = false
                    aplicarPedidoClave()
                }
                return
            }
            aplicarPedidoClave()
        }
    }

    private func aplicarPedidoClave() {
        forzarClave = true
        ultimaClaveForzada = ahoraMicros()
        if let b = ultimoBuffer, ahoraMicros() &- ultimoEnvio > 100_000 {
            codificarInterno(b, orientacion: ultimaOrientacion, pts: ahoraMicros())
        }
    }

    /// Con la pantalla quieta ReplayKit no manda cuadros. Sin tráfico, la Wi-Fi del iPhone entra en
    /// ahorro de energía y los paquetes se retrasan segundos (se vio "red 9107 ms" en el inicio).
    /// Por eso se recodifica el último cuadro 10 veces por segundo: al ser idéntico pesa muy poco,
    /// mantiene la radio despierta y además el encoder lo aprovecha para afinar la nitidez.
    private func iniciarRefresco() {
        guard refresco == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: cola)
        t.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
        t.setEventHandler { [weak self] in
            guard let self, let b = self.ultimoBuffer else { return }
            let ahora = ahoraMicros()
            self.cerrojo.lock()
            let quieto = ahora &- self.ultimoEnvio > 100_000 && self.pendientes == 0
            if quieto { self.ultimoEnvio = ahora }
            self.cerrojo.unlock()
            guard quieto else { return }
            if let puede = self.puedeCodificar, !puede() { return }
            self.codificarInterno(b, orientacion: self.ultimaOrientacion, pts: ahora)
        }
        t.resume()
        refresco = t
    }

    /// Cambia el bitrate en vivo (lo decide el control de tasa).
    public func cambiarBitrate(_ bps: Int) {
        cola.async { [self] in
            bitrate = bps
            if let s = sesion {
                VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bps))
            }
        }
    }

    public func detener() {
        cola.sync {
            refresco?.cancel()
            refresco = nil
            if let s = sesion {
                VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
                VTCompressionSessionInvalidate(s)
            }
            sesion = nil
            if let t = transferencia { VTPixelTransferSessionInvalidate(t) }
            transferencia = nil
            pool = nil
            ultimoBuffer = nil
        }
    }

    // MARK: - Escalado

    private func escalar(_ fuente: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(fuente), h = CVPixelBufferGetHeight(fuente)
        if w != anchoFuente || h != altoFuente || sesion == nil {
            guard configurar(anchoFuente: w, altoFuente: h) else { return nil }
        }
        guard let pool, let transferencia else { return nil }
        var destino: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &destino) == kCVReturnSuccess, let destino else { return nil }
        guard VTPixelTransferSessionTransferImage(transferencia, from: fuente, to: destino) == noErr else { return nil }
        return destino
    }

    private func configurar(anchoFuente w: Int, altoFuente h: Int) -> Bool {
        if let s = sesion { VTCompressionSessionInvalidate(s) }
        sesion = nil
        anchoFuente = w; altoFuente = h
        let escala = min(1.0, Double(ajustes.ladoMaximo) / Double(max(w, h)))
        ancho = Int((Double(w) * escala / 2).rounded()) * 2
        alto = Int((Double(h) * escala / 2).rounded()) * 2

        // Pool de destino en rango de vídeo BT.709 (el PC decodifica con esos coeficientes).
        let atributos: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: ancho,
            kCVPixelBufferHeightKey: alto,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
        ]
        var nuevoPool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 3] as CFDictionary,
                                atributos as CFDictionary, &nuevoPool)
        pool = nuevoPool

        if transferencia == nil {
            var t: VTPixelTransferSession?
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &t)
            if let t {
                VTSessionSetProperty(t, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
                VTSessionSetProperty(t, key: kVTPixelTransferPropertyKey_DestinationColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
                VTSessionSetProperty(t, key: kVTPixelTransferPropertyKey_DestinationTransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
            }
            transferencia = t
        }

        let especificacion: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
        ]
        var s: VTCompressionSession?
        let estado = VTCompressionSessionCreate(
            allocator: nil, width: Int32(ancho), height: Int32(alto),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: especificacion as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        guard estado == noErr, let s else { return false }

        let fps = max(1, ajustes.fps)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_ConstrainedHigh_AutoLevel)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        let maximo = ajustes.bitrateMbps * 1_000_000
        bitrate = ControlTasa.inicialSugerido(ancho: ancho, alto: alto, fps: fps, maximo: maximo)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps * 2))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 2))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        VTCompressionSessionPrepareToEncodeFrames(s)
        sesion = s
        forzarClave = true
        alConfigurar?(ancho, alto, bitrate)
        iniciarRefresco()
        return true
    }

    // MARK: - Codificación

    private func codificarInterno(_ buffer: CVPixelBuffer, orientacion: UInt8, pts: UInt64) {
        guard let sesion else { return }
        var propiedades: CFDictionary?
        if forzarClave {
            propiedades = [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary
            forzarClave = false
        }
        let tiempo = CMTime(value: CMTimeValue(pts), timescale: 1_000_000)
        VTCompressionSessionEncodeFrame(sesion, imageBuffer: buffer, presentationTimeStamp: tiempo,
                                        duration: .invalid, frameProperties: propiedades,
                                        infoFlagsOut: nil) { [weak self] estado, _, muestra in
            guard estado == noErr, let muestra, let self else { return }
            guard let (datos, clave) = Self.annexB(de: muestra) else { return }
            self.alSalir?(datos, clave, orientacion, pts)
        }
    }

    /// Convierte una muestra AVCC (longitudes de 4 bytes) en Annex-B con SPS/PPS en los cuadros clave.
    static func annexB(de muestra: CMSampleBuffer) -> (Data, Bool)? {
        guard let bloque = CMSampleBufferGetDataBuffer(muestra) else { return nil }
        var esClave = true
        if let adjuntos = CMSampleBufferGetSampleAttachmentsArray(muestra, createIfNecessary: false) as? [[String: Any]],
           let primero = adjuntos.first,
           let noSync = primero[kCMSampleAttachmentKey_NotSync as String] as? Bool, noSync {
            esClave = false
        }

        let inicio: [UInt8] = [0, 0, 0, 1]
        var salida = Data()

        if esClave, let formato = CMSampleBufferGetFormatDescription(muestra) {
            var cantidad = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(formato, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: &cantidad,
                                                               nalUnitHeaderLengthOut: nil)
            for i in 0..<cantidad {
                var puntero: UnsafePointer<UInt8>?
                var tam = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(formato, parameterSetIndex: i, parameterSetPointerOut: &puntero,
                                                                      parameterSetSizeOut: &tam, parameterSetCountOut: nil,
                                                                      nalUnitHeaderLengthOut: nil) == noErr, let puntero {
                    salida.append(contentsOf: inicio)
                    salida.append(puntero, count: tam)
                }
            }
        }

        let largo = CMBlockBufferGetDataLength(bloque)
        var crudo = [UInt8](repeating: 0, count: largo)
        guard CMBlockBufferCopyDataBytes(bloque, atOffset: 0, dataLength: largo, destination: &crudo) == noErr else { return nil }
        var pos = 0
        while pos + 4 <= largo {
            let n = Int(crudo[pos]) << 24 | Int(crudo[pos + 1]) << 16 | Int(crudo[pos + 2]) << 8 | Int(crudo[pos + 3])
            pos += 4
            guard n > 0, pos + n <= largo else { break }
            salida.append(contentsOf: inicio)
            salida.append(contentsOf: crudo[pos..<pos + n])
            pos += n
        }
        return (salida, esClave)
    }
}

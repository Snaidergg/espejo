import Foundation
import AVFoundation
import CoreMedia

/// Convierte el audio que entrega ReplayKit (cualquier formato PCM: 16/32 bits, entero o float,
/// big o little endian, mono o estéreo, 44,1 o 48 kHz) a PCM de 16 bits, 48 kHz, estéreo
/// intercalado, y lo parte en trozos de 5 ms que caben en un paquete.
///
/// ReplayKit suele dar el audio de las apps en 16 bits **big-endian**, que AVAudioConverter no
/// acepta directamente; por eso las muestras se leen a mano y solo se usa el convertidor
/// para cambiar la frecuencia.
public final class ProcesadorAudio {
    public static let frecuencia: Double = 48_000
    public static let canales = 2
    /// 240 cuadros = 5 ms = 960 bytes por paquete.
    public static let cuadrosPorPaquete = 240

    /// (pts en µs, PCM s16le estéreo intercalado)
    public var alSalir: ((UInt64, Data) -> Void)?

    private let formatoSalida = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: ProcesadorAudio.frecuencia,
                                              channels: AVAudioChannelCount(ProcesadorAudio.canales), interleaved: true)!
    private var convertidor: AVAudioConverter?
    private var formatoEntrada: AVAudioFormat?
    private var pendiente = Data()

    public init() {}

    public func procesar(_ muestra: CMSampleBuffer) {
        guard let fmt = CMSampleBufferGetFormatDescription(muestra),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmt) else { return }
        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM else { return }

        var buffers: [Data] = []
        do {
            try muestra.withAudioBufferList { lista, _ in
                for b in lista {
                    guard let p = b.mData else { continue }
                    buffers.append(Data(bytes: p, count: Int(b.mDataByteSize)))
                }
            }
        } catch {
            return
        }
        guard let (izq, der) = Self.decodificar(asbd: asbd, buffers: buffers), !izq.isEmpty else { return }
        convertir(izq: izq, der: der, frecuencia: asbd.mSampleRate)
    }

    /// Lee las muestras según el formato. Devuelve los canales izquierdo y derecho en Float (−1…1).
    static func decodificar(asbd: AudioStreamBasicDescription, buffers: [Data]) -> ([Float], [Float])? {
        let flags = asbd.mFormatFlags
        let esFloat = flags & kAudioFormatFlagIsFloat != 0
        let bigEndian = flags & kAudioFormatFlagIsBigEndian != 0
        let separado = flags & kAudioFormatFlagIsNonInterleaved != 0
        let bits = Int(asbd.mBitsPerChannel)
        let canales = max(1, Int(asbd.mChannelsPerFrame))
        guard bits == 16 || bits == 32, let primero = buffers.first else { return nil }
        let bytesMuestra = bits / 8

        func leer(_ d: Data, _ i: Int) -> Float {
            let o = i * bytesMuestra
            guard o + bytesMuestra <= d.count else { return 0 }
            return d.withUnsafeBytes { raw -> Float in
                if bits == 16 {
                    var v = raw.loadUnaligned(fromByteOffset: o, as: UInt16.self)
                    v = bigEndian ? UInt16(bigEndian: v) : UInt16(littleEndian: v)
                    return Float(Int16(bitPattern: v)) / 32768
                }
                var v = raw.loadUnaligned(fromByteOffset: o, as: UInt32.self)
                v = bigEndian ? UInt32(bigEndian: v) : UInt32(littleEndian: v)
                return esFloat ? Float(bitPattern: v) : Float(Int32(bitPattern: v)) / 2_147_483_648
            }
        }

        var izq: [Float] = [], der: [Float] = []
        if separado {
            let n = primero.count / bytesMuestra
            let segundo = buffers.count > 1 ? buffers[1] : primero
            izq.reserveCapacity(n); der.reserveCapacity(n)
            for i in 0..<n {
                izq.append(leer(primero, i))
                der.append(leer(segundo, i))
            }
        } else {
            let n = primero.count / (bytesMuestra * canales)
            izq.reserveCapacity(n); der.reserveCapacity(n)
            for i in 0..<n {
                let l = leer(primero, i * canales)
                izq.append(l)
                der.append(canales > 1 ? leer(primero, i * canales + 1) : l)
            }
        }
        return (izq, der)
    }

    /// Cambia la frecuencia a 48 kHz y emite paquetes de 5 ms.
    func convertir(izq: [Float], der: [Float], frecuencia: Double) {
        if formatoEntrada?.sampleRate != frecuencia {
            formatoEntrada = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: frecuencia, channels: 2, interleaved: false)
            convertidor = formatoEntrada.flatMap { AVAudioConverter(from: $0, to: formatoSalida) }
        }
        guard let formatoEntrada, let convertidor,
              let entrada = AVAudioPCMBuffer(pcmFormat: formatoEntrada, frameCapacity: AVAudioFrameCount(izq.count)) else { return }
        entrada.frameLength = AVAudioFrameCount(izq.count)
        izq.withUnsafeBufferPointer { entrada.floatChannelData![0].update(from: $0.baseAddress!, count: izq.count) }
        der.withUnsafeBufferPointer { entrada.floatChannelData![1].update(from: $0.baseAddress!, count: der.count) }

        let capacidad = AVAudioFrameCount(Double(izq.count) * Self.frecuencia / frecuencia) + 64
        guard let salida = AVAudioPCMBuffer(pcmFormat: formatoSalida, frameCapacity: capacidad) else { return }
        var entregado = false
        var error: NSError?
        convertidor.convert(to: salida, error: &error) { _, estado in
            if entregado {
                estado.pointee = .noDataNow // conserva el estado del convertidor entre llamadas
                return nil
            }
            entregado = true
            estado.pointee = .haveData
            return entrada
        }
        guard error == nil, salida.frameLength > 0, let datos = salida.int16ChannelData else { return }
        pendiente.append(Data(bytes: datos[0], count: Int(salida.frameLength) * Self.canales * 2))

        let tamPaquete = Self.cuadrosPorPaquete * Self.canales * 2
        let ahora = ahoraMicros()
        while pendiente.count >= tamPaquete {
            let trozo = pendiente.prefix(tamPaquete)
            pendiente.removeFirst(tamPaquete)
            alSalir?(ahora, Data(trozo))
        }
    }
}

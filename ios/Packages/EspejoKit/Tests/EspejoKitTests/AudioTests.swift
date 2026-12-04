import XCTest
import AVFoundation
@testable import EspejoKit

final class AudioTests: XCTestCase {
    private func asbd(bits: UInt32, canales: UInt32, flags: AudioFormatFlags, frecuencia: Double = 44_100) -> AudioStreamBasicDescription {
        let bytes = bits / 8 * (flags & kAudioFormatFlagIsNonInterleaved != 0 ? 1 : canales)
        return AudioStreamBasicDescription(mSampleRate: frecuencia, mFormatID: kAudioFormatLinearPCM, mFormatFlags: flags,
                                           mBytesPerPacket: bytes, mFramesPerPacket: 1, mBytesPerFrame: bytes,
                                           mChannelsPerFrame: canales, mBitsPerChannel: bits, mReserved: 0)
    }

    /// Así entrega ReplayKit el audio de las apps: 16 bits big-endian, estéreo intercalado.
    func testDecodifica16BitsBigEndian() throws {
        let d = Data([0x40, 0x00, 0xC0, 0x00,   // L = 0.5, R = -0.5
                      0x7F, 0xFF, 0x00, 0x00])  // L ≈ 1,  R = 0
        let f = asbd(bits: 16, canales: 2, flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsPacked)
        let (l, r) = try XCTUnwrap(ProcesadorAudio.decodificar(asbd: f, buffers: [d]))
        XCTAssertEqual(l, [0.5, Float(32767) / 32768])
        XCTAssertEqual(r, [-0.5, 0])
    }

    func testDecodificaMonoLittleEndianDuplicandoCanal() throws {
        let d = Data([0x00, 0x20])  // 0x2000 = 0.25
        let f = asbd(bits: 16, canales: 1, flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked)
        let (l, r) = try XCTUnwrap(ProcesadorAudio.decodificar(asbd: f, buffers: [d]))
        XCTAssertEqual(l, [0.25]); XCTAssertEqual(r, [0.25])
    }

    func testDecodificaFloatNoIntercalado() throws {
        var a: Float = 0.75, b: Float = -0.25
        let f = asbd(bits: 32, canales: 2, flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved | kAudioFormatFlagIsPacked)
        let (l, r) = try XCTUnwrap(ProcesadorAudio.decodificar(asbd: f, buffers: [Data(bytes: &a, count: 4), Data(bytes: &b, count: 4)]))
        XCTAssertEqual(l, [0.75]); XCTAssertEqual(r, [-0.25])
    }

    /// 100 ms a 44,1 kHz deben salir como ~100 ms a 48 kHz en paquetes de 5 ms (960 bytes).
    func testConvierteA48kEnPaquetes() {
        let p = ProcesadorAudio()
        var paquetes: [Data] = []
        p.alSalir = { _, d in paquetes.append(d) }
        let n = 4410
        let seno = (0..<n).map { Float(sin(Double($0) * 2 * .pi * 440 / 44_100)) * 0.5 }
        for _ in 0..<3 { p.convertir(izq: seno, der: seno, frecuencia: 44_100) }
        XCTAssertTrue(paquetes.allSatisfy { $0.count == 960 })
        // 300 ms → 60 paquetes; el convertidor puede retener unas pocas muestras.
        XCTAssertGreaterThanOrEqual(paquetes.count, 55)
        XCTAssertLessThanOrEqual(paquetes.count, 60)
    }
}

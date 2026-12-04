import Foundation

/// Ajusta el bitrate según lo que reporta el PC, para que la cola de la Wi-Fi no crezca.
///
/// La latencia alta que se veía (RTT de 300 ms a 1,2 s) no venía de codificar ni de decodificar:
/// el iPhone enviaba más datos de los que la Wi-Fi podía subir y se formaba una cola.
/// El PC mide el RTT (su ping espera detrás del vídeo en esa misma cola) y lo reporta:
/// - si el RTT sube más de 40 ms sobre el mínimo o hay pérdidas → bitrate × 0,7;
/// - si sube más de 120 ms → además se deja de codificar hasta que la cola se vacíe;
/// - si todo va bien durante 1 s → bitrate × 1,08 (hasta el máximo elegido en la app).
public final class ControlTasa {
    public static let minimo = 2_000_000

    public let maximo: Int
    public private(set) var bitrate: Int
    public private(set) var drenando = false

    private var buenos = 0
    private var enfriamiento = 0
    private var perdidosPrevios: UInt32?

    public init(maximo: Int, inicial: Int) {
        self.maximo = max(Self.minimo, maximo)
        self.bitrate = min(self.maximo, max(Self.minimo, inicial))
    }

    /// Bitrate inicial razonable: ~0,15 bits por píxel, sin pasar del máximo.
    public static func inicialSugerido(ancho: Int, alto: Int, fps: Int, maximo: Int) -> Int {
        let porPixel = Int(Double(ancho * alto * max(1, fps)) * 0.15)
        return min(maximo, max(6_000_000, min(porPixel, 12_000_000)))
    }

    /// Procesa un reporte del PC (tiempos en µs). Devuelve true si cambió el bitrate.
    @discardableResult
    public func reporte(rtt: UInt32, rttMinimo: UInt32, perdidos: UInt32) -> Bool {
        let exceso = Int(rtt) - Int(rttMinimo)
        let nuevasPerdidas = perdidosPrevios.map { perdidos > $0 } ?? false
        perdidosPrevios = perdidos
        drenando = exceso > 120_000
        if enfriamiento > 0 { enfriamiento -= 1 }

        if exceso > 40_000 || nuevasPerdidas {
            buenos = 0
            // Tras bajar, esperar 1 s antes de volver a bajar: la cola tarda en vaciarse.
            guard enfriamiento == 0 else { return false }
            let nuevo = max(Self.minimo, bitrate * 7 / 10)
            enfriamiento = 2
            defer { bitrate = nuevo }
            return nuevo != bitrate
        }

        buenos += 1
        if buenos >= 2 && bitrate < maximo {
            bitrate = min(maximo, bitrate * 108 / 100)
            return true
        }
        return false
    }
}

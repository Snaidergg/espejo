import XCTest
@testable import EspejoKit

final class ControlTasaTests: XCTestCase {
    func testBajaConColaYEsperaAntesDeVolverABajar() {
        let c = ControlTasa(maximo: 40_000_000, inicial: 20_000_000)
        XCTAssertTrue(c.reporte(rtt: 300_000, rttMinimo: 20_000, perdidos: 0))
        XCTAssertEqual(c.bitrate, 14_000_000)
        XCTAssertTrue(c.drenando)
        // Enfriamiento: el siguiente reporte malo no vuelve a bajar.
        XCTAssertFalse(c.reporte(rtt: 250_000, rttMinimo: 20_000, perdidos: 0))
        XCTAssertEqual(c.bitrate, 14_000_000)
        XCTAssertTrue(c.reporte(rtt: 200_000, rttMinimo: 20_000, perdidos: 0))
        XCTAssertEqual(c.bitrate, 9_800_000)
    }

    func testSubeSiLaRedVaBienSinPasarDelMaximo() {
        let c = ControlTasa(maximo: 10_000_000, inicial: 9_000_000)
        XCTAssertFalse(c.reporte(rtt: 20_000, rttMinimo: 18_000, perdidos: 0))
        XCTAssertTrue(c.reporte(rtt: 20_000, rttMinimo: 18_000, perdidos: 0))
        XCTAssertEqual(c.bitrate, 9_720_000)
        c.reporte(rtt: 20_000, rttMinimo: 18_000, perdidos: 0)
        XCTAssertEqual(c.bitrate, 10_000_000)
        XCTAssertFalse(c.drenando)
    }

    func testLasPerdidasNuevasBajanElBitrate() {
        let c = ControlTasa(maximo: 20_000_000, inicial: 10_000_000)
        c.reporte(rtt: 20_000, rttMinimo: 20_000, perdidos: 5)
        XCTAssertTrue(c.reporte(rtt: 20_000, rttMinimo: 20_000, perdidos: 8))
        XCTAssertEqual(c.bitrate, 7_000_000)
    }

    func testNuncaBajaDelMinimo() {
        let c = ControlTasa(maximo: 20_000_000, inicial: 2_500_000)
        c.reporte(rtt: 900_000, rttMinimo: 20_000, perdidos: 0)
        XCTAssertEqual(c.bitrate, ControlTasa.minimo)
    }

    func testInicialSugerido() {
        // 884×1918 a 60 fps ≈ 15 Mbps → se limita a 12 Mbps para arrancar sin saturar.
        XCTAssertEqual(ControlTasa.inicialSugerido(ancho: 884, alto: 1918, fps: 60, maximo: 40_000_000), 12_000_000)
        XCTAssertEqual(ControlTasa.inicialSugerido(ancho: 406, alto: 882, fps: 60, maximo: 40_000_000), 6_000_000)
        XCTAssertEqual(ControlTasa.inicialSugerido(ancho: 884, alto: 1918, fps: 60, maximo: 8_000_000), 8_000_000)
    }
}

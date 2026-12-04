import XCTest
import CryptoKit
@testable import EspejoKit

final class ProtocoloTests: XCTestCase {
    let clave = Data(0..<32)

    private func hex(_ s: String) -> Data {
        var d = Data()
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            d.append(UInt8(s[i..<j], radix: 16)!)
            i = j
        }
        return d
    }

    /// Vectores generados con la librería `cryptography` de Python; el receptor C# usa los mismos.
    func testVectorHola() throws {
        let canal = CanalCifrado(clave: clave, sesion: 0x01020304, direccion: .telefonoAPC, secuenciaInicial: 5)
        var e = EscritorBytes()
        e.texto("iPad"); e.u8(Protocolo.codecH264)
        let p = try canal.sellar(.hola, e.datos)
        XCTAssertEqual(p, hex("45530101010203040000000000000005f61bc70b40fc8e1b29d145fa9669bc0ed4a33b5e086c"))
    }

    func testVectorPingDelPC() throws {
        let p = hex("45530106010203048000000000000007af9a7847afd36c5473e3ef7df5e98154fc71b6b56ce0aa19")
        let m = try CanalCifrado.abrir(p, clave: SymmetricKey(data: clave), direccionEsperada: .pcATelefono)
        XCTAssertEqual(m.tipo, .ping)
        XCTAssertEqual(m.sesion, 0x01020304)
        var l = LectorBytes(m.cuerpo)
        XCTAssertEqual(try l.u64(), 123456789)
    }

    func testRechazaDireccionContraria() throws {
        let canal = CanalCifrado(clave: clave, sesion: 9, direccion: .telefonoAPC)
        let p = try canal.sellar(.adios)
        XCTAssertThrowsError(try CanalCifrado.abrir(p, clave: SymmetricKey(data: clave), direccionEsperada: .pcATelefono))
    }

    func testRechazaManipulacion() throws {
        let canal = CanalCifrado(clave: clave, sesion: 9, direccion: .telefonoAPC)
        var p = try canal.sellar(.video, Data([1, 2, 3, 4]))
        p[p.count - 20] ^= 0xFF
        XCTAssertThrowsError(try CanalCifrado.abrir(p, clave: SymmetricKey(data: clave), direccionEsperada: .telefonoAPC))
    }

    func testFragmentacion() throws {
        let cuadro = Data((0..<3000).map { UInt8($0 % 251) })
        let frags = FragmentoVideo.partir(cuadro, idCuadro: 7, esClave: true, orientacion: 6, pts: 42)
        XCTAssertEqual(frags.count, 3)
        var unido = Data()
        for f in frags {
            let d = try FragmentoVideo.decodificar(f.codificar())
            XCTAssertEqual(d.idCuadro, 7); XCTAssertEqual(d.total, 3)
            XCTAssertTrue(d.esClave); XCTAssertEqual(d.orientacion, 6); XCTAssertEqual(d.pts, 42)
            unido.append(d.datos)
        }
        XCTAssertEqual(unido, cuadro)
    }

    func testQR() throws {
        let k = Data(0..<32).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let e = try XCTUnwrap(Emparejamiento(textoQR: "espejo://v1?h=192.168.1.20,10.0.0.5&p=47800&k=\(k)&n=Mi%20PC"))
        XCTAssertEqual(e.hosts, ["192.168.1.20", "10.0.0.5"])
        XCTAssertEqual(e.puerto, 47800)
        XCTAssertEqual(e.clave, clave)
        XCTAssertEqual(e.nombrePC, "Mi PC")
        XCTAssertNil(Emparejamiento(textoQR: "https://ejemplo.com"))
    }
}

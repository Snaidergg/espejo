import Foundation
import CryptoKit

/// Constantes del protocolo. Ver docs/protocolo.md.
public enum Protocolo {
    public static let magia: [UInt8] = [0x45, 0x53] // "ES"
    public static let version: UInt8 = 1
    public static let tamCabecera = 16
    public static let tamEtiqueta = 16
    public static let puertoPorDefecto: UInt16 = 47800
    /// Puerto TCP de 127.0.0.1 donde la app le pasa la configuración a la extensión.
    public static let puertoConfigLocal: UInt16 = 47801
    public static let maxDatosPorFragmento = 1150
    public static let codecH264: UInt8 = 1
}

public enum TipoMensaje: UInt8 {
    case hola = 1
    case bienvenida = 2
    case video = 3
    case audio = 4
    case pedirClave = 5
    case ping = 6
    case pong = 7
    case adios = 8
    case reporte = 9
}

public enum Direccion: UInt8 {
    case telefonoAPC = 0
    case pcATelefono = 1
}

/// Reloj monotónico en microsegundos.
public func ahoraMicros() -> UInt64 {
    DispatchTime.now().uptimeNanoseconds / 1000
}

// MARK: - Escritura y lectura de bytes (big-endian)

public struct EscritorBytes {
    public private(set) var datos = Data()
    public init() {}

    public mutating func u8(_ v: UInt8) { datos.append(v) }
    public mutating func u16(_ v: UInt16) { var b = v.bigEndian; withUnsafeBytes(of: &b) { datos.append(contentsOf: $0) } }
    public mutating func u32(_ v: UInt32) { var b = v.bigEndian; withUnsafeBytes(of: &b) { datos.append(contentsOf: $0) } }
    public mutating func u64(_ v: UInt64) { var b = v.bigEndian; withUnsafeBytes(of: &b) { datos.append(contentsOf: $0) } }
    public mutating func bytes(_ d: Data) { datos.append(d) }
    public mutating func texto(_ s: String) {
        var utf8 = Data(s.utf8)
        if utf8.count > 255 { utf8 = utf8.prefix(255) }
        u8(UInt8(utf8.count))
        datos.append(utf8)
    }
}

public struct LectorBytes {
    private let datos: [UInt8]
    public private(set) var posicion = 0
    public init(_ d: Data) { datos = [UInt8](d) }

    public var restantes: Int { datos.count - posicion }

    public mutating func u8() throws -> UInt8 {
        guard restantes >= 1 else { throw ErrorProtocolo.corto }
        defer { posicion += 1 }
        return datos[posicion]
    }
    public mutating func u16() throws -> UInt16 { UInt16(try entero(2)) }
    public mutating func u32() throws -> UInt32 { UInt32(try entero(4)) }
    public mutating func u64() throws -> UInt64 { try entero(8) }
    public mutating func resto() -> Data {
        defer { posicion = datos.count }
        return Data(datos[posicion...])
    }
    public mutating func texto() throws -> String {
        let n = Int(try u8())
        guard restantes >= n else { throw ErrorProtocolo.corto }
        defer { posicion += n }
        return String(decoding: datos[posicion..<posicion + n], as: UTF8.self)
    }
    private mutating func entero(_ n: Int) throws -> UInt64 {
        guard restantes >= n else { throw ErrorProtocolo.corto }
        var v: UInt64 = 0
        for i in 0..<n { v = (v << 8) | UInt64(datos[posicion + i]) }
        posicion += n
        return v
    }
}

public enum ErrorProtocolo: Error {
    case corto
    case magiaInvalida
    case versionInvalida
    case direccionInvalida
    case tipoDesconocido
}

// MARK: - Canal cifrado

/// Sella y abre paquetes con AES-256-GCM. La cabecera es el AAD y sus bytes 4…15 el nonce.
public final class CanalCifrado {
    public let clave: SymmetricKey
    public let sesion: UInt32
    public let direccion: Direccion
    private var secuencia: UInt64
    private let cerrojo = NSLock()

    public init(clave: Data, sesion: UInt32, direccion: Direccion, secuenciaInicial: UInt64? = nil) {
        self.clave = SymmetricKey(data: clave)
        self.sesion = sesion
        self.direccion = direccion
        // Arrancar en la hora actual (µs) evita repetir nonces si la app se reinicia con la misma sesión.
        self.secuencia = (secuenciaInicial ?? UInt64(Date().timeIntervalSince1970 * 1_000_000)) & 0x7FFF_FFFF_FFFF_FFFF
    }

    public static func cabecera(tipo: UInt8, sesion: UInt32, secuenciaConDireccion: UInt64) -> Data {
        var e = EscritorBytes()
        e.u8(Protocolo.magia[0]); e.u8(Protocolo.magia[1])
        e.u8(Protocolo.version)
        e.u8(tipo)
        e.u32(sesion)
        e.u64(secuenciaConDireccion)
        return e.datos
    }

    public func sellar(_ tipo: TipoMensaje, _ cuerpo: Data = Data()) throws -> Data {
        cerrojo.lock()
        let seq = secuencia
        secuencia &+= 1
        cerrojo.unlock()
        let seqDir = (seq & 0x7FFF_FFFF_FFFF_FFFF) | (UInt64(direccion.rawValue) << 63)
        let cab = Self.cabecera(tipo: tipo.rawValue, sesion: sesion, secuenciaConDireccion: seqDir)
        let nonce = try AES.GCM.Nonce(data: cab[4..<16])
        let caja = try AES.GCM.seal(cuerpo, using: clave, nonce: nonce, authenticating: cab)
        var paquete = cab
        paquete.append(caja.ciphertext)
        paquete.append(caja.tag)
        return paquete
    }

    public struct Abierto {
        public let tipo: TipoMensaje
        public let sesion: UInt32
        public let cuerpo: Data
    }

    /// Abre un paquete. `direccionEsperada` es la del emisor (evita reflejar paquetes propios).
    public static func abrir(_ paquete: Data, clave: SymmetricKey, direccionEsperada: Direccion) throws -> Abierto {
        let p = Data(paquete) // índices desde 0
        guard p.count >= Protocolo.tamCabecera + Protocolo.tamEtiqueta else { throw ErrorProtocolo.corto }
        guard p[0] == Protocolo.magia[0], p[1] == Protocolo.magia[1] else { throw ErrorProtocolo.magiaInvalida }
        guard p[2] == Protocolo.version else { throw ErrorProtocolo.versionInvalida }
        guard let tipo = TipoMensaje(rawValue: p[3]) else { throw ErrorProtocolo.tipoDesconocido }
        guard (p[8] >> 7) == direccionEsperada.rawValue else { throw ErrorProtocolo.direccionInvalida }
        let cab = p.prefix(Protocolo.tamCabecera)
        let nonce = try AES.GCM.Nonce(data: cab[4..<16])
        let cifrado = p[Protocolo.tamCabecera..<(p.count - Protocolo.tamEtiqueta)]
        let tag = p.suffix(Protocolo.tamEtiqueta)
        let caja = try AES.GCM.SealedBox(nonce: nonce, ciphertext: cifrado, tag: tag)
        let cuerpo = try AES.GCM.open(caja, using: clave, authenticating: cab)
        var l = LectorBytes(cab)
        _ = try l.u32()
        let sesion = try l.u32()
        return Abierto(tipo: tipo, sesion: sesion, cuerpo: cuerpo)
    }
}

// MARK: - Cuerpos de mensajes

public struct FragmentoVideo {
    public var idCuadro: UInt32
    public var indice: UInt16
    public var total: UInt16
    public var esClave: Bool
    public var orientacion: UInt8
    public var pts: UInt64
    public var datos: Data

    public init(idCuadro: UInt32, indice: UInt16, total: UInt16, esClave: Bool, orientacion: UInt8, pts: UInt64, datos: Data) {
        self.idCuadro = idCuadro; self.indice = indice; self.total = total
        self.esClave = esClave; self.orientacion = orientacion; self.pts = pts; self.datos = datos
    }

    public func codificar() -> Data {
        var e = EscritorBytes()
        e.u32(idCuadro); e.u16(indice); e.u16(total)
        e.u8(esClave ? 1 : 0); e.u8(orientacion); e.u64(pts)
        e.bytes(datos)
        return e.datos
    }

    public static func decodificar(_ d: Data) throws -> FragmentoVideo {
        var l = LectorBytes(d)
        let id = try l.u32(), i = try l.u16(), t = try l.u16()
        let b = try l.u8(), o = try l.u8(), pts = try l.u64()
        return FragmentoVideo(idCuadro: id, indice: i, total: t, esClave: b & 1 == 1, orientacion: o, pts: pts, datos: l.resto())
    }

    /// Parte un cuadro Annex-B en fragmentos.
    public static func partir(_ cuadro: Data, idCuadro: UInt32, esClave: Bool, orientacion: UInt8, pts: UInt64,
                              maximo: Int = Protocolo.maxDatosPorFragmento) -> [FragmentoVideo] {
        let bytes = Data(cuadro)
        let total = max(1, (bytes.count + maximo - 1) / maximo)
        return (0..<total).map { i in
            let ini = i * maximo
            let fin = min(bytes.count, ini + maximo)
            return FragmentoVideo(idCuadro: idCuadro, indice: UInt16(i), total: UInt16(total), esClave: esClave,
                                  orientacion: orientacion, pts: pts, datos: bytes[ini..<fin])
        }
    }
}

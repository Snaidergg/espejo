import Foundation

/// Datos que vienen en el QR del PC, más los ajustes de calidad elegidos en la app.
public struct Emparejamiento: Codable, Equatable {
    public var hosts: [String]
    public var puerto: UInt16
    public var clave: Data
    public var nombrePC: String
    public var ajustes: AjustesVideo

    public init(hosts: [String], puerto: UInt16, clave: Data, nombrePC: String, ajustes: AjustesVideo = AjustesVideo()) {
        self.hosts = hosts; self.puerto = puerto; self.clave = clave; self.nombrePC = nombrePC; self.ajustes = ajustes
    }

    /// Lee `espejo://v1?h=ip1,ip2&p=47800&k=<base64url>&n=Nombre`.
    public init?(textoQR: String) {
        guard let comp = URLComponents(string: textoQR.trimmingCharacters(in: .whitespacesAndNewlines)),
              comp.scheme == "espejo" else { return nil }
        var valores: [String: String] = [:]
        for item in comp.queryItems ?? [] { valores[item.name] = item.value ?? "" }
        let hosts = (valores["h"] ?? "").split(separator: ",").map(String.init).filter { !$0.isEmpty }
        guard !hosts.isEmpty,
              let clave = Self.base64URL(valores["k"] ?? ""), clave.count == 32 else { return nil }
        self.hosts = hosts
        self.puerto = UInt16(valores["p"] ?? "") ?? Protocolo.puertoPorDefecto
        self.clave = clave
        self.nombrePC = valores["n"] ?? "PC"
        self.ajustes = AjustesVideo()
    }

    static func base64URL(_ s: String) -> Data? {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        return Data(base64Encoded: b)
    }
}

public struct AjustesVideo: Codable, Equatable {
    /// Lado más largo de la imagen enviada (px). 1920 = calidad 1080p.
    public var ladoMaximo: Int = 1920
    public var bitrateMbps: Int = 16
    public var fps: Int = 60

    public init(ladoMaximo: Int = 1920, bitrateMbps: Int = 16, fps: Int = 60) {
        self.ladoMaximo = ladoMaximo; self.bitrateMbps = bitrateMbps; self.fps = fps
    }
}

/// Guarda el emparejamiento en los UserDefaults del proceso (app o extensión, cada uno el suyo).
public enum AlmacenEmparejamiento {
    private static let claveDefaults = "espejo.emparejamiento"

    public static func cargar() -> Emparejamiento? {
        guard let d = UserDefaults.standard.data(forKey: claveDefaults) else { return nil }
        return try? JSONDecoder().decode(Emparejamiento.self, from: d)
    }

    public static func guardar(_ e: Emparejamiento?) {
        if let e, let d = try? JSONEncoder().encode(e) {
            UserDefaults.standard.set(d, forKey: claveDefaults)
        } else {
            UserDefaults.standard.removeObject(forKey: claveDefaults)
        }
    }
}

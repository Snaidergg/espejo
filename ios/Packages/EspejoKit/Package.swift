// swift-tools-version:5.9
// Núcleo compartido por la app y la extensión de transmisión.
// Se prueba con `swift test` en GitHub Actions sin compilar la app.
import PackageDescription

let package = Package(
    name: "EspejoKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "EspejoKit", targets: ["EspejoKit"]),
    ],
    targets: [
        .target(name: "EspejoKit"),
        .testTarget(name: "EspejoKitTests", dependencies: ["EspejoKit"]),
    ]
)

import SwiftUI

@main
struct EspejoApp: App {
    @StateObject private var modelo = ModeloApp()
    @Environment(\.scenePhase) private var fase

    var body: some Scene {
        WindowGroup {
            VistaPrincipal()
                .environmentObject(modelo)
                .preferredColorScheme(.dark)
        }
        .onChange(of: fase) { _, nueva in
            if nueva == .active { modelo.reactivar() }
        }
    }
}

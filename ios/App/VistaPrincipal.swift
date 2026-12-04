import SwiftUI
import EspejoKit

struct VistaPrincipal: View {
    @EnvironmentObject var modelo: ModeloApp
    @State private var escaneando = false
    @State private var qrInvalido = false
    @State private var controlador = ControladorSelector()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    if let e = modelo.emparejamiento {
                        tarjetaPC(e)
                        botonTransmitir
                        ajustes(e.ajustes)
                        ayuda
                    } else {
                        sinEmparejar
                    }
                }
                .padding()
            }
            .navigationTitle("Espejo")
            .sheet(isPresented: $escaneando) {
                ZStack(alignment: .bottom) {
                    EscanerQR { texto in
                        escaneando = false
                        if !modelo.usarQR(texto) { qrInvalido = true }
                    }
                    .ignoresSafeArea()
                    Text("Apunta al QR que muestra Espejo en tu PC")
                        .padding()
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 40)
                }
            }
            .alert("Ese QR no es de Espejo", isPresented: $qrInvalido) {
                Button("OK", role: .cancel) {}
            }
        }
    }

    private var sinEmparejar: some View {
        VStack(spacing: 16) {
            Image(systemName: "display.and.arrow.down")
                .font(.system(size: 64))
                .foregroundStyle(.tint)
                .padding(.top, 40)
            Text("Abre el receptor de Espejo en tu PC y escanea el código QR que aparece.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button {
                escaneando = true
            } label: {
                Label("Escanear QR del PC", systemImage: "qrcode.viewfinder")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
    }

    private func tarjetaPC(_ e: Emparejamiento) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "desktopcomputer")
                Text(e.nombrePC).font(.headline)
                Spacer()
                Menu {
                    Button("Escanear otro QR", systemImage: "qrcode.viewfinder") { escaneando = true }
                    Button("Olvidar este PC", systemImage: "trash", role: .destructive) { modelo.olvidar() }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
            Text(e.hosts.joined(separator: " · ") + " : \(e.puerto)")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
            HStack {
                switch modelo.estadoPrueba {
                case .nada: Text("Sin probar").foregroundStyle(.secondary)
                case .probando: ProgressView(); Text("Conectando…")
                case .ok(let quien): Image(systemName: "checkmark.circle.fill").foregroundStyle(.green); Text("Conectado a \(quien)")
                case .fallo: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red); Text("No responde")
                }
                Spacer()
                Button("Probar") { modelo.probarConexion() }
                    .disabled(modelo.estadoPrueba == .probando)
            }
            .font(.subheadline)
            if modelo.estadoPrueba == .fallo {
                Text("Revisa que el receptor esté abierto, que ambos estén en la misma Wi-Fi y que el Firewall de Windows permita Espejo en redes privadas.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 16))
    }

    private var botonTransmitir: some View {
        ZStack {
            // El selector del sistema tiene que estar en pantalla para funcionar.
            SelectorTransmision(controlador: controlador)
                .frame(width: 44, height: 44)
                .opacity(0.02)
            Button {
                controlador.abrir()
            } label: {
                Label("Transmitir pantalla", systemImage: "dot.radiowaves.left.and.right")
                    .font(.title3.bold())
                    .frame(maxWidth: .infinity, minHeight: 56)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
        }
    }

    private func ajustes(_ a: AjustesVideo) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Calidad").font(.headline)
            Picker("Resolución", selection: Binding(
                get: { a.ladoMaximo },
                set: { var n = a; n.ladoMaximo = $0; modelo.cambiarAjustes(n) })) {
                Text("720p").tag(1280)
                Text("1080p").tag(1920)
                Text("1440p").tag(2560)
            }
            .pickerStyle(.segmented)
            Picker("Cuadros por segundo", selection: Binding(
                get: { a.fps },
                set: { var n = a; n.fps = $0; modelo.cambiarAjustes(n) })) {
                Text("30 fps").tag(30)
                Text("60 fps").tag(60)
            }
            .pickerStyle(.segmented)
            HStack {
                Text("Bitrate máx.")
                Slider(value: Binding(
                    get: { Double(a.bitrateMbps) },
                    set: { var n = a; n.bitrateMbps = Int($0); modelo.cambiarAjustes(n) }), in: 4...40, step: 2)
                Text("\(a.bitrateMbps) Mbps").monospacedDigit().frame(width: 72, alignment: .trailing)
            }
            Toggle(isOn: Binding(
                get: { a.audio },
                set: { var n = a; n.audio = $0; modelo.cambiarAjustes(n) })) {
                VStack(alignment: .leading) {
                    Text("Enviar audio")
                    Text("Sonido de los juegos. El micrófono se activa con su botón al iniciar la transmisión.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Text("El bitrate se ajusta solo según la Wi-Fi, sin pasar de este máximo. Los cambios se aplican en la siguiente transmisión.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding()
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 16))
    }

    private var ayuda: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Consejos").font(.headline)
            Text("• Lo más rápido: conecta el iPhone al PC con el cable. El receptor lo detecta solo y la imagen pasa por USB; si lo desconectas, sigue por Wi-Fi.")
            Text("• Por Wi-Fi, usa la red de 5 GHz y, si puedes, conecta el PC al router por cable.")
            Text("• También puedes empezar desde el Centro de Control: mantén pulsado el botón de grabar y elige Espejo.")
            Text("• Activa \"No molestar\" para que las notificaciones no salgan en el stream.")
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

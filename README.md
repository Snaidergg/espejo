# Espejo

Envía la pantalla del iPhone al PC por la red local, con poca latencia, para usarla en streams (OBS).
Sin capturadora, sin Mac y sin depender de apps de terceros.

```
iPhone (ReplayKit → H.264 por hardware → AES-GCM) ──Wi-Fi (UDP) o cable USB (TCP)──► PC (FFmpeg → ventana → OBS)
```

## Partes

| Carpeta | Qué es |
|---|---|
| `ios/App` | App SwiftUI: escanea el QR, prueba la conexión, ajustes de calidad y botón "Transmitir". |
| `ios/Transmision` | Extensión de transmisión (ReplayKit): captura **toda** la pantalla, la codifica y la envía. |
| `ios/Packages/EspejoKit` | Núcleo compartido: protocolo, cifrado, codificador VideoToolbox, emisor UDP. |
| `pc/Espejo.Receptor` | Receptor para Windows (.NET 8, WPF + FFmpeg): muestra el QR y la imagen. |
| `docs/protocolo.md` | Formato de los paquetes. |

## Compilar

- **iPhone**: GitHub Actions (`.github/workflows/ios.yml`) genera `Espejo.ipa` sin firmar → instalar con **Sideloadly**.
  La app tiene 2 identificadores (app + extensión). Con un Apple ID gratuito hay que volver a firmar cada 7 días.
- **PC**: GitHub Actions (`pc.yml`) genera la carpeta `Espejo-PC` (autocontenida, no hace falta instalar .NET).
  En local: `pc/tools/descargar-ffmpeg.ps1` y luego `dotnet run --project pc/Espejo.Receptor`.

## Uso

1. Abre `Espejo.exe` en el PC. La primera vez, Windows pregunta por el Firewall: permite **redes privadas**.
2. En el iPhone abre Espejo → **Escanear QR del PC** → acepta el permiso de **red local**.
3. Pulsa **Transmitir pantalla** → *Iniciar transmisión*.
   Con el iPhone conectado al PC por cable, la imagen pasa por USB automáticamente (la barra del receptor dice "USB").
4. En OBS: fuente **Captura de ventana** → `[Espejo.exe]: Espejo — …`.
5. Audio: fuente **Captura de audio de aplicación** → `[Espejo.exe]`. El micrófono del iPhone se activa con su botón en la hoja *Iniciar transmisión*.

Teclas del receptor: `F11`/doble clic pantalla completa · `H` ocultar estado · `R` girar · `G` fondo verde · `N` nueva clave.

## Fases

- [x] v0.1 — vídeo H.264, emparejamiento por QR, cifrado, medición de latencia.
- [x] v0.1.1–0.1.2 — control de tasa según la Wi-Fi, giro correcto, Wi-Fi despierta con pantalla quieta.
- [x] v0.2 — modo cable USB (usbmuxd), con vuelta automática a Wi-Fi.
- [x] v0.3 — audio de las apps y micrófono (PCM 48 kHz, búfer contra saltos de red).
- [x] v0.3.1 — audio a la par del vídeo: el búfer gasta lo que sobra (2 % más rápido) y solo crece si la red da saltos.
- [ ] Descubrimiento por Bonjour + PIN.
- [ ] v0.4 — HEVC, decodificación por GPU (D3D11VA), ajustes en vivo desde la app.

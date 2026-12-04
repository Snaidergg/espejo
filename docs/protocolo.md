# Protocolo de Espejo (v1)

Por **Wi-Fi** todo viaja por **UDP** en la red local (puerto del PC: **47800**).
Por **cable USB** los mismos paquetes viajan por **TCP**: la extensión del iPhone escucha en el
puerto **47802** y el receptor abre un túnel hasta él con el servicio de Apple `usbmuxd`
(127.0.0.1:27015 en Windows, viene con iTunes). En TCP cada paquete va precedido de su longitud (u32).
Si llega un `hola` por el cable con la misma sesión, ambos lados cambian a USB sin reiniciar;
si se desconecta el cable, el iPhone vuelve a enviar `hola` por Wi-Fi.
Todos los enteros van en **big-endian**.

## Emparejamiento (QR)

El receptor del PC muestra un QR con este texto:

```
espejo://v1?h=192.168.1.20,10.0.0.5&p=47800&k=<clave base64url, 32 bytes>&n=<nombre del PC>
```

- `h`: IPs IPv4 candidatas del PC (el iPhone prueba todas y se queda con la primera que responde).
- `p`: puerto UDP.
- `k`: clave AES-256 de 32 bytes en base64url sin relleno. Se guarda en el PC
  (`%APPDATA%\Espejo\config.json`) para no tener que escanear cada vez.
- `n`: nombre del PC (solo informativo).

## Paquete

```
 0      2     3      4          8                     16
 +------+-----+------+----------+---------------------+---------------------------+--------+
 | "ES" | ver | tipo | sesión   | secuencia + direcc. | cuerpo cifrado (AES-GCM)  | tag 16 |
 +------+-----+------+----------+---------------------+---------------------------+--------+
   2 B    1 B   1 B     4 B            8 B
```

- `ver` = 1.
- `sesión`: número aleatorio que elige el iPhone al iniciar cada transmisión. El PC responde con la misma.
- `secuencia`: contador de 64 bits; el **bit más alto** indica la dirección
  (0 = iPhone→PC, 1 = PC→iPhone). Cada lado arranca su contador en la hora actual en
  microsegundos, así nunca se repite aunque una app se reinicie.
- **Nonce AES-GCM** (12 bytes) = bytes 4…15 de la cabecera (sesión + secuencia).
- **Datos autenticados (AAD)** = los 16 bytes de la cabecera.
- Paquete = cabecera ‖ texto cifrado ‖ tag (16 bytes).

## Mensajes (cuerpo descifrado)

| tipo | nombre      | dirección   | cuerpo |
|-----:|-------------|-------------|--------|
| 1 | `hola`        | iPhone→PC | nombre (u8 longitud + UTF-8), codec u8 (1 = H.264) |
| 2 | `bienvenida`  | PC→iPhone | nombre del PC (u8 longitud + UTF-8) |
| 3 | `video`       | iPhone→PC | idCuadro u32, índice u16, total u16, banderas u8 (bit0 = cuadro clave), orientación u8, pts u64 (µs, reloj del iPhone), datos |
| 4 | `audio`       | iPhone→PC | fuente u8 (0 = apps, 1 = micrófono), canales u8 (2), frecuencia u32 (48000), pts u64 (µs), PCM s16le intercalado (240 cuadros = 5 ms) |
| 5 | `pedirClave`  | PC→iPhone | vacío — pide un cuadro clave (IDR) |
| 6 | `ping`        | PC→iPhone | tPC u64 (µs, reloj del PC) |
| 7 | `pong`        | iPhone→PC | tPC u64 (eco), tTeléfono u64 (µs) |
| 8 | `adios`       | ambos     | vacío |
| 9 | `reporte`     | PC→iPhone | rtt u32 (µs), rttMínimo u32 (µs, últimos 30 s), perdidos u32 (acumulado) |

### Vídeo

- H.264 en formato **Annex-B** (códigos de inicio `00 00 00 01`). Los cuadros clave llevan SPS y PPS delante.
- Cada cuadro se parte en fragmentos de hasta 1150 bytes de datos (el paquete entero cabe en 1 MTU).
- `orientación` es el valor de `CGImagePropertyOrientation` que entrega ReplayKit
  (1 = normal, 3 = 180°, 6 = el receptor gira 270°, 8 = el receptor gira 90°; comprobado con iPhone real).
- Si el PC pierde un fragmento, descarta ese cuadro y todos los siguientes hasta recibir un cuadro clave,
  que pide con `pedirClave` (como mucho cada 300 ms).

### Audio

- ReplayKit entrega el audio en formatos variables (las apps suelen venir en 16 bits big-endian a 44,1 kHz).
  El iPhone lo convierte a PCM s16le, 48 kHz, estéreo y lo envía en paquetes de 5 ms (~1,5 Mbps por fuente).
- El audio no se salta por congestión (solo el vídeo).
- El PC tiene un búfer por fuente: empieza a sonar con 40 ms acumulados, vuelve a acumular si se vacía
  y descarta lo más viejo si pasa de 120 ms. Mezcla las fuentes y las reproduce por WASAPI.

### Conexión

1. El iPhone envía `hola` a todas las IPs del QR cada 500 ms.
2. El PC responde `bienvenida` y `pedirClave`. El iPhone se queda con esa IP.
3. El PC envía `ping` cada 200 ms; el iPhone contesta `pong`. Con eso el PC calcula el RTT y la
   diferencia de relojes para estimar la latencia de extremo a extremo.
4. Cada 500 ms el PC envía `reporte` con el menor RTT de ese intervalo. El iPhone baja el bitrate (×0,7) si el RTT supera el mínimo en más de 40 ms
   o hay pérdidas nuevas, deja de codificar si lo supera en más de 120 ms, y lo sube (×1,08) si la red va bien.
   Como mucho fuerza un cuadro clave por segundo.
5. Si el iPhone no recibe nada en 3 s, vuelve al paso 1. Si el PC no recibe nada en 3 s, vuelve a mostrar el QR.

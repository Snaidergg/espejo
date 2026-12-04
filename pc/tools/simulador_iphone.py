"""Simula el iPhone: envía un archivo .h264 (Annex-B) al receptor con el protocolo de Espejo.

Uso:  python simulador_iphone.py video.h264 [--host 127.0.0.1] [--perdida 0.01]
Requiere:  pip install cryptography
Lee la clave de %APPDATA%\\Espejo\\config.json (la misma que pone el QR).
"""
import argparse, base64, json, os, random, socket, struct, threading, time
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

T_HOLA, T_BIENVENIDA, T_VIDEO, T_AUDIO, T_PEDIR_CLAVE, T_PING, T_PONG, T_ADIOS, T_REPORTE = 1, 2, 3, 4, 5, 6, 7, 8, 9
AUDIO_SILENCIO = bytes(960)  # 5 ms de silencio, 48 kHz estéreo s16le
MAX_FRAG = 1150


def micros():
    return time.perf_counter_ns() // 1000


class Canal:
    def __init__(self, clave):
        self.aes = AESGCM(clave)
        self.sesion = random.randint(1, 0xFFFFFFFF)
        self.seq = (time.time_ns() // 1000) & 0x7FFFFFFFFFFFFFFF
        self.lock = threading.Lock()

    def sellar(self, tipo, cuerpo=b""):
        with self.lock:
            seq = self.seq
            self.seq += 1
        cab = b"ES" + bytes([1, tipo]) + struct.pack(">IQ", self.sesion, seq)
        return cab + self.aes.encrypt(cab[4:16], cuerpo, cab)

    def abrir(self, p):
        cab = p[:16]
        if cab[:2] != b"ES" or (cab[8] >> 7) != 1:
            return None
        try:
            return cab[3], struct.unpack(">I", cab[4:8])[0], self.aes.decrypt(cab[4:16], p[16:], cab)
        except Exception:
            return None


def cuadros_annexb(datos):
    """Agrupa las NAL en cuadros (una porción por cuadro)."""
    pos, nals = [], []
    i = 0
    while True:
        i = datos.find(b"\x00\x00\x01", i)
        if i < 0:
            break
        inicio = i - 1 if i > 0 and datos[i - 1] == 0 else i
        pos.append((inicio, i + 3))
        i += 3
    for k, (ini, cuerpo) in enumerate(pos):
        fin = pos[k + 1][0] if k + 1 < len(pos) else len(datos)
        nals.append(datos[cuerpo:fin])
    cuadro, tiene_porcion, clave = [], False, False
    for n in nals:
        t = n[0] & 0x1F
        if (t in (7, 9) or t in (1, 5)) and tiene_porcion:
            yield b"".join(b"\x00\x00\x00\x01" + x for x in cuadro), clave
            cuadro, tiene_porcion, clave = [], False, False
        cuadro.append(n)
        if t in (1, 5):
            tiene_porcion = True
        if t == 5:
            clave = True
    if cuadro:
        yield b"".join(b"\x00\x00\x00\x01" + x for x in cuadro), clave


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("video")
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--fps", type=int, default=60)
    ap.add_argument("--perdida", type=float, default=0.0, help="fracción de paquetes a descartar")
    ap.add_argument("--vueltas", type=int, default=3)
    a = ap.parse_args()

    cfg = json.load(open(os.path.join(os.environ["APPDATA"], "Espejo", "config.json")))
    canal = Canal(base64.b64decode(cfg["Clave"]))
    destino = (a.host, cfg.get("Puerto", 47800))
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(0.5)

    conectado = threading.Event()
    vivo = True
    pedidos = [0]
    reportes = []

    def recibir():
        while vivo:
            try:
                p, _ = s.recvfrom(2048)
            except (socket.timeout, OSError):
                continue
            m = canal.abrir(p)
            if not m or m[1] != canal.sesion:
                continue
            tipo, _, cuerpo = m
            if tipo == T_BIENVENIDA:
                print("Conectado a", cuerpo[1:1 + cuerpo[0]].decode())
                conectado.set()
            elif tipo == T_PING:
                s.sendto(canal.sellar(T_PONG, cuerpo[:8] + struct.pack(">Q", micros())), destino)
            elif tipo == T_REPORTE:
                rtt, rtt_min, perdidos = struct.unpack(">III", cuerpo[:12])
                reportes.append((rtt, rtt_min, perdidos))
            elif tipo == T_PEDIR_CLAVE:
                pedidos[0] += 1

    threading.Thread(target=recibir, daemon=True).start()
    nombre = "Simulador".encode()
    while not conectado.is_set():
        s.sendto(canal.sellar(T_HOLA, bytes([len(nombre)]) + nombre + b"\x01"), destino)
        conectado.wait(0.5)

    cuadros = list(cuadros_annexb(open(a.video, "rb").read()))
    print(f"{len(cuadros)} cuadros, {sum(1 for _, c in cuadros if c)} clave")
    id_cuadro, enviados, descartados = 0, 0, 0
    intervalo = 1 / a.fps
    siguiente = time.perf_counter()
    for _ in range(a.vueltas):
        for datos, clave in cuadros:
            id_cuadro = (id_cuadro + 1) & 0xFFFFFFFF
            total = (len(datos) + MAX_FRAG - 1) // MAX_FRAG
            pts = micros()
            for i in range(total):
                trozo = datos[i * MAX_FRAG:(i + 1) * MAX_FRAG]
                cuerpo = struct.pack(">IHHBBQ", id_cuadro, i, total, 1 if clave else 0, 1, pts) + trozo
                if random.random() < a.perdida:
                    descartados += 1
                    continue
                s.sendto(canal.sellar(T_VIDEO, cuerpo), destino)
                enviados += 1
            # Audio en silencio (para no hacer ruido al probar): 5 ms por paquete.
            for _ in range(max(1, round(1000 / a.fps / 5))):
                s.sendto(canal.sellar(T_AUDIO, struct.pack(">BBIQ", 0, 2, 48000, micros()) + AUDIO_SILENCIO), destino)
            siguiente += intervalo
            espera = siguiente - time.perf_counter()
            if espera > 0:
                time.sleep(espera)
    s.sendto(canal.sellar(T_ADIOS), destino)
    vivo = False
    print(f"paquetes enviados {enviados}, descartados {descartados}, cuadros clave pedidos por el PC {pedidos[0]}")
    if reportes:
        print(f"reportes {len(reportes)}, último rtt {reportes[-1][0]/1000:.1f} ms, mínimo {reportes[-1][1]/1000:.1f} ms, perdidos {reportes[-1][2]}")


if __name__ == "__main__":
    main()

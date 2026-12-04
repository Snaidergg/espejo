"""Simula el servicio USB de Apple (usbmuxd) con un iPhone transmitiendo por cable.

Sirve para probar el modo USB del receptor sin el teléfono:
    set ESPEJO_USBMUX_PUERTO=27115   (en la consola donde se abre Espejo.exe)
    python usbmux_simulado.py video.h264 --puerto 27115
"""
import argparse, base64, json, os, plistlib, socket, struct, sys, threading, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from simulador_iphone import Canal, cuadros_annexb, micros, MAX_FRAG, T_HOLA, T_BIENVENIDA, T_VIDEO, T_PING, T_PONG, T_ADIOS, T_REPORTE

PUERTO_APP = 47802


def leer_exacto(s, n):
    d = b""
    while len(d) < n:
        x = s.recv(n - len(d))
        if not x:
            raise ConnectionError
        d += x
    return d


def responder(s, plist):
    cuerpo = plistlib.dumps(plist)
    s.sendall(struct.pack("<IIII", 16 + len(cuerpo), 1, 8, 1) + cuerpo)


def telefono(s, canal, cuadros, fps, estado):
    """Hace de extensión del iPhone sobre el túnel TCP (paquetes con longitud u32 big-endian)."""
    lock = threading.Lock()

    def enviar(p):
        with lock:
            s.sendall(struct.pack(">I", len(p)) + p)

    conectado = threading.Event()

    def recibir():
        try:
            while True:
                n = struct.unpack(">I", leer_exacto(s, 4))[0]
                m = canal.abrir(leer_exacto(s, n))
                if not m or m[1] != canal.sesion:
                    continue
                tipo, _, cuerpo = m
                if tipo == T_BIENVENIDA:
                    conectado.set()
                elif tipo == T_PING:
                    enviar(canal.sellar(T_PONG, cuerpo[:8] + struct.pack(">Q", micros())))
                elif tipo == T_REPORTE:
                    estado["reportes"].append(struct.unpack(">III", cuerpo[:12]))
        except (ConnectionError, OSError):
            pass

    threading.Thread(target=recibir, daemon=True).start()
    nombre = b"iPhone USB"
    enviar(canal.sellar(T_HOLA, bytes([len(nombre)]) + nombre + b"\x01"))
    if not conectado.wait(3):
        print("el receptor no respondió por USB")
        return
    print("Conectado por USB")
    id_cuadro, siguiente = 0, time.perf_counter()
    for datos, clave in cuadros:
        id_cuadro += 1
        total = (len(datos) + MAX_FRAG - 1) // MAX_FRAG
        pts = micros()
        for i in range(total):
            cuerpo = struct.pack(">IHHBBQ", id_cuadro, i, total, 1 if clave else 0, 1, pts) + datos[i * MAX_FRAG:(i + 1) * MAX_FRAG]
            enviar(canal.sellar(T_VIDEO, cuerpo))
        siguiente += 1 / fps
        if (e := siguiente - time.perf_counter()) > 0:
            time.sleep(e)
    enviar(canal.sellar(T_ADIOS))
    estado["terminado"] = True


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("video")
    ap.add_argument("--puerto", type=int, default=27115)
    ap.add_argument("--fps", type=int, default=60)
    a = ap.parse_args()
    cfg = json.load(open(os.path.join(os.environ["APPDATA"], "Espejo", "config.json")))
    canal = Canal(base64.b64decode(cfg["Clave"]))
    cuadros = list(cuadros_annexb(open(a.video, "rb").read()))
    estado = {"reportes": [], "terminado": False, "listados": 0}

    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", a.puerto))
    srv.listen()
    srv.settimeout(1)
    print(f"usbmuxd simulado en 127.0.0.1:{a.puerto}")
    inicio = time.time()
    while not estado["terminado"] and time.time() - inicio < 60:
        try:
            s, _ = srv.accept()
        except socket.timeout:
            continue
        cab = leer_exacto(s, 16)
        largo = struct.unpack("<IIII", cab)[0] - 16
        msg = plistlib.loads(leer_exacto(s, largo))
        if msg["MessageType"] == "ListDevices":
            estado["listados"] += 1
            responder(s, {"DeviceList": [{"DeviceID": 7, "MessageType": "Attached",
                                          "Properties": {"ConnectionType": "USB", "DeviceID": 7}}]})
            s.close()
        elif msg["MessageType"] == "Connect":
            puerto = struct.unpack(">H", struct.pack("<H", msg["PortNumber"]))[0]
            ok = msg["DeviceID"] == 7 and puerto == PUERTO_APP
            responder(s, {"MessageType": "Result", "Number": 0 if ok else 3})
            if ok:
                threading.Thread(target=telefono, args=(s, canal, cuadros, a.fps, estado), daemon=True).start()
            else:
                print("Connect con puerto o dispositivo incorrecto:", msg)
                s.close()
    r = estado["reportes"]
    print(f"consultas de dispositivos {estado['listados']}, reportes {len(r)}"
          + (f", último rtt {r[-1][0] / 1000:.1f} ms, perdidos {r[-1][2]}" if r else ""))


if __name__ == "__main__":
    main()

using System.Buffers.Binary;
using System.Diagnostics;
using System.Net;
using System.Net.Sockets;

namespace Espejo.Receptor;

public enum EstadoConexion { Esperando, Conectado }

public static class Reloj
{
    private static readonly double _ticksPorMicro = Stopwatch.Frequency / 1_000_000.0;
    public static ulong AhoraMicros => (ulong)(Stopwatch.GetTimestamp() / _ticksPorMicro);
}

/// Por dónde le llegan y se le envían los paquetes al iPhone.
public abstract class Enlace
{
    public abstract string Nombre { get; }
    public abstract void Enviar(byte[] paquete);
}

public sealed class EnlaceUdp : Enlace
{
    private readonly UdpClient _udp;
    private readonly IPEndPoint _destino;
    public EnlaceUdp(UdpClient udp, IPEndPoint destino) { _udp = udp; _destino = destino; }
    public override string Nombre => "Wi-Fi";
    public override void Enviar(byte[] p)
    {
        try { _udp.Send(p, p.Length, _destino); } catch (SocketException) { }
    }
}

/// Túnel TCP por el cable (usbmuxd). Cada paquete va precedido de su longitud (u32 big-endian).
public sealed class EnlaceUsb : Enlace
{
    private readonly TcpClient _tcp;
    private readonly NetworkStream _flujo;
    public volatile bool Cerrado;
    public EnlaceUsb(TcpClient tcp) { _tcp = tcp; _tcp.SendTimeout = 2000; _flujo = tcp.GetStream(); }
    public override string Nombre => "USB";

    public override void Enviar(byte[] p)
    {
        if (Cerrado) return;
        Span<byte> largo = stackalloc byte[4];
        BinaryPrimitives.WriteUInt32BigEndian(largo, (uint)p.Length);
        try { _flujo.Write(largo); _flujo.Write(p); }
        catch (Exception) { Cerrar(); }
    }

    /// Lee el siguiente paquete; null si el túnel se cerró.
    public byte[]? Leer()
    {
        try
        {
            Span<byte> largo = stackalloc byte[4];
            _flujo.ReadExactly(largo);
            int n = (int)BinaryPrimitives.ReadUInt32BigEndian(largo);
            if (n <= 0 || n > 1 << 20) { Cerrar(); return null; }
            var p = new byte[n];
            _flujo.ReadExactly(p);
            return p;
        }
        catch (Exception) { Cerrar(); return null; }
    }

    public void Cerrar() { Cerrado = true; try { _tcp.Dispose(); } catch { } }
}

/// Recibe paquetes del iPhone (por Wi-Fi/UDP o por cable USB), rearma los cuadros,
/// los decodifica y los deja en el buzón.
public sealed class Receptor : IDisposable
{
    private readonly UdpClient _udp;
    private readonly CanalCifrado _canal;
    private readonly Thread _hilo;
    private readonly Thread _hiloUsb;
    private EnlaceUsb? _usb;
    public const ushort PuertoUsb = 47802;
    private readonly Timer _temporizador;
    private readonly Ensamblador _ensamblador = new();
    private readonly Decodificador _decodificador = new();
    private readonly object _cerrojo = new();
    private volatile bool _vivo = true;

    private Enlace? _enlace;
    private uint _sesion;
    private ulong _ultimaRecepcion;
    private ulong _ultimoPedidoClave;
    private ulong _ultimoPing;
    private ulong _ultimoReporte;
    private ulong _rttVentana = ulong.MaxValue;

    // Sincronización de relojes (muestra con el menor RTT de los últimos 30 s).
    private readonly Queue<(ulong rtt, long desfase)> _muestras = new();

    // Estadísticas
    private long _bytesVideo;
    private int _cuadrosDecodificados;

    public Buzon Buzon { get; } = new();
    public EstadoConexion Estado { get; private set; } = EstadoConexion.Esperando;
    public string NombreDispositivo { get; private set; } = "";
    public double RttMs { get; private set; }
    /// relojTeléfono ≈ relojPC + Desfase (µs)
    public long Desfase { get; private set; }
    public bool HayDesfase { get; private set; }
    public double Mbps { get; private set; }
    public double CuadrosPorSegundo { get; private set; }
    public int CuadrosPerdidos => _ensamblador.Perdidos;

    // Audio: la salida se abre con el primer paquete (si el iPhone no envía audio, no se toca el dispositivo).
    private SalidaAudio? _audio;
    private ulong _ultimoAudio;
    public bool AudioActivo => _ultimoAudio != 0 && Reloj.AhoraMicros - _ultimoAudio < 1_000_000;
    public double AudioMs => _audio?.MsEnBuffer ?? 0;
    public int AudioCortes => _audio?.Cortes ?? 0;
    public string? AudioError => _audio?.Error;
    /// "Wi-Fi" o "USB".
    public string Transporte { get; private set; } = "";

    public event Action? CambioEstado;

    public Receptor(byte[] clave, int puerto)
    {
        _canal = new CanalCifrado(clave);
        _udp = new UdpClient(AddressFamily.InterNetwork);
        _udp.Client.ReceiveBufferSize = 8 * 1024 * 1024;
        // Evita que Windows cierre el socket con WSAECONNRESET cuando el iPhone desaparece.
        const int SIO_UDP_CONNRESET = -1744830452;
        _udp.Client.IOControl(SIO_UDP_CONNRESET, new byte[] { 0, 0, 0, 0 }, null);
        _udp.Client.Bind(new IPEndPoint(IPAddress.Any, puerto));

        _hilo = new Thread(Bucle) { IsBackground = true, Name = "Espejo red", Priority = ThreadPriority.AboveNormal };
        _hilo.Start();
        _hiloUsb = new Thread(BucleUsb) { IsBackground = true, Name = "Espejo USB", Priority = ThreadPriority.AboveNormal };
        _hiloUsb.Start();
        _temporizador = new Timer(_ => Tic(), null, 100, 100);
    }

    private void Bucle()
    {
        var desde = new IPEndPoint(IPAddress.Any, 0);
        while (_vivo)
        {
            byte[] datos;
            try { datos = _udp.Receive(ref desde); }
            catch (SocketException) { continue; }
            catch (ObjectDisposedException) { return; }

            var m = _canal.Abrir(datos);
            if (m is not { } msg) continue;
            lock (_cerrojo) Procesar(msg, desde, null, datos.Length);
        }
    }

    /// Cada segundo busca un iPhone por cable con la transmisión iniciada y abre el túnel.
    private void BucleUsb()
    {
        while (_vivo)
        {
            EnlaceUsb? enlace = null;
            try
            {
                foreach (var id in UsbMux.DispositivosUsb())
                {
                    var tcp = UsbMux.Conectar(id, PuertoUsb);
                    if (tcp != null) { enlace = new EnlaceUsb(tcp); break; }
                }
            }
            catch (Exception) { }

            if (enlace == null)
            {
                for (int i = 0; i < 10 && _vivo; i++) Thread.Sleep(100);
                continue;
            }

            lock (_cerrojo) _usb = enlace;
            // El iPhone envía "hola" en cuanto se abre el túnel; desde ahí, igual que por UDP.
            while (_vivo && enlace.Leer() is { } datos)
            {
                var m = _canal.Abrir(datos);
                if (m is not { } msg) continue;
                lock (_cerrojo) Procesar(msg, null, enlace, datos.Length);
            }
            lock (_cerrojo)
            {
                _usb = null;
                if (_enlace == enlace) { _enlace = null; Transporte = ""; }
            }
        }
    }

    private void Procesar(MensajeAbierto m, IPEndPoint? desdeUdp, EnlaceUsb? usb, int tam)
    {
        if (m.Tipo == TipoMensaje.Hola)
        {
            var l = new LectorBytes(m.Cuerpo);
            string nombre = l.Texto();
            // Misma sesión por otro camino (p. ej. se conectó el cable): se cambia de enlace sin reiniciar.
            bool nueva = m.Sesion != _sesion || Estado != EstadoConexion.Conectado;
            _enlace = usb != null ? usb : new EnlaceUdp(_udp, new IPEndPoint(desdeUdp!.Address, desdeUdp.Port));
            Transporte = _enlace.Nombre;
            if (nueva)
            {
                _sesion = m.Sesion;
                NombreDispositivo = nombre;
                _ensamblador.Reiniciar();
                _decodificador.Vaciar();
                _muestras.Clear();
                HayDesfase = false;
            }
            _ultimaRecepcion = Reloj.AhoraMicros;
            Enviar(TipoMensaje.Bienvenida, new EscritorBytes().Texto(Environment.MachineName).Bytes());
            Enviar(TipoMensaje.PedirClave, ReadOnlySpan<byte>.Empty);
            if (Estado != EstadoConexion.Conectado) { Estado = EstadoConexion.Conectado; CambioEstado?.Invoke(); }
            return;
        }

        // El resto de mensajes solo de la sesión activa.
        if (m.Sesion != _sesion || _enlace == null) return;
        _ultimaRecepcion = Reloj.AhoraMicros;

        switch (m.Tipo)
        {
            case TipoMensaje.Video:
            {
                _bytesVideo += tam;
                var l = new LectorBytes(m.Cuerpo);
                var f = new Fragmento(l.U32(), l.U16(), l.U16(), (l.U8() & 1) == 1, l.U8(), l.U64(), l.Resto().ToArray());
                var cuadro = _ensamblador.Agregar(f, Reloj.AhoraMicros, out bool pedirClave);
                if (pedirClave) PedirClave();
                if (cuadro is { } c) Decodificar(c);
                break;
            }
            case TipoMensaje.Audio:
            {
                _bytesVideo += tam;
                var l = new LectorBytes(m.Cuerpo);
                if (l.Restantes < 14) break;
                byte fuente = l.U8(), canales = l.U8();
                uint frecuencia = l.U32();
                l.U64(); // pts (para sincronía futura)
                if (canales != BufferJitter.Canales || frecuencia != BufferJitter.Frecuencia) break;
                _audio ??= new SalidaAudio();
                _audio.Recibir(fuente, l.Resto());
                _ultimoAudio = Reloj.AhoraMicros;
                break;
            }
            case TipoMensaje.Pong:
            {
                var l = new LectorBytes(m.Cuerpo);
                ulong tPC = l.U64(), tTel = l.U64();
                ulong ahora = Reloj.AhoraMicros;
                if (ahora < tPC) break;
                ulong rtt = ahora - tPC;
                long desfase = (long)tTel - (long)(tPC + rtt / 2);
                _muestras.Enqueue((rtt, desfase));
                while (_muestras.Count > 150) _muestras.Dequeue(); // 30 s con ping cada 200 ms
                var mejor = _muestras.MinBy(x => x.rtt);
                RttMs = rtt / 1000.0;
                Desfase = mejor.desfase;
                HayDesfase = true;
                // Reporte para el control de tasa del iPhone cada 500 ms: si el RTT sube sobre el
                // mínimo, la cola de subida de la Wi-Fi está creciendo. Se reporta el menor RTT
                // de la ventana para que un pico suelto no baje el bitrate.
                _rttVentana = Math.Min(_rttVentana, rtt);
                if (ahora - _ultimoReporte < 500_000) break;
                _ultimoReporte = ahora;
                ulong rttReportado = _rttVentana;
                _rttVentana = ulong.MaxValue;
                Enviar(TipoMensaje.Reporte, new EscritorBytes()
                    .U32((uint)Math.Min(rttReportado, uint.MaxValue))
                    .U32((uint)Math.Min(mejor.rtt, uint.MaxValue))
                    .U32((uint)_ensamblador.Perdidos)
                    .Bytes());
                break;
            }
            case TipoMensaje.Adios:
                Desconectar();
                break;
        }
    }

    private void Decodificar(CuadroCompleto c)
    {
        try
        {
            if (_decodificador.Decodificar(c.Datos, Buzon.Obtener, out var img) && img != null)
            {
                img.Orientacion = c.Orientacion;
                img.Pts = c.Pts;
                Buzon.Publicar(img);
                _cuadrosDecodificados++;
            }
        }
        catch (Exception)
        {
            PedirClave();
        }
    }

    private void PedirClave()
    {
        ulong ahora = Reloj.AhoraMicros;
        if (ahora - _ultimoPedidoClave < 500_000) return;
        _ultimoPedidoClave = ahora;
        Enviar(TipoMensaje.PedirClave, ReadOnlySpan<byte>.Empty);
    }

    private void Enviar(TipoMensaje tipo, ReadOnlySpan<byte> cuerpo)
    {
        if (_enlace == null) return;
        _enlace.Enviar(_canal.Sellar(tipo, _sesion, cuerpo));
    }

    private void Desconectar()
    {
        _enlace = null;
        Transporte = "";
        _sesion = 0;
        if (Estado != EstadoConexion.Esperando) { Estado = EstadoConexion.Esperando; CambioEstado?.Invoke(); }
    }

    private ulong _ultimaEstadistica;
    private long _bytesPrevios;
    private int _cuadrosPrevios;

    private void Tic()
    {
        lock (_cerrojo)
        {
            ulong ahora = Reloj.AhoraMicros;
            if (Estado == EstadoConexion.Conectado)
            {
                if (ahora - _ultimaRecepcion > 3_000_000) { Desconectar(); return; }
                if (ahora - _ultimoPing >= 200_000)
                {
                    _ultimoPing = ahora;
                    Enviar(TipoMensaje.Ping, new EscritorBytes().U64(ahora).Bytes());
                }
                if (_ensamblador.Limpiar(ahora)) PedirClave();
            }
            if (ahora - _ultimaEstadistica >= 1_000_000)
            {
                double seg = (ahora - _ultimaEstadistica) / 1e6;
                if (_ultimaEstadistica != 0)
                {
                    Mbps = (_bytesVideo - _bytesPrevios) * 8 / seg / 1e6;
                    CuadrosPorSegundo = (_cuadrosDecodificados - _cuadrosPrevios) / seg;
                }
                _bytesPrevios = _bytesVideo;
                _cuadrosPrevios = _cuadrosDecodificados;
                _ultimaEstadistica = ahora;
            }
        }
    }

    public void Dispose()
    {
        _vivo = false;
        lock (_cerrojo)
        {
            if (_enlace != null) Enviar(TipoMensaje.Adios, ReadOnlySpan<byte>.Empty);
            _usb?.Cerrar();
        }
        _temporizador.Dispose();
        _udp.Dispose();
        _hilo.Join(500);
        lock (_cerrojo) { _decodificador.Dispose(); _audio?.Dispose(); }
        _canal.Dispose();
    }
}

/// Último cuadro decodificado, más un pequeño grupo de búferes reutilizables (evita basura de ~7 MB por cuadro).
public sealed class Buzon
{
    private readonly object _l = new();
    private CuadroBgra? _pendiente;
    private readonly Stack<CuadroBgra> _libres = new();

    public CuadroBgra Obtener(int ancho, int alto)
    {
        lock (_l)
        {
            while (_libres.Count > 0)
            {
                var c = _libres.Pop();
                if (c.Ancho == ancho && c.Alto == alto) return c;
            }
        }
        return new CuadroBgra { Ancho = ancho, Alto = alto, Pixeles = new byte[ancho * alto * 4] };
    }

    public void Publicar(CuadroBgra c)
    {
        lock (_l)
        {
            if (_pendiente != null) _libres.Push(_pendiente);
            _pendiente = c;
        }
    }

    public CuadroBgra? Tomar()
    {
        lock (_l) { var c = _pendiente; _pendiente = null; return c; }
    }

    public void Devolver(CuadroBgra c)
    {
        lock (_l) { if (_libres.Count < 3) _libres.Push(c); }
    }
}

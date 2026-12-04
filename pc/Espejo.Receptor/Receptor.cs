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

/// Recibe paquetes UDP del iPhone, rearma los cuadros, los decodifica y los deja en el buzón.
public sealed class Receptor : IDisposable
{
    private readonly UdpClient _udp;
    private readonly CanalCifrado _canal;
    private readonly Thread _hilo;
    private readonly Timer _temporizador;
    private readonly Ensamblador _ensamblador = new();
    private readonly Decodificador _decodificador = new();
    private readonly object _cerrojo = new();
    private volatile bool _vivo = true;

    private IPEndPoint? _remoto;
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
            lock (_cerrojo) Procesar(msg, desde, datos.Length);
        }
    }

    private void Procesar(MensajeAbierto m, IPEndPoint desde, int tam)
    {
        if (m.Tipo == TipoMensaje.Hola)
        {
            var l = new LectorBytes(m.Cuerpo);
            string nombre = l.Texto();
            bool nueva = m.Sesion != _sesion || _remoto == null || !_remoto.Equals(desde) || Estado != EstadoConexion.Conectado;
            if (nueva)
            {
                _remoto = new IPEndPoint(desde.Address, desde.Port);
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
        if (m.Sesion != _sesion || _remoto == null || !_remoto.Address.Equals(desde.Address)) return;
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
        if (_remoto == null) return;
        var p = _canal.Sellar(tipo, _sesion, cuerpo);
        try { _udp.Send(p, p.Length, _remoto); } catch (SocketException) { }
    }

    private void Desconectar()
    {
        _remoto = null;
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
            if (_remoto != null) Enviar(TipoMensaje.Adios, ReadOnlySpan<byte>.Empty);
        }
        _temporizador.Dispose();
        _udp.Dispose();
        _hilo.Join(500);
        lock (_cerrojo) _decodificador.Dispose();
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

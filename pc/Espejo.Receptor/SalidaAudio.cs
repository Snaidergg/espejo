using NAudio.CoreAudioApi;
using NAudio.Wave;
using NAudio.Wave.SampleProviders;

namespace Espejo.Receptor;

/// Búfer contra los saltos de la red para una fuente de audio (PCM s16le, 48 kHz, estéreo).
/// - Arranca a sonar cuando acumula `objetivo` ms.
/// - Si se vacía, vuelve a acumular antes de seguir (un corte limpio en vez de chasquidos) y sube el
///   colchón mínimo (`piso`) 10 ms, para que en una Wi-Fi con saltos no se corte una y otra vez.
/// - Si durante medio segundo nunca baja de `piso` + 5 ms, sobra audio: lo reproduce un 2 % más rápido
///   (interpolando, sin chasquidos) hasta volver al piso. Así el audio no se queda atrasado del vídeo.
/// - Si acumula más de `maximo` ms de golpe, descarta lo más viejo.
public sealed class BufferJitter : ISampleProvider
{
    public const int Frecuencia = 48_000;
    public const int Canales = 2;
    private const int MuestrasPorMs = Frecuencia * Canales / 1000;
    private const double PasoRapido = 1.02;
    private const int CuadrosVentana = Frecuencia / 2; // decide cada 0,5 s

    private readonly float[] _anillo = new float[Frecuencia * Canales]; // 1 s
    private readonly object _l = new();
    private readonly int _maximo;
    private int _objetivo, _piso;
    private int _lectura, _cuenta;
    private bool _llenando = true;
    private bool _acelerando;
    private double _frac;
    private int _minVentana = int.MaxValue, _cuadrosVentana;

    public WaveFormat WaveFormat { get; } = WaveFormat.CreateIeeeFloatWaveFormat(Frecuencia, Canales);
    public int Cortes { get; private set; }
    public int Descartadas { get; private set; }
    public double MsEnBuffer { get { lock (_l) return (double)_cuenta / MuestrasPorMs; } }
    public double PisoMs { get { lock (_l) return (double)_piso / MuestrasPorMs; } }
    public bool Acelerando { get { lock (_l) return _acelerando; } }

    public BufferJitter(int objetivoMs = 30, int maximoMs = 120, int pisoMs = 15)
    {
        _objetivo = objetivoMs * MuestrasPorMs;
        _maximo = maximoMs * MuestrasPorMs;
        _piso = pisoMs * MuestrasPorMs;
    }

    public void Agregar(ReadOnlySpan<byte> pcm16)
    {
        int n = pcm16.Length / 2;
        lock (_l)
        {
            int sobra = _cuenta + n - _maximo;
            if (sobra > 0)
            {
                sobra = Math.Min(sobra, _cuenta);
                sobra -= sobra % Canales;
                _lectura = (_lectura + sobra) % _anillo.Length;
                _cuenta -= sobra;
                Descartadas += sobra / Canales;
            }
            int escritura = (_lectura + _cuenta) % _anillo.Length;
            for (int i = 0; i < n && _cuenta < _anillo.Length; i++)
            {
                short m = (short)(pcm16[2 * i] | (pcm16[2 * i + 1] << 8));
                _anillo[escritura] = m / 32768f;
                escritura = (escritura + 1) % _anillo.Length;
                _cuenta++;
            }
        }
    }

    public int Read(float[] buffer, int offset, int count)
    {
        lock (_l)
        {
            if (_llenando && _cuenta >= _objetivo) _llenando = false;
            int pedidos = count / Canales, hechos = 0;
            if (!_llenando)
            {
                _minVentana = Math.Min(_minVentana, _cuenta);
                double paso = _acelerando ? PasoRapido : 1.0;
                while (hechos < pedidos)
                {
                    int disponibles = _cuenta / Canales;
                    if (disponibles < 1) break;
                    int i0 = _lectura;
                    int i1 = disponibles > 1 ? (_lectura + Canales) % _anillo.Length : i0;
                    float t = (float)_frac;
                    int o = offset + hechos * Canales;
                    for (int c = 0; c < Canales; c++)
                        buffer[o + c] = _anillo[i0 + c] + (_anillo[i1 + c] - _anillo[i0 + c]) * t;
                    hechos++;
                    _frac += paso;
                    int avanzar = Math.Min((int)_frac, disponibles);
                    _frac -= (int)_frac;
                    _lectura = (_lectura + avanzar * Canales) % _anillo.Length;
                    _cuenta -= avanzar * Canales;
                }
                _cuadrosVentana += hechos;
                if (_cuadrosVentana >= CuadrosVentana) DecidirVelocidad();
            }
            if (hechos < pedidos)
            {
                Array.Clear(buffer, offset + hechos * Canales, count - hechos * Canales);
                if (!_llenando)
                {
                    _llenando = true;
                    Cortes++;
                    _acelerando = false;
                    _frac = 0;
                    // La red da saltos: más colchón (máx. 60 ms).
                    _piso = Math.Min(_piso + 10 * MuestrasPorMs, 60 * MuestrasPorMs);
                    _objetivo = Math.Max(_objetivo, _piso + 15 * MuestrasPorMs);
                }
            }
        }
        return count; // siempre devuelve el pedido completo: silencio si falta audio
    }

    private void DecidirVelocidad()
    {
        bool sobra = _minVentana > _piso + 5 * MuestrasPorMs;
        if (_acelerando && !sobra) _frac = 0;
        _acelerando = sobra;
        _minVentana = int.MaxValue;
        _cuadrosVentana = 0;
    }
}

/// Reproduce el audio del iPhone por la salida predeterminada de Windows (WASAPI compartido).
/// En OBS se captura con "Captura de audio de aplicación" eligiendo Espejo.exe.
public sealed class SalidaAudio : IDisposable
{
    private readonly MixingSampleProvider _mezcla;
    private readonly Dictionary<byte, BufferJitter> _fuentes = new();
    private WasapiOut? _salida;

    public bool Disponible => _salida != null;
    public string? Error { get; private set; }

    public SalidaAudio()
    {
        _mezcla = new MixingSampleProvider(WaveFormat.CreateIeeeFloatWaveFormat(BufferJitter.Frecuencia, BufferJitter.Canales))
        {
            ReadFully = true,
        };
        try
        {
            _salida = new WasapiOut(AudioClientShareMode.Shared, true, 15);
            _salida.Init(_mezcla);
            _salida.Play();
        }
        catch (Exception ex)
        {
            Error = ex.Message;
            _salida?.Dispose();
            _salida = null;
        }
    }

    /// fuente: 0 = sonido de las apps, 1 = micrófono del iPhone.
    public void Recibir(byte fuente, ReadOnlySpan<byte> pcm16)
    {
        BufferJitter b;
        lock (_fuentes)
        {
            if (!_fuentes.TryGetValue(fuente, out b!))
            {
                b = new BufferJitter();
                _fuentes[fuente] = b;
                _mezcla.AddMixerInput(b);
            }
        }
        b.Agregar(pcm16);
    }

    /// Milisegundos en el búfer de la fuente principal (para la barra de estado).
    public double MsEnBuffer
    {
        get { lock (_fuentes) return _fuentes.TryGetValue(0, out var b) ? b.MsEnBuffer : 0; }
    }

    public int Cortes
    {
        get { lock (_fuentes) return _fuentes.Values.Sum(b => b.Cortes); }
    }

    public void Dispose()
    {
        _salida?.Stop();
        _salida?.Dispose();
        _salida = null;
    }
}

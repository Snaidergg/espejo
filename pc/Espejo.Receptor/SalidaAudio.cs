using NAudio.CoreAudioApi;
using NAudio.Wave;
using NAudio.Wave.SampleProviders;

namespace Espejo.Receptor;

/// Búfer contra los saltos de la red para una fuente de audio (PCM s16le, 48 kHz, estéreo).
/// - Arranca a sonar cuando acumula `objetivo` ms (por defecto 40 ms).
/// - Si se vacía, vuelve a acumular antes de seguir (un corte limpio en vez de chasquidos).
/// - Si acumula más de `maximo` ms (el reloj del iPhone va un poco más rápido o llegó una ráfaga),
///   descarta lo más viejo para que la latencia no crezca.
public sealed class BufferJitter : ISampleProvider
{
    public const int Frecuencia = 48_000;
    public const int Canales = 2;

    private readonly float[] _anillo = new float[Frecuencia * Canales]; // 1 s
    private readonly object _l = new();
    private readonly int _objetivo, _maximo;
    private int _lectura, _cuenta;
    private bool _llenando = true;

    public WaveFormat WaveFormat { get; } = WaveFormat.CreateIeeeFloatWaveFormat(Frecuencia, Canales);
    public int Cortes { get; private set; }
    public int Descartadas { get; private set; }
    public double MsEnBuffer { get { lock (_l) return _cuenta * 1000.0 / (Frecuencia * Canales); } }

    public BufferJitter(int objetivoMs = 40, int maximoMs = 120)
    {
        _objetivo = objetivoMs * Frecuencia * Canales / 1000;
        _maximo = maximoMs * Frecuencia * Canales / 1000;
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
            int dar = _llenando ? 0 : Math.Min(count, _cuenta);
            for (int i = 0; i < dar; i++)
            {
                buffer[offset + i] = _anillo[_lectura];
                _lectura = (_lectura + 1) % _anillo.Length;
            }
            _cuenta -= dar;
            if (dar < count)
            {
                Array.Clear(buffer, offset + dar, count - dar);
                if (!_llenando) { _llenando = true; Cortes++; }
            }
        }
        return count; // siempre devuelve el pedido completo: silencio si falta audio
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
            _salida = new WasapiOut(AudioClientShareMode.Shared, true, 20);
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

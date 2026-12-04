namespace Espejo.Receptor;

public readonly record struct Fragmento(uint IdCuadro, ushort Indice, ushort Total, bool EsClave, byte Orientacion, ulong Pts, byte[] Datos);

public readonly record struct CuadroCompleto(uint Id, byte[] Datos, bool EsClave, byte Orientacion, ulong Pts);

/// Rearma cuadros a partir de fragmentos UDP. Si falta un cuadro, los siguientes
/// (que dependen de él) se descartan hasta que llegue un cuadro clave.
public sealed class Ensamblador
{
    private sealed class Parcial
    {
        public byte[]?[] Trozos = Array.Empty<byte[]?>();
        public int Recibidos;
        public bool EsClave;
        public byte Orientacion;
        public ulong Pts;
        public ulong Creado;
    }

    private readonly Dictionary<uint, Parcial> _parciales = new();
    private uint? _ultimoEntregado;
    private bool _esperandoClave = true;

    public int Perdidos { get; private set; }

    public void Reiniciar()
    {
        _parciales.Clear();
        _ultimoEntregado = null;
        _esperandoClave = true;
    }

    private static bool AntesOIgual(uint a, uint b) => (int)(a - b) <= 0;

    public CuadroCompleto? Agregar(Fragmento f, ulong ahora, out bool pedirClave)
    {
        pedirClave = false;
        if (f.Total == 0 || f.Indice >= f.Total || f.Total > 4096) return null;
        if (_ultimoEntregado is { } u && AntesOIgual(f.IdCuadro, u)) return null;

        if (!_parciales.TryGetValue(f.IdCuadro, out var p))
        {
            p = new Parcial { Trozos = new byte[]?[f.Total], EsClave = f.EsClave, Orientacion = f.Orientacion, Pts = f.Pts, Creado = ahora };
            _parciales[f.IdCuadro] = p;
        }
        if (p.Trozos.Length != f.Total || p.Trozos[f.Indice] != null) return null;
        p.Trozos[f.Indice] = f.Datos;
        p.Recibidos++;
        if (p.Recibidos < f.Total) return null;

        // Cuadro completo.
        _parciales.Remove(f.IdCuadro);
        var datos = new byte[p.Trozos.Sum(t => t!.Length)];
        int pos = 0;
        foreach (var t in p.Trozos) { Buffer.BlockCopy(t!, 0, datos, pos, t!.Length); pos += t.Length; }

        // Los parciales más antiguos ya no van a servir.
        var viejos = _parciales.Keys.Where(k => AntesOIgual(k, f.IdCuadro)).ToList();
        foreach (var k in viejos) _parciales.Remove(k);
        Perdidos += viejos.Count;

        bool hueco = _ultimoEntregado is { } ult && f.IdCuadro - ult > 1;
        _ultimoEntregado = f.IdCuadro;

        if (p.EsClave)
        {
            _esperandoClave = false;
        }
        else if (_esperandoClave || hueco)
        {
            _esperandoClave = true;
            pedirClave = true;
            return null;
        }
        return new CuadroCompleto(f.IdCuadro, datos, p.EsClave, p.Orientacion, p.Pts);
    }

    /// Descarta cuadros incompletos de más de 150 ms. Devuelve true si hay que pedir un cuadro clave.
    public bool Limpiar(ulong ahora)
    {
        var caducados = _parciales.Where(kv => ahora - kv.Value.Creado > 150_000).Select(kv => kv.Key).ToList();
        foreach (var k in caducados)
        {
            _parciales.Remove(k);
            Perdidos++;
            _esperandoClave = true;
            if (_ultimoEntregado is not { } u || !AntesOIgual(k, u)) _ultimoEntregado = k;
        }
        return caducados.Count > 0 || _esperandoClave;
    }
}

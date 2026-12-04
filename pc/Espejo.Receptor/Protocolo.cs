using System.IO;
using System.Buffers.Binary;
using System.Security.Cryptography;
using System.Text;

namespace Espejo.Receptor;

// Ver docs/protocolo.md. Debe coincidir byte a byte con ios/Packages/EspejoKit/Sources/EspejoKit/Protocolo.swift

public enum TipoMensaje : byte
{
    Hola = 1,
    Bienvenida = 2,
    Video = 3,
    Audio = 4,
    PedirClave = 5,
    Ping = 6,
    Pong = 7,
    Adios = 8,
    Reporte = 9,
}

public static class Protocolo
{
    public const byte Version = 1;
    public const int TamCabecera = 16;
    public const int TamEtiqueta = 16;
    public const int PuertoPorDefecto = 47800;
    public const byte DirTelefonoAPC = 0;
    public const byte DirPCATelefono = 1;
}

public readonly record struct MensajeAbierto(TipoMensaje Tipo, uint Sesion, byte[] Cuerpo);

/// AES-256-GCM: la cabecera es el AAD y sus bytes 4..15 el nonce.
public sealed class CanalCifrado : IDisposable
{
    private readonly AesGcm _aes;
    private long _secuencia;

    public CanalCifrado(byte[] clave, long? secuenciaInicial = null)
    {
        _aes = new AesGcm(clave, Protocolo.TamEtiqueta);
        // Arrancar en la hora actual en µs: no se repiten nonces aunque el receptor se reinicie.
        _secuencia = (secuenciaInicial ?? DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() * 1000) & long.MaxValue;
    }

    public byte[] Sellar(TipoMensaje tipo, uint sesion, ReadOnlySpan<byte> cuerpo)
    {
        ulong seq = (ulong)(Interlocked.Increment(ref _secuencia) - 1) & 0x7FFF_FFFF_FFFF_FFFFUL;
        ulong seqDir = seq | ((ulong)Protocolo.DirPCATelefono << 63);
        var paquete = new byte[Protocolo.TamCabecera + cuerpo.Length + Protocolo.TamEtiqueta];
        var cab = paquete.AsSpan(0, Protocolo.TamCabecera);
        cab[0] = (byte)'E'; cab[1] = (byte)'S'; cab[2] = Protocolo.Version; cab[3] = (byte)tipo;
        BinaryPrimitives.WriteUInt32BigEndian(cab[4..], sesion);
        BinaryPrimitives.WriteUInt64BigEndian(cab[8..], seqDir);
        _aes.Encrypt(cab[4..16], cuerpo,
            paquete.AsSpan(Protocolo.TamCabecera, cuerpo.Length),
            paquete.AsSpan(Protocolo.TamCabecera + cuerpo.Length, Protocolo.TamEtiqueta),
            cab);
        return paquete;
    }

    /// Abre un paquete enviado por el iPhone. Devuelve null si no es válido.
    public MensajeAbierto? Abrir(ReadOnlySpan<byte> p)
    {
        if (p.Length < Protocolo.TamCabecera + Protocolo.TamEtiqueta) return null;
        if (p[0] != (byte)'E' || p[1] != (byte)'S' || p[2] != Protocolo.Version) return null;
        if ((p[8] >> 7) != Protocolo.DirTelefonoAPC) return null;
        var cab = p[..Protocolo.TamCabecera];
        int n = p.Length - Protocolo.TamCabecera - Protocolo.TamEtiqueta;
        var cuerpo = new byte[n];
        try
        {
            _aes.Decrypt(cab[4..16], p.Slice(Protocolo.TamCabecera, n), p[^Protocolo.TamEtiqueta..], cuerpo, cab);
        }
        catch (CryptographicException)
        {
            return null;
        }
        return new MensajeAbierto((TipoMensaje)p[3], BinaryPrimitives.ReadUInt32BigEndian(cab[4..]), cuerpo);
    }

    public void Dispose() => _aes.Dispose();
}

public ref struct LectorBytes
{
    private readonly ReadOnlySpan<byte> _d;
    private int _pos;
    public LectorBytes(ReadOnlySpan<byte> d) { _d = d; _pos = 0; }
    public int Restantes => _d.Length - _pos;
    public byte U8() => _d[_pos++];
    public ushort U16() { var v = BinaryPrimitives.ReadUInt16BigEndian(_d[_pos..]); _pos += 2; return v; }
    public uint U32() { var v = BinaryPrimitives.ReadUInt32BigEndian(_d[_pos..]); _pos += 4; return v; }
    public ulong U64() { var v = BinaryPrimitives.ReadUInt64BigEndian(_d[_pos..]); _pos += 8; return v; }
    public string Texto() { int n = U8(); var s = Encoding.UTF8.GetString(_d.Slice(_pos, n)); _pos += n; return s; }
    public ReadOnlySpan<byte> Resto() { var r = _d[_pos..]; _pos = _d.Length; return r; }
}

public sealed class EscritorBytes
{
    private readonly MemoryStream _m = new();
    public EscritorBytes U8(byte v) { _m.WriteByte(v); return this; }
    public EscritorBytes U32(uint v) { Span<byte> b = stackalloc byte[4]; BinaryPrimitives.WriteUInt32BigEndian(b, v); _m.Write(b); return this; }
    public EscritorBytes U64(ulong v) { Span<byte> b = stackalloc byte[8]; BinaryPrimitives.WriteUInt64BigEndian(b, v); _m.Write(b); return this; }
    public EscritorBytes Texto(string s)
    {
        var b = Encoding.UTF8.GetBytes(s);
        if (b.Length > 255) b = b[..255];
        U8((byte)b.Length); _m.Write(b); return this;
    }
    public byte[] Bytes() => _m.ToArray();
}

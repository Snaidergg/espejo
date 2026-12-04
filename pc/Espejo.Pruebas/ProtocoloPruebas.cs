using Espejo.Receptor;
using Xunit;

namespace Espejo.Pruebas;

public class ProtocoloPruebas
{
    private static readonly byte[] Clave = Enumerable.Range(0, 32).Select(i => (byte)i).ToArray();

    // Mismos vectores que ios/Packages/EspejoKit/Tests/EspejoKitTests/ProtocoloTests.swift
    [Fact]
    public void AbreHolaDelIPhone()
    {
        var p = Convert.FromHexString("45530101010203040000000000000005f61bc70b40fc8e1b29d145fa9669bc0ed4a33b5e086c");
        using var canal = new CanalCifrado(Clave);
        var m = canal.Abrir(p);
        Assert.NotNull(m);
        Assert.Equal(TipoMensaje.Hola, m!.Value.Tipo);
        Assert.Equal(0x01020304u, m.Value.Sesion);
        var l = new LectorBytes(m.Value.Cuerpo);
        Assert.Equal("iPad", l.Texto());
        Assert.Equal(1, l.U8());
    }

    [Fact]
    public void SellaPingIgualQueSwift()
    {
        using var canal = new CanalCifrado(Clave, secuenciaInicial: 7);
        var p = canal.Sellar(TipoMensaje.Ping, 0x01020304, new EscritorBytes().U64(123456789).Bytes());
        Assert.Equal("45530106010203048000000000000007af9a7847afd36c5473e3ef7df5e98154fc71b6b56ce0aa19",
            Convert.ToHexString(p).ToLowerInvariant());
    }

    [Fact]
    public void RechazaPaqueteManipulado()
    {
        var p = Convert.FromHexString("45530101010203040000000000000005f61bc70b40fc8e1b29d145fa9669bc0ed4a33b5e086c");
        p[18] ^= 0xFF;
        using var canal = new CanalCifrado(Clave);
        Assert.Null(canal.Abrir(p));
    }

    [Fact]
    public void RechazaPaquetesPropios()
    {
        using var canal = new CanalCifrado(Clave);
        var p = canal.Sellar(TipoMensaje.Ping, 5, new byte[8]);
        Assert.Null(canal.Abrir(p));
    }

    private static Fragmento F(uint id, ushort i, ushort t, bool clave = false) =>
        new(id, i, t, clave, 1, 0, new[] { (byte)id, (byte)i });

    [Fact]
    public void EnsamblaFueraDeOrden()
    {
        var e = new Ensamblador();
        Assert.Null(e.Agregar(F(1, 1, 2, true), 0, out _));
        var c = e.Agregar(F(1, 0, 2, true), 0, out _);
        Assert.NotNull(c);
        Assert.Equal(new byte[] { 1, 0, 1, 1 }, c!.Value.Datos);
    }

    [Fact]
    public void TrasPerdidaEsperaCuadroClave()
    {
        var e = new Ensamblador();
        Assert.NotNull(e.Agregar(F(1, 0, 1, true), 0, out _));
        Assert.NotNull(e.Agregar(F(2, 0, 1), 0, out _));
        // Se pierde el 3
        Assert.Null(e.Agregar(F(4, 0, 1), 0, out bool pedir));
        Assert.True(pedir);
        Assert.Null(e.Agregar(F(5, 0, 1), 0, out _));
        Assert.NotNull(e.Agregar(F(6, 0, 1, true), 0, out _));
        Assert.NotNull(e.Agregar(F(7, 0, 1), 0, out _));
    }

    [Fact]
    public void PrimerCuadroDebeSerClave()
    {
        var e = new Ensamblador();
        Assert.Null(e.Agregar(F(1, 0, 1), 0, out bool pedir));
        Assert.True(pedir);
    }
}

using Espejo.Receptor;
using Xunit;

namespace Espejo.Pruebas;

public class AudioPruebas
{
    // 5 ms de audio estéreo s16le con un valor fijo.
    private static byte[] Paquete(short valor, int ms = 5)
    {
        int muestras = 48 * ms * 2;
        var b = new byte[muestras * 2];
        for (int i = 0; i < muestras; i++) { b[2 * i] = (byte)valor; b[2 * i + 1] = (byte)(valor >> 8); }
        return b;
    }

    [Fact]
    public void EsperaAAcumular40msAntesDeSonar()
    {
        var j = new BufferJitter(objetivoMs: 40);
        var salida = new float[480];
        for (int i = 0; i < 7; i++) j.Agregar(Paquete(16384)); // 35 ms
        j.Read(salida, 0, salida.Length);
        Assert.All(salida, m => Assert.Equal(0f, m));
        j.Agregar(Paquete(16384)); // 40 ms
        j.Read(salida, 0, salida.Length);
        Assert.All(salida, m => Assert.Equal(0.5f, m));
    }

    [Fact]
    public void AlVaciarseCuentaUnCorteYVuelveAAcumular()
    {
        var j = new BufferJitter(objetivoMs: 10);
        j.Agregar(Paquete(1000, 10));
        var salida = new float[48 * 2 * 15]; // pide 15 ms, solo hay 10
        j.Read(salida, 0, salida.Length);
        Assert.Equal(1, j.Cortes);
        Assert.Equal(0f, salida[^1]);
        Assert.Equal(0, j.MsEnBuffer);
    }

    [Fact]
    public void NuncaPasaDelMaximo()
    {
        var j = new BufferJitter(objetivoMs: 40, maximoMs: 120);
        for (int i = 0; i < 60; i++) j.Agregar(Paquete(1)); // 300 ms
        Assert.True(j.MsEnBuffer <= 120.01, $"{j.MsEnBuffer} ms");
        Assert.True(j.Descartadas > 0);
    }
    [Fact]
    public void SiSobraAudioLoGastaHastaElPiso()
    {
        var j = new BufferJitter(objetivoMs: 30, pisoMs: 15);
        j.Agregar(Paquete(1000, 100)); // ráfaga: 100 ms de golpe
        var salida = new float[48 * 2 * 5];
        for (int i = 0; i < 1200; i++) // 6 s al ritmo real: 5 ms entran, 5 ms salen
        {
            j.Agregar(Paquete(1000));
            j.Read(salida, 0, salida.Length);
        }
        Assert.InRange(j.MsEnBuffer, 10, 30);
        Assert.Equal(0, j.Cortes);
        Assert.All(salida, m => Assert.Equal(1000 / 32768f, m, 5)); // sin chasquidos: la señal no cambia
    }

    [Fact]
    public void TrasUnCorteSubeElColchon()
    {
        var j = new BufferJitter(objetivoMs: 30, pisoMs: 15);
        j.Agregar(Paquete(1000, 30));
        var salida = new float[48 * 2 * 40];
        j.Read(salida, 0, salida.Length);
        Assert.Equal(1, j.Cortes);
        Assert.Equal(25, j.PisoMs);
    }
}

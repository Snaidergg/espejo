using System.IO;
using FFmpeg.AutoGen;

namespace Espejo.Receptor;

/// Un cuadro decodificado en BGRX (4 bytes por píxel), listo para la ventana.
public sealed class CuadroBgra
{
    public byte[] Pixeles = Array.Empty<byte>();
    public int Ancho, Alto;
    public byte Orientacion = 1;
    public ulong Pts;
}

/// Decodificador H.264 de FFmpeg configurado para latencia mínima (sin hilos por cuadro).
public sealed unsafe class Decodificador : IDisposable
{
    private AVCodecContext* _ctx;
    private AVFrame* _cuadro;
    private AVPacket* _paquete;
    private SwsContext* _sws;
    private int _swsAncho, _swsAlto, _swsFormato = -1, _swsRango = -1;

    public static void Inicializar()
    {
        ffmpeg.RootPath = Path.Combine(AppContext.BaseDirectory, "ffmpeg");
    }

    public Decodificador()
    {
        var codec = ffmpeg.avcodec_find_decoder(AVCodecID.AV_CODEC_ID_H264);
        if (codec == null) throw new InvalidOperationException("FFmpeg no tiene decodificador H.264");
        _ctx = ffmpeg.avcodec_alloc_context3(codec);
        _ctx->flags |= ffmpeg.AV_CODEC_FLAG_LOW_DELAY;
        _ctx->flags2 |= ffmpeg.AV_CODEC_FLAG2_FAST;
        _ctx->thread_count = 1; // los hilos por cuadro añaden un cuadro de retraso por hilo
        int r = ffmpeg.avcodec_open2(_ctx, codec, null);
        if (r < 0) throw new InvalidOperationException($"avcodec_open2 falló ({r})");
        _cuadro = ffmpeg.av_frame_alloc();
        _paquete = ffmpeg.av_packet_alloc();
    }

    /// Reinicia el estado (nueva sesión): descarta referencias del stream anterior.
    public void Vaciar() => ffmpeg.avcodec_flush_buffers(_ctx);

    /// Decodifica un cuadro Annex-B. Devuelve true y rellena `destino` si salió una imagen.
    public bool Decodificar(byte[] datos, Func<int, int, CuadroBgra> pedirDestino, out CuadroBgra? destino)
    {
        destino = null;
        fixed (byte* p = datos)
        {
            _paquete->data = p;
            _paquete->size = datos.Length;
            int r = ffmpeg.avcodec_send_packet(_ctx, _paquete);
            _paquete->data = null;
            _paquete->size = 0;
            if (r < 0) return false;
        }

        bool hay = false;
        while (ffmpeg.avcodec_receive_frame(_ctx, _cuadro) == 0)
        {
            int w = _cuadro->width, h = _cuadro->height;
            int rango = _cuadro->color_range == AVColorRange.AVCOL_RANGE_JPEG ? 1 : 0;
            if (_sws == null || w != _swsAncho || h != _swsAlto || _cuadro->format != _swsFormato || rango != _swsRango)
            {
                ffmpeg.sws_freeContext(_sws);
                _sws = ffmpeg.sws_getContext(w, h, (AVPixelFormat)_cuadro->format, w, h,
                    AVPixelFormat.AV_PIX_FMT_BGRA, (int)SwsFlags.SWS_POINT, null, null, null);
                // El iPhone codifica en BT.709; sin esto los colores salen apagados.
                int* coef = ffmpeg.sws_getCoefficients(ffmpeg.SWS_CS_ITU709);
                var tabla = new int_array4();
                for (uint i = 0; i < 4; i++) tabla[i] = coef[i];
                ffmpeg.sws_setColorspaceDetails(_sws, tabla, rango, tabla, 1, 0, 1 << 16, 1 << 16);
                _swsAncho = w; _swsAlto = h; _swsFormato = _cuadro->format; _swsRango = rango;
            }

            var c = pedirDestino(w, h);
            fixed (byte* dst = c.Pixeles)
            {
                var dstDatos = new byte*[] { dst, null, null, null };
                var dstPaso = new int[] { w * 4, 0, 0, 0 };
                ffmpeg.sws_scale(_sws, _cuadro->data.ToArray(), _cuadro->linesize.ToArray(), 0, h, dstDatos, dstPaso);
            }
            ffmpeg.av_frame_unref(_cuadro);
            destino = c;
            hay = true;
        }
        return hay;
    }

    public void Dispose()
    {
        if (_sws != null) { ffmpeg.sws_freeContext(_sws); _sws = null; }
        var f = _cuadro; ffmpeg.av_frame_free(&f); _cuadro = null;
        var pk = _paquete; ffmpeg.av_packet_free(&pk); _paquete = null;
        var c = _ctx; ffmpeg.avcodec_free_context(&c); _ctx = null;
    }
}

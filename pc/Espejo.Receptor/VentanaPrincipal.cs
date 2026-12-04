using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using QRCoder;

namespace Espejo.Receptor;

public static class Programa
{
    [STAThread]
    public static void Main()
    {
        Decodificador.Inicializar();
        var app = new Application { ShutdownMode = ShutdownMode.OnMainWindowClose };
        app.Run(new VentanaPrincipal());
    }
}

/// Ventana del receptor. Pensada para capturarla en OBS con "Captura de ventana".
public sealed class VentanaPrincipal : Window
{
    private static readonly Brush FondoNegro = Brushes.Black;
    private static readonly Brush FondoVerde = new SolidColorBrush(Color.FromRgb(0, 255, 0));

    private readonly Configuracion _config;
    private Receptor? _receptor;

    private readonly Grid _raiz = new();
    private readonly Image _video = new() { Stretch = Stretch.Uniform };
    private readonly RotateTransform _rotacion = new(0);
    private readonly Border _panelQR = new();
    private readonly Image _qr = new() { Width = 320, Height = 320 };
    private readonly TextBlock _textoQR = new();
    private readonly TextBlock _estado = new();
    private readonly Border _barraEstado = new();

    private WriteableBitmap? _bitmap;
    private byte _orientacion = 1;
    private int _giroManual;
    private bool _pantallaCompleta;
    private WindowState _estadoPrevio;
    private double _latenciaMs = double.NaN;
    private ulong _ultimoTextoEstado;

    public VentanaPrincipal()
    {
        _config = Configuracion.Cargar();
        Title = "Espejo";
        // Tamaño inicial vertical (como el iPhone) que quepa en la pantalla.
        Height = Math.Min(900, SystemParameters.WorkArea.Height - 40);
        Width = Math.Round(Height * 0.6);
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        Background = FondoNegro;

        RenderOptions.SetBitmapScalingMode(_video, BitmapScalingMode.Linear);
        _video.LayoutTransform = _rotacion;
        _raiz.Children.Add(_video);

        // Panel de emparejamiento
        var pila = new StackPanel { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
        pila.Children.Add(new TextBlock
        {
            Text = "Espejo", FontSize = 32, FontWeight = FontWeights.Bold, Foreground = Brushes.White,
            HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 0, 0, 12),
        });
        pila.Children.Add(new Border { Background = Brushes.White, Padding = new Thickness(12), CornerRadius = new CornerRadius(12), Child = _qr, HorizontalAlignment = HorizontalAlignment.Center });
        _textoQR.Foreground = Brushes.LightGray;
        _textoQR.FontSize = 14;
        _textoQR.TextAlignment = TextAlignment.Center;
        _textoQR.TextWrapping = TextWrapping.Wrap;
        _textoQR.MaxWidth = 420;
        _textoQR.Margin = new Thickness(0, 16, 0, 0);
        pila.Children.Add(_textoQR);
        _panelQR.Child = pila;
        _panelQR.Background = new SolidColorBrush(Color.FromArgb(235, 18, 18, 22));
        _raiz.Children.Add(_panelQR);

        // Barra de estado (H para ocultarla)
        _estado.Foreground = Brushes.White;
        _estado.FontFamily = new FontFamily("Consolas");
        _estado.FontSize = 12;
        _barraEstado.Child = _estado;
        _barraEstado.Background = new SolidColorBrush(Color.FromArgb(170, 0, 0, 0));
        _barraEstado.Padding = new Thickness(8, 4, 8, 4);
        _barraEstado.HorizontalAlignment = HorizontalAlignment.Left;
        _barraEstado.VerticalAlignment = VerticalAlignment.Bottom;
        _raiz.Children.Add(_barraEstado);

        Content = _raiz;

        Loaded += (_, _) => Iniciar();
        Closed += (_, _) => _receptor?.Dispose();
        KeyDown += AlPulsarTecla;
        MouseDoubleClick += (_, _) => AlternarPantallaCompleta();
        CompositionTarget.Rendering += AlDibujar;
    }

    private void Iniciar()
    {
        try
        {
            _receptor = new Receptor(_config.ClaveBytes, _config.Puerto);
        }
        catch (Exception ex)
        {
            MessageBox.Show(this, $"No se pudo abrir el puerto UDP {_config.Puerto}.\n¿Hay otro Espejo abierto?\n\n{ex.Message}",
                "Espejo", MessageBoxButton.OK, MessageBoxImage.Error);
            Close();
            return;
        }
        _receptor.CambioEstado += () => Dispatcher.BeginInvoke(ActualizarPanel);
        MostrarQR();
        ActualizarPanel();
    }

    private void MostrarQR()
    {
        var ips = Red.IPsLocales();
        string texto = _config.TextoQR(ips);
        using var gen = new QRCodeGenerator();
        using var datos = gen.CreateQrCode(texto, QRCodeGenerator.ECCLevel.M);
        var png = new PngByteQRCode(datos).GetGraphic(10);
        var img = new BitmapImage();
        using (var ms = new MemoryStream(png))
        {
            img.BeginInit();
            img.CacheOption = BitmapCacheOption.OnLoad;
            img.StreamSource = ms;
            img.EndInit();
        }
        img.Freeze();
        _qr.Source = img;
        RenderOptions.SetBitmapScalingMode(_qr, BitmapScalingMode.NearestNeighbor);

        string lista = ips.Count > 0 ? string.Join("  ·  ", ips) : "(sin red)";
        _textoQR.Text =
            "Abre Espejo en el iPhone y escanea este código.\n" +
            "Con el cable USB conectado, la imagen va por el cable (más rápido y estable).\n" +
            $"{Environment.MachineName}  —  {lista}  —  UDP {_config.Puerto}\n\n" +
            "Si no conecta: misma Wi-Fi, red de Windows en \"Privada\" y permitir Espejo en el Firewall.\n\n" +
            "F11 / doble clic: pantalla completa   ·   H: ocultar estado   ·   R: girar   ·   G: fondo verde   ·   N: nueva clave";
    }

    private void ActualizarPanel()
    {
        bool conectado = _receptor?.Estado == EstadoConexion.Conectado;
        _panelQR.Visibility = conectado ? Visibility.Collapsed : Visibility.Visible;
        Title = conectado ? $"Espejo — {_receptor!.NombreDispositivo}" : "Espejo — esperando iPhone";
        if (!conectado) { _video.Source = null; _bitmap = null; }
    }

    private void AlDibujar(object? sender, EventArgs e)
    {
        var r = _receptor;
        if (r == null) return;

        var c = r.Buzon.Tomar();
        if (c != null)
        {
            if (_bitmap == null || _bitmap.PixelWidth != c.Ancho || _bitmap.PixelHeight != c.Alto)
            {
                _bitmap = new WriteableBitmap(c.Ancho, c.Alto, 96, 96, PixelFormats.Bgr32, null);
                _video.Source = _bitmap;
            }
            _bitmap.WritePixels(new Int32Rect(0, 0, c.Ancho, c.Alto), c.Pixeles, c.Ancho * 4, 0);
            if (c.Orientacion != _orientacion) { _orientacion = c.Orientacion; AplicarGiro(); }
            if (r.HayDesfase)
            {
                long ahoraEnTelefono = (long)Reloj.AhoraMicros + r.Desfase;
                double ms = (ahoraEnTelefono - (long)c.Pts) / 1000.0;
                _latenciaMs = double.IsNaN(_latenciaMs) ? ms : _latenciaMs * 0.9 + ms * 0.1;
            }
            r.Buzon.Devolver(c);
        }

        ulong ahora = Reloj.AhoraMicros;
        if (ahora - _ultimoTextoEstado > 500_000)
        {
            _ultimoTextoEstado = ahora;
            if (r.Estado == EstadoConexion.Conectado)
            {
                string res = _bitmap != null ? $"{_bitmap.PixelWidth}×{_bitmap.PixelHeight}" : "—";
                string lat = double.IsNaN(_latenciaMs) ? "—" : $"{_latenciaMs:0} ms";
                _estado.Text = $"{r.NombreDispositivo} ({r.Transporte})  {res}  {r.CuadrosPorSegundo:0} fps  {r.Mbps:0.0} Mbps  " +
                               $"latencia ≈ {lat}  red {r.RttMs:0} ms  perdidos {r.CuadrosPerdidos}  " +
                               (r.AudioError != null ? "audio: error de salida" : r.AudioActivo ? $"audio {r.AudioMs:0} ms" : "sin audio");
            }
            else
            {
                _estado.Text = "Esperando al iPhone…";
                _latenciaMs = double.NaN;
            }
        }
    }

    private void AplicarGiro()
    {
        int baseGrados = _orientacion switch
        {
            3 or 4 => 180,
            // Comprobado con un iPhone real: en horizontal la imagen salía girada 180°.
            5 or 6 => 270,
            7 or 8 => 90,
            _ => 0,
        };
        _rotacion.Angle = (baseGrados + _giroManual) % 360;
    }

    private void AlPulsarTecla(object sender, KeyEventArgs e)
    {
        switch (e.Key)
        {
            case Key.F11:
                AlternarPantallaCompleta();
                break;
            case Key.Escape when _pantallaCompleta:
                AlternarPantallaCompleta();
                break;
            case Key.H:
                _barraEstado.Visibility = _barraEstado.Visibility == Visibility.Visible ? Visibility.Collapsed : Visibility.Visible;
                break;
            case Key.R:
                _giroManual = (_giroManual + 90) % 360;
                AplicarGiro();
                break;
            case Key.G:
                Background = Background == FondoVerde ? FondoNegro : FondoVerde;
                break;
            case Key.N:
                if (MessageBox.Show(this, "¿Generar una clave nueva? Tendrás que volver a escanear el QR en el iPhone.",
                        "Espejo", MessageBoxButton.YesNo, MessageBoxImage.Question) == MessageBoxResult.Yes)
                {
                    _config.NuevaClave();
                    _receptor?.Dispose();
                    _receptor = null;
                    Iniciar();
                }
                break;
        }
    }

    private void AlternarPantallaCompleta()
    {
        if (!_pantallaCompleta)
        {
            _estadoPrevio = WindowState;
            WindowStyle = WindowStyle.None;
            WindowState = WindowState.Normal; // necesario para que cubra la barra de tareas
            WindowState = WindowState.Maximized;
        }
        else
        {
            WindowStyle = WindowStyle.SingleBorderWindow;
            WindowState = _estadoPrevio;
        }
        _pantallaCompleta = !_pantallaCompleta;
    }
}

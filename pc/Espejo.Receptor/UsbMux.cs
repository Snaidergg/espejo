using System.Buffers.Binary;
using System.IO;
using System.Net.Sockets;
using System.Text;
using System.Xml;

namespace Espejo.Receptor;

/// Cliente mínimo de usbmuxd: el servicio "Apple Mobile Device" (viene con iTunes / Dispositivos Apple)
/// que escucha en 127.0.0.1:27015 y permite abrir una conexión TCP a un puerto del iPhone por el cable.
/// Es el mismo canal que usan Sideloadly o iTunes; no necesita drivers extra.
public static class UsbMux
{
    /// Para pruebas con un usbmuxd simulado: variable de entorno ESPEJO_USBMUX_PUERTO.
    public static int PuertoServicio =>
        int.TryParse(Environment.GetEnvironmentVariable("ESPEJO_USBMUX_PUERTO"), out var p) ? p : 27015;

    /// IDs de los iPhone conectados por cable (ignora los que solo están por Wi-Fi).
    public static List<int> DispositivosUsb()
    {
        var lista = new List<int>();
        using var tcp = Abrir();
        if (tcp == null) return lista;
        var s = tcp.GetStream();
        Escribir(s, new Dictionary<string, object>
        {
            ["MessageType"] = "ListDevices",
            ["ClientVersionString"] = "espejo",
            ["ProgName"] = "Espejo",
        });
        var r = Leer(s);
        if (r?.GetValueOrDefault("DeviceList") is List<object> devs)
        {
            foreach (var d in devs.OfType<Dictionary<string, object>>())
            {
                if (d.GetValueOrDefault("Properties") is Dictionary<string, object> props
                    && props.GetValueOrDefault("ConnectionType") as string == "USB"
                    && d.GetValueOrDefault("DeviceID") is long id)
                    lista.Add((int)id);
            }
        }
        return lista;
    }

    /// Abre un túnel TCP al `puerto` del iPhone. Devuelve null si nadie escucha ahí
    /// (por ejemplo, si la transmisión no está iniciada).
    public static TcpClient? Conectar(int dispositivo, ushort puerto)
    {
        var tcp = Abrir();
        if (tcp == null) return null;
        try
        {
            var s = tcp.GetStream();
            Escribir(s, new Dictionary<string, object>
            {
                ["MessageType"] = "Connect",
                ["ClientVersionString"] = "espejo",
                ["ProgName"] = "Espejo",
                ["DeviceID"] = (long)dispositivo,
                // usbmuxd espera el puerto en orden de red guardado como entero.
                ["PortNumber"] = (long)BinaryPrimitives.ReverseEndianness(puerto),
            });
            var r = Leer(s);
            if (r?.GetValueOrDefault("Number") is long n && n == 0)
            {
                tcp.ReceiveTimeout = 0;
                tcp.NoDelay = true;
                return tcp; // desde aquí el socket es un túnel directo al iPhone
            }
        }
        catch (Exception) { }
        tcp.Dispose();
        return null;
    }

    private static TcpClient? Abrir()
    {
        try
        {
            var tcp = new TcpClient { NoDelay = true, ReceiveTimeout = 3000, SendTimeout = 3000 };
            tcp.Connect("127.0.0.1", PuertoServicio);
            return tcp;
        }
        catch (SocketException)
        {
            return null; // servicio de Apple no instalado o parado
        }
    }

    // Cabecera: longitud total, versión 1, mensaje 8 (plist), etiqueta; little-endian.
    private static void Escribir(Stream s, Dictionary<string, object> plist)
    {
        var cuerpo = Encoding.UTF8.GetBytes(Plist.Escribir(plist));
        var cab = new byte[16];
        BinaryPrimitives.WriteUInt32LittleEndian(cab.AsSpan(0), (uint)(16 + cuerpo.Length));
        BinaryPrimitives.WriteUInt32LittleEndian(cab.AsSpan(4), 1);
        BinaryPrimitives.WriteUInt32LittleEndian(cab.AsSpan(8), 8);
        BinaryPrimitives.WriteUInt32LittleEndian(cab.AsSpan(12), 1);
        s.Write(cab);
        s.Write(cuerpo);
        s.Flush();
    }

    private static Dictionary<string, object>? Leer(Stream s)
    {
        var cab = new byte[16];
        s.ReadExactly(cab);
        int largo = (int)BinaryPrimitives.ReadUInt32LittleEndian(cab) - 16;
        if (largo <= 0 || largo > 1 << 20) return null;
        var cuerpo = new byte[largo];
        s.ReadExactly(cuerpo);
        return Plist.Leer(Encoding.UTF8.GetString(cuerpo)) as Dictionary<string, object>;
    }
}

/// Plist XML mínimo (dict, array, string, integer, true/false, data).
public static class Plist
{
    public static string Escribir(Dictionary<string, object> raiz)
    {
        var sb = new StringBuilder();
        sb.Append("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n");
        sb.Append("<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n");
        sb.Append("<plist version=\"1.0\">");
        Valor(sb, raiz);
        sb.Append("</plist>\n");
        return sb.ToString();
    }

    private static void Valor(StringBuilder sb, object v)
    {
        switch (v)
        {
            case Dictionary<string, object> d:
                sb.Append("<dict>");
                foreach (var (k, x) in d) { sb.Append("<key>").Append(System.Security.SecurityElement.Escape(k)).Append("</key>"); Valor(sb, x); }
                sb.Append("</dict>");
                break;
            case IEnumerable<object> a:
                sb.Append("<array>");
                foreach (var x in a) Valor(sb, x);
                sb.Append("</array>");
                break;
            case long or int:
                sb.Append("<integer>").Append(v).Append("</integer>");
                break;
            case bool b:
                sb.Append(b ? "<true/>" : "<false/>");
                break;
            default:
                sb.Append("<string>").Append(System.Security.SecurityElement.Escape(v.ToString())).Append("</string>");
                break;
        }
    }

    public static object? Leer(string xml)
    {
        var doc = new XmlDocument { XmlResolver = null };
        using var lector = XmlReader.Create(new StringReader(xml), new XmlReaderSettings { DtdProcessing = DtdProcessing.Ignore, XmlResolver = null });
        doc.Load(lector);
        var raiz = doc.DocumentElement?.ChildNodes.OfType<XmlElement>().FirstOrDefault();
        return raiz == null ? null : Nodo(raiz);
    }

    private static object? Nodo(XmlElement e) => e.Name switch
    {
        "dict" => Dict(e),
        "array" => e.ChildNodes.OfType<XmlElement>().Select(Nodo).Where(x => x != null).Cast<object>().ToList(),
        "integer" => long.Parse(e.InnerText),
        "string" => e.InnerText,
        "true" => true,
        "false" => false,
        "data" => Convert.FromBase64String(e.InnerText.Trim()),
        _ => e.InnerText,
    };

    private static Dictionary<string, object> Dict(XmlElement e)
    {
        var d = new Dictionary<string, object>();
        var hijos = e.ChildNodes.OfType<XmlElement>().ToList();
        for (int i = 0; i + 1 < hijos.Count; i += 2)
            if (hijos[i].Name == "key" && Nodo(hijos[i + 1]) is { } v) d[hijos[i].InnerText] = v;
        return d;
    }
}

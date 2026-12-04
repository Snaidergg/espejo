using System.IO;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text.Json;

namespace Espejo.Receptor;

/// Clave y puerto guardados en %APPDATA%\Espejo\config.json, para escanear el QR una sola vez.
public sealed class Configuracion
{
    public string Clave { get; set; } = "";
    public int Puerto { get; set; } = Protocolo.PuertoPorDefecto;

    private static string Ruta => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "Espejo", "config.json");

    public byte[] ClaveBytes => Convert.FromBase64String(Clave);

    public static Configuracion Cargar()
    {
        try
        {
            if (File.Exists(Ruta))
            {
                var c = JsonSerializer.Deserialize<Configuracion>(File.ReadAllText(Ruta));
                if (c != null && c.ClaveBytes.Length == 32) return c;
            }
        }
        catch { /* configuración dañada: se crea otra */ }
        var nueva = new Configuracion();
        nueva.NuevaClave();
        return nueva;
    }

    /// Genera una clave nueva: los iPhone emparejados antes tendrán que volver a escanear.
    public void NuevaClave()
    {
        Clave = Convert.ToBase64String(RandomNumberGenerator.GetBytes(32));
        Guardar();
    }

    public void Guardar()
    {
        Directory.CreateDirectory(Path.GetDirectoryName(Ruta)!);
        File.WriteAllText(Ruta, JsonSerializer.Serialize(this, new JsonSerializerOptions { WriteIndented = true }));
    }

    public string TextoQR(IReadOnlyList<IPAddress> ips)
    {
        string k = Convert.ToBase64String(ClaveBytes).Replace('+', '-').Replace('/', '_').TrimEnd('=');
        string h = string.Join(",", ips.Select(i => i.ToString()));
        string n = Uri.EscapeDataString(Environment.MachineName);
        return $"espejo://v1?h={h}&p={Puerto}&k={k}&n={n}";
    }
}

public static class Red
{
    /// IPv4 locales útiles: primero las de adaptadores con puerta de enlace (Wi-Fi/Ethernet reales),
    /// descartando las virtuales (VirtualBox, WSL, Docker) cuando hay alternativas.
    public static List<IPAddress> IPsLocales()
    {
        var conPuerta = new List<IPAddress>();
        var otras = new List<IPAddress>();
        foreach (var ni in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (ni.OperationalStatus != OperationalStatus.Up) continue;
            if (ni.NetworkInterfaceType is NetworkInterfaceType.Loopback or NetworkInterfaceType.Tunnel) continue;
            var props = ni.GetIPProperties();
            bool tienePuerta = props.GatewayAddresses.Any(g =>
                g.Address.AddressFamily == AddressFamily.InterNetwork && !g.Address.Equals(IPAddress.Any));
            string desc = (ni.Description + " " + ni.Name).ToLowerInvariant();
            bool virtual_ = desc.Contains("virtual") || desc.Contains("vethernet") || desc.Contains("wsl")
                            || desc.Contains("docker") || desc.Contains("hyper-v") || desc.Contains("vmware");
            foreach (var u in props.UnicastAddresses)
            {
                if (u.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                if (IPAddress.IsLoopback(u.Address) || u.Address.ToString().StartsWith("169.254.")) continue;
                if (tienePuerta && !virtual_) conPuerta.Add(u.Address); else otras.Add(u.Address);
            }
        }
        return conPuerta.Count > 0 ? conPuerta : otras;
    }
}

using Espejo.Receptor;
using Xunit;

namespace Espejo.Pruebas;

public class UsbMuxPruebas
{
    // Formato de la respuesta real de usbmuxd a ListDevices (con DOCTYPE, data y valores anidados).
    private const string RespuestaListDevices = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>DeviceList</key>
            <array>
                <dict>
                    <key>DeviceID</key><integer>2</integer>
                    <key>MessageType</key><string>Attached</string>
                    <key>Properties</key>
                    <dict>
                        <key>ConnectionSpeed</key><integer>480000000</integer>
                        <key>ConnectionType</key><string>USB</string>
                        <key>DeviceID</key><integer>2</integer>
                        <key>ProductID</key><integer>4776</integer>
                        <key>SerialNumber</key><string>00000000-0000000000000000</string>
                        <key>USBSerialNumber</key><data>AAAA</data>
                    </dict>
                </dict>
                <dict>
                    <key>DeviceID</key><integer>5</integer>
                    <key>Properties</key>
                    <dict><key>ConnectionType</key><string>Network</string></dict>
                </dict>
            </array>
        </dict>
        </plist>
        """;

    [Fact]
    public void LeeListaDeDispositivos()
    {
        var raiz = Assert.IsType<Dictionary<string, object>>(Plist.Leer(RespuestaListDevices));
        var lista = Assert.IsType<List<object>>(raiz["DeviceList"]);
        Assert.Equal(2, lista.Count);
        var d = Assert.IsType<Dictionary<string, object>>(lista[0]);
        Assert.Equal(2L, d["DeviceID"]);
        var props = Assert.IsType<Dictionary<string, object>>(d["Properties"]);
        Assert.Equal("USB", props["ConnectionType"]);
    }

    [Fact]
    public void EscribeYLeeConnect()
    {
        var xml = Plist.Escribir(new Dictionary<string, object>
        {
            ["MessageType"] = "Connect",
            ["DeviceID"] = 2L,
            ["PortNumber"] = 47802L,
        });
        var d = Assert.IsType<Dictionary<string, object>>(Plist.Leer(xml));
        Assert.Equal("Connect", d["MessageType"]);
        Assert.Equal(47802L, d["PortNumber"]);
    }
}

package android.net.wifi;

/** android shim：WifiInfo 降级桩，固定假值（指纹类用途够用）。 */
public class WifiInfo {
    public String getMacAddress() {
        return "02:00:00:00:00:00";
    }

    public String getSSID() {
        return "\"MarcoMovie\"";
    }

    public String getBSSID() {
        return "02:00:00:00:00:00";
    }

    public int getIpAddress() {
        // 192.168.1.2 小端序
        return 0x0201A8C0;
    }

    public int getNetworkId() {
        return 0;
    }

    public int getRssi() {
        return -50;
    }

    public int getLinkSpeed() {
        return 433;
    }
}

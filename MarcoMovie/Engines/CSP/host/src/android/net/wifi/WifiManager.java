package android.net.wifi;

/**
 * android shim：Wi-Fi 管理降级桩，恒报已连接。
 * 王二小多站 home 前以 WifiManager 判网/取 MAC 做指纹；
 * 返回 null 会让强转处 NPE，给桩并返回固定假 MAC/IP。
 */
public class WifiManager {
    public static final int WIFI_STATE_DISABLED = 1;
    public static final int WIFI_STATE_ENABLED = 3;

    public WifiInfo getConnectionInfo() {
        return new WifiInfo();
    }

    public boolean isWifiEnabled() {
        return true;
    }

    public int getWifiState() {
        return WIFI_STATE_ENABLED;
    }

    public boolean setWifiEnabled(boolean enabled) {
        return true;
    }
}

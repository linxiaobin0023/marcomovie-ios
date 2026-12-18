package android.net;

/** android shim：网络状态占位，默认已连接（Wi-Fi）。 */
public class NetworkInfo {
    public enum State { CONNECTING, CONNECTED, SUSPENDED, DISCONNECTING,
                        DISCONNECTED, UNKNOWN }
    public enum DetailedState { IDLE, SCANNING, CONNECTING, AUTHENTICATING,
                                OBTAINING_IPADDR, CONNECTED, SUSPENDED,
                                DISCONNECTING, DISCONNECTED, FAILED,
                                BLOCKED, VERIFYING_POOR_LINK, CAPTIVE_PORTAL_CHECK }

    private final int type;
    private final boolean connected;

    public NetworkInfo(int type, boolean connected) {
        this.type = type;
        this.connected = connected;
    }

    public boolean isConnected() { return connected; }
    public boolean isConnectedOrConnecting() { return connected; }
    public boolean isAvailable() { return connected; }
    public int getType() { return type; }
    public int getSubtype() { return 0; }
    public String getTypeName() { return type == ConnectivityManager.TYPE_WIFI ? "WIFI" : "MOBILE"; }
    public String getSubtypeName() { return ""; }
    public State getState() { return connected ? State.CONNECTED : State.DISCONNECTED; }
    public DetailedState getDetailedState() {
        return connected ? DetailedState.CONNECTED : DetailedState.DISCONNECTED;
    }
    public String getExtraInfo() { return null; }
    public String getReason() { return null; }
}

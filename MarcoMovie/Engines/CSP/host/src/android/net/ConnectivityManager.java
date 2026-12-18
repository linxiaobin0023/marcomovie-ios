package android.net;

/** android shim：连接管理降级桩，恒报 Wi-Fi 已连接
 *  （插件 Init.init 以此决定是否启动其代理线程；真实请求走 OkHttp）。 */
public class ConnectivityManager {
    public static final int TYPE_MOBILE = 0;
    public static final int TYPE_WIFI = 1;
    public static final int TYPE_ETHERNET = 9;

    public NetworkInfo getActiveNetworkInfo() {
        return new NetworkInfo(TYPE_WIFI, true);
    }

    public NetworkInfo getNetworkInfo(int networkType) {
        return new NetworkInfo(networkType, true);
    }

    public NetworkInfo[] getAllNetworkInfo() {
        return new NetworkInfo[] { getActiveNetworkInfo() };
    }

    public boolean getBackgroundDataSetting() {
        return true;
    }
}

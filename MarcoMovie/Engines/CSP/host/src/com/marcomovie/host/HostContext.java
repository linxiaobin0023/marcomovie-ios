package com.marcomovie.host;

import android.content.Context;
import android.content.SharedPreferences;
import android.os.Environment;

import java.io.File;

/**
 * 插件拿到的 Context 实现：目录映射沙盒 csp 工作目录，
 * 每 jar 独立子目录（files/cache/shared_prefs 隔离），assets 指向 jar 解压目录。
 */
public class HostContext extends Context {
    private final ClassLoader pluginClassLoader;

    public HostContext(File workDir, File assetsDir, ClassLoader pluginClassLoader) {
        this.baseDir = workDir;
        this.assetsDir = assetsDir;
        this.pluginClassLoader = pluginClassLoader;
        if (workDir != null && !workDir.exists()) workDir.mkdirs();
    }

    /** 全局默认 Context（Prefers/Path 等无实例场景的兜底）。 */
    public static HostContext global() {
        return new HostContext(Environment.getDataDirectory(), null,
                HostContext.class.getClassLoader());
    }

    @Override public SharedPreferences getSharedPreferences(String name, int mode) {
        return FileSharedPreferences.forName(
                new File(base(), "shared_prefs"), name);
    }

    @Override public ClassLoader getClassLoader() {
        return pluginClassLoader != null ? pluginClassLoader
                : super.getClassLoader();
    }

    @Override public Object getSystemService(String name) {
        // connectivity 给桩（Init.init 强转 ConnectivityManager 读
        // getActiveNetworkInfo().isConnected()）；其余未知服务返回 null
        // （插件普遍做 null 判断；返回假对象反而容易 NPE 在更深处）。
        if (CONNECTIVITY_SERVICE.equals(name)) {
            return new android.net.ConnectivityManager();
        }
        if (WIFI_SERVICE.equals(name)) {
            return new android.net.wifi.WifiManager();
        }
        return null;
    }
}

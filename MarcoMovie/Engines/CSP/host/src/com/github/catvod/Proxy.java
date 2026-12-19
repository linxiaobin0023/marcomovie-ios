package com.github.catvod;

import com.marcomovie.host.CspProxyServer;

/**
 * TVBox / FongMi 宿主代理契约类。
 * 王二小 ProxyOrigin.init() 与摸鱼儿 Proxy.init() 均优先反射本类取本地代理端口与 URL，
 * 避免全端口段扫描（8964..9998）并确保返回实际监听的 127.0.0.1:<port>。
 */
public final class Proxy {

    private Proxy() { }

    public static int getPort() {
        return CspProxyServer.getPort();
    }

    public static boolean isRunning() {
        return getPort() > 0;
    }

    public static String getHostPort() {
        return "127.0.0.1:" + getPort();
    }

    public static String getUrl() {
        return getUrl(true);
    }

    public static String getUrl(boolean local) {
        return "http://127.0.0.1:" + getPort() + "/proxy";
    }

    public static String getOriginUrl() {
        return getUrl(true);
    }

    public static String getUrl(String siteKey, String param) {
        StringBuilder sb = new StringBuilder(getUrl(true));
        sb.append("?do=").append(siteKey == null ? "" : siteKey);
        if (param != null && !param.isEmpty()) {
            if (!param.startsWith("&")) sb.append('&');
            sb.append(param);
        }
        return sb.toString();
    }
}

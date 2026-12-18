package android.webkit;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * android shim：内存 cookie 表（部分 spider 存登录态）。
 * 按 host 存 name=value，getCookie 返回 "a=1; b=2" 形式。
 */
public class CookieManager {
    private static final CookieManager INSTANCE = new CookieManager();

    private final Map<String, LinkedHashMap<String, String>> byHost =
            new LinkedHashMap<String, LinkedHashMap<String, String>>();
    private boolean acceptCookie = true;

    public static CookieManager getInstance() {
        return INSTANCE;
    }

    private static String hostOf(String url) {
        if (url == null) return "";
        try {
            String h = new java.net.URI(url).getHost();
            return h == null ? url : h;
        } catch (Exception e) {
            return url;
        }
    }

    public synchronized void setCookie(String url, String value) {
        if (value == null) return;
        String host = hostOf(url);
        LinkedHashMap<String, String> jar = byHost.get(host);
        if (jar == null) {
            jar = new LinkedHashMap<String, String>();
            byHost.put(host, jar);
        }
        for (String part : value.split(";")) {
            String pair = part.trim();
            int eq = pair.indexOf('=');
            if (eq <= 0) continue;
            String name = pair.substring(0, eq).trim();
            String v = pair.substring(eq + 1).trim();
            // 跳过属性段
            String lower = name.toLowerCase();
            if (lower.equals("path") || lower.equals("domain")
                    || lower.equals("expires") || lower.equals("max-age")
                    || lower.equals("secure") || lower.equals("httponly")
                    || lower.equals("samesite")) {
                continue;
            }
            if (v.isEmpty()) jar.remove(name);
            else jar.put(name, v);
        }
    }

    public synchronized String getCookie(String url) {
        LinkedHashMap<String, String> jar = byHost.get(hostOf(url));
        if (jar == null || jar.isEmpty()) return null;
        StringBuilder sb = new StringBuilder();
        for (Map.Entry<String, String> e : jar.entrySet()) {
            if (sb.length() > 0) sb.append("; ");
            sb.append(e.getKey()).append('=').append(e.getValue());
        }
        return sb.toString();
    }

    public void setAcceptCookie(boolean accept) {
        acceptCookie = accept;
    }

    public boolean acceptCookie() {
        return acceptCookie;
    }

    public synchronized void removeAllCookies(ValueCallback<Boolean> callback) {
        byHost.clear();
        if (callback != null) callback.onReceiveValue(Boolean.TRUE);
    }

    public synchronized void removeSessionCookies(ValueCallback<Boolean> callback) {
        byHost.clear();
        if (callback != null) callback.onReceiveValue(Boolean.TRUE);
    }

    public synchronized boolean removeAllCookie() {
        boolean had = !byHost.isEmpty();
        byHost.clear();
        return had;
    }

    public synchronized boolean removeSessionCookie() {
        return removeAllCookie();
    }

    public void flush() { }

    /** host 侧调试：全部 host 清单。 */
    public synchronized List<String> hosts() {
        return new ArrayList<String>(byHost.keySet());
    }
}

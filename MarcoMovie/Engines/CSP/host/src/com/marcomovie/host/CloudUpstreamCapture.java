package com.marcomovie.host;

import java.util.Locale;

import okhttp3.Headers;
import okhttp3.Request;
import okhttp3.Response;

/**
 * 网盘上游直链捕获槽（供 Swift 原生多连接 Range 代理交棒）。
 *
 * 背景：spider 返回的 chunk lease（127.0.0.1/chunk?id=…）上游直链只存在
 * jar 内存，Swift 侧拿不到；jar 内 Java chunk 代理在 Zero 解释执行下
 * 吞吐被单核封顶（实测稳态 ~1.57MB/s），多连接加速必须把上游交棒给
 * Swift 原生代理。本类在 OkHttp 守卫拦截器里记录最近一次网盘 CDN
 * Range 请求的 URL+请求头，以及下载接口下发的 __puus cookie；
 * Swift 在播放 lease 前清槽、探针触发一次 lease 拉取、再读槽交棒。
 *
 * 纪律：只存内存，不落盘、不打日志（直链/cookie 是凭据）。
 */
public final class CloudUpstreamCapture {

    private static final Object LOCK = new Object();
    private static String upstreamUrl = "";
    private static String provider = "";
    private static String userAgent = "";
    private static String referer = "";
    private static String cookie = "";
    private static String origin = "";
    private static String authorization = "";
    private static String puus = "";
    private static long capturedAtMillis = 0L;

    private CloudUpstreamCapture() { }

    /** host 是否网盘 CDN/API 形态；返回 provider 名，非网盘返回空串。 */
    static String providerForHost(String host) {
        if (host == null) return "";
        String h = host.toLowerCase(Locale.ROOT);
        if (h.contains("quark.cn") || h.contains("quarkdrive")) return "quark";
        if (h.contains("uc.cn") || h.contains("ucdrive")) return "uc";
        if (h.contains("baidupcs.com") || h.contains("pan.baidu.com")) return "baidu";
        if (h.contains("115.com") || h.contains("115cdn") || h.contains("115vod")) return "pan115";
        if (h.contains("aliyundrive") || h.contains("aliyuncs.com") || h.contains("alipan")) return "aliyun";
        return "";
    }

    /** 守卫拦截器调用：记录网盘 CDN Range 请求与 __puus 下发。 */
    static void observe(Request req, Response resp) {
        try {
            String host = req.url().host();
            String p = providerForHost(host);
            if (p.isEmpty()) return;
            // __puus 由下载接口 Set-Cookie 下发（夸克/UC 直链 206 必需，
            // 带账号 cookie 反而 412）；任何网盘响应都扫一遍。
            if (resp != null) {
                Headers headers = resp.headers();
                for (int i = 0; i < headers.size(); i++) {
                    if ("set-cookie".equalsIgnoreCase(headers.name(i))) {
                        String v = headers.value(i);
                        int idx = v.indexOf("__puus=");
                        if (idx >= 0) {
                            String rest = v.substring(idx);
                            int semi = rest.indexOf(';');
                            String pair = (semi >= 0 ? rest.substring(0, semi) : rest).trim();
                            if (pair.length() > "__puus=".length()) {
                                synchronized (LOCK) { puus = pair; }
                            }
                        }
                    }
                }
            }
            boolean isRange = req.header("Range") != null || req.header("range") != null;
            if (!isRange) return;
            // API 域名（drive-pc/pan 等）的 Range 不是媒体直链，跳过。
            String h = host.toLowerCase(Locale.ROOT);
            if (h.startsWith("drive-pc.") || h.startsWith("pan.") || h.startsWith("uop.")
                    || h.startsWith("pc-api.") || h.startsWith("webapi.")) {
                return;
            }
            synchronized (LOCK) {
                upstreamUrl = req.url().toString();
                provider = p;
                userAgent = nullToEmpty(req.header("User-Agent"));
                referer = nullToEmpty(req.header("Referer"));
                cookie = nullToEmpty(req.header("Cookie"));
                origin = nullToEmpty(req.header("Origin"));
                authorization = nullToEmpty(req.header("Authorization"));
                capturedAtMillis = System.currentTimeMillis();
            }
        } catch (Throwable ignored) {
            // 捕获失败绝不影响 spider 原请求。
        }
    }

    /** 清上游槽（保留 __puus：它在 playerContent 阶段已下发）。 */
    static void clearUpstream() {
        synchronized (LOCK) {
            upstreamUrl = "";
            provider = "";
            userAgent = "";
            referer = "";
            cookie = "";
            origin = "";
            authorization = "";
            capturedAtMillis = 0L;
        }
    }

    /** 读槽 JSON；无捕获返回空对象。直链/cookie 只经本机 JNI 交 Swift 内存。 */
    static String snapshotJson() {
        synchronized (LOCK) {
            try {
                org.json.JSONObject obj = new org.json.JSONObject();
                if (!upstreamUrl.isEmpty()) {
                    obj.put("url", upstreamUrl);
                    obj.put("provider", provider);
                    obj.put("at", capturedAtMillis);
                    org.json.JSONObject headers = new org.json.JSONObject();
                    if (!userAgent.isEmpty()) headers.put("User-Agent", userAgent);
                    if (!referer.isEmpty()) headers.put("Referer", referer);
                    if (!cookie.isEmpty()) headers.put("Cookie", cookie);
                    if (!origin.isEmpty()) headers.put("Origin", origin);
                    if (!authorization.isEmpty()) headers.put("Authorization", authorization);
                    obj.put("headers", headers);
                }
                if (!puus.isEmpty()) obj.put("puus", puus);
                return obj.toString();
            } catch (Throwable t) {
                return "{}";
            }
        }
    }

    private static String nullToEmpty(String s) {
        return s == null ? "" : s;
    }
}

package com.marcomovie.host;

import java.io.IOException;
import java.lang.reflect.Field;
import java.net.Proxy;
import java.net.URL;
import java.net.URLConnection;
import java.util.concurrent.TimeUnit;

import okhttp3.Interceptor;
import okhttp3.OkHttpClient;
import okhttp3.Request;
import okhttp3.Response;

/**
 * 网络硬超时守卫（DexConvert ASM 改写的落点）。
 *
 * - 插件 Spider API 调用（CspWorker 串行线程）：注入 30~60s 总调用上限，
 *   防止慢滴水响应永久卡死串行队列。
 * - 本地流式媒体代理（CspProxyServer 工作线程或带 Range 请求头的拉流）：
 *   豁免总时长 callTimeout，仅保留 connectTimeout(<=15s) 与 readTimeout(<=25s)，
 *   彻底修复长视频播放 30~60 秒后被 OkHttp callTimeout 强杀断流的 P0 缺陷。
 */
public final class OkHttpGuard {

    /** 单次 Spider API HTTP 调用总时长上限（秒）。 */
    static final long MAX_CALL_SECONDS = 60;
    /** 未设置 callTimeout 时的默认值（秒）。 */
    static final long DEFAULT_CALL_SECONDS = 30;
    /** 代理流式连接/读超时上限（毫秒）。 */
    static final int MAX_CONNECT_MILLIS = 15_000;
    static final int MAX_READ_MILLIS = 25_000;

    private OkHttpGuard() { }

    public static OkHttpClient build(OkHttpClient.Builder builder) {
        long callSeconds = DEFAULT_CALL_SECONDS;
        try {
            long current = readTimeoutMillis(builder, "callTimeout");
            if (current > 0) {
                callSeconds = Math.min(MAX_CALL_SECONDS, Math.max(1L, (current + 999L) / 1000L));
            }
            // 清除全局 callTimeout，改由拦截器按线程/请求区分：API 强制 30~60s，媒体流不杀长连接。
            builder.callTimeout(0, TimeUnit.MILLISECONDS);
            long connectMs = readTimeoutMillis(builder, "connectTimeout");
            if (connectMs <= 0 || connectMs > MAX_CONNECT_MILLIS) {
                builder.connectTimeout(MAX_CONNECT_MILLIS, TimeUnit.MILLISECONDS);
            }
            long readMs = readTimeoutMillis(builder, "readTimeout");
            if (readMs <= 0 || readMs > MAX_READ_MILLIS) {
                builder.readTimeout(MAX_READ_MILLIS, TimeUnit.MILLISECONDS);
            }
            final long effectiveApiCallSeconds = callSeconds;
            builder.addInterceptor(new Interceptor() {
                @Override public Response intercept(Chain chain) throws IOException {
                    Request req = chain.request();
                    boolean isMediaStream = CspProxyServer.isProxyThread()
                            || req.header("Range") != null
                            || req.header("range") != null;
                    if (isMediaStream) {
                        chain.call().timeout().clearTimeout();
                    } else {
                        chain.call().timeout().timeout(effectiveApiCallSeconds, TimeUnit.SECONDS);
                    }
                    Response resp = chain.proceed(req);
                    // 网盘上游捕获：供 Swift 原生多连接代理交棒（只存内存）。
                    CloudUpstreamCapture.observe(req, resp);
                    return resp;
                }
            });
        } catch (Throwable ignored) {
            try {
                builder.callTimeout(DEFAULT_CALL_SECONDS, TimeUnit.SECONDS);
            } catch (Throwable ignored2) { }
        }
        return builder.build();
    }

    private static long readTimeoutMillis(OkHttpClient.Builder builder, String fieldName)
            throws Exception {
        // OkHttp 4.x Builder timeout 字段名稳定（callTimeout/connectTimeout/readTimeout）。
        Field field = OkHttpClient.Builder.class.getDeclaredField(fieldName);
        field.setAccessible(true);
        Object value = field.get(builder);
        return value instanceof Number ? ((Number) value).longValue() : 0L;
    }

    public static URLConnection openConnection(URL url) throws IOException {
        URLConnection connection = url.openConnection();
        applyTimeouts(connection);
        return connection;
    }

    public static URLConnection openConnection(URL url, Proxy proxy)
            throws IOException {
        URLConnection connection = url.openConnection(proxy);
        applyTimeouts(connection);
        return connection;
    }

    private static void applyTimeouts(URLConnection connection) {
        // HttpURLConnection 默认 connect/read 均为 0（无限），预置上限；
        // 插件在拿到连接后显式 setConnectTimeout 仍可覆盖。
        connection.setConnectTimeout(15_000);
        connection.setReadTimeout(20_000);
    }
}

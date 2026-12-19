package com.marcomovie.host;

import java.io.IOException;
import java.lang.reflect.Field;
import java.net.Proxy;
import java.net.URL;
import java.net.URLConnection;
import java.util.concurrent.TimeUnit;

import okhttp3.OkHttpClient;

/**
 * 网络硬超时守卫（DexConvert ASM 改写的落点）。
 *
 * 插件自建 OkHttpClient 普遍不设 callTimeout：慢滴水响应能让
 * readTimeout 永远不触发，单站 invoke 无限卡死并堵住 CSP 串行
 * 队列（王二小自测实测）。build() 前注入 callTimeout 上限；
 * 插件已显式设置 callTimeout 时尊重其值但封顶 60 秒。
 * URL.openConnection 同理预置连接/读超时（插件后设可覆盖）。
 */
public final class OkHttpGuard {

    /** 单次 HTTP 调用总时长上限（秒）。 */
    static final long MAX_CALL_SECONDS = 60;
    /** 未设置 callTimeout 时的默认值（秒）。 */
    static final long DEFAULT_CALL_SECONDS = 30;

    private OkHttpGuard() { }

    public static OkHttpClient build(OkHttpClient.Builder builder) {
        try {
            long current = readCallTimeoutMillis(builder);
            if (current <= 0) {
                builder.callTimeout(DEFAULT_CALL_SECONDS, TimeUnit.SECONDS);
            } else if (current > MAX_CALL_SECONDS * 1000L) {
                builder.callTimeout(MAX_CALL_SECONDS, TimeUnit.SECONDS);
            }
        } catch (Throwable ignored) {
            // 反射失败时至少保证有上限（覆盖插件设置也比卡死好）。
            try {
                builder.callTimeout(DEFAULT_CALL_SECONDS, TimeUnit.SECONDS);
            } catch (Throwable ignored2) { }
        }
        return builder.build();
    }

    private static long readCallTimeoutMillis(OkHttpClient.Builder builder)
            throws Exception {
        // OkHttp 4.x Builder.callTimeout 为 internal 属性，字段名稳定。
        Field field = OkHttpClient.Builder.class
                .getDeclaredField("callTimeout");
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

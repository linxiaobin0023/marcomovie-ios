package com.github.catvod.net;

import java.io.IOException;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.TimeUnit;

import okhttp3.Call;
import okhttp3.Dns;
import okhttp3.FormBody;
import okhttp3.Headers;
import okhttp3.MediaType;
import okhttp3.OkHttpClient;
import okhttp3.Request;
import okhttp3.RequestBody;
import okhttp3.Response;

/**
 * CatVod 契约层：插件最常用静态封装，内部转真 OkHttp 4.x。
 * 签名对齐 FongMi/CatVod 原生 OkHttp 类（string/post/newCall/client/dns/cancel）。
 */
public class OkHttp {
    private static final long TIMEOUT = 15;
    private static OkHttpClient client;

    public static synchronized OkHttpClient client() {
        if (client == null) {
            client = new OkHttpClient.Builder()
                    .connectTimeout(TIMEOUT, TimeUnit.SECONDS)
                    .readTimeout(TIMEOUT, TimeUnit.SECONDS)
                    .writeTimeout(TIMEOUT, TimeUnit.SECONDS)
                    // 硬上限：慢滴水响应下 readTimeout 永不触发，
                    // 无 callTimeout 单站 invoke 可无限卡死串行队列。
                    .callTimeout(30, TimeUnit.SECONDS)
                    .build();
        }
        return client;
    }

    public static OkHttpClient client(long timeoutSeconds) {
        long callSeconds = Math.min(60, Math.max(30, timeoutSeconds * 2));
        return client().newBuilder()
                .connectTimeout(timeoutSeconds, TimeUnit.SECONDS)
                .readTimeout(timeoutSeconds, TimeUnit.SECONDS)
                .writeTimeout(timeoutSeconds, TimeUnit.SECONDS)
                .callTimeout(callSeconds, TimeUnit.SECONDS)
                .build();
    }

    public static Dns dns() {
        return client().dns();
    }

    public static Map<String, String> getHeaders(String url) {
        Map<String, String> headers = new HashMap<String, String>();
        headers.put("User-Agent",
                "Mozilla/5.0 (Linux; Android 13; iPhone) AppleWebKit/537.36 "
                        + "(KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36");
        return headers;
    }

    public static Call newCall(String url, String tag) {
        return newCall(url, null, tag);
    }

    public static Call newCall(String url, Map<String, String> headers, String tag) {
        Request.Builder builder = new Request.Builder().url(url);
        if (tag != null) builder.tag(tag);
        addHeaders(builder, headers);
        return client().newCall(builder.build());
    }

    public static String string(String url) {
        return string(url, null);
    }

    public static String string(String url, Map<String, String> headers) {
        try {
            Response response = newCall(url, headers, url).execute();
            try {
                return response.body() == null ? "" : response.body().string();
            } finally {
                response.close();
            }
        } catch (IOException e) {
            return "";
        }
    }

    public static OkResult post(String url, Map<String, String> params) {
        return post(url, params, null);
    }

    public static OkResult post(String url, Map<String, String> params,
                                Map<String, String> headers) {
        FormBody.Builder form = new FormBody.Builder();
        if (params != null) {
            for (Map.Entry<String, String> e : params.entrySet()) {
                form.add(e.getKey(), e.getValue() == null ? "" : e.getValue());
            }
        }
        return execute(url, form.build(), headers);
    }

    public static OkResult post(String url, String json) {
        return post(url, json, null);
    }

    public static OkResult post(String url, String json,
                                Map<String, String> headers) {
        RequestBody body = RequestBody.create(json == null ? "" : json,
                MediaType.parse("application/json; charset=utf-8"));
        return execute(url, body, headers);
    }

    private static OkResult execute(String url, RequestBody body,
                                    Map<String, String> headers) {
        try {
            Request.Builder builder = new Request.Builder().url(url).post(body);
            addHeaders(builder, headers);
            Response response = client().newCall(builder.build()).execute();
            try {
                String text = response.body() == null ? "" : response.body().string();
                return new OkResult(response.code(), text,
                        toHeaderMap(response.headers()));
            } finally {
                response.close();
            }
        } catch (IOException e) {
            return new OkResult(0, "");
        }
    }

    private static Map<String, List<String>> toHeaderMap(Headers headers) {
        Map<String, List<String>> map = new HashMap<String, List<String>>();
        for (String name : headers.names()) {
            map.put(name, headers.values(name));
        }
        return map;
    }

    private static void addHeaders(Request.Builder builder,
                                   Map<String, String> headers) {
        Map<String, String> merged = getHeaders(null);
        if (headers != null) merged.putAll(headers);
        for (Map.Entry<String, String> e : merged.entrySet()) {
            if (e.getKey() != null && e.getValue() != null) {
                builder.header(e.getKey(), e.getValue());
            }
        }
    }

    public static void cancel(String tag) {
        if (tag == null) return;
        for (Call call : client().dispatcher().queuedCalls()) {
            if (tag.equals(call.request().tag())) call.cancel();
        }
        for (Call call : client().dispatcher().runningCalls()) {
            if (tag.equals(call.request().tag())) call.cancel();
        }
    }

    public static void cancelAll() {
        client().dispatcher().cancelAll();
    }
}

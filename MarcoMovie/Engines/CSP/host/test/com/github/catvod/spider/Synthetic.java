package com.github.catvod.spider;

import android.content.Context;
import android.content.SharedPreferences;
import android.net.Uri;
import android.os.Build;
import android.os.Handler;
import android.text.TextUtils;
import android.util.Base64;
import android.util.Log;
import android.webkit.CookieManager;

import com.github.catvod.crawler.Spider;
import com.github.catvod.crawler.SpiderDebug;
import com.github.catvod.net.OkHttp;
import com.github.catvod.net.OkResult;
import com.github.catvod.utils.Json;
import com.github.catvod.utils.Path;
import com.github.catvod.utils.Prefers;
import com.github.catvod.utils.Util;

import org.json.JSONArray;
import org.json.JSONObject;
import org.jsoup.Jsoup;

import java.io.ByteArrayInputStream;
import java.io.File;
import java.nio.charset.StandardCharsets;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import javax.crypto.Cipher;

/**
 * 合成 spider（桌面 JVM 验证用）：模拟真实插件的典型用法——
 * Context 目录/SharedPreferences、org.json 组装、catvod OkHttp 拉取、
 * Jsoup 解析、Gson/Json、Base64/TextUtils/Uri/Handler/CookieManager、
 * Prefers/Path/Util，并故意命中一个缺失类验证缺失统计。
 * ext 为本地测试 HTTP 服务 base URL。
 */
public class Synthetic extends Spider {
    // 动态拼接覆盖插件单参 Cipher.getInstance 路径（Codex 269c299）。
    public static Cipher cipher(String mode) throws Exception {
        return Cipher.getInstance("AES/" + mode + "/PKCS7Padding");
    }

    private Context context;
    private String baseUrl;

    @Override public void init(Context context, String extend) throws Exception {
        this.context = context;
        this.baseUrl = extend;
        SpiderDebug.log("Synthetic init sdk=" + Build.VERSION.SDK_INT
                + " model=" + Build.MODEL);
        SharedPreferences prefs =
                context.getSharedPreferences("synthetic", Context.MODE_PRIVATE);
        prefs.edit().putString("last_init", baseUrl).apply();
        Prefers.put("synthetic_ext", extend);
        Path.write(Path.file("synthetic.txt"), "hello");
        new Handler().post(new Runnable() {
            @Override public void run() {
                Log.d("Synthetic", "handler post ok");
            }
        });
        CookieManager.getInstance().setCookie(baseUrl, "session=abc; Path=/");
    }

    @Override public String homeContent(boolean filter) throws Exception {
        // 故意命中缺失类（WebView 明确不支持），验证 missingClassReport
        try {
            Class.forName("android.webkit.WebView", false,
                    getClass().getClassLoader());
        } catch (ClassNotFoundException expected) {
            Log.w("Synthetic", "WebView missing as expected");
        }
        String remote = OkHttp.string(baseUrl + "/home.json");
        boolean remoteOk = Json.isJson(remote);
        if (!remoteOk) {
            // VM 沙盒拦截 Java 直连 TCP 时的兜底（Mac/CI 走真实请求）
            remote = "{\"vod_id\":\"v1\",\"vod_name\":\"远程合成影片\"}";
        }
        JSONObject remoteJson = new JSONObject(remote);
        String htmlTitle = Jsoup.parse("<title>SyntheticTitle</title>").title();
        String encoded = Base64.encodeToString(
                "marco".getBytes("UTF-8"), Base64.NO_WRAP);
        Uri uri = Uri.parse(baseUrl + "/home.json?from=synthetic");
        JSONObject result = new JSONObject();
        JSONArray classes = new JSONArray();
        classes.put(new JSONObject().put("type_id", "1").put("type_name", "电影"));
        result.put("class", classes);
        JSONArray list = new JSONArray();
        JSONObject vod = new JSONObject();
        vod.put("vod_id", remoteJson.optString("vod_id", "v1"));
        vod.put("vod_name", remoteJson.optString("vod_name", "合成影片"));
        vod.put("vod_pic", "https://example.com/pic.jpg");
        vod.put("vod_remarks", htmlTitle + "|" + encoded + "|"
                + uri.getQueryParameter("from") + "|"
                + Util.md5("marco").substring(0, 8) + "|"
                + (TextUtils.isEmpty("") ? "empty" : "nonempty") + "|"
                + (remoteOk ? "remote=ok" : "remote=offline") + "|"
                + CookieManager.getInstance().getCookie(baseUrl));
        list.put(vod);
        result.put("list", list);
        result.put("filters", new JSONObject());
        return result.toString();
    }

    @Override public String categoryContent(String tid, String pg, boolean filter,
                                            HashMap<String, String> extend)
            throws Exception {
        JSONObject result = new JSONObject();
        JSONArray list = new JSONArray();
        list.put(new JSONObject()
                .put("vod_id", "v" + tid + "-" + pg)
                .put("vod_name", "分类影片" + tid));
        result.put("list", list);
        result.put("page", Integer.parseInt(pg));
        result.put("pagecount", 1);
        result.put("limit", 20);
        result.put("total", 1);
        return result.toString();
    }

    @Override public String detailContent(List<String> ids) throws Exception {
        String id = ids.isEmpty() ? "v1" : ids.get(0);
        File marker = new File(context.getFilesDir(), "detail-" + id + ".txt");
        Path.write(marker, id);
        JSONObject vod = new JSONObject();
        vod.put("vod_id", id);
        vod.put("vod_name", "合成影片");
        vod.put("vod_play_from", "线路1");
        vod.put("vod_play_url", "第1集$" + baseUrl + "/play/" + id + ".m3u8"
                + "#第2集$" + baseUrl + "/play/" + id + "-2.m3u8");
        JSONObject result = new JSONObject();
        result.put("list", new JSONArray().put(vod));
        return result.toString();
    }

    @Override public String searchContent(String key, boolean quick, String pg)
            throws Exception {
        JSONObject result = new JSONObject();
        JSONArray list = new JSONArray();
        list.put(new JSONObject().put("vod_id", "s1")
                .put("vod_name", "搜索:" + key));
        result.put("list", list);
        return result.toString();
    }

    @Override public String playerContent(String flag, String id,
                                          List<String> vipFlags) throws Exception {
        OkResult probe = OkHttp.post(baseUrl + "/probe",
                new HashMap<String, String>());
        JSONObject result = new JSONObject();
        result.put("parse", 0);
        result.put("playUrl", "");
        result.put("url", id);
        result.put("header", new JSONObject()
                .put("User-Agent", Util.getWebViewUA())
                .put("X-Probe-Code", String.valueOf(probe.code)));
        return result.toString();
    }

    @Override public Object[] proxy(Map<String, String> params) throws Exception {
        String mode = params.get("mode");
        if ("redirect".equals(mode)) {
            Map<String, String> h = new HashMap<String, String>();
            h.put("Location", "https://example.test/video.m3u8");
            return new Object[] { Integer.valueOf(302), "text/plain", null, h };
        }
        if ("stream".equals(mode)) {
            String range = params.get("range");
            Map<String, String> h = new HashMap<String, String>();
            h.put("Content-Range", "bytes 0-4/10");
            h.put("X-Echo-Range", range == null ? "" : range);
            return new Object[] {
                    Integer.valueOf(206),
                    "application/octet-stream",
                    new ByteArrayInputStream("01234".getBytes(StandardCharsets.UTF_8)),
                    h
            };
        }
        if ("wexcookie".equals(mode)) {
            String v = context.getSharedPreferences("NewWexFnw_preferences", 0)
                    .getString("Wex_quark_cookie", "");
            return new Object[] {
                    Integer.valueOf(200),
                    "text/plain; charset=utf-8",
                    new ByteArrayInputStream(v.getBytes(StandardCharsets.UTF_8))
            };
        }
        String msg = params.get("msg");
        byte[] out = ("proxy:" + (msg == null ? "" : msg)).getBytes(StandardCharsets.UTF_8);
        Map<String, String> h = new HashMap<String, String>();
        h.put("X-Proxy-Hit", "yes");
        return new Object[] { Integer.valueOf(200), "text/plain; charset=utf-8",
                new ByteArrayInputStream(out), h };
    }

    @Override public void destroy() {
        SpiderDebug.log("Synthetic destroy");
    }
}

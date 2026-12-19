package com.marcomovie.host.test;

import com.marcomovie.host.CipherCompat;
import com.marcomovie.host.SpiderHost;
import com.sun.net.httpserver.HttpServer;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.File;
import java.io.OutputStream;
import java.lang.reflect.Field;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.security.NoSuchAlgorithmException;
import java.util.Arrays;
import java.util.Map;
import javax.crypto.Cipher;
import javax.crypto.IllegalBlockSizeException;
import javax.crypto.NoSuchPaddingException;
import javax.crypto.spec.SecretKeySpec;

/**
 * 桌面 JVM 验证入口：本地 HTTP 服务 + 合成 spider jar，
 * 经 SpiderHost 契约（configure/createSpider/invokeSpider/destroy/
 * missingClassReport/convertDex 失败路径）跑 home/category/detail/
 * search/play 全链路并断言。用法：
 *   java -cp build/host.jar:test-classes com.marcomovie.host.test.TestMain \
 *       &lt;synthetic-spider.jar&gt; &lt;workDir&gt; [converted.jar]
 * 传第三参时改用 convertDex 产物 jar 建实例（dex 管线验证）。
 */
public class TestMain {
    private static int failures = 0;

    private static void check(String name, boolean ok, String detail) {
        System.out.println((ok ? "PASS " : "FAIL ") + name
                + (detail == null || detail.isEmpty() ? "" : " :: " + detail));
        if (!ok) failures++;
    }

    private static void checkCipher(ClassLoader loader, boolean converted) throws Exception {
        SecretKeySpec key = new SecretKeySpec(new byte[16], "AES");
        byte[] block = new byte[16];
        for (String mode : new String[] { "CBC", "ECB" }) {
            Cipher encrypt = Cipher.getInstance("AES/" + mode + "/PKCS5Padding");
            encrypt.init(Cipher.ENCRYPT_MODE, key);
            byte[] ciphertext = encrypt.doFinal(block);
            Cipher decrypt = converted
                    ? (Cipher) loader.loadClass("com.github.catvod.spider.Synthetic")
                            .getMethod("cipher", String.class).invoke(null, mode)
                    : CipherCompat.getInstance("AES/" + mode + "/PKCS7Padding");
            decrypt.init(Cipher.DECRYPT_MODE, key, encrypt.getParameters());
            check("AES " + mode + " padding", ciphertext.length == 32
                    && Arrays.equals(block, decrypt.doFinal(ciphertext)), "");
            try {
                decrypt.doFinal(new byte[3]);
                check("invalid ciphertext rejected", false, mode);
            } catch (IllegalBlockSizeException expected) {
                check("invalid ciphertext rejected", true, mode);
            }
        }
        try {
            CipherCompat.getInstance("AES/CBC/UnknownPadding");
            check("unknown padding rejected", false, "");
        } catch (NoSuchAlgorithmException | NoSuchPaddingException expected) {
            check("unknown padding rejected", true, "");
        }
    }

    public static void main(String[] args) throws Exception {
        String spiderJar = args[0];
        String workDir = args[1];
        String convertedJar = args.length > 2 ? args[2] : null;

        HttpServer server = HttpServer.create(
                new InetSocketAddress("127.0.0.1", 0), 0);
        server.createContext("/home.json", exchange -> {
            byte[] body = "{\"vod_id\":\"v1\",\"vod_name\":\"远程合成影片\"}"
                    .getBytes(StandardCharsets.UTF_8);
            exchange.getResponseHeaders().set("Content-Type", "application/json");
            exchange.sendResponseHeaders(200, body.length);
            OutputStream out = exchange.getResponseBody();
            out.write(body);
            out.close();
        });
        server.createContext("/probe", exchange -> {
            byte[] body = "ok".getBytes(StandardCharsets.UTF_8);
            exchange.sendResponseHeaders(200, body.length);
            OutputStream out = exchange.getResponseBody();
            out.write(body);
            out.close();
        });
        server.start();
        String baseUrl = "http://127.0.0.1:" + server.getAddress().getPort();
        try {
            run(spiderJar, workDir, convertedJar, baseUrl);
        } finally {
            server.stop(0);
        }
        System.out.println(failures == 0
                ? "ALL PASS" : failures + " FAILURES");
        System.exit(failures == 0 ? 0 : 1);
    }

    private static void run(String spiderJar, String workDir,
                            String convertedJar, String baseUrl) throws Exception {
        check("ping", "ok".equals(SpiderHost.ping("", "")), "");
        check("configure", "ok".equals(
                SpiderHost.configure(workDir, "test-android-id")), workDir);
        SpiderHost.resetMissingReport("", "");

        String jarToLoad = spiderJar;
        if (convertedJar != null) {
            // spiderJar 此时是含 classes.dex 的 jar，走 convertDex 管线
            String stats = SpiderHost.convertDex(spiderJar,
                    new JSONObject()
                            .put("output", convertedJar)
                            .put("dexEntries", new JSONArray().put("classes.dex"))
                            .toString());
            System.out.println("convertDex stats: " + stats);
            JSONObject statsJson = new JSONObject(stats);
            check("convertDex dexCount", statsJson.optInt("dexCount") == 1, stats);
            check("convertDex classCount>=1",
                    statsJson.optInt("classCount") >= 1, stats);
            check("convertDex output exists", new File(convertedJar).isFile(), "");
            jarToLoad = convertedJar;
        } else {
            // 无 dex 的 jar 转换应明确报错（失败分级）
            boolean threw = false;
            try {
                SpiderHost.convertDex(spiderJar,
                        new File(workDir, "should-not-exist.jar").getPath());
            } catch (RuntimeException e) {
                threw = e.getMessage() != null
                        && e.getMessage().contains("无 dex");
                System.out.println("convertDex negative: " + e.getMessage());
            }
            check("convertDex no-dex throws", threw, "");
        }

        String payload = new JSONObject()
                .put("className", "com.github.catvod.spider.Synthetic")
                .put("ext", baseUrl)
                .toString();
        String handle = SpiderHost.createSpider(jarToLoad, payload);
        check("createSpider handle", handle != null
                && handle.startsWith("spider-"), handle);
        check("optional Init excluded", "[]".equals(SpiderHost.missingClassReport("", "")), "");

        Field registry = SpiderHost.class.getDeclaredField("LOADERS");
        registry.setAccessible(true);
        Map<?, ?> loaders = (Map<?, ?>) registry.get(null);
        String jarPath = new File(jarToLoad).getCanonicalPath();
        ClassLoader loader = (ClassLoader) loaders.get(jarPath);
        checkCipher(loader, convertedJar != null);
        String sibling = SpiderHost.createSpider(jarToLoad, payload);
        check("share loader", loader != null && loader == loaders.get(jarPath), "");
        SpiderHost.destroySpider(sibling, "");
        String resource = "com/github/catvod/spider/Synthetic.class";
        check("loader live until last destroy", loader.getResource(resource) != null, "");

        String home = SpiderHost.invokeSpider(handle,
                "{\"method\":\"homeContent\",\"args\":[true]}");
        System.out.println("home: " + home);
        JSONObject homeJson = new JSONObject(home);
        check("home class", homeJson.optJSONArray("class") != null
                && homeJson.optJSONArray("class").length() == 1, "");
        JSONObject vod = homeJson.optJSONArray("list").optJSONObject(0);
        check("home vod_name from remote",
                "远程合成影片".equals(vod.optString("vod_name")), vod.toString());
        check("home remarks jsoup/base64/uri/md5/cookie",
                vod.optString("vod_remarks").contains("SyntheticTitle")
                        && vod.optString("vod_remarks").contains("bWFyY28=")
                        && vod.optString("vod_remarks").contains("synthetic")
                        && vod.optString("vod_remarks").contains("session=abc"),
                vod.optString("vod_remarks"));

        String category = SpiderHost.invokeSpider(handle,
                "{\"method\":\"categoryContent\",\"args\":[\"1\",\"2\",false,{}]}");
        System.out.println("category: " + category);
        check("category list", new JSONObject(category)
                .optJSONArray("list").length() == 1, "");

        String detail = SpiderHost.invokeSpider(handle,
                "{\"method\":\"detailContent\",\"args\":[[\"v1\"]]}");
        System.out.println("detail: " + detail);
        JSONObject detailVod = new JSONObject(detail)
                .optJSONArray("list").optJSONObject(0);
        check("detail play url", detailVod.optString("vod_play_url")
                .contains("第1集$"), detailVod.optString("vod_play_url"));

        String search = SpiderHost.invokeSpider(handle,
                "{\"method\":\"searchContent\",\"args\":[\"合成\",false,\"1\"]}");
        System.out.println("search: " + search);
        check("search list", new JSONObject(search)
                .optJSONArray("list").optJSONObject(0)
                .optString("vod_name").contains("合成"), "");

        String play = SpiderHost.invokeSpider(handle,
                "{\"method\":\"playerContent\",\"args\":[\"线路1\",\""
                        + baseUrl + "/play/v1.m3u8\",[]]}");
        System.out.println("play: " + play);
        JSONObject playJson = new JSONObject(play);
        check("play url", playJson.optString("url").endsWith("/play/v1.m3u8"), "");
        boolean remoteOk = vod.optString("vod_remarks").contains("remote=ok");
        String probeCode = playJson.optJSONObject("header")
                .optString("X-Probe-Code");
        check("play probe code (remote=" + (remoteOk ? "ok" : "offline") + ")",
                remoteOk ? "200".equals(probeCode) : "0".equals(probeCode),
                "probe=" + probeCode);

        String report = SpiderHost.missingClassReport("", "");
        System.out.println("missingClassReport: " + report);
        JSONArray missing = new JSONArray(report);
        check("missing report has WebView once", missing.length() == 1
                && "android.webkit.WebView".equals(missing.getJSONObject(0).getString("name"))
                && missing.getJSONObject(0).getInt("count") == 1, report);

        check("destroy", "ok".equals(SpiderHost.destroy(handle, "")), "");
        check("last destroy closes loader", !loaders.containsKey(jarPath)
                && loader.getResource(resource) == null, "");
        SpiderHost.resetMissingReport("", "");
        boolean createFailed = false;
        try {
            SpiderHost.createSpider(jarToLoad, "com.github.catvod.spider.Missing");
        } catch (RuntimeException e) {
            createFailed = e.getCause() instanceof ClassNotFoundException;
        }
        check("failed create removes loader", createFailed && !loaders.containsKey(jarPath), "");
        missing = new JSONArray(SpiderHost.missingClassReport("", ""));
        check("failed create counted once", missing.length() == 1
                && missing.getJSONObject(0).getInt("count") == 1, missing.toString());
        boolean unknownThrew = false;
        try {
            SpiderHost.invokeSpider(handle,
                    "{\"method\":\"homeContent\",\"args\":[true]}");
        } catch (RuntimeException e) {
            unknownThrew = true;
        }
        check("invoke after destroy throws", unknownThrew, "");

        // org.json 语义抽查：NULL/opt/数字/嵌套往返
        JSONObject parsed = new JSONObject(
                "{\"a\":null,\"b\":1.5,\"c\":[1,\"x\",true],\"d\":{\"e\":2}}");
        check("org.json null/opt", parsed.isNull("a")
                && parsed.optInt("missing", 7) == 7
                && parsed.optDouble("b") == 1.5
                && parsed.optJSONArray("c").optBoolean(2)
                && parsed.optJSONObject("d").optInt("e") == 2, parsed.toString());
        check("org.json roundtrip", new JSONObject(parsed.toString())
                .optJSONArray("c").optString(1).equals("x"), "");
        check("org.json getString coercion", "1.5".equals(parsed.getString("b"))
                && "1".equals(parsed.getJSONArray("c").getString(0))
                && "true".equals(parsed.getJSONArray("c").getString(2)), "");
    }
}

package com.marcomovie.host.test;

import com.marcomovie.host.CipherCompat;
import com.marcomovie.host.FishNativeShim;
import com.marcomovie.host.SpiderHost;
import com.marcomovie.host.WexNativeShim;
import com.sun.net.httpserver.HttpServer;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.InetSocketAddress;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.security.NoSuchAlgorithmException;
import java.util.Arrays;
import java.util.zip.ZipFile;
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

    private static void checkCipher(String convertedJar) throws Exception {
        SecretKeySpec key = new SecretKeySpec(new byte[16], "AES");
        byte[] block = new byte[16];
        for (String mode : new String[] { "CBC", "ECB" }) {
            Cipher encrypt = Cipher.getInstance("AES/" + mode + "/PKCS5Padding");
            encrypt.init(Cipher.ENCRYPT_MODE, key);
            byte[] ciphertext = encrypt.doFinal(block);
            Cipher decrypt = CipherCompat.getInstance("AES/" + mode + "/PKCS7Padding");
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
        if (convertedJar != null) {
            // ASM 转发实证：converted Synthetic 常量池应引用 CipherCompat。
            try (ZipFile zip = new ZipFile(convertedJar)) {
                java.io.InputStream in = zip.getInputStream(
                        zip.getEntry("com/github/catvod/spider/Synthetic.class"));
                java.io.ByteArrayOutputStream out = new java.io.ByteArrayOutputStream();
                byte[] buf = new byte[8192]; int n;
                while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
                byte[] bytes = out.toByteArray();
                check("ASM CipherCompat rewrite",
                        new String(bytes, StandardCharsets.ISO_8859_1).contains("CipherCompat"), "");
            }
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
        checkCipher(convertedJar);
        String handle = SpiderHost.createSpider(jarToLoad, payload);
        check("createSpider handle", handle != null
                && handle.startsWith("spider-"), handle);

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
        check("missing report has WebView",
                report.contains("android.webkit.WebView"), report);

        // 本地代理服务 (CspProxyServer + com.github.catvod.Proxy + SpiderHost.invokeProxy) 实测
        int pPort = Integer.parseInt(SpiderHost.proxyPort("", ""));
        check("proxyPort bound", pPort > 0 && pPort == com.github.catvod.Proxy.getPort(),
                "port=" + pPort);
        check("com.github.catvod.Proxy.getUrl",
                ("http://127.0.0.1:" + pPort + "/proxy").equals(com.github.catvod.Proxy.getUrl(true)),
                com.github.catvod.Proxy.getUrl(true));
        if (pPort > 0) {
            String proxyBase = "http://127.0.0.1:" + pPort + "/proxy";
            HttpURLConnection ckConn = (HttpURLConnection) new URL(proxyBase + "?do=ck").openConnection();
            ckConn.setConnectTimeout(3000);
            ckConn.setReadTimeout(3000);
            check("proxy do=ck 200 ok",
                    ckConn.getResponseCode() == 200 && "ok".equals(readText(ckConn.getInputStream())),
                    "code=" + ckConn.getResponseCode());

            HttpURLConnection txtConn = (HttpURLConnection) new URL(proxyBase + "?do=Synthetic&mode=text&msg=hi+b64").openConnection();
            check("proxy do=Synthetic text",
                    txtConn.getResponseCode() == 200
                            && "yes".equals(txtConn.getHeaderField("X-Proxy-Hit"))
                            && "proxy:hi+b64".equals(readText(txtConn.getInputStream())),
                    "code=" + txtConn.getResponseCode());

            HttpURLConnection redirConn = (HttpURLConnection) new URL(proxyBase + "?do=Synthetic&mode=redirect").openConnection();
            redirConn.setInstanceFollowRedirects(false);
            check("proxy do=Synthetic 302",
                    redirConn.getResponseCode() == 302
                            && "https://example.test/video.m3u8".equals(redirConn.getHeaderField("Location")),
                    "loc=" + redirConn.getHeaderField("Location"));

            HttpURLConnection rngConn = (HttpURLConnection) new URL(proxyBase + "?do=Synthetic&mode=stream").openConnection();
            rngConn.setRequestProperty("Range", "bytes=0-4");
            check("proxy do=Synthetic 206 range",
                    rngConn.getResponseCode() == 206
                            && "bytes=0-4".equals(rngConn.getHeaderField("X-Echo-Range"))
                            && "01234".equals(readText(rngConn.getInputStream())),
                    "code=" + rngConn.getResponseCode());

            // 网盘凭据桥接同步（文件 + Prefers + per-jar NewWexFnw_preferences + 清理）
            check("syncCloudCookies set",
                    "ok".equals(SpiderHost.syncCloudCookies(
                            "{\"quark\":\"qk_test_ck\",\"aliyun\":\"ali_test_tk\"}", "")), "");
            HttpURLConnection wexCk = (HttpURLConnection) new URL(proxyBase + "?do=Synthetic&mode=wexcookie").openConnection();
            check("syncCloudCookies per-jar wex prefs",
                    "qk_test_ck".equals(readText(wexCk.getInputStream())), "");
            File qkFile = new File(android.os.Environment.getExternalStorageDirectory(), "TV/quark_cookie.txt");
            check("syncCloudCookies file + Prefers",
                    qkFile.isFile()
                            && "qk_test_ck".equals(com.github.catvod.utils.Path.read(qkFile))
                            && "ali_test_tk".equals(com.github.catvod.utils.Prefers.getString("ali_token")), "");
            SpiderHost.syncCloudCookies("{\"quark\":\"\"}", "");
            HttpURLConnection wexCk2 = (HttpURLConnection) new URL(proxyBase + "?do=Synthetic&mode=wexcookie").openConnection();
            check("syncCloudCookies clear removes pref & file",
                    !qkFile.exists() && "".equals(readText(wexCk2.getInputStream())), "");
        }

        check("destroy", "ok".equals(SpiderHost.destroy(handle, "")), "");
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

        // FishNativeShim 加解密与 _secText/_secAesCbc* 验真
        byte[] extEnc = FishNativeShim.extEn("{\"url\":\"https://demo.test\"}");
        byte[] extDec = FishNativeShim.extDe(new String(extEnc, StandardCharsets.UTF_8));
        check("FishNative extEn/extDe roundtrip",
                "{\"url\":\"https://demo.test\"}".equals(new String(extDec, StandardCharsets.UTF_8)), "");
        byte[] urlEnc = FishNativeShim.urlEn("https://notice.test/cfg");
        byte[] urlDec = FishNativeShim.urlDe(new String(urlEnc, StandardCharsets.UTF_8));
        check("FishNative urlEn/urlDe roundtrip",
                "https://notice.test/cfg".equals(new String(urlDec, StandardCharsets.UTF_8)), "");
        check("FishNative cKey 32B", FishNativeShim.cKey("a", "b").length == 32, "");
        String secLogin = FishNativeShim._secText(
                "N1./xQiCZoNVySuaEJJHHf92OR2F+HFFRIrDbEyvOPhtZjJx3EyJxgPAMBRaszwSBjpKRdS3m2dEQrhvFlRyEeLyw==");
        check("FishNative _secText verified vector", "login".equals(secLogin), secLogin);
        check("FishNative _secText invalid rejected",
                "".equals(FishNativeShim._secText("N1.AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA==")), "");
        byte[] secEnc = FishNativeShim._secAesCbcEnc("0123456789abcdef", "fedcba9876543210",
                "hello-fish".getBytes(StandardCharsets.UTF_8));
        byte[] secDec = FishNativeShim._secAesCbcDec("0123456789abcdef", "fedcba9876543210", secEnc);
        check("FishNative _secAesCbc roundtrip",
                "hello-fish".equals(new String(secDec, StandardCharsets.UTF_8)), "");
        byte[] accEnc = FishNativeShim._secAesCbcEncJsonAccess(
                "0123456789abcdef", "fedcba9876543210", "token", "abc123",
                "{\"pg\":1}".getBytes(StandardCharsets.UTF_8));
        byte[] accDec = FishNativeShim._secAesCbcDec("0123456789abcdef", "fedcba9876543210", accEnc);
        check("FishNative _secAesCbcEncJsonAccess",
                "{\"token\":\"abc123\",\"pg\":1}".equals(new String(accDec, StandardCharsets.UTF_8)),
                new String(accDec, StandardCharsets.UTF_8));

        // WexNativeShim (LoadNiMa + MyCrypto) 验真
        String wexEnc = WexNativeShim.loadNiMaEncode(null, "wex-secret-123");
        String wexDec = WexNativeShim.loadNiMaDecode(null, wexEnc);
        check("WexNative LoadNiMa roundtrip", "wex-secret-123".equals(wexDec)
                && !WexNativeShim.loadNiMaContains("测试影片"), wexDec);
        byte[] myKey = "0123456789abcdef".getBytes(StandardCharsets.UTF_8);
        byte[] myIv = "abcdef0123456789".getBytes(StandardCharsets.UTF_8);
        byte[] myCbc = WexNativeShim.myCryptoAesCbcEncrypt("hello-wex".getBytes(StandardCharsets.UTF_8), myKey, myIv);
        byte[] myCbcDec = WexNativeShim.myCryptoAesCbcDecrypt(myCbc, myKey, myIv);
        check("WexNative MyCrypto AES-CBC roundtrip",
                "hello-wex".equals(new String(myCbcDec, StandardCharsets.UTF_8)), "");
        byte[] myEcb = WexNativeShim.myCryptoAesEcbEncrypt("hello-ecb".getBytes(StandardCharsets.UTF_8), myKey);
        byte[] myEcbDec = WexNativeShim.myCryptoAesEcbDecrypt(myEcb, myKey);
        check("WexNative MyCrypto AES-ECB roundtrip",
                "hello-ecb".equals(new String(myEcbDec, StandardCharsets.UTF_8)), "");
        byte[] extPlain = "https://ydyp.test/ok".getBytes(StandardCharsets.UTF_8);
        byte[] myCryptoKey = "grgrefrbvdregthtbvvm".getBytes(StandardCharsets.UTF_8);
        StringBuilder extHex = new StringBuilder("ydyp");
        int prev = 0x6D;
        for (int i = 0; i < extPlain.length; i++) {
            int x = (extPlain[i] & 0xFF) ^ prev ^ (myCryptoKey[i % myCryptoKey.length] & 0xFF);
            int ror3 = ((x >>> 3) | (x << 5)) & 0xFF;
            int c = (ror3 + 11 * i + 0x29) & 0xFF;
            extHex.append(String.format("%02x", c));
            prev = c;
        }
        byte[] myExtOut = WexNativeShim.myCryptoExtDe(extHex.toString());
        check("WexNative MyCrypto.extDe",
                "https://ydyp.test/ok".equals(new String(myExtOut, StandardCharsets.UTF_8)),
                new String(myExtOut, StandardCharsets.UTF_8));
        check("WexNative MyCrypto.md5/sha256",
                WexNativeShim.myCryptoMd5("abc".getBytes(StandardCharsets.UTF_8)).length == 16
                        && WexNativeShim.myCryptoSha256("abc".getBytes(StandardCharsets.UTF_8)).length == 32, "");
    }

    private static String readText(InputStream in) throws Exception {
        try {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buf = new byte[4096];
            int n;
            while ((n = in.read(buf)) != -1) out.write(buf, 0, n);
            return new String(out.toByteArray(), StandardCharsets.UTF_8);
        } finally {
            if (in != null) in.close();
        }
    }
}

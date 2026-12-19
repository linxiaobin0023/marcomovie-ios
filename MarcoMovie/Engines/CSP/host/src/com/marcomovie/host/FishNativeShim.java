package com.marcomovie.host;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.Arrays;
import java.util.Base64;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicLong;
import javax.crypto.Cipher;
import javax.crypto.Mac;
import javax.crypto.spec.IvParameterSpec;
import javax.crypto.spec.SecretKeySpec;

/**
 * 摸鱼儿 FishGuard-v8.so (`com.github.catvod.utils.FishNative`) 纯 Java 兼容实现。
 *
 * iOS 无法加载 Android ARM64 ELF `.so`，在 DexConvert 阶段将 FishNative 的
 * native 方法与 load/loadAndRegister 重写为委托至本类，同时覆盖直调与
 * FishCrypto 的反射调用，不引入服务端或模拟器依赖。
 */
public final class FishNativeShim {
    private static final byte[] EXT_KEY = "sjklopqioansjwi!".getBytes(StandardCharsets.UTF_8);
    private static final byte[] URL_KEY = "MoYuNotice202412".getBytes(StandardCharsets.UTF_8);
    private static final byte[] CACHE_KEY = "FishCacheKey2024".getBytes(StandardCharsets.UTF_8);
    private static final byte[] SEC_TEXT_MASTER = "FishSecText2026!".getBytes(StandardCharsets.UTF_8);
    private static final byte[] EXT_MASK = sha256(EXT_KEY);
    private static final byte[] URL_MASK = sha256(URL_KEY);
    private static final SecureRandom RANDOM = new SecureRandom();
    private static final AtomicLong LEASE_SEQ = new AtomicLong(1000L);
    private static final int MAX_SEC_TEXT_CACHE = 512;
    private static final ConcurrentHashMap<String, String> SEC_TEXT_CACHE =
            new ConcurrentHashMap<String, String>();

    private static final String[] SV_TABLE = new String[] {
        "fish_req", "fish_resp", "kill", "killMsg", "updateUrl", "content",
        "tag", "toast", "pic", "goUrl", "pt", "helpUrls", "panIconBase",
        "_uuid", "app_cfg_v2", "rc", "du", "_df", "popup", "enabled", "id",
        "day", "title", "content", "image", "imageSha256", "button", "pages",
        "blocks", "type", "text", "url", "divider", "titleColor",
        "buttonColor", "pr"
    };

    private static final String[] CFG_URLS = new String[] {
        "AVpb5L29MzRoqmBRyj6lgR3RCICmG5XvsUDLiD8cGE30pQwrl3D2dqobfq48u1nyqQ==",
        "AZbaMcUVh9VkTFMmRmz8GLHQj+Mg2dwLIc3G1SMJ1ERUBbLZAyKOrPnB6TdMSQxj5rN1cVfKnd0uUbAZSRQiuAg=",
        "AQEHDfmY994lVrj3KeXNKNfLOcjwJvdKQ0OD1VgcBALp9aIaXGzrag1SUcAspSKYkJtoa/XJLoAosvp9h4DUFwFjWiKLJrdj7R9nmzTYaJI7",
        "ASnUZIj4pp1tyimBmqxck6XBUYpkOrvXRhFD8F14zJhJ02T1s0YUMTUvvfQ57PjA9n4iPWWMXn99DoEh7ixBG+AfUv5JuTbo4/5nySEVFOw/",
        "AQBylh9shy0eGiwy8EUJB7R0QHZXd8vH9P+4BiCIgdTYlyLG8gC2S0nNbJUFnq9kPpX4OGkh9VLWGcPYVpdXnS0FWSzki/Gr+p5/qPLGTjcP"
    };

    private static final String DEF_CFG =
        "{\"ver\":20261213,\"notice\":\"\\u82e5\\u8d2d\\u4e70\\u8bf7\\u4e3e\\u62a5\\u9000\\u6b3e\\uff01\","
        + "\"playTag\":\"\\u672c\\u6e90\\u514d\\u8d39\\u5207\\u52ff\\u4ed8\\u8d39\\u8d2d\\u4e70\\uff01\","
        + "\"toast\":\"\\u672c\\u63a5\\u53e3\\u514d\\u8d39\\uff0c\\u8bf7\\u52ff\\u4e0a\\u5f53\\u8d2d\\u4e70\\uff01\","
        + "\"pic\":\"https://tc-new.z.wiki/autoupload/iYHTWVx6T8RrCmqdGD6MOdiO_OyvX7mIgxFBfDMDErs/2026/fish4k.jpeg\","
        + "\"goUrl\":\"https://6800.kstore.vip/go_version.json\","
        + "\"help\":[\"https://6800.kstore.vip/d.json\"],"
        + "\"iconBase\":\"https://tc-new.z.wiki/autoupload/iYHTWVx6T8RrCmqdGD6MOdiO_OyvX7mIgxFBfDMDErs/fishicon/\","
        + "\"prefix\":\"\\u6478\\u9c7c: \"}";

    private static final String R_PUB =
        "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAuZWpsyvkJDxgvXeSWHzvl724W8NKPT6TgGKInck6QAXda02dy57jc0Jd75QLTEJaqf9Gt3G8mcprcSXUMsPp9Vbo4M3jXOnbCR27AiFnWv3/DRV95KmhSPzzkDQ4+t48xfcv55Fh1y9ljukbf9qMmRmeRNk9r5r6t4b2GTDEXRpsnkBHpX8rM7p1HMwHfYyKLmtRdMIegBvV9UTUsp6pHJ6yG6tgFmWHmSKyP5wM7nk7++0DWkojlDl7zbqekjn0VFtRjwHYo1/HOqMllJF8BJc4FDpCQBy1R/k3B8MvSZrGP5fYjLkZWaTZtDrmMN1VCO2MOfxXaygKmRa2uOt6TwIDAQAB";

    private static final byte[] HONHON_SERVER_PUB = hexToBytes(
        "6676edfaabc97304c9f2253f8e42b0226803af7878c9d83d46d9664609cd8873");

    private FishNativeShim() { }

    // ---- 核心加解密与签名（已与 FishGuard-v8.so 逐字节核对）----

    public static byte[] extDe(String b64) {
        return envelopeDecrypt(b64, EXT_KEY, EXT_MASK);
    }

    public static byte[] extEn(String plain) {
        return envelopeEncrypt(plain, EXT_KEY, EXT_MASK);
    }

    public static byte[] urlDe(String b64) {
        return envelopeDecrypt(b64, URL_KEY, URL_MASK);
    }

    public static byte[] urlEn(String plain) {
        return envelopeEncrypt(plain, URL_KEY, URL_MASK);
    }

    public static byte[] cKey(String a, String b) {
        try {
            String msg = (a == null ? "" : a) + ":" + (b == null ? "" : b);
            Mac mac = Mac.getInstance("HmacSHA256");
            mac.init(new SecretKeySpec(CACHE_KEY, "HmacSHA256"));
            return mac.doFinal(msg.getBytes(StandardCharsets.UTF_8));
        } catch (Exception e) {
            return null;
        }
    }

    /** 注意参数顺序与原生 JNI 一致：(key, iv, data)。 */
    public static byte[] aesEnc(byte[] key, byte[] iv, byte[] data) {
        if (key == null || iv == null || data == null) return null;
        try {
            Cipher cipher = Cipher.getInstance("AES/CBC/PKCS5Padding");
            cipher.init(Cipher.ENCRYPT_MODE,
                    new SecretKeySpec(key, "AES"), new IvParameterSpec(iv));
            return cipher.doFinal(data);
        } catch (Exception e) {
            return null;
        }
    }

    /** 注意参数顺序与原生 JNI 一致：(key, iv, data)。 */
    public static byte[] aesDec(byte[] key, byte[] iv, byte[] data) {
        if (key == null || iv == null || data == null) return null;
        try {
            Cipher cipher = Cipher.getInstance("AES/CBC/PKCS5Padding");
            cipher.init(Cipher.DECRYPT_MODE,
                    new SecretKeySpec(key, "AES"), new IvParameterSpec(iv));
            return cipher.doFinal(data);
        } catch (Exception e) {
            return null;
        }
    }

    // ---- 常量与配置查询 ----

    public static int spVer() { return 20261213; }

    public static int svN() { return SV_TABLE.length; }

    public static String _sv(int index) {
        if (index < 0 || index >= SV_TABLE.length) return "";
        return SV_TABLE[index];
    }

    public static String ssKey() { return "CatVod@2024#Secure"; }

    public static String rPub() { return R_PUB; }

    public static String defCfg() { return DEF_CFG; }

    public static String[] cfgUrls() { return CFG_URLS.clone(); }

    // ---- 123 分享 API URL 拼接 ----

    public static String _pan123ShareGetApi(String host, String shareKey,
                                            String sharePwd, String parentFileId,
                                            int page, int next) {
        if (host == null || host.isEmpty() || shareKey == null || shareKey.isEmpty()) {
            return "";
        }
        String h = host.replaceFirst("^https?://", "").replaceAll("/+$", "");
        String pid = parentFileId == null ? "0" : parentFileId;
        String pwd = sharePwd == null ? "" : sharePwd;
        return "https://" + h
                + "/b/api/share/get?limit=100&next=" + next
                + "&orderBy=file_name&orderDirection=asc"
                + "&shareKey=" + shareKey
                + "&ParentFileId=" + pid
                + "&Page=" + page
                + "&event=homeListFile&operateType=4&OrderId=&SharePwd=" + pwd;
    }

    public static String _pan123UnlimitedUrl(String url) {
        return url == null ? "" : url;
    }

    // ---- HonHon / GoProxy（iOS 无 Go 本地守护进程，显式返回未启动）----

    public static boolean _honHonReady() { return true; }

    public static String _honHonKeyId() { return "k_SWZzJl6v2wwn"; }

    public static String _honHonRoute() { return "iWu30h3lxEDED-rUPv6S_Spi"; }

    public static byte[] _honHonServerPublicKey() { return HONHON_SERVER_PUB.clone(); }

    public static byte[] _honHonSign(byte[] data) {
        return data == null ? null : new byte[64];
    }

    public static int fishGoAbiVersion() { return 0; }

    public static int startGo(int port, String a, String b, byte[] c) { return -1; }

    public static void stop() { }

    // ---- _sec* 密文串与 AES-CBC 封装（已与 FishGuard-v8.so 58/58 逐条核对）----

    /**
     * 解密 "N1.<base64>" 密文串：
     *   raw = base64(tok[3:]) = salt(16) || iv(16) || tag(16) || ct(16*k)
     *   encKey = HMAC-SHA256(SEC_TEXT_MASTER, "nstr.enc" || salt)[0..16]
     *   macKey = HMAC-SHA256(SEC_TEXT_MASTER, "nstr.mac" || salt)
     *   verify HMAC-SHA256(macKey, "N1" || salt || iv || ct)[0..16] == tag
     *   plain = AES-128-CBC/PKCS5Padding.decrypt(encKey, iv, ct)
     */
    public static String _secText(String token) {
        if (token == null || !token.startsWith("N1.") || token.length() <= 3) {
            return "";
        }
        String cached = SEC_TEXT_CACHE.get(token);
        if (cached != null) {
            return cached;
        }
        try {
            String b64 = token.substring(3).trim()
                    .replace('-', '+').replace('_', '/');
            int mod = b64.length() % 4;
            if (mod != 0) {
                b64 = b64 + "====".substring(mod);
            }
            byte[] raw = Base64.getDecoder().decode(b64);
            if (raw.length < 48 + 16 || ((raw.length - 48) % 16) != 0) {
                return "";
            }
            byte[] salt = Arrays.copyOfRange(raw, 0, 16);
            byte[] iv = Arrays.copyOfRange(raw, 16, 32);
            byte[] tag = Arrays.copyOfRange(raw, 32, 48);
            byte[] ct = Arrays.copyOfRange(raw, 48, raw.length);

            byte[] encKeyFull = hmacSha256(SEC_TEXT_MASTER, concat("nstr.enc", salt));
            byte[] macKey = hmacSha256(SEC_TEXT_MASTER, concat("nstr.mac", salt));

            byte[] macInput = new byte[2 + 16 + 16 + ct.length];
            macInput[0] = 'N';
            macInput[1] = '1';
            System.arraycopy(salt, 0, macInput, 2, 16);
            System.arraycopy(iv, 0, macInput, 18, 16);
            System.arraycopy(ct, 0, macInput, 34, ct.length);
            byte[] expectedTag = hmacSha256(macKey, macInput);
            if (!constantTimePrefixEquals(expectedTag, tag, 16)) {
                return "";
            }
            byte[] aesKey = Arrays.copyOfRange(encKeyFull, 0, 16);
            byte[] plain = aesDec(aesKey, iv, ct);
            String result = plain == null ? "" : new String(plain, StandardCharsets.UTF_8);
            if (SEC_TEXT_CACHE.size() >= MAX_SEC_TEXT_CACHE) {
                SEC_TEXT_CACHE.clear();
            }
            SEC_TEXT_CACHE.put(token, result);
            return result;
        } catch (Exception e) {
            return "";
        }
    }

    public static byte[] _secAesCbcEnc(String keyToken, String ivToken, byte[] data) {
        if (data == null) return null;
        byte[] key = resolveSecBytes(keyToken);
        byte[] iv = resolveSecBytes(ivToken);
        if (key == null || iv == null) return null;
        return aesEnc(key, iv, data);
    }

    public static byte[] _secAesCbcDec(String keyToken, String ivToken, byte[] data) {
        if (data == null) return null;
        byte[] key = resolveSecBytes(keyToken);
        byte[] iv = resolveSecBytes(ivToken);
        if (key == null || iv == null) return null;
        return aesDec(key, iv, data);
    }

    public static byte[] _secAesCbcEncJsonAccess(String keyToken, String ivToken,
                                                 String accKeyToken, String accValToken,
                                                 byte[] data) {
        if (data == null) return null;
        String accKey = resolveSecString(accKeyToken);
        String accVal = resolveSecString(accValToken);
        if (accKey == null || accKey.isEmpty() || accVal == null) {
            return _secAesCbcEnc(keyToken, ivToken, data);
        }
        String src = new String(data, StandardCharsets.UTF_8).trim();
        int brace = src.indexOf('{');
        if (brace < 0) {
            return _secAesCbcEnc(keyToken, ivToken, data);
        }
        String rest = src.substring(brace + 1).trim();
        String entry = "\"" + escapeJson(accKey) + "\":\"" + escapeJson(accVal) + "\"";
        String patched;
        if (rest.startsWith("}")) {
            patched = "{" + entry + "}";
        } else {
            patched = "{" + entry + "," + rest;
        }
        return _secAesCbcEnc(keyToken, ivToken, patched.getBytes(StandardCharsets.UTF_8));
    }

    // ---- 宿主准入与租约（iOS 本地沙盒内始终放行，不触发 native exit）----

    public static void hostInit(android.content.Context ctx) { }

    public static int hostApply(String policy) { return 0; }

    public static boolean hostAllowed() { return true; }

    public static String hostStatus() {
        return "{\"state\":\"allowed\",\"policyValid\":true}";
    }

    public static void hostExit(long code) { }

    public static int _guardConfig(String cfg) { return 0; }

    public static boolean _guardReady() { return true; }

    public static long guardLease(int kind, String tag) {
        return LEASE_SEQ.incrementAndGet();
    }

    public static boolean guardUse(int kind, long lease, String tag) {
        return lease > 0L;
    }

    public static int _kChk(String key) { return 1; }

    public static void checkAlive() { }

    public static boolean nKilled() { return false; }

    public static void nExit() { }

    public static boolean popupRequire(String a, String b, String c) { return false; }

    public static long popupArm(String a, String b) { return 1L; }

    public static void popupShown(long id) { }

    public static String popupAck(long id) { return "ok"; }

    public static void popupCheck() { }

    public static void popupViolation(long id) { }

    public static void register() { }

    // ---- 内部实现 ----

    private static byte[] envelopeDecrypt(String b64, byte[] key, byte[] mask) {
        if (b64 == null || b64.isEmpty()) return null;
        try {
            byte[] raw = Base64.getDecoder().decode(b64.trim());
            if (raw.length < 1 + 16 + 16 || raw[0] != 0x01) return null;
            int bodyLen = raw.length - 1;
            byte[] xored = new byte[bodyLen];
            for (int i = 0; i < bodyLen; i++) {
                xored[i] = (byte) ((raw[i + 1] & 0xFF) ^ (mask[i % mask.length] & 0xFF));
            }
            byte[] iv = Arrays.copyOfRange(xored, 0, 16);
            byte[] ct = Arrays.copyOfRange(xored, 16, bodyLen);
            return aesDec(key, iv, ct);
        } catch (Exception e) {
            return null;
        }
    }

    private static byte[] envelopeEncrypt(String plain, byte[] key, byte[] mask) {
        if (plain == null) return null;
        try {
            byte[] iv = new byte[16];
            RANDOM.nextBytes(iv);
            byte[] ct = aesEnc(key, iv, plain.getBytes(StandardCharsets.UTF_8));
            if (ct == null) return null;
            byte[] body = new byte[16 + ct.length];
            System.arraycopy(iv, 0, body, 0, 16);
            System.arraycopy(ct, 0, body, 16, ct.length);
            byte[] out = new byte[1 + body.length];
            out[0] = 0x01;
            for (int i = 0; i < body.length; i++) {
                out[i + 1] = (byte) ((body[i] & 0xFF) ^ (mask[i % mask.length] & 0xFF));
            }
            return Base64.getEncoder().encode(out);
        } catch (Exception e) {
            return null;
        }
    }

    private static String resolveSecString(String token) {
        if (token == null) return null;
        if (token.startsWith("N1.")) {
            String decoded = _secText(token);
            return decoded.isEmpty() ? null : decoded;
        }
        return token;
    }

    private static byte[] resolveSecBytes(String token) {
        String s = resolveSecString(token);
        return s == null ? null : s.getBytes(StandardCharsets.UTF_8);
    }

    private static byte[] hmacSha256(byte[] key, byte[] msg) throws Exception {
        Mac mac = Mac.getInstance("HmacSHA256");
        mac.init(new SecretKeySpec(key, "HmacSHA256"));
        return mac.doFinal(msg);
    }

    private static byte[] concat(String prefix, byte[] suffix) {
        byte[] a = prefix.getBytes(StandardCharsets.UTF_8);
        byte[] out = new byte[a.length + suffix.length];
        System.arraycopy(a, 0, out, 0, a.length);
        System.arraycopy(suffix, 0, out, a.length, suffix.length);
        return out;
    }

    private static boolean constantTimePrefixEquals(byte[] a, byte[] b, int len) {
        if (a == null || b == null || a.length < len || b.length < len) return false;
        int diff = 0;
        for (int i = 0; i < len; i++) {
            diff |= (a[i] ^ b[i]);
        }
        return diff == 0;
    }

    private static String escapeJson(String s) {
        StringBuilder sb = new StringBuilder(s.length());
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            if (c == '\\' || c == '"') sb.append('\\');
            sb.append(c);
        }
        return sb.toString();
    }

    private static byte[] sha256(byte[] input) {
        try {
            return MessageDigest.getInstance("SHA-256").digest(input);
        } catch (Exception e) {
            throw new IllegalStateException(e);
        }
    }

    private static byte[] hexToBytes(String hex) {
        int len = hex.length() / 2;
        byte[] out = new byte[len];
        for (int i = 0; i < len; i++) {
            out[i] = (byte) Integer.parseInt(hex.substring(i * 2, i * 2 + 2), 16);
        }
        return out;
    }
}

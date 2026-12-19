package com.marcomovie.host;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.text.SimpleDateFormat;
import java.util.Base64;
import java.util.Date;
import java.util.Locale;
import java.util.TimeZone;
import javax.crypto.Cipher;
import javax.crypto.spec.IvParameterSpec;
import javax.crypto.spec.SecretKeySpec;

/**
 * 王二小内层 Native 库纯 Java 兼容实现：
 *   1. `com.wexfnw.libso.LoadNiMa`（来自内层 jar `assets/libwex_v8.so`）
 *   2. `com.github.catvod.spider.MyCrypto`（来自运行时下载的 `libdecjni.so`）
 *
 * 所有核心算法（LoadNiMa encode/decode、MyCrypto.Awdm、MyCrypto.extDe、
 * md5/sha1/sha256/aesCbc/aesEcb）均已与原生 ARM64 `.so` 逐字节核对一致。
 */
public final class WexNativeShim {
    private static final byte[] LOADNIMA_IV =
            "Wexfnwshinidieha".getBytes(StandardCharsets.UTF_8);
    private static final byte[] MYCRYPTO_KEY =
            "grgrefrbvdregthtbvvm".getBytes(StandardCharsets.UTF_8);
    private static final TimeZone CN_TZ = TimeZone.getTimeZone("Asia/Shanghai");
    private static final long CN_OFFSET_MS = 8L * 3600L * 1000L;
    private static final long DAY_MS = 24L * 3600L * 1000L;
    private static volatile long cachedCnDay = Long.MIN_VALUE;
    private static volatile byte[] cachedLoadNiMaKey;

    private WexNativeShim() { }

    // ================= LoadNiMa (libwex_v8.so) =================

    public static void loadNiMaInit(String arg) { }

    /** 标题敏感词过滤，返回 false 表示不屏蔽。 */
    public static boolean loadNiMaContains(String title) {
        return false;
    }

    public static String loadNiMaDecode(android.content.Context ctx, String b64) {
        if (b64 == null || b64.isEmpty()) return "";
        try {
            byte[] key = todayLoadNiMaKey();
            byte[] raw = Base64.getDecoder().decode(b64.trim());
            Cipher cipher = Cipher.getInstance("AES/CBC/PKCS5Padding");
            cipher.init(Cipher.DECRYPT_MODE,
                    new SecretKeySpec(key, "AES"), new IvParameterSpec(LOADNIMA_IV));
            return new String(cipher.doFinal(raw), StandardCharsets.UTF_8);
        } catch (Exception e) {
            return b64;
        }
    }

    public static String loadNiMaDecodeData(android.content.Context ctx, String b64) {
        return loadNiMaDecode(ctx, b64);
    }

    public static String loadNiMaEncode(android.content.Context ctx, String plain) {
        if (plain == null) return "";
        try {
            byte[] key = todayLoadNiMaKey();
            Cipher cipher = Cipher.getInstance("AES/CBC/PKCS5Padding");
            cipher.init(Cipher.ENCRYPT_MODE,
                    new SecretKeySpec(key, "AES"), new IvParameterSpec(LOADNIMA_IV));
            return Base64.getEncoder().encodeToString(
                    cipher.doFinal(plain.getBytes(StandardCharsets.UTF_8)));
        } catch (Exception e) {
            return "";
        }
    }

    public static String loadNiMaHelloJNI() {
        return "Hello from WexNativeShim";
    }

    private static byte[] todayLoadNiMaKey() {
        long now = System.currentTimeMillis();
        long cnDay = Math.floorDiv(now + CN_OFFSET_MS, DAY_MS);
        byte[] key = cachedLoadNiMaKey;
        if (key != null && cachedCnDay == cnDay) {
            return key;
        }
        SimpleDateFormat fmt = new SimpleDateFormat("yyyyMMdd", Locale.US);
        fmt.setTimeZone(CN_TZ);
        byte[] fresh = (fmt.format(new Date(now)) + "woshini8").getBytes(StandardCharsets.UTF_8);
        cachedLoadNiMaKey = fresh;
        cachedCnDay = cnDay;
        return fresh;
    }

    // ================= MyCrypto (libdecjni.so) =================

    /**
     * 派生 AES-256-ECB 密钥（fmix32 状态流 + 变长循环右移）并解密 ct。
     * 用于 AnimeAiApiBase 解密 DoH TXT 里的接口域名（如 http://app.nyafun.vip）。
     */
    public static byte[] myCryptoAwdm(String hexKey, byte[] ct) {
        if (hexKey == null || ct == null) return null;
        try {
            byte[] raw = hexToBytes(hexKey.trim());
            if (raw == null || raw.length == 0) return null;
            byte[] derivedKey = deriveAwdmKey(raw);
            return myCryptoAesEcbDecrypt(ct, derivedKey);
        } catch (Exception e) {
            return null;
        }
    }

    static byte[] deriveAwdmKey(byte[] raw) {
        int len = raw.length;
        byte[] out = new byte[len];
        int state = 0x9E3779B9 ^ len;
        int prev = 0xC3;
        for (int i = 0; i < len; i++) {
            int b = raw[i] & 0xFF;
            int k1 = MYCRYPTO_KEY[i % MYCRYPTO_KEY.length] & 0xFF;
            int s = state ^ prev ^ i ^ (k1 << 8);
            s ^= (s >>> 15);
            s *= 0x85EBCA6B;
            s ^= (s >>> 12);
            s *= 0xC2B2AE35;
            s ^= (s >>> 15);
            int k2 = MYCRYPTO_KEY[(i * 7 + 3) % MYCRYPTO_KEY.length] & 0xFF;
            int v = ((b ^ k2) - ((s >>> 11) ^ i)) & 0xFF;
            int rot = ((s >>> 19) ^ i) & 7;
            int r = ((v >>> rot) | (v << (8 - rot))) & 0xFF;
            out[i] = (byte) (r ^ ((prev + s) & 0xFF));
            prev = b;
            state = s;
        }
        return out;
    }

    /**
     * 解密 ydyp_ 链接载荷（跳过 4 字符前缀后 hex 解码，再做 rol3 + 滚动 XOR）。
     */
    public static byte[] myCryptoExtDe(String input) {
        if (input == null || input.length() <= 4) return null;
        byte[] raw = hexToBytes(input.substring(4).trim());
        if (raw == null) return null;
        byte[] out = new byte[raw.length];
        int prev = 0x6D;
        for (int i = 0; i < raw.length; i++) {
            int c = raw[i] & 0xFF;
            int v = (c - 11 * i - 0x29) & 0xFF;
            int rot = ((v << 3) | (v >>> 5)) & 0xFF;
            out[i] = (byte) (rot ^ prev ^ (MYCRYPTO_KEY[i % MYCRYPTO_KEY.length] & 0xFF));
            prev = c;
        }
        return out;
    }

    public static byte[] myCryptoMd5(byte[] data) {
        return digest("MD5", data);
    }

    public static byte[] myCryptoSha1(byte[] data) {
        return digest("SHA-1", data);
    }

    public static byte[] myCryptoSha256(byte[] data) {
        return digest("SHA-256", data);
    }

    /** 注意 MyCrypto 原生参数顺序为 (data, key, iv)。 */
    public static byte[] myCryptoAesCbcEncrypt(byte[] data, byte[] key, byte[] iv) {
        return aesCbc(Cipher.ENCRYPT_MODE, data, key, iv);
    }

    public static byte[] myCryptoAesCbcDecrypt(byte[] data, byte[] key, byte[] iv) {
        return aesCbc(Cipher.DECRYPT_MODE, data, key, iv);
    }

    /** 注意 MyCrypto 原生参数顺序为 (data, key)。 */
    public static byte[] myCryptoAesEcbEncrypt(byte[] data, byte[] key) {
        return aesEcb(Cipher.ENCRYPT_MODE, data, key);
    }

    public static byte[] myCryptoAesEcbDecrypt(byte[] data, byte[] key) {
        return aesEcb(Cipher.DECRYPT_MODE, data, key);
    }

    public static void myCryptoRungo(String a, String b) { }

    // 其余低频专用方法保底返回 null（避免 UnsatisfiedLinkError 中断进程）。
    public static byte[] myCryptoFallback1(byte[] a) { return null; }
    public static byte[] myCryptoFallback2(byte[] a, byte[] b) { return null; }
    public static byte[] myCryptoFallback3(byte[] a, byte[] b, byte[] c) { return null; }
    public static byte[] myCryptoFallbackIntBytes(int a, byte[] b) { return null; }
    public static byte[] myCryptoFallbackStrBytes(String a, byte[] b) { return null; }
    public static byte[] myCryptoFallbackBytesStr(byte[] a, String b) { return null; }
    public static byte[] myCryptoFallbackBytesStrStr(byte[] a, String b, String c) { return null; }

    private static byte[] digest(String alg, byte[] data) {
        if (data == null) return null;
        try {
            return MessageDigest.getInstance(alg).digest(data);
        } catch (Exception e) {
            return null;
        }
    }

    private static byte[] aesCbc(int mode, byte[] data, byte[] key, byte[] iv) {
        if (data == null || key == null || iv == null) return null;
        try {
            Cipher cipher = Cipher.getInstance("AES/CBC/PKCS5Padding");
            cipher.init(mode, new SecretKeySpec(key, "AES"), new IvParameterSpec(iv));
            return cipher.doFinal(data);
        } catch (Exception e) {
            return null;
        }
    }

    private static byte[] aesEcb(int mode, byte[] data, byte[] key) {
        if (data == null || key == null) return null;
        try {
            Cipher cipher = Cipher.getInstance("AES/ECB/PKCS5Padding");
            cipher.init(mode, new SecretKeySpec(key, "AES"));
            return cipher.doFinal(data);
        } catch (Exception e) {
            return null;
        }
    }

    private static byte[] hexToBytes(String hex) {
        if (hex == null || (hex.length() & 1) != 0) return null;
        int len = hex.length() / 2;
        byte[] out = new byte[len];
        for (int i = 0; i < len; i++) {
            int hi = Character.digit(hex.charAt(i * 2), 16);
            int lo = Character.digit(hex.charAt(i * 2 + 1), 16);
            if (hi < 0 || lo < 0) return null;
            out[i] = (byte) ((hi << 4) | lo);
        }
        return out;
    }
}

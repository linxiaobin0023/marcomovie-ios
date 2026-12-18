package com.github.catvod.utils;

import android.text.TextUtils;
import android.util.Base64;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.Locale;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/** CatVod 契约层工具（按常见命中面提供，签名对齐 FongMi Util）。 */
public class Util {

    public static String md5(String src) {
        if (TextUtils.isEmpty(src)) return "";
        return md5(src.getBytes(StandardCharsets.UTF_8));
    }

    public static String md5(byte[] bytes) {
        try {
            MessageDigest digest = MessageDigest.getInstance("MD5");
            return hex(digest.digest(bytes));
        } catch (Exception e) {
            return "";
        }
    }

    public static String sha1(String src) {
        try {
            MessageDigest digest = MessageDigest.getInstance("SHA-1");
            return hex(digest.digest(src.getBytes(StandardCharsets.UTF_8)));
        } catch (Exception e) {
            return "";
        }
    }

    public static String sha256(String src) {
        try {
            MessageDigest digest = MessageDigest.getInstance("SHA-256");
            return hex(digest.digest(src.getBytes(StandardCharsets.UTF_8)));
        } catch (Exception e) {
            return "";
        }
    }

    private static String hex(byte[] bytes) {
        StringBuilder sb = new StringBuilder(bytes.length * 2);
        for (byte b : bytes) sb.append(String.format("%02x", b & 0xff));
        return sb.toString();
    }

    public static String base64Encode(String src) {
        return Base64.encodeToString(
                src.getBytes(StandardCharsets.UTF_8), Base64.NO_WRAP);
    }

    public static String base64Decode(String src) {
        return new String(Base64.decode(src, Base64.DEFAULT),
                StandardCharsets.UTF_8);
    }

    /** 字节数人类可读（1.5 MB 形式）。 */
    public static String getSize(long size) {
        if (size <= 0) return "0 B";
        String[] units = new String[] {"B", "KB", "MB", "GB", "TB"};
        int digitGroups = (int) (Math.log10(size) / Math.log10(1024));
        if (digitGroups >= units.length) digitGroups = units.length - 1;
        return String.format(Locale.US, "%.1f %s",
                size / Math.pow(1024, digitGroups), units[digitGroups]);
    }

    public static String getWebViewUA() {
        return "Mozilla/5.0 (Linux; Android 13; iPhone) AppleWebKit/537.36 "
                + "(KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36";
    }

    public static String substring(String text, String start, String end) {
        if (text == null) return "";
        int s = start == null ? 0 : text.indexOf(start);
        if (s < 0) return "";
        s += start == null ? 0 : start.length();
        int e = end == null ? text.length() : text.indexOf(end, s);
        if (e < 0) e = text.length();
        return text.substring(s, e);
    }

    public static String regex(String text, String pattern) {
        if (text == null || pattern == null) return "";
        Matcher m = Pattern.compile(pattern).matcher(text);
        return m.find() ? (m.groupCount() >= 1 ? m.group(1) : m.group()) : "";
    }

    public static boolean isEmpty(String text) {
        return TextUtils.isEmpty(text);
    }

    public static int parseInt(String text) {
        try {
            return Integer.parseInt(text.trim());
        } catch (Exception e) {
            return 0;
        }
    }
}

package com.github.catvod.utils;

import android.content.SharedPreferences;
import android.os.Environment;

import com.marcomovie.host.FileSharedPreferences;

import java.io.File;

/**
 * CatVod 契约层：键值存储，文件-backed，
 * 与 SharedPreferences 共用同一存储目录（shared_prefs/prefers.json）。
 */
public class Prefers {

    private static SharedPreferences prefs() {
        return FileSharedPreferences.forName(
                new File(Environment.getDataDirectory(), "shared_prefs"), "prefers");
    }

    public static String getString(String key) {
        return getString(key, "");
    }

    public static String getString(String key, String defValue) {
        return prefs().getString(key, defValue);
    }

    public static int getInt(String key) {
        return getInt(key, 0);
    }

    public static int getInt(String key, int defValue) {
        return prefs().getInt(key, defValue);
    }

    public static long getLong(String key) {
        return getLong(key, 0L);
    }

    public static long getLong(String key, long defValue) {
        return prefs().getLong(key, defValue);
    }

    public static boolean getBoolean(String key) {
        return getBoolean(key, false);
    }

    public static boolean getBoolean(String key, boolean defValue) {
        return prefs().getBoolean(key, defValue);
    }

    public static float getFloat(String key) {
        return getFloat(key, 0f);
    }

    public static float getFloat(String key, float defValue) {
        return prefs().getFloat(key, defValue);
    }

    public static void put(String key, Object value) {
        SharedPreferences.Editor editor = prefs().edit();
        if (value == null) {
            editor.remove(key);
        } else if (value instanceof String) {
            editor.putString(key, (String) value);
        } else if (value instanceof Integer) {
            editor.putInt(key, ((Integer) value).intValue());
        } else if (value instanceof Long) {
            editor.putLong(key, ((Long) value).longValue());
        } else if (value instanceof Boolean) {
            editor.putBoolean(key, ((Boolean) value).booleanValue());
        } else if (value instanceof Float) {
            editor.putFloat(key, ((Float) value).floatValue());
        } else if (value instanceof Double) {
            editor.putFloat(key, ((Double) value).floatValue());
        } else {
            editor.putString(key, String.valueOf(value));
        }
        editor.apply();
    }

    public static void remove(String key) {
        prefs().edit().remove(key).apply();
    }

    public static void clear() {
        prefs().edit().clear().apply();
    }
}

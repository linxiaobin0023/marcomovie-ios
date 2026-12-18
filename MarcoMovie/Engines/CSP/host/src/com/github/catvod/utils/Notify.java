package com.github.catvod.utils;

import android.util.Log;

/** CatVod 契约层：toast 降级为日志（P1）。 */
public class Notify {
    public static void show(String text) {
        Log.i("Notify", text);
    }

    public static void show(int resId) {
        Log.i("Notify", "resId=" + resId);
    }
}

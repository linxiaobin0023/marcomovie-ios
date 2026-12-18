package com.github.catvod.crawler;

import android.util.Log;

/** CatVod 契约层：插件日志出口，转 android Log shim。 */
public class SpiderDebug {
    private static final String TAG = "SpiderDebug";

    public static void log(String msg) {
        Log.d(TAG, msg);
    }

    public static void log(Throwable th) {
        Log.e(TAG, Log.getStackTraceString(th));
    }
}

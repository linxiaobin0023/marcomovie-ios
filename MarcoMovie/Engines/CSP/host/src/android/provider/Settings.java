package android.provider;

import android.content.ContentResolver;

/**
 * android shim：ANDROID_ID 给固定派生值（风控指纹一致性；
 * 系统属性 marcomovie.csp.androidId 可覆盖，SpiderHost.configure 注入）。
 */
public final class Settings {
    private Settings() { }

    public static final class Secure {
        public static final String ANDROID_ID = "android_id";

        private Secure() { }

        public static String getString(ContentResolver resolver, String name) {
            if (ANDROID_ID.equals(name)) {
                String id = java.lang.System.getProperty("marcomovie.csp.androidId");
                return id != null ? id : "a1b2c3d4e5f60708";
            }
            return null;
        }

        public static int getInt(ContentResolver resolver, String name, int def) {
            return def;
        }

        public static long getLong(ContentResolver resolver, String name, long def) {
            return def;
        }
    }

    public static final class System {
        private System() { }

        public static String getString(ContentResolver resolver, String name) {
            return null;
        }

        public static int getInt(ContentResolver resolver, String name, int def) {
            return def;
        }
    }

    public static final class Global {
        private Global() { }

        public static String getString(ContentResolver resolver, String name) {
            return null;
        }

        public static int getInt(ContentResolver resolver, String name, int def) {
            return def;
        }
    }
}

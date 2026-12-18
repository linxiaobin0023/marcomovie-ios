package android.os;

/**
 * android shim：给合理固定值（部分 spider 做 UA/风控判断）。
 * SDK_INT=33（Android 13）是 CSP 生态最常见的兼容档位。
 */
public class Build {
    public static final String BOARD = "marcomovie";
    public static final String BOOTLOADER = "unknown";
    public static final String BRAND = "Apple";
    public static final String DEVICE = "iPhone";
    public static final String DISPLAY = "MarcoMovie";
    public static final String FINGERPRINT =
            "Apple/iPhone/iPhone:13/TP1A.220624.014/1:user/release-keys";
    public static final String HARDWARE = "arm64";
    public static final String HOST = "marcomovie";
    public static final String ID = "TP1A.220624.014";
    public static final String MANUFACTURER = "Apple";
    public static final String MODEL = "iPhone";
    public static final String PRODUCT = "iPhone";
    public static final String[] SUPPORTED_ABIS = new String[] {"arm64-v8a"};
    public static final String[] SUPPORTED_32_BIT_ABIS = new String[0];
    public static final String[] SUPPORTED_64_BIT_ABIS = new String[] {"arm64-v8a"};
    public static final String TAGS = "release-keys";
    public static final long TIME = 0L;
    public static final String TYPE = "user";
    public static final String USER = "marcomovie";
    public static final String CPU_ABI = "arm64-v8a";
    public static final String CPU_ABI2 = "";
    public static final String SERIAL = "unknown";

    public static String getSerial() { return SERIAL; }

    public static class VERSION {
        public static final String CODENAME = "REL";
        public static final String INCREMENTAL = "1";
        public static final String RELEASE = "13";
        public static final String RELEASE_OR_CODENAME = "13";
        public static final int SDK_INT = 33;
        public static final String SDK = "33";
        public static final String SECURITY_PATCH = "2023-01-05";
        public static final int PREVIEW_SDK_INT = 0;
        public static final String BASE_OS = "";
    }

    public static class VERSION_CODES {
        public static final int BASE = 1;
        public static final int CUPCAKE = 3;
        public static final int DONUT = 4;
        public static final int ECLAIR = 5;
        public static final int FROYO = 8;
        public static final int GINGERBREAD = 9;
        public static final int HONEYCOMB = 11;
        public static final int ICE_CREAM_SANDWICH = 14;
        public static final int JELLY_BEAN = 16;
        public static final int KITKAT = 19;
        public static final int LOLLIPOP = 21;
        public static final int LOLLIPOP_MR1 = 22;
        public static final int M = 23;
        public static final int N = 24;
        public static final int N_MR1 = 25;
        public static final int O = 26;
        public static final int O_MR1 = 27;
        public static final int P = 28;
        public static final int Q = 29;
        public static final int R = 30;
        public static final int S = 31;
        public static final int S_V2 = 32;
        public static final int TIRAMISU = 33;
        public static final int UPSIDE_DOWN_CAKE = 34;
        public static final int VANILLA_ICE_CREAM = 35;
        public static final int CUR_DEVELOPMENT = 10000;
    }
}

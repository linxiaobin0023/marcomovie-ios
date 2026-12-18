package android.graphics;
/** android shim：颜色常量与解析。 */
public class Color {
    public static final int BLACK = 0xFF000000, WHITE = 0xFFFFFFFF;
    public static final int RED = 0xFFFF0000, GREEN = 0xFF00FF00, BLUE = 0xFF0000FF;
    public static final int TRANSPARENT = 0, GRAY = 0xFF888888, DKGRAY = 0xFF444444;
    public static final int LTGRAY = 0xFFCCCCCC, YELLOW = 0xFFFFFF00, CYAN = 0xFF00FFFF;
    public static final int MAGENTA = 0xFFFF00FF;
    public static int parseColor(String s) {
        if (s == null) return BLACK;
        s = s.trim();
        if (s.startsWith("#")) {
            long v = Long.parseLong(s.substring(1), 16);
            if (s.length() == 7) v |= 0xFF000000L;
            return (int) v;
        }
        return BLACK;
    }
    public static int argb(int a, int r, int g, int b) {
        return (a << 24) | (r << 16) | (g << 8) | b;
    }
    public static int rgb(int r, int g, int b) { return argb(255, r, g, b); }
    public static int alpha(int c) { return c >>> 24; }
    public static int red(int c) { return (c >> 16) & 0xFF; }
    public static int green(int c) { return (c >> 8) & 0xFF; }
    public static int blue(int c) { return c & 0xFF; }
}

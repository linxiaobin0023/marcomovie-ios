package android.util;

/** android shim：合理固定值（iPhone 级别密度）。 */
public class DisplayMetrics {
    public static final int DENSITY_LOW = 120;
    public static final int DENSITY_MEDIUM = 160;
    public static final int DENSITY_HIGH = 240;
    public static final int DENSITY_XHIGH = 320;
    public static final int DENSITY_XXHIGH = 480;
    public static final int DENSITY_XXXHIGH = 640;
    public static final int DENSITY_DEFAULT = 160;

    public int widthPixels = 1170;
    public int heightPixels = 2532;
    public float density = 3.0f;
    public int densityDpi = 480;
    public float scaledDensity = 3.0f;
    public float xdpi = 460f;
    public float ydpi = 460f;

    public DisplayMetrics() { }

    public void setToDefaults() { }
}

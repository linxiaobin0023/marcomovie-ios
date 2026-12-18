package android.util;
/** android shim 桩。 */
public class TypedValue {
    public static final int COMPLEX_UNIT_PX = 0, COMPLEX_UNIT_DIP = 1, COMPLEX_UNIT_SP = 2;
    public static float applyDimension(int unit, float value, DisplayMetrics metrics) {
        if (unit == COMPLEX_UNIT_DIP || unit == COMPLEX_UNIT_SP) {
            return value * (metrics == null ? 3.0f : metrics.density);
        }
        return value;
    }
}

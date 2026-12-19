package android.content.res;
public class ColorStateList {
    private final int defaultColor;
    public ColorStateList(int[][] states, int[] colors) {
        this.defaultColor = (colors != null && colors.length > 0) ? colors[0] : 0;
    }
    public static ColorStateList valueOf(int color) { return new ColorStateList(null, new int[]{color}); }
    public int getDefaultColor() { return defaultColor; }
}

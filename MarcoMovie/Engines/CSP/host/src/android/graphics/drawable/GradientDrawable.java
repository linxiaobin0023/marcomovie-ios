package android.graphics.drawable;
/** android shim 桩。 */
public class GradientDrawable extends Drawable {
    public enum Orientation { TOP_BOTTOM, LEFT_RIGHT, BL_TR, BR_TL, BOTTOM_TOP, RIGHT_LEFT, TL_BR, TR_BL }
    public GradientDrawable() { }
    public GradientDrawable(Orientation o, int[] colors) { }
    public void setColor(int color) { }
    public void setColors(int[] colors) { }
    public void setCornerRadius(float radius) { }
    public void setCornerRadii(float[] radii) { }
    public void setStroke(int width, int color) { }
    public void setShape(int shape) { }
}

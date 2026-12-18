package android.graphics;
/** android shim 桩：画笔属性占位。 */
public class Paint {
    public static final int ANTI_ALIAS_FLAG = 1;
    public enum Style { FILL, STROKE, FILL_AND_STROKE }
    public enum Align { LEFT, CENTER, RIGHT }
    private int color = Color.BLACK;
    private float textSize = 12f;
    public Paint() { }
    public Paint(int flags) { }
    public void setColor(int c) { color = c; }
    public int getColor() { return color; }
    public void setTextSize(float s) { textSize = s; }
    public float getTextSize() { return textSize; }
    public void setAntiAlias(boolean aa) { }
    public void setStyle(Style s) { }
    public void setStrokeWidth(float w) { }
    public void setAlpha(int a) { }
    public float measureText(String text) { return text == null ? 0 : text.length() * textSize * 0.6f; }
}

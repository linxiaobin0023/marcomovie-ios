package android.graphics;
/** android shim 桩：绘制动作无操作。 */
public class Canvas {
    public Canvas() { }
    public Canvas(Bitmap bitmap) { }
    public void drawColor(int color) { }
    public void drawBitmap(Bitmap b, float left, float top, Paint p) { }
    public void drawText(String text, float x, float y, Paint p) { }
    public void drawRect(Rect r, Paint p) { }
    public void drawRect(float l, float t, float r, float b, Paint p) { }
    public void drawRoundRect(RectF rect, float rx, float ry, Paint p) { }
    public void drawRoundRect(float l, float t, float r, float b, float rx, float ry, Paint p) { }
    public void drawCircle(float cx, float cy, float radius, Paint p) { }
    public void drawLine(float sx, float sy, float ex, float ey, Paint p) { }
    public void drawPath(Path path, Paint p) { }
    public void drawBitmap(Bitmap b, Rect src, RectF dst, Paint p) { }
    public void drawBitmap(Bitmap b, Matrix m, Paint p) { }
    public int save() { return 1; }
    public void restore() { }
    public void translate(float dx, float dy) { }
    public void scale(float sx, float sy) { }
    public void rotate(float degrees) { }
    public int getWidth() { return 0; }
    public int getHeight() { return 0; }
    public boolean clipRect(RectF rect) { return true; }
    public boolean clipPath(Path path) { return true; }
}

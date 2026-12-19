package android.graphics;
public class Path {
    public enum Direction { CW, CCW }
    public enum FillType { WINDING, EVEN_ODD, INVERSE_WINDING, INVERSE_EVEN_ODD }
    public Path() { }
    public void moveTo(float x, float y) { }
    public void lineTo(float x, float y) { }
    public void quadTo(float x1, float y1, float x2, float y2) { }
    public void cubicTo(float x1, float y1, float x2, float y2, float x3, float y3) { }
    public void close() { }
    public void reset() { }
    public void addRect(float l, float t, float r, float b, Direction d) { }
    public void addCircle(float x, float y, float radius, Direction d) { }
    public void addRoundRect(RectF rect, float rx, float ry, Direction d) { }
    public void setFillType(FillType ft) { }
    public boolean isEmpty() { return true; }
}

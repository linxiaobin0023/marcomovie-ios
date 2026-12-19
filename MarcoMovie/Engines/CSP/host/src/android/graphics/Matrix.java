package android.graphics;
public class Matrix {
    public Matrix() { }
    public void reset() { }
    public boolean setRotate(float degrees) { return true; }
    public boolean setRotate(float degrees, float px, float py) { return true; }
    public boolean setScale(float sx, float sy) { return true; }
    public boolean setScale(float sx, float sy, float px, float py) { return true; }
    public boolean setTranslate(float dx, float dy) { return true; }
    public boolean postRotate(float degrees) { return true; }
    public boolean postScale(float sx, float sy) { return true; }
    public boolean postTranslate(float dx, float dy) { return true; }
    public boolean preRotate(float degrees) { return true; }
    public boolean preScale(float sx, float sy) { return true; }
    public boolean preTranslate(float dx, float dy) { return true; }
    public void mapPoints(float[] pts) { }
    public void getValues(float[] values) { }
}

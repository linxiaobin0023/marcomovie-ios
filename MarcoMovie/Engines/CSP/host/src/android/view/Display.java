package android.view;
import android.graphics.Point;
import android.util.DisplayMetrics;
/** android shim 桩。 */
public class Display {
    public void getSize(Point outSize) { outSize.set(1170, 2532); }
    public void getMetrics(DisplayMetrics metrics) { }
    public int getWidth() { return 1170; }
    public int getHeight() { return 2532; }
    public int getRotation() { return 0; }
}

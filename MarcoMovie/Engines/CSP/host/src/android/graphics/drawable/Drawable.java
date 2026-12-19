package android.graphics.drawable;
import android.graphics.Canvas;
import android.graphics.Rect;
/** android shim 桩：Drawable 占位（Init/EasyTip 类加载依赖）。 */
public class Drawable {
    public abstract static class ConstantState {
        public abstract Drawable newDrawable();
        public int getChangingConfigurations() { return 0; }
    }
    private Rect bounds = new Rect();
    public void draw(Canvas canvas) { }
    public void setBounds(int l, int t, int r, int b) { bounds.set(l, t, r, b); }
    public void setBounds(Rect bounds) { if (bounds != null) this.bounds = bounds; }
    public Rect getBounds() { return bounds; }
    public int getIntrinsicWidth() { return -1; }
    public int getIntrinsicHeight() { return -1; }
    public void setAlpha(int alpha) { }
    public int getOpacity() { return -3; }
    public void setVisible(boolean visible, boolean restart) { }
    public boolean isVisible() { return true; }
}

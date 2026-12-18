package android.view;
import android.graphics.drawable.Drawable;
/** android shim 桩。 */
public class Window {
    public static final int FEATURE_NO_TITLE = 1;
    public void setBackgroundDrawable(Drawable drawable) { }
    public void setBackgroundDrawableResource(int resId) { }
    public void setLayout(int width, int height) { }
    public void setGravity(int gravity) { }
    public void setFlags(int flags, int mask) { }
    public void addFlags(int flags) { }
    public void clearFlags(int flags) { }
    public View getDecorView() { return null; }
    public WindowManager.LayoutParams getAttributes() { return new WindowManager.LayoutParams(); }
    public void setAttributes(WindowManager.LayoutParams params) { }
}

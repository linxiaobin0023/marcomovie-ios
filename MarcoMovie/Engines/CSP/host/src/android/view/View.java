package android.view;
import android.content.Context;
import android.graphics.drawable.Drawable;
import android.util.AttributeSet;
/** android shim 桩：View 占位，动作降级无操作/post 直接执行。 */
public class View {
    public static final int VISIBLE = 0, INVISIBLE = 4, GONE = 8;
    public interface OnClickListener { void onClick(View v); }
    public interface OnKeyListener {
        boolean onKey(View v, int keyCode, android.view.KeyEvent event);
    }
    public interface OnTouchListener {
        boolean onTouch(View v, android.view.MotionEvent event);
    }
    public interface OnLongClickListener { boolean onLongClick(View v); }
    public interface OnFocusChangeListener {
        void onFocusChange(View v, boolean hasFocus);
    }
    public interface OnAttachStateChangeListener {
        void onViewAttachedToWindow(View v);
        void onViewDetachedFromWindow(View v);
    }
    public static class LayoutParams {
        public static final int MATCH_PARENT = -1, WRAP_CONTENT = -2, FILL_PARENT = -1;
        public int width, height;
        public LayoutParams(int w, int h) { width=w; height=h; }
        public LayoutParams(LayoutParams source) { width=source.width; height=source.height; }
    }
    private final Context context;
    private LayoutParams layoutParams;
    private int visibility = VISIBLE;
    public View(Context context) { this.context = context; }
    public View(Context context, AttributeSet attrs) { this.context = context; }
    public View(Context context, AttributeSet attrs, int defStyleAttr) { this.context = context; }
    public Context getContext() { return context; }
    public void setLayoutParams(LayoutParams params) { layoutParams = params; }
    public LayoutParams getLayoutParams() { return layoutParams; }
    public void setVisibility(int v) { visibility = v; }
    public int getVisibility() { return visibility; }
    public void setOnClickListener(OnClickListener l) { }
    public void setBackground(Drawable background) { }
    public void setBackgroundColor(int color) { }
    public void setBackgroundResource(int resId) { }
    public void setPadding(int l, int t, int r, int b) { }
    public boolean post(Runnable action) { if (action != null) action.run(); return true; }
    public boolean postDelayed(Runnable action, long delayMillis) { return post(action); }
    public void requestLayout() { }
    public void invalidate() { }
    public int getWidth() { return 0; }
    public int getHeight() { return 0; }
    public void setId(int id) { }
    public int getId() { return 0; }
    public <T extends View> T findViewById(int id) { return null; }
}

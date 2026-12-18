package android.view;
import android.content.Context;
import android.util.AttributeSet;
/** android shim 桩。 */
public class ViewGroup extends View {
    public static class LayoutParams extends View.LayoutParams {
        public LayoutParams(int w, int h) { super(w, h); }
        public LayoutParams(View.LayoutParams source) { super(source); }
    }
    public static class MarginLayoutParams extends LayoutParams {
        public int leftMargin, topMargin, rightMargin, bottomMargin;
        public MarginLayoutParams(int w, int h) { super(w, h); }
        public void setMargins(int l, int t, int r, int b) {
            leftMargin=l; topMargin=t; rightMargin=r; bottomMargin=b;
        }
    }
    public ViewGroup(Context context) { super(context); }
    public ViewGroup(Context context, AttributeSet attrs) { super(context, attrs); }
    public void addView(View child) { }
    public void addView(View child, LayoutParams params) { }
    public void addView(View child, int index) { }
    public void removeView(View view) { }
    public void removeAllViews() { }
    public int getChildCount() { return 0; }
    public View getChildAt(int index) { return null; }
}

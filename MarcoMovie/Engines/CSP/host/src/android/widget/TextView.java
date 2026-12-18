package android.widget;
import android.content.Context;
import android.util.AttributeSet;
import android.view.View;
/** android shim 桩。 */
public class TextView extends View {
    private CharSequence text = "";
    public TextView(Context context) { super(context); }
    public TextView(Context context, AttributeSet attrs) { super(context, attrs); }
    public void setText(CharSequence text) { this.text = text; }
    public void setText(int resId) { this.text = ""; }
    public CharSequence getText() { return text; }
    public void setTextColor(int color) { }
    public void setTextSize(float size) { }
    public void setGravity(int gravity) { }
    public void setSingleLine(boolean singleLine) { }
}

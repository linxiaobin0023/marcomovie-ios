package android.widget;
import android.content.Context;
import android.view.View;
import android.util.Log;
/** android shim：Toast 降级为日志。 */
public class Toast {
    public static final int LENGTH_SHORT = 0, LENGTH_LONG = 1;
    private final CharSequence text;
    private Toast(CharSequence text) { this.text = text; }
    public static Toast makeText(Context context, CharSequence text, int duration) {
        return new Toast(text);
    }
    public static Toast makeText(Context context, int resId, int duration) {
        return new Toast("");
    }
    public void show() { Log.i("Toast", String.valueOf(text)); }
    public void cancel() { }
    public void setView(View view) { }
    public void setGravity(int gravity, int xOffset, int yOffset) { }
    public void setDuration(int duration) { }
}

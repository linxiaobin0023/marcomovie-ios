package android.app;
import android.content.Context;
import android.view.View;
import android.view.Window;
/** android shim 桩：Dialog 降级无操作（EasyTip 弹窗等）。 */
public class Dialog {
    private final Context context;
    private final Window window = new Window();
    public Dialog(Context context) { this.context = context; }
    public Dialog(Context context, int themeResId) { this.context = context; }
    public Context getContext() { return context; }
    public Window getWindow() { return window; }
    public void show() { }
    public void dismiss() { }
    public void cancel() { }
    public boolean isShowing() { return false; }
    public void setContentView(View view) { }
    public void setContentView(int layoutResID) { }
    public void setCancelable(boolean flag) { }
    public void setCanceledOnTouchOutside(boolean cancel) { }
    public <T extends View> T findViewById(int id) { return null; }
}

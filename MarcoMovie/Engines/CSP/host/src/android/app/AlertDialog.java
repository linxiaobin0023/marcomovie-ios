package android.app;
import android.content.Context;
import android.content.DialogInterface;
import android.view.View;
/** android shim 桩。 */
public class AlertDialog extends Dialog {
    public AlertDialog(Context context) { super(context); }
    public static class Builder {
        private final Context context;
        public Builder(Context context) { this.context = context; }
        public Builder setTitle(CharSequence title) { return this; }
        public Builder setMessage(CharSequence message) { return this; }
        public Builder setView(View view) { return this; }
        public Builder setPositiveButton(CharSequence text, DialogInterface.OnClickListener l) { return this; }
        public Builder setNegativeButton(CharSequence text, DialogInterface.OnClickListener l) { return this; }
        public Builder setCancelable(boolean cancelable) { return this; }
        public AlertDialog create() { return new AlertDialog(context); }
        public AlertDialog show() { return create(); }
    }
}

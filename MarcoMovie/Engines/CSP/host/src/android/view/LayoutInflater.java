package android.view;
import android.content.Context;
/** android shim 桩：inflate 返回占位 View。 */
public class LayoutInflater {
    private final Context context;
    private LayoutInflater(Context context) { this.context = context; }
    public static LayoutInflater from(Context context) { return new LayoutInflater(context); }
    public View inflate(int resource, ViewGroup root) { return new View(context); }
    public View inflate(int resource, ViewGroup root, boolean attachToRoot) { return new View(context); }
    public Context getContext() { return context; }
}

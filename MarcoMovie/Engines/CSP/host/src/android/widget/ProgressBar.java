package android.widget;
import android.content.Context;
import android.util.AttributeSet;
import android.view.View;
public class ProgressBar extends View {
    private int progress, max = 100;
    public ProgressBar(Context c) { super(c); }
    public ProgressBar(Context c, AttributeSet a) { super(c, a); }
    public ProgressBar(Context c, AttributeSet a, int d) { super(c, a, d); }
    public void setIndeterminate(boolean b) { }
    public void setMax(int m) { max = m; }
    public int getMax() { return max; }
    public void setProgress(int p) { progress = p; }
    public int getProgress() { return progress; }
}

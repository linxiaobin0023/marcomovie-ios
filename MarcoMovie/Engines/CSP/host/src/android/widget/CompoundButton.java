package android.widget;
import android.content.Context;
import android.util.AttributeSet;
public class CompoundButton extends Button {
    public interface OnCheckedChangeListener { void onCheckedChanged(CompoundButton b, boolean isChecked); }
    private boolean checked;
    public CompoundButton(Context c) { super(c); }
    public CompoundButton(Context c, AttributeSet a) { super(c, a); }
    public boolean isChecked() { return checked; }
    public void setChecked(boolean c) { checked = c; }
    public void setOnCheckedChangeListener(OnCheckedChangeListener l) { }
}

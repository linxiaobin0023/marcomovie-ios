package android.widget;
import android.content.Context;
import android.util.AttributeSet;
public class RadioGroup extends LinearLayout {
    public interface OnCheckedChangeListener { void onCheckedChanged(RadioGroup g, int checkedId); }
    public RadioGroup(Context c) { super(c); }
    public RadioGroup(Context c, AttributeSet a) { super(c, a); }
    public void setOnCheckedChangeListener(OnCheckedChangeListener l) { }
    public void check(int id) { }
    public int getCheckedRadioButtonId() { return -1; }
}

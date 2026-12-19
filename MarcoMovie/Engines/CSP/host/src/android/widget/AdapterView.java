package android.widget;
import android.content.Context;
import android.util.AttributeSet;
import android.view.View;
import android.view.ViewGroup;
public abstract class AdapterView<T extends Adapter> extends ViewGroup {
    public interface OnItemClickListener { void onItemClick(AdapterView<?> parent, View view, int pos, long id); }
    public interface OnItemSelectedListener {
        void onItemSelected(AdapterView<?> parent, View view, int pos, long id);
        void onNothingSelected(AdapterView<?> parent);
    }
    public AdapterView(Context c) { super(c); }
    public AdapterView(Context c, AttributeSet a) { super(c, a); }
    public void setOnItemClickListener(OnItemClickListener l) { }
    public void setOnItemSelectedListener(OnItemSelectedListener l) { }
    public int getSelectedItemPosition() { return 0; }
    public Object getSelectedItem() { return null; }
}

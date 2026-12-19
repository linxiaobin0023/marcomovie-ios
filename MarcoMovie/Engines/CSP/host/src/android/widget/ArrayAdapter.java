package android.widget;
import android.content.Context;
import android.view.View;
import android.view.ViewGroup;
import java.util.Arrays;
import java.util.List;
public class ArrayAdapter<T> implements ListAdapter, SpinnerAdapter {
    private final List<T> items;
    public ArrayAdapter(Context c, int res, List<T> items) { this.items = items; }
    public ArrayAdapter(Context c, int res, T[] items) { this.items = Arrays.asList(items); }
    @Override public int getCount() { return items == null ? 0 : items.size(); }
    @Override public Object getItem(int position) { return items.get(position); }
    @Override public long getItemId(int position) { return position; }
    @Override public View getView(int position, View convertView, ViewGroup parent) { return convertView; }
    public void setDropDownViewResource(int resource) { }
}

package android.database;
import java.io.Closeable;
public interface Cursor extends Closeable {
    int getCount();
    boolean moveToFirst();
    boolean moveToNext();
    int getColumnIndex(String name);
    String getString(int idx);
    int getInt(int idx);
    long getLong(int idx);
    boolean isNull(int idx);
    @Override void close();
}

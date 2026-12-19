package android.database.sqlite;

public class SQLiteDatabase extends SQLiteClosable {
    public interface CursorFactory { }

    @Override
    protected void onAllReferencesReleased() { }
}

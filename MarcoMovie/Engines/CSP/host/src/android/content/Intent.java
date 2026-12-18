package android.content;

import android.net.Uri;
import android.os.Bundle;

import java.util.ArrayList;
import java.util.HashSet;
import java.util.Set;

/** android shim：字段载体子集；startActivity 在 Context 侧降级为日志。 */
public class Intent {
    public static final String ACTION_MAIN = "android.intent.action.MAIN";
    public static final String ACTION_VIEW = "android.intent.action.VIEW";
    public static final String ACTION_SEND = "android.intent.action.SEND";
    public static final String ACTION_SEARCH = "android.intent.action.SEARCH";
    public static final String CATEGORY_LAUNCHER = "android.intent.category.LAUNCHER";
    public static final String CATEGORY_DEFAULT = "android.intent.category.DEFAULT";
    public static final String EXTRA_TEXT = "android.intent.extra.TEXT";
    public static final String EXTRA_SUBJECT = "android.intent.extra.SUBJECT";
    public static final String EXTRA_TITLE = "android.intent.extra.TITLE";
    public static final int FLAG_ACTIVITY_NEW_TASK = 0x10000000;
    public static final int FLAG_ACTIVITY_CLEAR_TOP = 0x04000000;
    public static final int FLAG_ACTIVITY_SINGLE_TOP = 0x20000000;
    public static final int FLAG_GRANT_READ_URI_PERMISSION = 0x00000001;

    private String action;
    private Uri data;
    private String type;
    private String packageName;
    private String className;
    private int flags;
    private Bundle extras;
    private final Set<String> categories = new HashSet<String>();

    public Intent() { }

    public Intent(String action) { this.action = action; }

    public Intent(String action, Uri uri) {
        this.action = action;
        this.data = uri;
    }

    public Intent(Context packageContext, Class<?> cls) {
        this.className = cls == null ? null : cls.getName();
        this.packageName = packageContext == null ? null : packageContext.getPackageName();
    }

    public Intent(Intent other) {
        if (other != null) {
            action = other.action;
            data = other.data;
            type = other.type;
            packageName = other.packageName;
            className = other.className;
            flags = other.flags;
            extras = other.extras == null ? null : new Bundle(other.extras);
            categories.addAll(other.categories);
        }
    }

    public String getAction() { return action; }
    public Intent setAction(String action) { this.action = action; return this; }
    public Uri getData() { return data; }
    public Intent setData(Uri data) { this.data = data; return this; }
    public String getType() { return type; }
    public Intent setType(String type) { this.type = type; return this; }

    public Intent setDataAndType(Uri data, String type) {
        this.data = data;
        this.type = type;
        return this;
    }

    public String getPackage() { return packageName; }
    public Intent setPackage(String packageName) { this.packageName = packageName; return this; }

    public Intent setClassName(String packageName, String className) {
        this.packageName = packageName;
        this.className = className;
        return this;
    }

    public Intent setClass(Context packageContext, Class<?> cls) {
        this.className = cls == null ? null : cls.getName();
        return this;
    }

    public int getFlags() { return flags; }
    public Intent setFlags(int flags) { this.flags = flags; return this; }
    public Intent addFlags(int flags) { this.flags |= flags; return this; }

    public Intent addCategory(String category) {
        categories.add(category);
        return this;
    }

    public Set<String> getCategories() { return categories; }

    public Bundle getExtras() { return extras; }

    public Intent putExtras(Bundle extras) {
        if (this.extras == null) this.extras = new Bundle();
        this.extras.putAll(extras);
        return this;
    }

    private Bundle ensureExtras() {
        if (extras == null) extras = new Bundle();
        return extras;
    }

    public boolean hasExtra(String name) {
        return extras != null && extras.containsKey(name);
    }

    public Intent putExtra(String name, String value) {
        ensureExtras().putString(name, value);
        return this;
    }

    public Intent putExtra(String name, int value) {
        ensureExtras().putInt(name, value);
        return this;
    }

    public Intent putExtra(String name, long value) {
        ensureExtras().putLong(name, value);
        return this;
    }

    public Intent putExtra(String name, boolean value) {
        ensureExtras().putBoolean(name, value);
        return this;
    }

    public Intent putExtra(String name, double value) {
        ensureExtras().putDouble(name, value);
        return this;
    }

    public Intent putExtra(String name, String[] value) {
        ensureExtras().putStringArray(name, value);
        return this;
    }

    public Intent putStringArrayListExtra(String name, ArrayList<String> value) {
        ensureExtras().putStringArrayList(name, value);
        return this;
    }

    public String getStringExtra(String name) {
        return extras == null ? null : extras.getString(name);
    }

    public int getIntExtra(String name, int defaultValue) {
        return extras == null ? defaultValue : extras.getInt(name, defaultValue);
    }

    public long getLongExtra(String name, long defaultValue) {
        return extras == null ? defaultValue : extras.getLong(name, defaultValue);
    }

    public boolean getBooleanExtra(String name, boolean defaultValue) {
        return extras == null ? defaultValue : extras.getBoolean(name, defaultValue);
    }

    public double getDoubleExtra(String name, double defaultValue) {
        return extras == null ? defaultValue : extras.getDouble(name, defaultValue);
    }

    public String[] getStringArrayExtra(String name) {
        return extras == null ? null : extras.getStringArray(name);
    }

    public ArrayList<String> getStringArrayListExtra(String name) {
        return extras == null ? null : extras.getStringArrayList(name);
    }

    @Override public String toString() {
        return "Intent{action=" + action + " data=" + data
                + " class=" + className + "}";
    }
}

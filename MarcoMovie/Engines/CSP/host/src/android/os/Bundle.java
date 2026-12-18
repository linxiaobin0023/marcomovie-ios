package android.os;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.Map;
import java.util.Set;

/** android shim：HashMap 载体子集。 */
public class Bundle {
    private final HashMap<String, Object> map = new HashMap<String, Object>();

    public Bundle() { }

    public Bundle(Bundle other) {
        if (other != null) map.putAll(other.map);
    }

    public void putString(String key, String value) { map.put(key, value); }
    public void putInt(String key, int value) { map.put(key, Integer.valueOf(value)); }
    public void putLong(String key, long value) { map.put(key, Long.valueOf(value)); }
    public void putBoolean(String key, boolean value) { map.put(key, Boolean.valueOf(value)); }
    public void putDouble(String key, double value) { map.put(key, Double.valueOf(value)); }
    public void putFloat(String key, float value) { map.put(key, Float.valueOf(value)); }
    public void putStringArrayList(String key, ArrayList<String> value) { map.put(key, value); }
    public void putStringArray(String key, String[] value) { map.put(key, value); }
    public void putBundle(String key, Bundle value) { map.put(key, value); }
    public void putSerializable(String key, java.io.Serializable value) { map.put(key, value); }

    public String getString(String key) { return getString(key, null); }

    public String getString(String key, String defaultValue) {
        Object v = map.get(key);
        return v instanceof String ? (String) v : defaultValue;
    }

    public int getInt(String key) { return getInt(key, 0); }

    public int getInt(String key, int defaultValue) {
        Object v = map.get(key);
        return v instanceof Number ? ((Number) v).intValue() : defaultValue;
    }

    public long getLong(String key) { return getLong(key, 0L); }

    public long getLong(String key, long defaultValue) {
        Object v = map.get(key);
        return v instanceof Number ? ((Number) v).longValue() : defaultValue;
    }

    public boolean getBoolean(String key) { return getBoolean(key, false); }

    public boolean getBoolean(String key, boolean defaultValue) {
        Object v = map.get(key);
        return v instanceof Boolean ? ((Boolean) v).booleanValue() : defaultValue;
    }

    public double getDouble(String key) { return getDouble(key, 0.0); }

    public double getDouble(String key, double defaultValue) {
        Object v = map.get(key);
        return v instanceof Number ? ((Number) v).doubleValue() : defaultValue;
    }

    public float getFloat(String key) { return getFloat(key, 0f); }

    public float getFloat(String key, float defaultValue) {
        Object v = map.get(key);
        return v instanceof Number ? ((Number) v).floatValue() : defaultValue;
    }

    @SuppressWarnings("unchecked")
    public ArrayList<String> getStringArrayList(String key) {
        Object v = map.get(key);
        return v instanceof ArrayList ? (ArrayList<String>) v : null;
    }

    public String[] getStringArray(String key) {
        Object v = map.get(key);
        return v instanceof String[] ? (String[]) v : null;
    }

    public Bundle getBundle(String key) {
        Object v = map.get(key);
        return v instanceof Bundle ? (Bundle) v : null;
    }

    public Object get(String key) { return map.get(key); }
    public boolean containsKey(String key) { return map.containsKey(key); }
    public void remove(String key) { map.remove(key); }
    public void clear() { map.clear(); }
    public int size() { return map.size(); }
    public boolean isEmpty() { return map.isEmpty(); }
    public Set<String> keySet() { return map.keySet(); }

    public void putAll(Bundle other) {
        if (other != null) map.putAll(other.map);
    }

    Map<String, Object> rawMap() { return map; }
}

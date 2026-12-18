package com.marcomovie.host;

import android.content.SharedPreferences;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.File;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Iterator;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;

/**
 * SharedPreferences 文件-backed 实现：按 name 分文件（&lt;dir&gt;/&lt;name&gt;.json），
 * 值带类型标签落盘（区分 int/long/float/boolean/string/stringSet）。
 * 同路径单例缓存，Prefers 与 Context.getSharedPreferences 共用存储。
 */
public final class FileSharedPreferences implements SharedPreferences {
    private static final ConcurrentHashMap<String, FileSharedPreferences> CACHE =
            new ConcurrentHashMap<String, FileSharedPreferences>();

    private final File file;
    private final HashMap<String, Object> values = new HashMap<String, Object>();
    private final List<OnSharedPreferenceChangeListener> listeners =
            new ArrayList<OnSharedPreferenceChangeListener>();

    public static FileSharedPreferences forName(File dir, String name) {
        String safe = name == null ? "default" : name.replaceAll("[^A-Za-z0-9._-]", "_");
        File file = new File(dir, safe + ".json");
        String key;
        try {
            key = file.getCanonicalPath();
        } catch (Exception e) {
            key = file.getAbsolutePath();
        }
        FileSharedPreferences existing = CACHE.get(key);
        if (existing != null) return existing;
        FileSharedPreferences created = new FileSharedPreferences(file);
        FileSharedPreferences raced = CACHE.putIfAbsent(key, created);
        return raced != null ? raced : created;
    }

    private FileSharedPreferences(File file) {
        this.file = file;
        load();
    }

    private synchronized void load() {
        values.clear();
        try {
            if (!file.isFile()) return;
            String text = new String(Files.readAllBytes(file.toPath()),
                    StandardCharsets.UTF_8);
            if (text.trim().isEmpty()) return;
            JSONObject root = new JSONObject(text);
            Iterator<String> keys = root.keys();
            while (keys.hasNext()) {
                String key = keys.next();
                JSONObject entry = root.optJSONObject(key);
                if (entry == null) continue;
                String type = entry.optString("t", "s");
                Object raw = entry.opt("v");
                if ("i".equals(type)) values.put(key, Integer.valueOf(entry.optInt("v")));
                else if ("l".equals(type)) values.put(key, Long.valueOf(entry.optLong("v")));
                else if ("f".equals(type)) values.put(key, Float.valueOf((float) entry.optDouble("v")));
                else if ("b".equals(type)) values.put(key, Boolean.valueOf(entry.optBoolean("v")));
                else if ("ss".equals(type)) {
                    Set<String> set = new HashSet<String>();
                    JSONArray array = entry.optJSONArray("v");
                    if (array != null) {
                        for (int i = 0; i < array.length(); i++) set.add(array.optString(i));
                    }
                    values.put(key, set);
                } else if (raw != null) {
                    values.put(key, String.valueOf(raw));
                }
            }
        } catch (Exception e) {
            System.err.println("W/FileSharedPreferences: load failed " + file + ": " + e);
        }
    }

    private synchronized boolean persistLocked() {
        try {
            JSONObject root = new JSONObject();
            for (Map.Entry<String, Object> e : values.entrySet()) {
                JSONObject entry = new JSONObject();
                Object v = e.getValue();
                if (v instanceof Integer) { entry.put("t", "i"); entry.put("v", ((Integer) v).intValue()); }
                else if (v instanceof Long) { entry.put("t", "l"); entry.put("v", ((Long) v).longValue()); }
                else if (v instanceof Float) { entry.put("t", "f"); entry.put("v", ((Float) v).doubleValue()); }
                else if (v instanceof Boolean) { entry.put("t", "b"); entry.put("v", ((Boolean) v).booleanValue()); }
                else if (v instanceof Set) {
                    entry.put("t", "ss");
                    JSONArray array = new JSONArray();
                    for (Object item : (Set<?>) v) array.put(String.valueOf(item));
                    entry.put("v", array);
                } else {
                    entry.put("t", "s");
                    entry.put("v", String.valueOf(v));
                }
                root.put(e.getKey(), entry);
            }
            File parent = file.getParentFile();
            if (parent != null && !parent.exists()) parent.mkdirs();
            File tmp = new File(parent, file.getName() + ".tmp");
            Files.write(tmp.toPath(), root.toString().getBytes(StandardCharsets.UTF_8));
            try {
                Files.move(tmp.toPath(), file.toPath(),
                        java.nio.file.StandardCopyOption.REPLACE_EXISTING,
                        java.nio.file.StandardCopyOption.ATOMIC_MOVE);
            } catch (Exception atomicFailed) {
                Files.move(tmp.toPath(), file.toPath(),
                        java.nio.file.StandardCopyOption.REPLACE_EXISTING);
            }
            return true;
        } catch (Exception e) {
            System.err.println("W/FileSharedPreferences: persist failed " + file + ": " + e);
            return false;
        }
    }

    @Override public synchronized Map<String, ?> getAll() {
        return new HashMap<String, Object>(values);
    }

    @Override public synchronized String getString(String key, String defValue) {
        Object v = values.get(key);
        return v instanceof String ? (String) v : defValue;
    }

    @Override @SuppressWarnings("unchecked")
    public synchronized Set<String> getStringSet(String key, Set<String> defValues) {
        Object v = values.get(key);
        return v instanceof Set ? new HashSet<String>((Set<String>) v) : defValues;
    }

    @Override public synchronized int getInt(String key, int defValue) {
        Object v = values.get(key);
        return v instanceof Number ? ((Number) v).intValue() : defValue;
    }

    @Override public synchronized long getLong(String key, long defValue) {
        Object v = values.get(key);
        return v instanceof Number ? ((Number) v).longValue() : defValue;
    }

    @Override public synchronized float getFloat(String key, float defValue) {
        Object v = values.get(key);
        return v instanceof Number ? ((Number) v).floatValue() : defValue;
    }

    @Override public synchronized boolean getBoolean(String key, boolean defValue) {
        Object v = values.get(key);
        return v instanceof Boolean ? ((Boolean) v).booleanValue() : defValue;
    }

    @Override public synchronized boolean contains(String key) {
        return values.containsKey(key);
    }

    @Override public Editor edit() {
        return new EditorImpl();
    }

    @Override public synchronized void registerOnSharedPreferenceChangeListener(
            OnSharedPreferenceChangeListener listener) {
        if (listener != null) listeners.add(listener);
    }

    @Override public synchronized void unregisterOnSharedPreferenceChangeListener(
            OnSharedPreferenceChangeListener listener) {
        listeners.remove(listener);
    }

    private void notifyChanged(String key) {
        List<OnSharedPreferenceChangeListener> copy;
        synchronized (this) {
            copy = new ArrayList<OnSharedPreferenceChangeListener>(listeners);
        }
        for (OnSharedPreferenceChangeListener l : copy) {
            try {
                l.onSharedPreferenceChanged(this, key);
            } catch (Throwable ignored) { }
        }
    }

    private final class EditorImpl implements Editor {
        private final HashMap<String, Object> pending = new HashMap<String, Object>();
        private final Set<String> removals = new HashSet<String>();
        private boolean clearAll;

        @Override public Editor putString(String key, String value) {
            if (value == null) return remove(key);
            pending.put(key, value);
            removals.remove(key);
            return this;
        }

        @Override public Editor putStringSet(String key, Set<String> values) {
            if (values == null) return remove(key);
            pending.put(key, new HashSet<String>(values));
            removals.remove(key);
            return this;
        }

        @Override public Editor putInt(String key, int value) {
            pending.put(key, Integer.valueOf(value));
            removals.remove(key);
            return this;
        }

        @Override public Editor putLong(String key, long value) {
            pending.put(key, Long.valueOf(value));
            removals.remove(key);
            return this;
        }

        @Override public Editor putFloat(String key, float value) {
            pending.put(key, Float.valueOf(value));
            removals.remove(key);
            return this;
        }

        @Override public Editor putBoolean(String key, boolean value) {
            pending.put(key, Boolean.valueOf(value));
            removals.remove(key);
            return this;
        }

        @Override public Editor remove(String key) {
            pending.remove(key);
            removals.add(key);
            return this;
        }

        @Override public Editor clear() {
            clearAll = true;
            pending.clear();
            removals.clear();
            return this;
        }

        @Override public boolean commit() {
            List<String> changed = new ArrayList<String>();
            boolean ok;
            synchronized (FileSharedPreferences.this) {
                if (clearAll) values.clear();
                for (String key : removals) {
                    values.remove(key);
                    changed.add(key);
                }
                for (Map.Entry<String, Object> e : pending.entrySet()) {
                    values.put(e.getKey(), e.getValue());
                    changed.add(e.getKey());
                }
                ok = persistLocked();
            }
            for (String key : changed) notifyChanged(key);
            return ok;
        }

        @Override public void apply() {
            commit();
        }
    }
}

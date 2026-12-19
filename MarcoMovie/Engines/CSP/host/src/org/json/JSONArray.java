package org.json;

import java.io.Writer;
import java.lang.reflect.Array;
import java.util.ArrayList;
import java.util.Collection;
import java.util.List;

/** org.json 兼容实现（MarcoMovie CSP host 自写，语义对齐 AOSP）。 */
public class JSONArray {
    final List<Object> values;

    public JSONArray() {
        values = new ArrayList<Object>();
    }

    public JSONArray(Collection<?> copyFrom) {
        values = new ArrayList<Object>();
        if (copyFrom != null) {
            for (Object o : copyFrom) values.add(JSONObject.wrap(o));
        }
    }

    public JSONArray(Object array) throws JSONException {
        values = new ArrayList<Object>();
        if (array != null && array.getClass().isArray()) {
            int len = Array.getLength(array);
            for (int i = 0; i < len; i++) values.add(JSONObject.wrap(Array.get(array, i)));
        } else {
            throw new JSONException("Not a primitive array: " + array);
        }
    }

    public JSONArray(JSONTokener tokener) throws JSONException {
        values = new ArrayList<Object>();
        int c = tokener.nextCleanInternal();
        if (c == ']') return;
        if (c != '[') throw tokener.syntaxError("A JSONArray text must start with '['");
        while (true) {
            c = tokener.nextCleanInternal();
            if (c == ']') return;
            if (c == -1) throw tokener.syntaxError("A JSONArray text must end with ']'");
            tokener.back();
            values.add(tokener.nextValue());
            switch (tokener.nextCleanInternal()) {
                case ';':
                case ',':
                    if (tokener.nextCleanInternal() == ']') return;
                    tokener.back();
                    break;
                case ']':
                    return;
                default:
                    throw tokener.syntaxError("Expected ',' or ']'");
            }
        }
    }

    public JSONArray(String json) throws JSONException {
        this(new JSONTokener(json));
    }

    public int length() { return values.size(); }

    public boolean isNull(int index) {
        Object v = opt(index);
        return v == null || v == JSONObject.NULL;
    }

    public Object opt(int index) {
        return index < 0 || index >= values.size() ? null : values.get(index);
    }

    public Object get(int index) throws JSONException {
        Object v = opt(index);
        if (v == null) throw new JSONException("JSONArray[" + index + "] not found");
        return v;
    }

    public Object remove(int index) {
        return index < 0 || index >= values.size() ? null : values.remove(index);
    }

    public boolean getBoolean(int index) throws JSONException {
        Object v = get(index);
        Boolean b = JSONObject.toBoolean(v);
        if (b == null) throw JSONObject.typeError(String.valueOf(index), v, "boolean");
        return b.booleanValue();
    }

    public double getDouble(int index) throws JSONException {
        Object v = get(index);
        Double d = JSONObject.toDouble(v);
        if (d == null) throw JSONObject.typeError(String.valueOf(index), v, "double");
        return d.doubleValue();
    }

    public int getInt(int index) throws JSONException {
        Object v = get(index);
        Integer i = JSONObject.toInteger(v);
        if (i == null) throw JSONObject.typeError(String.valueOf(index), v, "int");
        return i.intValue();
    }

    public long getLong(int index) throws JSONException {
        Object v = get(index);
        Long l = JSONObject.toLong(v);
        if (l == null) throw JSONObject.typeError(String.valueOf(index), v, "long");
        return l.longValue();
    }

    public String getString(int index) throws JSONException {
        Object v = get(index);
        if (v instanceof String) return (String) v;
        if (v != null && v != JSONObject.NULL) return String.valueOf(v);
        throw JSONObject.typeError(String.valueOf(index), v, "String");
    }

    public JSONArray getJSONArray(int index) throws JSONException {
        Object v = get(index);
        if (v instanceof JSONArray) return (JSONArray) v;
        throw JSONObject.typeError(String.valueOf(index), v, "JSONArray");
    }

    public JSONObject getJSONObject(int index) throws JSONException {
        Object v = get(index);
        if (v instanceof JSONObject) return (JSONObject) v;
        throw JSONObject.typeError(String.valueOf(index), v, "JSONObject");
    }

    public boolean optBoolean(int index) { return optBoolean(index, false); }

    public boolean optBoolean(int index, boolean fallback) {
        Boolean b = JSONObject.toBoolean(opt(index));
        return b == null ? fallback : b.booleanValue();
    }

    public double optDouble(int index) { return optDouble(index, Double.NaN); }

    public double optDouble(int index, double fallback) {
        Double d = JSONObject.toDouble(opt(index));
        return d == null ? fallback : d.doubleValue();
    }

    public int optInt(int index) { return optInt(index, 0); }

    public int optInt(int index, int fallback) {
        Integer i = JSONObject.toInteger(opt(index));
        return i == null ? fallback : i.intValue();
    }

    public long optLong(int index) { return optLong(index, 0L); }

    public long optLong(int index, long fallback) {
        Long l = JSONObject.toLong(opt(index));
        return l == null ? fallback : l.longValue();
    }

    public String optString(int index) { return optString(index, ""); }

    public String optString(int index, String fallback) {
        Object v = opt(index);
        if (v == null || v == JSONObject.NULL) return fallback;
        if (v instanceof Number) {
            try { return JSONObject.numberToString((Number) v); }
            catch (JSONException e) { return String.valueOf(v); }
        }
        return String.valueOf(v);
    }

    public JSONArray optJSONArray(int index) {
        Object v = opt(index);
        return v instanceof JSONArray ? (JSONArray) v : null;
    }

    public JSONObject optJSONObject(int index) {
        Object v = opt(index);
        return v instanceof JSONObject ? (JSONObject) v : null;
    }

    public JSONArray put(boolean value) { return put(Boolean.valueOf(value)); }

    public JSONArray put(double value) throws JSONException {
        if (Double.isNaN(value) || Double.isInfinite(value)) {
            throw new JSONException("Forbidden numeric value: " + value);
        }
        return put(Double.valueOf(value));
    }

    public JSONArray put(int value) { return put(Integer.valueOf(value)); }

    public JSONArray put(long value) { return put(Long.valueOf(value)); }

    public JSONArray put(Object value) {
        // AOSP: put 做 wrap（Collection/Map/数组转 JSONArray/JSONObject）
        Object wrapped = JSONObject.wrap(value);
        values.add(wrapped == null ? value : wrapped);
        return this;
    }

    public JSONArray put(int index, boolean value) throws JSONException {
        return put(index, Boolean.valueOf(value));
    }

    public JSONArray put(int index, double value) throws JSONException {
        if (Double.isNaN(value) || Double.isInfinite(value)) {
            throw new JSONException("Forbidden numeric value: " + value);
        }
        return put(index, Double.valueOf(value));
    }

    public JSONArray put(int index, int value) throws JSONException {
        return put(index, Integer.valueOf(value));
    }

    public JSONArray put(int index, long value) throws JSONException {
        return put(index, Long.valueOf(value));
    }

    public JSONArray put(int index, Object value) throws JSONException {
        if (index < 0) throw new JSONException("Index " + index + " out of range");
        while (values.size() <= index) values.add(JSONObject.NULL);
        Object wrapped = JSONObject.wrap(value);
        values.set(index, wrapped == null ? value : wrapped);
        return this;
    }

    public JSONArray put(Collection<?> value) {
        return put(value == null ? JSONObject.NULL : new JSONArray(value));
    }

    public String join(String separator) throws JSONException {
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < values.size(); i++) {
            if (i > 0) sb.append(separator);
            Object v = values.get(i);
            // AOSP: 嵌套 JSONObject/JSONArray 输出其 JSON 文本，不转义成字符串
            if (v == null || v == JSONObject.NULL) {
                sb.append("\"\"");
            } else if (v instanceof JSONObject || v instanceof JSONArray) {
                sb.append(v.toString());
            } else {
                sb.append(JSONObject.quote(String.valueOf(v)));
            }
        }
        return sb.toString();
    }

    public JSONObject toJSONObject(JSONArray names) throws JSONException {
        if (names == null || names.length() == 0 || values.isEmpty()) return null;
        JSONObject result = new JSONObject();
        for (int i = 0; i < names.length(); i++) {
            result.put(names.getString(i), opt(i));
        }
        return result;
    }

    @Override public String toString() {
        try {
            return toString(0);
        } catch (JSONException e) {
            return null;
        }
    }

    public String toString(int indentSpaces) throws JSONException {
        StringBuilder sb = new StringBuilder();
        writeTo(sb, indentSpaces, 0);
        return sb.toString();
    }

    void writeTo(StringBuilder sb, int indent, int level) throws JSONException {
        if (values.isEmpty()) { sb.append("[]"); return; }
        sb.append('[');
        for (int i = 0; i < values.size(); i++) {
            if (i > 0) sb.append(',');
            if (indent > 0) {
                sb.append('\n');
                for (int j = 0; j < indent * (level + 1); j++) sb.append(' ');
            }
            sb.append(JSONObject.valueToString(values.get(i), indent, level + 1));
        }
        if (indent > 0) {
            sb.append('\n');
            for (int j = 0; j < indent * level; j++) sb.append(' ');
        }
        sb.append(']');
    }

    public Writer write(Writer writer) throws JSONException {
        try {
            writer.write(toString());
            return writer;
        } catch (Exception e) {
            throw new JSONException(e);
        }
    }

    /** 供 host 层转普通 List。 */
    public List<Object> toList() {
        List<Object> list = new ArrayList<Object>(values.size());
        for (Object v : values) list.add(JSONObject.unwrap(v));
        return list;
    }
}

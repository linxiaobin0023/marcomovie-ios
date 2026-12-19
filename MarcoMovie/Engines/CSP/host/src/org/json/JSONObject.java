package org.json;

import java.io.Writer;
import java.lang.reflect.Array;
import java.util.ArrayList;
import java.util.Collection;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * org.json 兼容实现（MarcoMovie CSP host 自写，语义对齐 AOSP）：
 * NULL 哨兵、opt* 宽容语义、数字解析（Long/Double）、插入序保留。
 */
public class JSONObject {
    public static final Object NULL = new Object() {
        @Override public boolean equals(Object o) { return o == this || o == null; }
        @Override public String toString() { return "null"; }
        @Override public int hashCode() { return 0; }
    };

    final LinkedHashMap<String, Object> nameValuePairs;

    public JSONObject() {
        nameValuePairs = new LinkedHashMap<String, Object>();
    }

    public JSONObject(Map<?, ?> copyFrom) {
        nameValuePairs = new LinkedHashMap<String, Object>();
        if (copyFrom != null) {
            for (Map.Entry<?, ?> e : copyFrom.entrySet()) {
                Object v = wrap(e.getValue());
                if (v != null) nameValuePairs.put(String.valueOf(e.getKey()), v);
            }
        }
    }

    public JSONObject(JSONObject copyFrom, String[] names) throws JSONException {
        nameValuePairs = new LinkedHashMap<String, Object>();
        for (String name : names) {
            Object v = copyFrom.opt(name);
            if (v != null) nameValuePairs.put(name, v);
        }
    }

    public JSONObject(JSONTokener tokener) throws JSONException {
        nameValuePairs = new LinkedHashMap<String, Object>();
        int c = tokener.nextCleanInternal();
        if (c != '{') throw tokener.syntaxError("A JSONObject text must begin with '{'");
        while (true) {
            c = tokener.nextCleanInternal();
            switch (c) {
                case -1:
                    throw tokener.syntaxError("A JSONObject text must end with '}'");
                case '}':
                    return;
                default:
                    tokener.back();
                    String name = readKey(tokener);
                    c = tokener.nextCleanInternal();
                    if (c != ':' && c != '=') {
                        throw tokener.syntaxError("Expected ':' after " + name);
                    }
                    if (c == '=') tokener.consumeIf('>'); // => 分隔符
                    Object value = tokener.nextValue();
                    nameValuePairs.put(name, value);
                    switch (tokener.nextCleanInternal()) {
                        case ';':
                        case ',':
                            // 允许尾逗号：下一轮循环处理 '}'
                            if (tokener.nextCleanInternal() == '}') return;
                            tokener.back();
                            break;
                        case '}':
                            return;
                        default:
                            throw tokener.syntaxError("Expected ',' or '}'");
                    }
            }
        }
    }

    private static String readKey(JSONTokener tokener) throws JSONException {
        int c = tokener.nextCleanInternal();
        if (c == '\'' || c == '"') return tokener.nextString((char) c);
        tokener.back();
        return tokener.readLiteral();
    }

    public JSONObject(String json) throws JSONException {
        this(new JSONTokener(json));
    }

    public int length() { return nameValuePairs.size(); }

    public boolean has(String name) { return nameValuePairs.containsKey(name); }

    public boolean isNull(String name) {
        Object v = nameValuePairs.get(name);
        return v == null || v == NULL;
    }

    public Iterator<String> keys() { return nameValuePairs.keySet().iterator(); }

    public JSONArray names() {
        return nameValuePairs.isEmpty() ? null
                : new JSONArray(new ArrayList<String>(nameValuePairs.keySet()));
    }

    public Object opt(String name) { return nameValuePairs.get(name); }

    public Object get(String name) throws JSONException {
        Object v = nameValuePairs.get(name);
        if (v == null) throw new JSONException("No value for " + name);
        return v;
    }

    public Object remove(String name) { return nameValuePairs.remove(name); }

    // ---- get*（严格，类型不符抛 JSONException，含字符串数字宽容转换） ----

    public boolean getBoolean(String name) throws JSONException {
        Object v = get(name);
        Boolean b = toBoolean(v);
        if (b == null) throw typeError(name, v, "boolean");
        return b.booleanValue();
    }

    public double getDouble(String name) throws JSONException {
        Object v = get(name);
        Double d = toDouble(v);
        if (d == null) throw typeError(name, v, "double");
        return d.doubleValue();
    }

    public int getInt(String name) throws JSONException {
        Object v = get(name);
        Integer i = toInteger(v);
        if (i == null) throw typeError(name, v, "int");
        return i.intValue();
    }

    public long getLong(String name) throws JSONException {
        Object v = get(name);
        Long l = toLong(v);
        if (l == null) throw typeError(name, v, "long");
        return l.longValue();
    }

    public String getString(String name) throws JSONException {
        Object v = get(name);
        if (v instanceof String) return (String) v;
        // AOSP org.json 语义：Number / Boolean 等非 null 值转字符串（csp_AppYQK channelId 等）。
        if (v != null && v != NULL) return String.valueOf(v);
        throw typeError(name, v, "String");
    }

    public JSONArray getJSONArray(String name) throws JSONException {
        Object v = get(name);
        if (v instanceof JSONArray) return (JSONArray) v;
        throw typeError(name, v, "JSONArray");
    }

    public JSONObject getJSONObject(String name) throws JSONException {
        Object v = get(name);
        if (v instanceof JSONObject) return (JSONObject) v;
        throw typeError(name, v, "JSONObject");
    }

    // ---- opt*（宽容，缺失/类型不符返回 fallback） ----

    public boolean optBoolean(String name) { return optBoolean(name, false); }

    public boolean optBoolean(String name, boolean fallback) {
        Boolean b = toBoolean(opt(name));
        return b == null ? fallback : b.booleanValue();
    }

    public double optDouble(String name) { return optDouble(name, Double.NaN); }

    public double optDouble(String name, double fallback) {
        Double d = toDouble(opt(name));
        return d == null ? fallback : d.doubleValue();
    }

    public int optInt(String name) { return optInt(name, 0); }

    public int optInt(String name, int fallback) {
        Integer i = toInteger(opt(name));
        return i == null ? fallback : i.intValue();
    }

    public long optLong(String name) { return optLong(name, 0L); }

    public long optLong(String name, long fallback) {
        Long l = toLong(opt(name));
        return l == null ? fallback : l.longValue();
    }

    public String optString(String name) { return optString(name, ""); }

    public String optString(String name, String fallback) {
        Object v = opt(name);
        if (v == null || v == NULL) return fallback;
        if (v instanceof Number) {
            try { return numberToString((Number) v); }
            catch (JSONException e) { return String.valueOf(v); }
        }
        return String.valueOf(v);
    }

    public JSONArray optJSONArray(String name) {
        Object v = opt(name);
        return v instanceof JSONArray ? (JSONArray) v : null;
    }

    public JSONObject optJSONObject(String name) {
        Object v = opt(name);
        return v instanceof JSONObject ? (JSONObject) v : null;
    }

    // ---- put ----

    public JSONObject put(String name, boolean value) throws JSONException {
        return put(name, Boolean.valueOf(value));
    }

    public JSONObject put(String name, double value) throws JSONException {
        if (Double.isNaN(value) || Double.isInfinite(value)) {
            throw new JSONException("Forbidden numeric value: " + value);
        }
        return put(name, Double.valueOf(value));
    }

    public JSONObject put(String name, int value) throws JSONException {
        return put(name, Integer.valueOf(value));
    }

    public JSONObject put(String name, long value) throws JSONException {
        return put(name, Long.valueOf(value));
    }

    public JSONObject put(String name, Object value) throws JSONException {
        if (name == null) throw new JSONException("Names must be non-null");
        if (value == null) {
            nameValuePairs.remove(name);
        } else {
            checkValue(value);
            nameValuePairs.put(name, value);
        }
        return this;
    }

    public JSONObject put(String name, Collection<?> value) throws JSONException {
        return put(name, value == null ? null : new JSONArray(value));
    }

    public JSONObject put(String name, Map<?, ?> value) throws JSONException {
        return put(name, value == null ? null : new JSONObject(value));
    }

    /** AOSP: 值追加为数组（已有数组则 append，否则新建数组）。 */
    public JSONObject append(String name, Object value) throws JSONException {
        checkValue(value);
        Object current = opt(name);
        if (current == null) {
            put(name, new JSONArray().put(value));
        } else if (current instanceof JSONArray) {
            ((JSONArray) current).put(value);
        } else {
            throw new JSONException("JSONObject[" + name
                    + "] is not a JSONArray.");
        }
        return this;
    }

    /** AOSP: 数值自增（缺失按 0 起，Integer/Long/Double 分型）。 */
    public JSONObject increment(String name) throws JSONException {
        Object value = opt(name);
        if (value == null) {
            put(name, 1);
        } else if (value instanceof Integer) {
            put(name, ((Integer) value).intValue() + 1);
        } else if (value instanceof Long) {
            put(name, ((Long) value).longValue() + 1L);
        } else if (value instanceof Double) {
            put(name, ((Double) value).doubleValue() + 1d);
        } else if (value instanceof Float) {
            put(name, Double.valueOf(((Float) value).doubleValue() + 1d));
        } else {
            throw new JSONException("Unable to increment [" + name + "].");
        }
        return this;
    }

    /** AOSP: 键已存在且值非空时抛错。 */
    public JSONObject putOnce(String name, Object value) throws JSONException {
        if (name != null && value != null) {
            if (opt(name) != null) {
                throw new JSONException("Duplicate key \"" + name + "\"");
            }
            put(name, value);
        }
        return this;
    }

    /** AOSP: 按 names 顺序取本对象的值组成 JSONArray。 */
    public JSONArray toJSONArray(JSONArray names) throws JSONException {
        if (names == null || names.length() == 0) return null;
        JSONArray result = new JSONArray();
        for (int i = 0; i < names.length(); i++) {
            result.put(opt(names.getString(i)));
        }
        return result;
    }

    public JSONObject putOpt(String name, Object value) throws JSONException {
        if (name != null && value != null) put(name, value);
        return this;
    }

    public JSONObject accumulate(String name, Object value) throws JSONException {
        Object current = opt(name);
        if (current == null) {
            put(name, value instanceof JSONArray
                    ? new JSONArray().put(value) : value);
        } else if (current instanceof JSONArray) {
            ((JSONArray) current).put(value);
        } else {
            JSONArray array = new JSONArray();
            array.put(current);
            array.put(value);
            put(name, array);
        }
        return this;
    }

    public Object query(String jsonPointer) throws JSONException {
        Object current = this;
        if (jsonPointer == null || jsonPointer.isEmpty()) return current;
        if (!jsonPointer.startsWith("/")) {
            throw new JSONException("Invalid JSON pointer: " + jsonPointer);
        }
        for (String raw : jsonPointer.substring(1).split("/", -1)) {
            String token = raw.replace("~1", "/").replace("~0", "~");
            if (current instanceof JSONObject) {
                current = ((JSONObject) current).opt(token);
            } else if (current instanceof JSONArray) {
                try {
                    current = ((JSONArray) current).opt(Integer.parseInt(token));
                } catch (NumberFormatException e) {
                    throw new JSONException("Invalid index: " + token);
                }
            } else {
                return null;
            }
            if (current == null) return null;
        }
        return current;
    }

    public Object optQuery(String jsonPointer) {
        try { return query(jsonPointer); } catch (JSONException e) { return null; }
    }

    // ---- 序列化 ----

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
        if (nameValuePairs.isEmpty()) { sb.append("{}"); return; }
        sb.append('{');
        boolean first = true;
        for (Map.Entry<String, Object> e : nameValuePairs.entrySet()) {
            if (!first) sb.append(',');
            first = false;
            if (indent > 0) {
                sb.append('\n');
                for (int i = 0; i < indent * (level + 1); i++) sb.append(' ');
            }
            sb.append(quote(e.getKey()));
            sb.append(indent > 0 ? ": " : ":");
            sb.append(valueToString(e.getValue(), indent, level + 1));
        }
        if (indent > 0) {
            sb.append('\n');
            for (int i = 0; i < indent * level; i++) sb.append(' ');
        }
        sb.append('}');
    }

    public Writer write(Writer writer) throws JSONException {
        try {
            writer.write(toString());
            return writer;
        } catch (Exception e) {
            throw new JSONException(e);
        }
    }

    // ---- 静态工具 ----

    public static String quote(String string) {
        if (string == null) return "\"\"";
        StringBuilder sb = new StringBuilder(string.length() + 2);
        sb.append('"');
        for (int i = 0; i < string.length(); i++) {
            char c = string.charAt(i);
            switch (c) {
                case '"': sb.append("\\\""); break;
                case '\\': sb.append("\\\\"); break;
                case '\b': sb.append("\\b"); break;
                case '\f': sb.append("\\f"); break;
                case '\n': sb.append("\\n"); break;
                case '\r': sb.append("\\r"); break;
                case '\t': sb.append("\\t"); break;
                default:
                    if (c < 0x20) {
                        sb.append(String.format("\\u%04x", (int) c));
                    } else {
                        sb.append(c);
                    }
            }
        }
        sb.append('"');
        return sb.toString();
    }

    /** 桌面版 org.json: quote 写 Writer 重载。 */
    public static Writer quote(String string, Writer writer)
            throws JSONException {
        try {
            writer.write(quote(string));
            return writer;
        } catch (Exception e) {
            throw new JSONException(e);
        }
    }

    public static String numberToString(Number number) throws JSONException {
        if (number == null) throw new JSONException("Number must be non-null");
        double d = number.doubleValue();
        if (Double.isNaN(d) || Double.isInfinite(d)) {
            throw new JSONException("Forbidden numeric value: " + d);
        }
        if (number instanceof Double || number instanceof Float) {
            if (d == Math.rint(d) && Math.abs(d) < 1e15) {
                return Long.toString((long) d);
            }
            return number.toString();
        }
        return number.toString();
    }

    public static String valueToString(Object value) throws JSONException {
        return valueToString(value, 0, 0);
    }

    static String valueToString(Object value, int indent, int level) throws JSONException {
        if (value == null || value == NULL) return "null";
        if (value instanceof JSONObject) {
            StringBuilder sb = new StringBuilder();
            ((JSONObject) value).writeTo(sb, indent, level);
            return sb.toString();
        }
        if (value instanceof JSONArray) {
            StringBuilder sb = new StringBuilder();
            ((JSONArray) value).writeTo(sb, indent, level);
            return sb.toString();
        }
        if (value instanceof Number) return numberToString((Number) value);
        if (value instanceof Boolean) return value.toString();
        if (value instanceof JSONString) {
            String s = ((JSONString) value).toJSONString();
            return s == null ? "null" : s;
        }
        return quote(String.valueOf(value));
    }

    public static Object wrap(Object o) {
        if (o == null) return NULL;
        if (o instanceof JSONObject || o instanceof JSONArray || o == NULL
                || o instanceof String || o instanceof Boolean
                || o instanceof Integer || o instanceof Long
                || o instanceof Double || o instanceof Float) {
            return o;
        }
        if (o instanceof Collection) return new JSONArray((Collection<?>) o);
        if (o.getClass().isArray()) {
            JSONArray array = new JSONArray();
            int len = Array.getLength(o);
            for (int i = 0; i < len; i++) array.put(wrap(Array.get(o, i)));
            return array;
        }
        if (o instanceof Map) return new JSONObject((Map<?, ?>) o);
        if (o instanceof Number) return o;
        Package pkg = o.getClass().getPackage();
        String pkgName = pkg == null ? "" : pkg.getName();
        if (pkgName.startsWith("java.") || pkgName.startsWith("javax.")
                || o.getClass().getClassLoader() == null) {
            return String.valueOf(o);
        }
        return null;
    }

    static void checkValue(Object value) throws JSONException {
        if (value instanceof Double) {
            double d = ((Double) value).doubleValue();
            if (Double.isNaN(d) || Double.isInfinite(d)) {
                throw new JSONException("Forbidden numeric value: " + d);
            }
        } else if (value instanceof Float) {
            float f = ((Float) value).floatValue();
            if (Float.isNaN(f) || Float.isInfinite(f)) {
                throw new JSONException("Forbidden numeric value: " + f);
            }
        }
    }

    static Boolean toBoolean(Object v) {
        if (v instanceof Boolean) return (Boolean) v;
        if (v instanceof String) {
            if ("true".equalsIgnoreCase((String) v)) return Boolean.TRUE;
            if ("false".equalsIgnoreCase((String) v)) return Boolean.FALSE;
        }
        return null;
    }

    static Double toDouble(Object v) {
        if (v instanceof Number) return Double.valueOf(((Number) v).doubleValue());
        if (v instanceof String) {
            try { return Double.valueOf((String) v); }
            catch (NumberFormatException e) { return null; }
        }
        return null;
    }

    static Integer toInteger(Object v) {
        if (v instanceof Number) return Integer.valueOf(((Number) v).intValue());
        if (v instanceof String) {
            try { return Integer.valueOf((String) v); }
            catch (NumberFormatException e) {
                Double d = toDouble(v);
                return d == null ? null : Integer.valueOf(d.intValue());
            }
        }
        return null;
    }

    static Long toLong(Object v) {
        if (v instanceof Number) return Long.valueOf(((Number) v).longValue());
        if (v instanceof String) {
            try { return Long.valueOf((String) v); }
            catch (NumberFormatException e) {
                Double d = toDouble(v);
                return d == null ? null : Long.valueOf(d.longValue());
            }
        }
        return null;
    }

    static JSONException typeError(String name, Object v, String type) {
        return new JSONException("Value " + v + " at " + name
                + " of type " + (v == null ? "null" : v.getClass().getName())
                + " cannot be converted to " + type);
    }

    /** 供 host 层把 JSONObject 转普通 Map（args 解包等）。 */
    public Map<String, Object> toMap() {
        Map<String, Object> map = new LinkedHashMap<String, Object>();
        for (Map.Entry<String, Object> e : nameValuePairs.entrySet()) {
            map.put(e.getKey(), unwrap(e.getValue()));
        }
        return map;
    }

    static Object unwrap(Object v) {
        if (v == NULL) return null;
        if (v instanceof JSONObject) return ((JSONObject) v).toMap();
        if (v instanceof JSONArray) return ((JSONArray) v).toList();
        return v;
    }
}

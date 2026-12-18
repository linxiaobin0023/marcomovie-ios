package org.json;

import java.io.StringWriter;
import java.io.Writer;
import java.util.ArrayList;
import java.util.List;

/** org.json 兼容实现（MarcoMovie CSP host 自写，语义对齐 AOSP）。 */
public class JSONStringer {
    private final Writer writer;
    private final List<Object> stack = new ArrayList<Object>();
    private boolean pendingSeparator;
    private String pendingKey;

    public JSONStringer() {
        this.writer = new StringWriter();
    }

    JSONStringer(Writer writer) {
        this.writer = writer;
    }

    private void beforeValue(boolean key) throws JSONException {
        if (stack.isEmpty()) {
            if (pendingSeparator) throw new JSONException("Nesting problem");
            pendingSeparator = true;
            return;
        }
        Object top = stack.get(stack.size() - 1);
        if (top instanceof Boolean) { // object marker: TRUE=expect key
            if (key) {
                if (!((Boolean) top).booleanValue()) throw new JSONException("Nesting problem");
                stack.set(stack.size() - 1, Boolean.FALSE);
                writeRaw(pendingSeparator ? "," : "");
                pendingSeparator = true;
            } else {
                if (((Boolean) top).booleanValue()) throw new JSONException("Nesting problem");
                stack.set(stack.size() - 1, Boolean.TRUE);
                writeRaw(":");
            }
        } else { // array
            if (key) throw new JSONException("Nesting problem");
            writeRaw(pendingSeparator ? "," : "");
            pendingSeparator = true;
        }
    }

    private void writeRaw(String s) throws JSONException {
        try { writer.write(s); } catch (Exception e) { throw new JSONException(e); }
    }

    public JSONStringer object() throws JSONException {
        beforeValue(false);
        stack.add(Boolean.TRUE);
        pendingSeparator = false;
        writeRaw("{");
        return this;
    }

    public JSONStringer endObject() throws JSONException {
        if (stack.isEmpty() || !(stack.get(stack.size() - 1) instanceof Boolean)
                || !((Boolean) stack.get(stack.size() - 1)).booleanValue()) {
            throw new JSONException("Nesting problem");
        }
        stack.remove(stack.size() - 1);
        writeRaw("}");
        pendingSeparator = true;
        return this;
    }

    public JSONStringer array() throws JSONException {
        beforeValue(false);
        stack.add(new Object());
        pendingSeparator = false;
        writeRaw("[");
        return this;
    }

    public JSONStringer endArray() throws JSONException {
        if (stack.isEmpty() || stack.get(stack.size() - 1) instanceof Boolean) {
            throw new JSONException("Nesting problem");
        }
        stack.remove(stack.size() - 1);
        writeRaw("]");
        pendingSeparator = true;
        return this;
    }

    public JSONStringer key(String name) throws JSONException {
        if (name == null) throw new JSONException("Names must be non-null");
        beforeValue(true);
        pendingKey = name;
        writeRaw(JSONObject.quote(name));
        return this;
    }

    public JSONStringer value(boolean value) throws JSONException {
        beforeValue(false);
        writeRaw(value ? "true" : "false");
        return this;
    }

    public JSONStringer value(double value) throws JSONException {
        beforeValue(false);
        writeRaw(JSONObject.numberToString(Double.valueOf(value)));
        return this;
    }

    public JSONStringer value(long value) throws JSONException {
        beforeValue(false);
        writeRaw(Long.toString(value));
        return this;
    }

    public JSONStringer value(Object value) throws JSONException {
        beforeValue(false);
        writeRaw(JSONObject.valueToString(value));
        return this;
    }

    @Override public String toString() {
        return writer.toString();
    }
}

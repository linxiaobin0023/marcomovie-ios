package org.json;

/** org.json 兼容实现（MarcoMovie CSP host 自写，语义对齐 AOSP）。 */
public class JSONException extends Exception {
    public JSONException(String message) { super(message); }
    public JSONException(String message, Throwable cause) { super(message, cause); }
    public JSONException(Throwable cause) { super(cause); }
}

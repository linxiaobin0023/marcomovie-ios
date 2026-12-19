package org.json;

/** org.json 兼容实现（MarcoMovie CSP host 自写，语义对齐 AOSP）。 */
public class JSONException extends Exception {
    public JSONException(String message) { super(message); }
    public JSONException(String message, Throwable cause) { super(message, cause); }
    public JSONException(Throwable cause) { super(cause); }
    /** 桌面版 org.json 变参构造器（内嵌桌面版的插件可能调用）。 */
    public JSONException(String message, Object... args) {
        super(String.format(message, args));
    }
}

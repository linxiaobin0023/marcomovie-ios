package com.github.catvod.net;

import java.util.List;
import java.util.Map;

/** CatVod 契约层：HTTP 结果载体（字段与 getter 双提供，兼容不同 fork）。 */
public class OkResult {
    public int code;
    public String body;
    public Map<String, List<String>> headers;

    public OkResult(int code, String body) {
        this.code = code;
        this.body = body;
    }

    public OkResult(int code, String body, Map<String, List<String>> headers) {
        this.code = code;
        this.body = body;
        this.headers = headers;
    }

    public int getCode() { return code; }
    public String getBody() { return body; }
    public Map<String, List<String>> getHeaders() { return headers; }

    public String getHeader(String name) {
        if (headers == null) return null;
        for (Map.Entry<String, List<String>> e : headers.entrySet()) {
            if (e.getKey() != null && e.getKey().equalsIgnoreCase(name)
                    && e.getValue() != null && !e.getValue().isEmpty()) {
                return e.getValue().get(0);
            }
        }
        return null;
    }
}

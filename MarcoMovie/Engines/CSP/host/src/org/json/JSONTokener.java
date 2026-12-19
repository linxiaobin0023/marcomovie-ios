package org.json;

/**
 * org.json 兼容实现（MarcoMovie CSP host 自写，语义对齐 AOSP）：
 * 宽容解析（单引号、无引号键、注释、尾逗号、= 与 => 分隔符）。
 */
public class JSONTokener {
    private final String in;
    private int pos;

    public JSONTokener(String in) {
        this.in = in == null ? "" : in;
    }

    /** 解析一个完整值（对象/数组/字符串/数字/布尔/null）。 */
    public Object nextValue() throws JSONException {
        int c = nextCleanInternal();
        switch (c) {
            case -1:
                throw syntaxError("End of input");
            case '{':
                back();
                return new JSONObject(this);
            case '[':
                back();
                return new JSONArray(this);
            case '\'':
            case '"':
                return nextString((char) c);
            default:
                back();
                return stringToValue(readLiteral());
        }
    }

    /** 读无引号字面量：true/false/null/数字/裸字符串（到分隔符为止）。 */
    String readLiteral() throws JSONException {
        StringBuilder sb = new StringBuilder();
        while (pos < in.length()) {
            char c = in.charAt(pos);
            if (c == ':' || c == ',' || c == '}' || c == ']' || c == '/'
                    || c == '\\' || Character.isWhitespace(c)) {
                break;
            }
            sb.append(c);
            pos++;
        }
        String literal = sb.toString().trim();
        if (literal.isEmpty()) throw syntaxError("Expected literal");
        return literal;
    }

    Object stringToValue(String literal) {
        if ("null".equalsIgnoreCase(literal)) return JSONObject.NULL;
        if ("true".equalsIgnoreCase(literal)) return Boolean.TRUE;
        if ("false".equalsIgnoreCase(literal)) return Boolean.FALSE;
        // 数字：AOSP 语义 Integer 优先、溢出 Long、再 Double
        // （插件 (Integer) 强转依赖此分型；此前一律 Long 会 ClassCast）
        try {
            if (literal.startsWith("0x") || literal.startsWith("0X")
                    || literal.startsWith("-0x") || literal.startsWith("-0X")) {
                long hex = Long.parseLong(
                        literal.replace("0x", "").replace("0X", ""), 16)
                        * (literal.startsWith("-") ? -1 : 1);
                if (hex >= Integer.MIN_VALUE && hex <= Integer.MAX_VALUE) {
                    return Integer.valueOf((int) hex);
                }
                return Long.valueOf(hex);
            }
            try {
                return Integer.valueOf(literal);
            } catch (NumberFormatException overflow) {
                return Long.valueOf(literal);
            }
        } catch (NumberFormatException ignored) { }
        try {
            Double d = Double.valueOf(literal);
            if (!d.isNaN() && !d.isInfinite()) return d;
        } catch (NumberFormatException ignored) { }
        return literal;
    }

    public String nextString(char quote) throws JSONException {
        StringBuilder sb = new StringBuilder();
        while (pos < in.length()) {
            char c = in.charAt(pos++);
            if (c == quote) return sb.toString();
            if (c == '\\') {
                if (pos >= in.length()) throw syntaxError("Unterminated escape");
                char e = in.charAt(pos++);
                switch (e) {
                    case 'b': sb.append('\b'); break;
                    case 'f': sb.append('\f'); break;
                    case 'n': sb.append('\n'); break;
                    case 'r': sb.append('\r'); break;
                    case 't': sb.append('\t'); break;
                    case 'u':
                        if (pos + 4 > in.length()) throw syntaxError("Bad \\u escape");
                        try {
                            sb.append((char) Integer.parseInt(in.substring(pos, pos + 4), 16));
                        } catch (NumberFormatException ex) {
                            throw syntaxError("Bad \\u escape");
                        }
                        pos += 4;
                        break;
                    default:
                        sb.append(e);
                        break;
                }
            } else {
                sb.append(c);
            }
        }
        throw syntaxError("Unterminated string");
    }

    /** 跳过空白与注释，返回下一个字符（已消费），EOF 返回 0（AOSP 语义）。 */
    public char nextClean() throws JSONException {
        int c = nextCleanInternal();
        return c == -1 ? 0 : (char) c;
    }

    int nextCleanInternal() throws JSONException {
        while (pos < in.length()) {
            char c = in.charAt(pos);
            if (Character.isWhitespace(c)) { pos++; continue; }
            if (c == '/') {
                if (pos + 1 < in.length() && in.charAt(pos + 1) == '/') {
                    while (pos < in.length() && in.charAt(pos) != '\n') pos++;
                    continue;
                }
                if (pos + 1 < in.length() && in.charAt(pos + 1) == '*') {
                    int end = in.indexOf("*/", pos + 2);
                    if (end < 0) throw syntaxError("Unterminated comment");
                    pos = end + 2;
                    continue;
                }
                if (pos + 1 < in.length() && in.charAt(pos + 1) == '#') {
                    while (pos < in.length() && in.charAt(pos) != '\n') pos++;
                    continue;
                }
            }
            if (c == '#') {
                while (pos < in.length() && in.charAt(pos) != '\n') pos++;
                continue;
            }
            pos++;
            return c;
        }
        return -1;
    }

    /** 当前位置（跳过空白后）是 c 则消费并返回 true。 */
    boolean consumeIf(char c) {
        skipWhitespace();
        if (pos < in.length() && in.charAt(pos) == c) { pos++; return true; }
        return false;
    }

    public char next() {
        return pos < in.length() ? in.charAt(pos++) : 0;
    }

    /** AOSP: 读接下来的 n 个字符。 */
    public String next(int length) throws JSONException {
        if (length == 0) return "";
        int start = pos;
        pos += length;
        if (pos > in.length()) {
            throw syntaxError("Substring bounds error");
        }
        return in.substring(start, pos);
    }

    /** AOSP: 读到 excludedChars 中任一字符为止（不消费该字符）。 */
    public String nextTo(String excludedChars) {
        if (excludedChars == null) return null;
        int start = pos;
        while (pos < in.length()
                && excludedChars.indexOf(in.charAt(pos)) < 0) {
            pos++;
        }
        return pos > start ? in.substring(start, pos).trim() : null;
    }

    /** AOSP: 读到 excludedChar 为止（不消费该字符）。 */
    public String nextTo(char excludedChar) {
        int start = pos;
        while (pos < in.length() && in.charAt(pos) != excludedChar) pos++;
        return pos > start ? in.substring(start, pos).trim() : null;
    }

    /** AOSP: 跳过 thru 及其之前全部内容；未找到跳到结尾。 */
    public void skipPast(String thru) {
        int index = in.indexOf(thru, pos);
        pos = index < 0 ? in.length() : index + thru.length();
    }

    /** AOSP: 跳到 to 字符处；找到返回该字符，否则 0。 */
    public char skipTo(char to) {
        int index = in.indexOf(to, pos);
        if (index < 0) {
            pos = in.length();
            return 0;
        }
        pos = index;
        return to;
    }

    public void back() {
        if (pos > 0) pos--;
    }

    public boolean more() {
        skipWhitespace();
        return pos < in.length();
    }

    void skipWhitespace() {
        while (pos < in.length() && Character.isWhitespace(in.charAt(pos))) pos++;
    }

    public JSONException syntaxError(String message) {
        int line = 1, col = 1;
        for (int i = 0; i < pos && i < in.length(); i++) {
            if (in.charAt(i) == '\n') { line++; col = 1; } else col++;
        }
        return new JSONException(message + " at character " + pos
                + " line " + line + " column " + col);
    }

    @Override public String toString() {
        return " at character " + pos;
    }
}

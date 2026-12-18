package android.util;

import java.io.PrintWriter;
import java.io.StringWriter;

/** android shim：转 host 标准错误日志（CSP host）。 */
public final class Log {
    public static final int VERBOSE = 2;
    public static final int DEBUG = 3;
    public static final int INFO = 4;
    public static final int WARN = 5;
    public static final int ERROR = 6;
    public static final int ASSERT = 7;

    private Log() { }

    private static int write(int priority, String tag, String msg) {
        String level;
        switch (priority) {
            case VERBOSE: level = "V"; break;
            case DEBUG: level = "D"; break;
            case INFO: level = "I"; break;
            case WARN: level = "W"; break;
            case ERROR: level = "E"; break;
            default: level = "A"; break;
        }
        System.err.println(level + "/" + tag + ": " + msg);
        return msg == null ? 0 : msg.length();
    }

    public static int v(String tag, String msg) { return write(VERBOSE, tag, msg); }
    public static int v(String tag, String msg, Throwable tr) {
        return write(VERBOSE, tag, msg + "\n" + getStackTraceString(tr));
    }
    public static int d(String tag, String msg) { return write(DEBUG, tag, msg); }
    public static int d(String tag, String msg, Throwable tr) {
        return write(DEBUG, tag, msg + "\n" + getStackTraceString(tr));
    }
    public static int i(String tag, String msg) { return write(INFO, tag, msg); }
    public static int i(String tag, String msg, Throwable tr) {
        return write(INFO, tag, msg + "\n" + getStackTraceString(tr));
    }
    public static int w(String tag, String msg) { return write(WARN, tag, msg); }
    public static int w(String tag, String msg, Throwable tr) {
        return write(WARN, tag, msg + "\n" + getStackTraceString(tr));
    }
    public static int w(String tag, Throwable tr) {
        return write(WARN, tag, getStackTraceString(tr));
    }
    public static int e(String tag, String msg) { return write(ERROR, tag, msg); }
    public static int e(String tag, String msg, Throwable tr) {
        return write(ERROR, tag, msg + "\n" + getStackTraceString(tr));
    }
    public static int wtf(String tag, String msg) { return write(ASSERT, tag, msg); }
    public static int wtf(String tag, String msg, Throwable tr) {
        return write(ASSERT, tag, msg + "\n" + getStackTraceString(tr));
    }
    public static int wtf(String tag, Throwable tr) {
        return write(ASSERT, tag, getStackTraceString(tr));
    }

    public static boolean isLoggable(String tag, int level) { return true; }

    public static String getStackTraceString(Throwable tr) {
        if (tr == null) return "";
        StringWriter sw = new StringWriter();
        tr.printStackTrace(new PrintWriter(sw));
        return sw.toString();
    }

    public static int println(int priority, String tag, String msg) {
        return write(priority, tag, msg);
    }
}

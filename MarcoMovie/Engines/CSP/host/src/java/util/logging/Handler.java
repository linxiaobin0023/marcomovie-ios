package java.util.logging;

import java.io.UnsupportedEncodingException;

public abstract class Handler {
    private Level level = Level.ALL;
    private Filter filter;
    private Formatter formatter;
    private String encoding;
    private ErrorManager errorManager = new ErrorManager();

    protected Handler() { }

    public abstract void publish(LogRecord record);
    public abstract void flush();
    public abstract void close() throws SecurityException;

    public synchronized void setFormatter(Formatter newFormatter)
            throws SecurityException {
        formatter = newFormatter;
    }

    public Formatter getFormatter() { return formatter; }

    public synchronized void setEncoding(String encoding)
            throws SecurityException, UnsupportedEncodingException {
        if (encoding != null) {
            // 校验编码名存在（JDK 行为），shim 内部统一 UTF-8 写出
            new String(new byte[0], encoding);
        }
        this.encoding = encoding;
    }

    public String getEncoding() { return encoding; }

    public synchronized void setFilter(Filter newFilter)
            throws SecurityException {
        filter = newFilter;
    }

    public Filter getFilter() { return filter; }

    public synchronized void setErrorManager(ErrorManager em) {
        if (em == null) throw new NullPointerException("em");
        errorManager = em;
    }

    public ErrorManager getErrorManager() { return errorManager; }

    protected void reportError(String msg, Exception ex, int code) {
        errorManager.error(msg, ex, code);
    }

    public synchronized void setLevel(Level newLevel)
            throws SecurityException {
        if (newLevel == null) throw new NullPointerException("newLevel");
        level = newLevel;
    }

    public Level getLevel() { return level; }

    public boolean isLoggable(LogRecord record) {
        int levelValue = getLevel().intValue();
        if (record.getLevel().intValue() < levelValue
                || levelValue == Level.OFF.intValue()) {
            return false;
        }
        Filter f = getFilter();
        return f == null || f.isLoggable(record);
    }
}

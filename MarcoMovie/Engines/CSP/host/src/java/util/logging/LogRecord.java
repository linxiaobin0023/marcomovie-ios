package java.util.logging;

import java.io.Serializable;
import java.time.Instant;
import java.util.ResourceBundle;
import java.util.concurrent.atomic.AtomicLong;

public class LogRecord implements Serializable {
    private static final long serialVersionUID = 1L;
    private static final AtomicLong SEQUENCE = new AtomicLong(0);

    private Level level;
    private long sequenceNumber;
    private String sourceClassName;
    private String sourceMethodName;
    private String message;
    private long threadID;
    private long millis;
    private Throwable thrown;
    private String loggerName;
    private ResourceBundle resourceBundle;
    private String resourceBundleName;
    private Object[] parameters;

    public LogRecord(Level level, String msg) {
        this.level = level;
        this.message = msg;
        this.sequenceNumber = SEQUENCE.incrementAndGet();
        this.millis = System.currentTimeMillis();
        this.threadID = Thread.currentThread().getId();
    }

    public String getLoggerName() { return loggerName; }
    public void setLoggerName(String name) { loggerName = name; }
    public ResourceBundle getResourceBundle() { return resourceBundle; }
    public void setResourceBundle(ResourceBundle bundle) {
        resourceBundle = bundle;
    }
    public String getResourceBundleName() { return resourceBundleName; }
    public void setResourceBundleName(String name) {
        resourceBundleName = name;
    }
    public Level getLevel() { return level; }
    public void setLevel(Level level) { this.level = level; }
    public long getSequenceNumber() { return sequenceNumber; }
    public void setSequenceNumber(long seq) { sequenceNumber = seq; }
    public String getSourceClassName() { return sourceClassName; }
    public void setSourceClassName(String name) { sourceClassName = name; }
    public String getSourceMethodName() { return sourceMethodName; }
    public void setSourceMethodName(String name) {
        sourceMethodName = name;
    }
    public String getMessage() { return message; }
    public void setMessage(String message) { this.message = message; }
    public Object[] getParameters() { return parameters; }
    public void setParameters(Object[] parameters) {
        this.parameters = parameters;
    }
    public int getThreadID() { return (int) threadID; }
    public void setThreadID(int threadID) { this.threadID = threadID; }
    public long getLongThreadID() { return threadID; }
    public LogRecord setLongThreadID(long threadID) {
        this.threadID = threadID;
        return this;
    }
    public long getMillis() { return millis; }
    public void setMillis(long millis) { this.millis = millis; }
    public Instant getInstant() { return Instant.ofEpochMilli(millis); }
    public void setInstant(Instant instant) {
        millis = instant.toEpochMilli();
    }
    public Throwable getThrown() { return thrown; }
    public void setThrown(Throwable thrown) { this.thrown = thrown; }
}

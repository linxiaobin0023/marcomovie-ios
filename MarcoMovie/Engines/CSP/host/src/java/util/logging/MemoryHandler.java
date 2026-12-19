package java.util.logging;

import java.util.ArrayDeque;
import java.util.Deque;

public class MemoryHandler extends Handler {
    private Handler target;
    private int size;
    private Level pushLevel;
    private final Deque<LogRecord> buffer = new ArrayDeque<LogRecord>();

    public MemoryHandler() {
        this(new ConsoleHandler(), 1000, Level.SEVERE);
    }

    public MemoryHandler(Handler target, int size, Level pushLevel) {
        if (target == null || pushLevel == null) {
            throw new NullPointerException();
        }
        if (size <= 0) throw new IllegalArgumentException("size <= 0");
        this.target = target;
        this.size = size;
        this.pushLevel = pushLevel;
    }

    public synchronized void publish(LogRecord record) {
        if (!isLoggable(record)) return;
        if (buffer.size() >= size) buffer.removeFirst();
        buffer.addLast(record);
        if (record.getLevel().intValue() >= pushLevel.intValue()) {
            push();
        }
    }

    public synchronized void push() {
        LogRecord record;
        while ((record = buffer.pollFirst()) != null) {
            target.publish(record);
        }
    }

    public void flush() { target.flush(); }

    public void close() throws SecurityException {
        target.close();
        setLevel(Level.OFF);
    }

    public synchronized void setPushLevel(Level newLevel)
            throws SecurityException {
        if (newLevel == null) throw new NullPointerException("newLevel");
        pushLevel = newLevel;
    }

    public Level getPushLevel() { return pushLevel; }

    public boolean isLoggable(LogRecord record) {
        return super.isLoggable(record);
    }
}

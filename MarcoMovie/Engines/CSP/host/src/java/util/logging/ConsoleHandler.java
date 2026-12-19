package java.util.logging;

public class ConsoleHandler extends StreamHandler {
    public ConsoleHandler() {
        setLevel(Level.INFO);
        setFormatter(new SimpleFormatter());
        setOutputStream(System.err);
    }

    public void publish(LogRecord record) {
        super.publish(record);
        flush();
    }

    public void close() {
        flush();
    }
}

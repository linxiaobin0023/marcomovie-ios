package java.util.logging;

import java.io.BufferedWriter;
import java.io.OutputStream;
import java.io.OutputStreamWriter;
import java.io.UnsupportedEncodingException;
import java.io.Writer;
import java.nio.charset.StandardCharsets;

public class StreamHandler extends Handler {
    private OutputStream output;
    private Writer writer;
    private boolean closed;

    public StreamHandler() {
        setFormatter(new SimpleFormatter());
    }

    public StreamHandler(OutputStream out, Formatter formatter) {
        setFormatter(formatter);
        setOutputStream(out);
    }

    protected synchronized void setOutputStream(OutputStream out)
            throws SecurityException {
        if (out == null) throw new NullPointerException("out");
        output = out;
        writer = new BufferedWriter(
                new OutputStreamWriter(out, StandardCharsets.UTF_8));
        closed = false;
        Formatter formatter = getFormatter();
        if (formatter != null) {
            try {
                writer.write(formatter.getHead(this));
                writer.flush();
            } catch (Exception e) {
                reportError(null, e, ErrorManager.WRITE_FAILURE);
            }
        }
    }

    public synchronized void setEncoding(String encoding)
            throws SecurityException, UnsupportedEncodingException {
        super.setEncoding(encoding);
        if (output != null) setOutputStream(output);
    }

    public synchronized void publish(LogRecord record) {
        if (!isLoggable(record) || writer == null || closed) return;
        Formatter formatter = getFormatter();
        if (formatter == null) formatter = new SimpleFormatter();
        try {
            writer.write(formatter.format(record));
            // shim 偏离 JDK 的缓冲语义：立即 flush，保证模拟器/真机
            // 日志可见（ConsoleHandler 本就 publish 后 flush）。
            writer.flush();
        } catch (Exception e) {
            reportError(null, e, ErrorManager.WRITE_FAILURE);
        }
    }

    public boolean isLoggable(LogRecord record) {
        return writer != null && super.isLoggable(record);
    }

    public synchronized void flush() {
        if (writer == null || closed) return;
        try {
            writer.flush();
        } catch (Exception e) {
            reportError(null, e, ErrorManager.FLUSH_FAILURE);
        }
    }

    public synchronized void close() throws SecurityException {
        if (writer == null || closed) return;
        closed = true;
        try {
            Formatter formatter = getFormatter();
            if (formatter != null) writer.write(formatter.getTail(this));
            writer.flush();
        } catch (Exception e) {
            reportError(null, e, ErrorManager.CLOSE_FAILURE);
        }
        writer = null;
        output = null;
    }
}

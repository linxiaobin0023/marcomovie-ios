package java.util.logging;

import java.io.PrintWriter;
import java.io.StringWriter;
import java.text.SimpleDateFormat;
import java.util.Date;

public class SimpleFormatter extends Formatter {
    public SimpleFormatter() { }

    public String format(LogRecord record) {
        StringBuilder sb = new StringBuilder();
        sb.append(new SimpleDateFormat("MMM dd, yyyy h:mm:ss a")
                .format(new Date(record.getMillis())));
        String source = record.getSourceClassName();
        if (source != null) {
            sb.append(' ').append(source);
            if (record.getSourceMethodName() != null) {
                sb.append(' ').append(record.getSourceMethodName());
            }
        } else if (record.getLoggerName() != null) {
            sb.append(' ').append(record.getLoggerName());
        }
        sb.append('\n');
        sb.append(record.getLevel() != null
                ? record.getLevel().getName() : "null");
        sb.append(": ").append(formatMessage(record)).append('\n');
        if (record.getThrown() != null) {
            StringWriter sw = new StringWriter();
            record.getThrown().printStackTrace(new PrintWriter(sw));
            sb.append(sw.toString());
        }
        return sb.toString();
    }
}

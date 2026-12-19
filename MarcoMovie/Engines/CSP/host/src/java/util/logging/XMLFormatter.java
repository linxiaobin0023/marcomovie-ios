package java.util.logging;

public class XMLFormatter extends Formatter {
    public XMLFormatter() { }

    public String format(LogRecord record) {
        StringBuilder sb = new StringBuilder();
        sb.append("<record>\n");
        sb.append("  <date>").append(record.getInstant())
          .append("</date>\n");
        sb.append("  <millis>").append(record.getMillis())
          .append("</millis>\n");
        sb.append("  <sequence>").append(record.getSequenceNumber())
          .append("</sequence>\n");
        if (record.getLoggerName() != null) {
            sb.append("  <logger>").append(escape(record.getLoggerName()))
              .append("</logger>\n");
        }
        sb.append("  <level>")
          .append(record.getLevel() != null
                  ? record.getLevel().getName() : "null")
          .append("</level>\n");
        sb.append("  <message>").append(escape(formatMessage(record)))
          .append("</message>\n");
        sb.append("</record>\n");
        return sb.toString();
    }

    public String getHead(Handler h) {
        return "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
                + "<!DOCTYPE log SYSTEM \"logger.dtd\">\n<log>\n";
    }

    public String getTail(Handler h) { return "</log>\n"; }

    private static String escape(String s) {
        if (s == null) return "";
        return s.replace("&", "&amp;").replace("<", "&lt;")
                .replace(">", "&gt;");
    }
}

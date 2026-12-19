package java.util.logging;

import java.text.MessageFormat;
import java.util.MissingResourceException;
import java.util.ResourceBundle;

public abstract class Formatter {
    protected Formatter() { }

    public abstract String format(LogRecord record);

    public String getHead(Handler h) { return ""; }
    public String getTail(Handler h) { return ""; }

    public String formatMessage(LogRecord record) {
        String format = record.getMessage();
        if (format == null) return "";
        ResourceBundle bundle = record.getResourceBundle();
        if (bundle == null && record.getResourceBundleName() != null) {
            try {
                bundle = ResourceBundle.getBundle(
                        record.getResourceBundleName());
            } catch (MissingResourceException e) {
                bundle = null;
            }
        }
        if (bundle != null) {
            try {
                format = bundle.getString(format);
            } catch (MissingResourceException e) {
                // 键缺失时按原样输出（JDK 行为）
            }
        }
        Object[] parameters = record.getParameters();
        if (parameters == null || parameters.length == 0) return format;
        if (format.indexOf("{0") < 0 && format.indexOf("{1") < 0
                && format.indexOf("{2") < 0 && format.indexOf("{3") < 0) {
            return format;
        }
        try {
            return MessageFormat.format(format, parameters);
        } catch (Exception e) {
            return format;
        }
    }
}

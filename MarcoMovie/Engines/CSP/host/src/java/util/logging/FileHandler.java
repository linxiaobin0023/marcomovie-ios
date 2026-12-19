package java.util.logging;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;

/**
 * 精简 FileHandler：支持 %h/%t/%g/%u/%% 模式替换与 append；
 * limit/count 轮转不实现（单文件），插件极少依赖轮转语义。
 */
public class FileHandler extends StreamHandler {

    public FileHandler() throws IOException, SecurityException {
        this("%h/java%u.log", false);
    }

    public FileHandler(String pattern)
            throws IOException, SecurityException {
        this(pattern, false);
    }

    public FileHandler(String pattern, boolean append)
            throws IOException, SecurityException {
        open(pattern, append);
    }

    public FileHandler(String pattern, int limit, int count)
            throws IOException, SecurityException {
        this(pattern, false);
    }

    public FileHandler(String pattern, int limit, int count,
                       boolean append)
            throws IOException, SecurityException {
        this(pattern, append);
    }

    public FileHandler(String pattern, long limit, int count,
                       boolean append) throws IOException {
        this(pattern, append);
    }

    private void open(String pattern, boolean append) throws IOException {
        File file = generate(pattern);
        File parent = file.getParentFile();
        if (parent != null && !parent.exists()) parent.mkdirs();
        setFormatter(new XMLFormatter());
        setOutputStream(new FileOutputStream(file, append));
    }

    private static File generate(String pattern) {
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < pattern.length(); i++) {
            char c = pattern.charAt(i);
            if (c == '%' && i + 1 < pattern.length()) {
                char next = pattern.charAt(++i);
                switch (next) {
                    case 'h':
                        sb.append(System.getProperty("user.home", "."));
                        break;
                    case 't':
                        sb.append(System.getProperty("java.io.tmpdir", "."));
                        break;
                    case 'g':
                        sb.append('0');
                        break;
                    case 'u':
                        sb.append('0');
                        break;
                    case '%':
                        sb.append('%');
                        break;
                    default:
                        sb.append(next);
                        break;
                }
            } else {
                sb.append(c);
            }
        }
        return new File(sb.toString());
    }

    public synchronized void publish(LogRecord record) {
        super.publish(record);
        flush();
    }

    public synchronized void close() throws SecurityException {
        super.close();
    }
}

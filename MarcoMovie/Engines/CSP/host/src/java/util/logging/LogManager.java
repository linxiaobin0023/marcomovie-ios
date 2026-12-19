package java.util.logging;

import java.io.IOException;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Enumeration;
import java.util.List;
import java.util.Properties;
import java.util.concurrent.ConcurrentHashMap;
import java.util.function.BiFunction;
import java.util.function.Function;

/**
 * 精简 LogManager：单例注册表 + 根 logger（INFO + ConsoleHandler）。
 * 配置文件解析只保留 properties 载入与 *.level 生效；handlers
 * 配置行忽略（shim 无配置文件场景，插件靠代码 addHandler）。
 */
public class LogManager {
    public static final String LOGGING_MXBEAN_NAME =
            "java.util.logging:type=Logging";

    private static final LogManager MANAGER = new LogManager();

    private final ConcurrentHashMap<String, Logger> loggers =
            new ConcurrentHashMap<String, Logger>();
    private final Properties properties = new Properties();
    private final List<Runnable> listeners =
            Collections.synchronizedList(new ArrayList<Runnable>());
    private final Logger root;

    protected LogManager() {
        root = new Logger("", null);
        root.setLevel(Level.INFO);
        root.addHandler(new ConsoleHandler());
        loggers.put("", root);
    }

    public static LogManager getLogManager() { return MANAGER; }

    Logger rootLogger() { return root; }

    Logger demandLogger(String name, String resourceBundleName) {
        if (name == null) throw new NullPointerException("name");
        Logger existing = loggers.get(name);
        if (existing != null) return existing;
        Logger created = new Logger(name, resourceBundleName);
        Logger raced = loggers.putIfAbsent(name, created);
        if (raced != null) return raced;
        created.setParentInternal(findParent(name));
        applyLevelProperty(created);
        return created;
    }

    private Logger findParent(String name) {
        String candidate = name;
        while (true) {
            int dot = candidate.lastIndexOf('.');
            if (dot < 0) return root;
            candidate = candidate.substring(0, dot);
            Logger parent = loggers.get(candidate);
            if (parent != null) return parent;
            if (candidate.isEmpty()) return root;
        }
    }

    private void applyLevelProperty(Logger logger) {
        String value = properties.getProperty(logger.getName() + ".level");
        if (value != null) {
            try {
                logger.setLevel(Level.parse(value.trim()));
            } catch (IllegalArgumentException ignored) { }
        }
    }

    public boolean addLogger(Logger logger) {
        if (logger == null || logger.getName() == null) return false;
        Logger raced = loggers.putIfAbsent(logger.getName(), logger);
        if (raced != null) return false;
        if (logger.getParent() == null
                && !logger.getName().isEmpty()) {
            logger.setParentInternal(findParent(logger.getName()));
        }
        return true;
    }

    public Logger getLogger(String name) {
        return loggers.get(name);
    }

    public Enumeration<String> getLoggerNames() {
        return Collections.enumeration(
                new ArrayList<String>(loggers.keySet()));
    }

    public void readConfiguration()
            throws IOException, SecurityException {
        // shim 无默认配置文件；保持当前配置（JDK 缺文件亦回退默认）。
    }

    public void readConfiguration(InputStream ins)
            throws IOException, SecurityException {
        Properties loaded = new Properties();
        loaded.load(ins);
        synchronized (properties) {
            properties.clear();
            properties.putAll(loaded);
        }
        for (Logger logger : loggers.values()) {
            if (logger != root) applyLevelProperty(logger);
        }
        String rootLevel = loaded.getProperty(".level");
        if (rootLevel != null) {
            try {
                root.setLevel(Level.parse(rootLevel.trim()));
            } catch (IllegalArgumentException ignored) { }
        }
        notifyListeners();
    }

    public void updateConfiguration(
            Function<String, BiFunction<String, String, String>> mapper)
            throws IOException {
        notifyListeners();
    }

    public void updateConfiguration(InputStream ins,
            Function<String, BiFunction<String, String, String>> mapper)
            throws IOException {
        readConfiguration(ins);
    }

    public void reset() throws SecurityException {
        for (Logger logger : loggers.values()) {
            logger.setLevel(null);
            for (Handler handler : logger.getHandlers()) {
                logger.removeHandler(handler);
                try {
                    handler.close();
                } catch (Throwable ignored) { }
            }
        }
        root.setLevel(Level.INFO);
    }

    public String getProperty(String name) {
        return properties.getProperty(name);
    }

    public void checkAccess() throws SecurityException { }

    public static synchronized LoggingMXBean getLoggingMXBean() {
        return new LoggingMXBeanImpl();
    }

    public LogManager addConfigurationListener(Runnable listener) {
        if (listener == null) throw new NullPointerException("listener");
        listeners.add(listener);
        return this;
    }

    public void removeConfigurationListener(Runnable listener) {
        listeners.remove(listener);
    }

    private void notifyListeners() {
        synchronized (listeners) {
            for (Runnable listener : listeners) {
                try {
                    listener.run();
                } catch (Throwable ignored) { }
            }
        }
    }

    private static final class LoggingMXBeanImpl
            implements LoggingMXBean {
        public List<String> getLoggerNames() {
            List<String> names = new ArrayList<String>();
            Enumeration<String> e = getLogManager().getLoggerNames();
            while (e.hasMoreElements()) names.add(e.nextElement());
            return names;
        }

        public String getLoggerLevel(String loggerName) {
            Logger logger = getLogManager().getLogger(loggerName);
            if (logger == null || logger.getLevel() == null) return "";
            return logger.getLevel().getName();
        }

        public void setLoggerLevel(String loggerName, String levelName) {
            Logger logger = getLogManager().getLogger(loggerName);
            if (logger == null) {
                throw new IllegalArgumentException(
                        "Logger " + loggerName + " does not exist");
            }
            logger.setLevel(levelName == null || levelName.isEmpty()
                    ? null : Level.parse(levelName));
        }

        public String getParentLoggerName(String loggerName) {
            Logger logger = getLogManager().getLogger(loggerName);
            if (logger == null || logger.getParent() == null) return "";
            String parentName = logger.getParent().getName();
            return parentName == null ? "" : parentName;
        }
    }
}

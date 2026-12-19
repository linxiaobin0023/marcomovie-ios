package java.util.logging;

import java.util.ResourceBundle;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.function.Supplier;

/**
 * 精简 Logger：注册表/父链/handler 传播语义对齐 JDK 常用面。
 * 有效级别沿父链上溯（根默认 INFO）；log 先过级别+Filter，
 * 再 publish 到自身与（useParentHandlers 时）祖先的 handlers。
 */
public class Logger {
    public static final String GLOBAL_LOGGER_NAME = "global";
    public static final Logger global = getLogger(GLOBAL_LOGGER_NAME);

    private final String name;
    private final String resourceBundleName;
    private ResourceBundle resourceBundle;
    private volatile Level level;
    private volatile Filter filter;
    private volatile Logger parent;
    private volatile boolean useParentHandlers = true;
    private final CopyOnWriteArrayList<Handler> handlers =
            new CopyOnWriteArrayList<Handler>();

    public static Logger getGlobal() { return global; }

    protected Logger(String name, String resourceBundleName) {
        this.name = name;
        this.resourceBundleName = resourceBundleName;
    }

    public static Logger getLogger(String name) {
        return LogManager.getLogManager().demandLogger(name, null);
    }

    public static Logger getLogger(String name, String resourceBundleName) {
        return LogManager.getLogManager()
                .demandLogger(name, resourceBundleName);
    }

    public static Logger getAnonymousLogger() {
        Logger logger = new Logger(null, null);
        logger.parent = LogManager.getLogManager().rootLogger();
        return logger;
    }

    public static Logger getAnonymousLogger(String resourceBundleName) {
        Logger logger = new Logger(null, resourceBundleName);
        logger.parent = LogManager.getLogManager().rootLogger();
        return logger;
    }

    public ResourceBundle getResourceBundle() { return resourceBundle; }
    public String getResourceBundleName() { return resourceBundleName; }
    public void setResourceBundle(ResourceBundle bundle) {
        resourceBundle = bundle;
    }

    public void setFilter(Filter newFilter) throws SecurityException {
        filter = newFilter;
    }

    public Filter getFilter() { return filter; }

    public void log(LogRecord record) {
        if (!isLoggable(record.getLevel())) return;
        Filter f = filter;
        if (f != null && !f.isLoggable(record)) return;
        if (record.getLoggerName() == null) record.setLoggerName(name);
        Logger logger = this;
        while (logger != null) {
            for (Handler handler : logger.handlers) {
                try {
                    handler.publish(record);
                } catch (Throwable ignored) {
                    // handler 故障不阻断业务（JDK 经 ErrorManager 报告）
                }
            }
            if (!logger.useParentHandlers) break;
            logger = logger.parent;
        }
    }

    private void doLog(Level level, String msg, Object[] params,
                       Throwable thrown) {
        if (!isLoggable(level)) return;
        LogRecord record = new LogRecord(level, msg);
        record.setLoggerName(name);
        record.setResourceBundle(resourceBundle);
        record.setResourceBundleName(resourceBundleName);
        if (params != null) record.setParameters(params);
        if (thrown != null) record.setThrown(thrown);
        log(record);
    }

    public void log(Level level, String msg) {
        doLog(level, msg, null, null);
    }

    public void log(Level level, Supplier<String> msgSupplier) {
        if (isLoggable(level)) {
            doLog(level, msgSupplier.get(), null, null);
        }
    }

    public void log(Level level, String msg, Object param1) {
        doLog(level, msg, new Object[] {param1}, null);
    }

    public void log(Level level, String msg, Object[] params) {
        doLog(level, msg, params, null);
    }

    public void log(Level level, String msg, Throwable thrown) {
        doLog(level, msg, null, thrown);
    }

    public void log(Level level, Throwable thrown,
                    Supplier<String> msgSupplier) {
        if (isLoggable(level)) {
            doLog(level, msgSupplier.get(), null, thrown);
        }
    }

    public void logp(Level level, String sourceClass, String sourceMethod,
                     String msg) {
        logp(level, sourceClass, sourceMethod, msg, (Object[]) null);
    }

    public void logp(Level level, String sourceClass, String sourceMethod,
                     Supplier<String> msgSupplier) {
        if (isLoggable(level)) {
            logp(level, sourceClass, sourceMethod, msgSupplier.get(),
                    (Object[]) null);
        }
    }

    public void logp(Level level, String sourceClass, String sourceMethod,
                     String msg, Object param1) {
        logp(level, sourceClass, sourceMethod, msg,
                new Object[] {param1});
    }

    public void logp(Level level, String sourceClass, String sourceMethod,
                     String msg, Object[] params) {
        if (!isLoggable(level)) return;
        LogRecord record = new LogRecord(level, msg);
        record.setLoggerName(name);
        record.setSourceClassName(sourceClass);
        record.setSourceMethodName(sourceMethod);
        record.setParameters(params);
        log(record);
    }

    public void logp(Level level, String sourceClass, String sourceMethod,
                     String msg, Throwable thrown) {
        if (!isLoggable(level)) return;
        LogRecord record = new LogRecord(level, msg);
        record.setLoggerName(name);
        record.setSourceClassName(sourceClass);
        record.setSourceMethodName(sourceMethod);
        record.setThrown(thrown);
        log(record);
    }

    public void logp(Level level, String sourceClass, String sourceMethod,
                     Throwable thrown, Supplier<String> msgSupplier) {
        if (isLoggable(level)) {
            logp(level, sourceClass, sourceMethod, msgSupplier.get(),
                    thrown);
        }
    }

    public void logrb(Level level, String sourceClass, String sourceMethod,
                      String bundleName, String msg) {
        logrb(level, sourceClass, sourceMethod, bundleName, msg,
                (Object[]) null);
    }

    public void logrb(Level level, String sourceClass, String sourceMethod,
                      String bundleName, String msg, Object param1) {
        logrb(level, sourceClass, sourceMethod, bundleName, msg,
                new Object[] {param1});
    }

    public void logrb(Level level, String sourceClass, String sourceMethod,
                      String bundleName, String msg, Object[] params) {
        if (!isLoggable(level)) return;
        LogRecord record = new LogRecord(level, msg);
        record.setLoggerName(name);
        record.setSourceClassName(sourceClass);
        record.setSourceMethodName(sourceMethod);
        record.setResourceBundleName(bundleName);
        record.setParameters(params);
        log(record);
    }

    public void logrb(Level level, String sourceClass, String sourceMethod,
                      ResourceBundle bundle, String msg, Object... params) {
        if (!isLoggable(level)) return;
        LogRecord record = new LogRecord(level, msg);
        record.setLoggerName(name);
        record.setSourceClassName(sourceClass);
        record.setSourceMethodName(sourceMethod);
        record.setResourceBundle(bundle);
        record.setParameters(params);
        log(record);
    }

    public void logrb(Level level, ResourceBundle bundle, String msg,
                      Object... params) {
        if (!isLoggable(level)) return;
        LogRecord record = new LogRecord(level, msg);
        record.setLoggerName(name);
        record.setResourceBundle(bundle);
        record.setParameters(params);
        log(record);
    }

    public void logrb(Level level, String sourceClass, String sourceMethod,
                      String bundleName, String msg, Throwable thrown) {
        if (!isLoggable(level)) return;
        LogRecord record = new LogRecord(level, msg);
        record.setLoggerName(name);
        record.setSourceClassName(sourceClass);
        record.setSourceMethodName(sourceMethod);
        record.setResourceBundleName(bundleName);
        record.setThrown(thrown);
        log(record);
    }

    public void logrb(Level level, String sourceClass, String sourceMethod,
                      ResourceBundle bundle, String msg, Throwable thrown) {
        if (!isLoggable(level)) return;
        LogRecord record = new LogRecord(level, msg);
        record.setLoggerName(name);
        record.setSourceClassName(sourceClass);
        record.setSourceMethodName(sourceMethod);
        record.setResourceBundle(bundle);
        record.setThrown(thrown);
        log(record);
    }

    public void logrb(Level level, ResourceBundle bundle, String msg,
                      Throwable thrown) {
        if (!isLoggable(level)) return;
        LogRecord record = new LogRecord(level, msg);
        record.setLoggerName(name);
        record.setResourceBundle(bundle);
        record.setThrown(thrown);
        log(record);
    }

    public void entering(String sourceClass, String sourceMethod) {
        logp(Level.FINER, sourceClass, sourceMethod, "ENTRY");
    }

    public void entering(String sourceClass, String sourceMethod,
                         Object param1) {
        logp(Level.FINER, sourceClass, sourceMethod, "ENTRY {0}", param1);
    }

    public void entering(String sourceClass, String sourceMethod,
                         Object[] params) {
        logp(Level.FINER, sourceClass, sourceMethod, "ENTRY", params);
    }

    public void exiting(String sourceClass, String sourceMethod) {
        logp(Level.FINER, sourceClass, sourceMethod, "RETURN");
    }

    public void exiting(String sourceClass, String sourceMethod,
                        Object result) {
        logp(Level.FINER, sourceClass, sourceMethod, "RETURN {0}", result);
    }

    public void throwing(String sourceClass, String sourceMethod,
                         Throwable thrown) {
        logp(Level.FINER, sourceClass, sourceMethod, "THROW", thrown);
    }

    public void severe(String msg) { log(Level.SEVERE, msg); }
    public void warning(String msg) { log(Level.WARNING, msg); }
    public void info(String msg) { log(Level.INFO, msg); }
    public void config(String msg) { log(Level.CONFIG, msg); }
    public void fine(String msg) { log(Level.FINE, msg); }
    public void finer(String msg) { log(Level.FINER, msg); }
    public void finest(String msg) { log(Level.FINEST, msg); }

    public void severe(Supplier<String> msgSupplier) {
        log(Level.SEVERE, msgSupplier);
    }

    public void warning(Supplier<String> msgSupplier) {
        log(Level.WARNING, msgSupplier);
    }

    public void info(Supplier<String> msgSupplier) {
        log(Level.INFO, msgSupplier);
    }

    public void config(Supplier<String> msgSupplier) {
        log(Level.CONFIG, msgSupplier);
    }

    public void fine(Supplier<String> msgSupplier) {
        log(Level.FINE, msgSupplier);
    }

    public void finer(Supplier<String> msgSupplier) {
        log(Level.FINER, msgSupplier);
    }

    public void finest(Supplier<String> msgSupplier) {
        log(Level.FINEST, msgSupplier);
    }

    public void setLevel(Level newLevel) throws SecurityException {
        level = newLevel;
    }

    public Level getLevel() { return level; }

    public boolean isLoggable(Level level) {
        if (level == null) return false;
        Level effective = null;
        Logger logger = this;
        while (logger != null && effective == null) {
            effective = logger.level;
            logger = logger.parent;
        }
        if (effective == null) effective = Level.INFO;
        return level.intValue() >= effective.intValue()
                && effective != Level.OFF;
    }

    public String getName() { return name; }

    public void addHandler(Handler handler) throws SecurityException {
        if (handler == null) throw new NullPointerException("handler");
        handlers.add(handler);
    }

    public void removeHandler(Handler handler) throws SecurityException {
        if (handler == null) return;
        handlers.remove(handler);
    }

    public Handler[] getHandlers() {
        return handlers.toArray(new Handler[0]);
    }

    public void setUseParentHandlers(boolean useParentHandlers) {
        this.useParentHandlers = useParentHandlers;
    }

    public boolean getUseParentHandlers() { return useParentHandlers; }

    public Logger getParent() { return parent; }

    public void setParent(Logger parent) {
        if (parent == null) throw new NullPointerException("parent");
        this.parent = parent;
    }

    /** LogManager 建链用（包内）。 */
    void setParentInternal(Logger parent) { this.parent = parent; }
}

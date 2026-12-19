package java.util.logging;

import java.io.Serializable;

/**
 * java.util.logging 精简 shim（iOS 镜像只有 java.base，无 java.logging 模块）。
 *
 * 本包源码随 host.jar 分发（app classpath 仅作载体）；java.* 包不能由
 * app classloader 定义（SecurityException: Prohibited package name），
 * 故 JVM 点火后由 JvmBridge.c 经 JNI DefineClass(NULL loader) 以
 * bootstrap loader 定义，OkHttp/插件的引用经父委派命中本 shim。
 * 禁止 -Xbootclasspath/a:logging.jar：HotSpot 打开 bootstrap zip 崩溃
 * （2026-12-19 模拟器实测）。
 * API 面对齐 JDK 公共签名（OkHttp/Okio 实测引用 + 插件常见面）。
 */
public class Level implements Serializable {
    private static final long serialVersionUID = 1L;

    public static final Level OFF = new Level("OFF", Integer.MAX_VALUE);
    public static final Level SEVERE = new Level("SEVERE", 1000);
    public static final Level WARNING = new Level("WARNING", 900);
    public static final Level INFO = new Level("INFO", 800);
    public static final Level CONFIG = new Level("CONFIG", 700);
    public static final Level FINE = new Level("FINE", 500);
    public static final Level FINER = new Level("FINER", 400);
    public static final Level FINEST = new Level("FINEST", 300);
    public static final Level ALL = new Level("ALL", Integer.MIN_VALUE);

    private final String name;
    private final int value;
    private final String resourceBundleName;

    protected Level(String name, int value) {
        this(name, value, null);
    }

    protected Level(String name, int value, String resourceBundleName) {
        if (name == null) throw new NullPointerException("name");
        this.name = name;
        this.value = value;
        this.resourceBundleName = resourceBundleName;
    }

    public String getResourceBundleName() { return resourceBundleName; }
    public String getName() { return name; }
    public String getLocalizedName() { return name; }

    public final String toString() { return name; }
    public final int intValue() { return value; }

    public static synchronized Level parse(String name)
            throws IllegalArgumentException {
        if (name == null) throw new NullPointerException("name");
        Level[] known = {OFF, SEVERE, WARNING, INFO, CONFIG,
                         FINE, FINER, FINEST, ALL};
        for (int i = 0; i < known.length; i++) {
            if (known[i].name.equals(name)) return known[i];
        }
        try {
            int v = Integer.parseInt(name);
            for (int i = 0; i < known.length; i++) {
                if (known[i].value == v) return known[i];
            }
            return new Level(name, v);
        } catch (NumberFormatException e) {
            throw new IllegalArgumentException("Bad level \"" + name + "\"");
        }
    }

    public boolean equals(Object ox) {
        if (!(ox instanceof Level)) return false;
        Level other = (Level) ox;
        return value == other.value && name.equals(other.name);
    }

    public int hashCode() { return value; }
}

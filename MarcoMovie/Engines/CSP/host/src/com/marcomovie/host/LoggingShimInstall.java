package com.marcomovie.host;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.InputStream;
import java.net.URL;
import java.net.URLDecoder;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.Enumeration;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.jar.JarEntry;
import java.util.jar.JarFile;

/**
 * java.util.logging shim 的字节供给（JNI 桥 DefineClass 用）。
 *
 * iOS 镜像只有 java.base；shim 源码在 host/src/java/util/logging，
 * 随 host.jar 分发。java.* 包不能由 app classloader 定义
 * （Prohibited package name），-Xbootclasspath/a 又让 HotSpot
 * 打开 bootstrap zip 崩溃，故 JvmBridge.c 在点火后取本类给出的
 * 类字节，以 JNI DefineClass(NULL loader) 定义到 bootstrap，
 * OkHttp/插件经父委派命中。本类自身禁止引用 java.util.logging。
 */
public final class LoggingShimInstall {

    private LoggingShimInstall() { }

    /** 定义顺序：被依赖者（父类/接口/签名类型）在前。 */
    private static final String[] PRIORITY = {
        "Level", "Filter", "ErrorManager", "LoggingPermission",
        "LogRecord", "Formatter", "SimpleFormatter", "XMLFormatter",
        "Handler", "StreamHandler", "ConsoleHandler", "FileHandler",
        "MemoryHandler", "LoggingMXBean", "Logger", "LogManager",
    };

    /**
     * host.jar 内全部 java/util/logging/*.class 的内部名
     * （java/util/logging/Logger 形态），按依赖序排列；
     * 找不到 jar 条目时回退到已知清单。
     */
    public static String[] classNames() {
        List<String> names = new ArrayList<String>();
        try {
            URL url = LoggingShimInstall.class
                    .getResource("/java/util/logging/Logger.class");
            if (url != null && "jar".equals(url.getProtocol())) {
                String spec = url.toExternalForm();
                int bang = spec.indexOf('!');
                String jarPath = spec.substring("jar:file:".length(), bang);
                jarPath = URLDecoder.decode(jarPath, "UTF-8");
                JarFile jar = new JarFile(new File(jarPath));
                try {
                    Enumeration<JarEntry> entries = jar.entries();
                    while (entries.hasMoreElements()) {
                        String name = entries.nextElement().getName();
                        if (name.startsWith("java/util/logging/")
                                && name.endsWith(".class")) {
                            names.add(name.substring(
                                    0, name.length() - ".class".length()));
                        }
                    }
                } finally {
                    jar.close();
                }
            }
        } catch (Throwable ignored) {
            names.clear();
        }
        if (names.isEmpty()) {
            for (String simple : PRIORITY) {
                names.add("java/util/logging/" + simple);
            }
        }
        final Map<String, Integer> rank = new HashMap<String, Integer>();
        for (int i = 0; i < PRIORITY.length; i++) {
            rank.put("java/util/logging/" + PRIORITY[i], i);
        }
        Collections.sort(names, new Comparator<String>() {
            @Override public int compare(String a, String b) {
                Integer ra = rank.get(a);
                Integer rb = rank.get(b);
                int va = ra != null ? ra : PRIORITY.length;
                int vb = rb != null ? rb : PRIORITY.length;
                if (va != vb) return va - vb;
                return a.compareTo(b);
            }
        });
        return names.toArray(new String[0]);
    }

    /** 单个 shim 类的字节（classpath 资源读取，不触发类定义）。 */
    public static byte[] classBytes(String internalName) throws Exception {
        InputStream in = LoggingShimInstall.class
                .getResourceAsStream("/" + internalName + ".class");
        if (in == null) {
            throw new IllegalStateException(
                    "host.jar 缺 shim 类字节: " + internalName);
        }
        try {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buffer = new byte[8192];
            int len;
            while ((len = in.read(buffer)) != -1) {
                out.write(buffer, 0, len);
            }
            return out.toByteArray();
        } finally {
            in.close();
        }
    }
}

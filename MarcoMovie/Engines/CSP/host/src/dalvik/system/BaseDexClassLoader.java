package dalvik.system;

import com.marcomovie.host.DexConvert;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.net.URL;
import java.net.URLClassLoader;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.List;

/**
 * dalvik.system.BaseDexClassLoader shim（iOS 无 ART，语义映射到 JVM）。
 *
 * Android 语义：从 dexPath（.dex/.jar/.apk，冒号分隔多路径）加载类。
 * iOS 映射：每个输入经 DexConvert（dex2jar+ASM）转成 class jar，
 * 缓存到 optimizedDirectory（为空时用 workdir/dexopt），再以
 * URLClassLoader 语义加载。转换结果按输入文件 md5 缓存，重复构造
 * 同一 dex 不重转。
 *
 * 注意：王二小类 native 守卫壳的真 dex 由 .so 解密后经 native
 * getLoader 构造 DexClassLoader——.so 本身在 iOS 跑不了（Phase 3b
 * Unicorn），本 shim 解决的是纯 Java 插件运行时释放 dex 再加载的
 * 形态，以及让引用 dalvik.system.* 的类不再 NoClassDefFoundError。
 */
public class BaseDexClassLoader extends URLClassLoader {

    private final String librarySearchPath;

    public BaseDexClassLoader(String dexPath, File optimizedDirectory,
                              String librarySearchPath, ClassLoader parent) {
        super(convertAll(dexPath, optimizedDirectory), parent);
        this.librarySearchPath = librarySearchPath;
    }

    /** 供 InMemoryDexClassLoader：已转换 jar 直接传入。 */
    protected BaseDexClassLoader(URL[] urls, String librarySearchPath,
                                 ClassLoader parent) {
        super(urls, parent);
        this.librarySearchPath = librarySearchPath;
    }

    /** native 库查找：iOS 无 .so 加载能力，恒返回 null（明确降级）。 */
    public String findLibrary(String name) {
        return null;
    }

    public String getLibrarySearchPath() {
        return librarySearchPath;
    }

    // ---- dex → class jar 转换与缓存 ----

    private static URL[] convertAll(String dexPath, File optimizedDirectory) {
        List<URL> urls = new ArrayList<URL>();
        if (dexPath == null || dexPath.isEmpty()) {
            return new URL[0];
        }
        File cacheDir = optimizedDirectory;
        if (cacheDir == null) {
            String workDir = System.getProperty("marcomovie.csp.workdir");
            cacheDir = workDir != null
                    ? new File(workDir, "dexopt")
                    : new File(System.getProperty("java.io.tmpdir"),
                            "mm-dexopt");
        }
        if (!cacheDir.exists()) cacheDir.mkdirs();
        for (String path : dexPath.split(":")) {
            if (path == null || path.trim().isEmpty()) continue;
            File input = new File(path.trim());
            try {
                File converted = convertCached(input, cacheDir);
                urls.add(converted.toURI().toURL());
            } catch (Exception e) {
                // Android 在 dex 损坏时构造期抛异常；保持同语义，
                // 不静默吞掉让插件后续莫名 ClassNotFound。
                throw new IllegalArgumentException(
                        "DexClassLoader: dex 转换失败 " + input + ": " + e, e);
            }
        }
        return urls.toArray(new URL[0]);
    }

    static File convertCached(File input, File cacheDir) throws Exception {
        if (!input.isFile()) {
            throw new IllegalArgumentException("dex 文件不存在: " + input);
        }
        // 已是 class jar（无 dex 条目）时直接用，不转换。
        if (!DexConvert.isRawDex(input) && !jarHasDex(input)) {
            return input;
        }
        String key = md5Hex(input);
        File converted = new File(cacheDir, "dex-" + key + ".jar");
        if (converted.isFile() && converted.length() > 0) {
            return converted;
        }
        DexConvert.convert(input, null, converted);
        System.err.println("I/DexClassLoader: 运行时 dex 转换完成 "
                + input.getName() + " -> " + converted.getName());
        return converted;
    }

    private static boolean jarHasDex(File file) {
        java.util.jar.JarFile jar = null;
        try {
            jar = new java.util.jar.JarFile(file);
            java.util.Enumeration<java.util.jar.JarEntry> e = jar.entries();
            while (e.hasMoreElements()) {
                String name = e.nextElement().getName();
                if (name.matches("classes[0-9]*\\.dex")) return true;
            }
            return false;
        } catch (Exception e) {
            return false;
        } finally {
            if (jar != null) try { jar.close(); } catch (Exception ignored) { }
        }
    }

    private static String md5Hex(File file) throws Exception {
        MessageDigest digest = MessageDigest.getInstance("MD5");
        FileInputStream in = new FileInputStream(file);
        try {
            byte[] buffer = new byte[8192];
            int len;
            while ((len = in.read(buffer)) != -1) {
                digest.update(buffer, 0, len);
            }
        } finally {
            in.close();
        }
        StringBuilder sb = new StringBuilder();
        for (byte b : digest.digest()) {
            sb.append(String.format("%02x", b & 0xff));
        }
        return sb.toString();
    }

    /** 把内存 dex 字节落盘到缓存目录（InMemoryDexClassLoader 用）。 */
    static File spillDex(byte[] dexBytes, File cacheDir) throws Exception {
        if (!cacheDir.exists()) cacheDir.mkdirs();
        MessageDigest digest = MessageDigest.getInstance("MD5");
        StringBuilder sb = new StringBuilder();
        for (byte b : digest.digest(dexBytes)) {
            sb.append(String.format("%02x", b & 0xff));
        }
        File dexFile = new File(cacheDir, "mem-" + sb + ".dex");
        if (!dexFile.isFile()) {
            FileOutputStream out = new FileOutputStream(dexFile);
            try {
                out.write(dexBytes);
            } finally {
                out.close();
            }
        }
        return dexFile;
    }

    static File defaultCacheDir() {
        String workDir = System.getProperty("marcomovie.csp.workdir");
        return workDir != null
                ? new File(workDir, "dexopt")
                : new File(System.getProperty("java.io.tmpdir"), "mm-dexopt");
    }

    static String utf8(byte[] bytes) {
        return new String(bytes, StandardCharsets.UTF_8);
    }
}

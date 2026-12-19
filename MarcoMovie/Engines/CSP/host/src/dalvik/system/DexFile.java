package dalvik.system;

import java.io.File;
import java.io.IOException;
import java.util.Collections;
import java.util.Enumeration;
import java.util.jar.JarEntry;
import java.util.jar.JarFile;

/**
 * dalvik.system.DexFile shim（已废弃 API，插件偶有引用）：
 * loadDex 把 dex 转 class jar 后返回 DexFile；entries 枚举类名；
 * loadClass 经转换 jar 的 URLClassLoader 加载。
 */
public class DexFile {

    private final File convertedJar;
    private final ClassLoader loader;

    private DexFile(File convertedJar, ClassLoader parent) throws IOException {
        this.convertedJar = convertedJar;
        this.loader = new java.net.URLClassLoader(
                new java.net.URL[] {convertedJar.toURI().toURL()}, parent);
    }

    public DexFile(File file) throws IOException {
        this(convert(file), DexFile.class.getClassLoader());
    }

    public DexFile(String fileName) throws IOException {
        this(new File(fileName));
    }

    public static DexFile loadDex(String sourcePathName,
                                  String outputPathName, int flags)
            throws IOException {
        File output = outputPathName != null
                ? new File(outputPathName) : null;
        File cacheDir = output != null && output.getParentFile() != null
                ? output.getParentFile() : BaseDexClassLoader.defaultCacheDir();
        try {
            File converted = BaseDexClassLoader.convertCached(
                    new File(sourcePathName), cacheDir);
            return new DexFile(converted, DexFile.class.getClassLoader());
        } catch (IOException e) {
            throw e;
        } catch (Exception e) {
            throw new IOException("DexFile.loadDex 转换失败: " + e, e);
        }
    }

    private static File convert(File file) throws IOException {
        try {
            return BaseDexClassLoader.convertCached(
                    file, BaseDexClassLoader.defaultCacheDir());
        } catch (IOException e) {
            throw e;
        } catch (Exception e) {
            throw new IOException("DexFile 转换失败: " + e, e);
        }
    }

    public Enumeration<String> entries() {
        java.util.List<String> names = new java.util.ArrayList<String>();
        JarFile jar = null;
        try {
            jar = new JarFile(convertedJar);
            Enumeration<JarEntry> e = jar.entries();
            while (e.hasMoreElements()) {
                String name = e.nextElement().getName();
                if (name.endsWith(".class")) {
                    names.add(name.substring(0, name.length() - 6)
                            .replace('/', '.'));
                }
            }
        } catch (Exception ignored) { }
        finally {
            if (jar != null) try { jar.close(); } catch (Exception ignored) { }
        }
        return Collections.enumeration(names);
    }

    public Class<?> loadClass(String name, ClassLoader loader) {
        try {
            ClassLoader effective = loader != null ? loader : this.loader;
            // 先用转换 jar 的 loader（插件类在其中），失败再试传入 loader
            try {
                return Class.forName(name, false, this.loader);
            } catch (ClassNotFoundException e) {
                return Class.forName(name, false, effective);
            }
        } catch (ClassNotFoundException e) {
            return null;
        }
    }

    public void close() throws IOException { }

    @Override public String toString() {
        return "DexFile[" + convertedJar + "]";
    }
}

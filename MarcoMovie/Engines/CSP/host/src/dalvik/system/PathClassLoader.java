package dalvik.system;

/**
 * dalvik.system.PathClassLoader shim：Android 上加载已安装 apk 的
 * 类；iOS 映射同 DexClassLoader（dexPath 转 class 后 URLClassLoader）。
 */
public class PathClassLoader extends BaseDexClassLoader {

    public PathClassLoader(String dexPath, ClassLoader parent) {
        super(dexPath, null, null, parent);
    }

    public PathClassLoader(String dexPath, String librarySearchPath,
                           ClassLoader parent) {
        super(dexPath, null, librarySearchPath, parent);
    }
}

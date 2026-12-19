package dalvik.system;

import java.io.File;

/**
 * dalvik.system.DexClassLoader shim：构造签名与 Android 一致，
 * 内部走 BaseDexClassLoader 的运行时 dex→class 转换。
 */
public class DexClassLoader extends BaseDexClassLoader {

    public DexClassLoader(String dexPath, String optimizedDirectory,
                          String librarySearchPath, ClassLoader parent) {
        super(dexPath,
                optimizedDirectory != null ? new File(optimizedDirectory) : null,
                librarySearchPath, parent);
    }
}

package dalvik.system;

import java.io.File;
import java.net.URL;
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.List;

/**
 * dalvik.system.InMemoryDexClassLoader shim：内存 dex 字节落盘缓存
 * 后走同一 dex→class 转换管线。
 */
public class InMemoryDexClassLoader extends BaseDexClassLoader {

    public InMemoryDexClassLoader(ByteBuffer[] dexBuffers,
                                  ClassLoader parent) {
        super(convertBuffers(dexBuffers), null, parent);
    }

    public InMemoryDexClassLoader(ByteBuffer dexBuffer,
                                  ClassLoader parent) {
        super(convertBuffers(new ByteBuffer[] {dexBuffer}), null, parent);
    }

    private static URL[] convertBuffers(ByteBuffer[] buffers) {
        List<URL> urls = new ArrayList<URL>();
        File cacheDir = defaultCacheDir();
        if (buffers != null) {
            for (ByteBuffer buffer : buffers) {
                if (buffer == null) continue;
                ByteBuffer copy = buffer.duplicate();
                byte[] bytes = new byte[copy.remaining()];
                copy.get(bytes);
                try {
                    File dexFile = spillDex(bytes, cacheDir);
                    File converted = convertCached(dexFile, cacheDir);
                    urls.add(converted.toURI().toURL());
                } catch (Exception e) {
                    throw new IllegalArgumentException(
                            "InMemoryDexClassLoader: dex 转换失败: " + e, e);
                }
            }
        }
        return urls.toArray(new URL[0]);
    }
}

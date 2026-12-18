package android.content.res;

import java.io.File;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.List;

/** android shim：open(name) 读 jar 解压的 assets 目录（SpiderHost 注入）。 */
public class AssetManager {
    public static final int ACCESS_UNKNOWN = 0;
    public static final int ACCESS_RANDOM = 1;
    public static final int ACCESS_STREAMING = 2;
    public static final int ACCESS_BUFFER = 3;

    private final File assetsDir;

    public AssetManager() {
        this(null);
    }

    public AssetManager(File assetsDir) {
        this.assetsDir = assetsDir;
    }

    public InputStream open(String fileName) throws IOException {
        return open(fileName, ACCESS_STREAMING);
    }

    public InputStream open(String fileName, int accessMode) throws IOException {
        if (assetsDir != null) {
            File f = new File(assetsDir, fileName);
            if (f.isFile()) return new FileInputStream(f);
            File nested = new File(assetsDir, "assets/" + fileName);
            if (nested.isFile()) return new FileInputStream(nested);
        }
        // 回退：classpath 资源（assets/ 前缀与裸名各试一次）
        ClassLoader cl = AssetManager.class.getClassLoader();
        InputStream in = cl == null ? null : cl.getResourceAsStream("assets/" + fileName);
        if (in == null && cl != null) in = cl.getResourceAsStream(fileName);
        if (in == null) throw new IOException("Asset not found: " + fileName);
        return in;
    }

    public String[] list(String path) throws IOException {
        if (assetsDir == null) return new String[0];
        File dir = path == null || path.isEmpty() ? assetsDir : new File(assetsDir, path);
        File[] files = dir.listFiles();
        if (files == null) return new String[0];
        List<String> names = new ArrayList<String>();
        for (File f : files) names.add(f.getName());
        return names.toArray(new String[0]);
    }

    public void close() { }
}

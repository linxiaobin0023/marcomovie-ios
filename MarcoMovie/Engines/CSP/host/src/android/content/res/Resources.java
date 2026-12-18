package android.content.res;

import android.util.DisplayMetrics;

/** android shim 桩：getString 等返回空/占位，命中不崩。 */
public class Resources {
    private final AssetManager assets;
    private final DisplayMetrics metrics = new DisplayMetrics();

    public Resources() {
        this(new AssetManager());
    }

    public Resources(AssetManager assets) {
        this.assets = assets == null ? new AssetManager() : assets;
    }

    public AssetManager getAssets() { return assets; }

    public DisplayMetrics getDisplayMetrics() { return metrics; }

    public String getString(int id) { return ""; }

    public String getString(int id, Object... formatArgs) { return ""; }

    public String[] getStringArray(int id) { return new String[0]; }

    public int getColor(int id) { return 0; }

    public float getDimension(int id) { return 0f; }

    public int getIdentifier(String name, String defType, String defPackage) {
        return 0;
    }
}

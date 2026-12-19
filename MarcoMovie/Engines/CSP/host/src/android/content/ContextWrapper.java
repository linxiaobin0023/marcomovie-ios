package android.content;

import java.io.File;

/** android shim：委托包装（插件偶尔 instanceof/强转用）。 */
public class ContextWrapper extends Context {
    private Context base;

    public ContextWrapper(Context base) {
        this.base = base;
    }

    protected void attachBaseContext(Context base) {
        this.base = base;
    }

    public Context getBaseContext() {
        return base;
    }

    @Override public File getFilesDir() { return base != null ? base.getFilesDir() : super.getFilesDir(); }
    @Override public File getNoBackupFilesDir() { return base != null ? base.getNoBackupFilesDir() : super.getNoBackupFilesDir(); }
    @Override public File getCacheDir() { return base != null ? base.getCacheDir() : super.getCacheDir(); }
    @Override public File getExternalFilesDir(String type) {
        return base != null ? base.getExternalFilesDir(type) : super.getExternalFilesDir(type);
    }
    @Override public File getExternalCacheDir() { return base != null ? base.getExternalCacheDir() : super.getExternalCacheDir(); }
    @Override public SharedPreferences getSharedPreferences(String name, int mode) {
        return base != null ? base.getSharedPreferences(name, mode) : super.getSharedPreferences(name, mode);
    }
    @Override public String getPackageName() { return base != null ? base.getPackageName() : super.getPackageName(); }
    @Override public Context getApplicationContext() {
        return base != null ? base.getApplicationContext() : this;
    }
    @Override public Object getSystemService(String name) {
        return base != null ? base.getSystemService(name) : super.getSystemService(name);
    }
    @Override public void startActivity(Intent intent) {
        if (base != null) base.startActivity(intent);
    }
    @Override public android.content.res.AssetManager getAssets() {
        return base != null ? base.getAssets() : super.getAssets();
    }
    @Override public android.content.res.Resources getResources() {
        return base != null ? base.getResources() : super.getResources();
    }
    @Override public ContentResolver getContentResolver() {
        return base != null ? base.getContentResolver() : super.getContentResolver();
    }
    @Override public android.content.pm.PackageManager getPackageManager() {
        return base != null ? base.getPackageManager() : super.getPackageManager();
    }
    @Override public android.content.pm.ApplicationInfo getApplicationInfo() {
        return base != null ? base.getApplicationInfo() : super.getApplicationInfo();
    }
    @Override public ClassLoader getClassLoader() {
        return base != null ? base.getClassLoader() : super.getClassLoader();
    }
}

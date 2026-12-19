package android.content;

import android.content.res.AssetManager;
import android.content.res.Resources;
import android.os.Environment;
import android.util.Log;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileNotFoundException;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;

/**
 * android shim：抽象类但全部方法有降级默认实现（插件拿到的是
 * com.marcomovie.host.HostContext）。目录映射沙盒 csp 目录；
 * getSystemService 按名降级返回 null 或桩；UI 类动作降级为日志。
 */
public abstract class Context {
    public static final int MODE_PRIVATE = 0;
    public static final int MODE_WORLD_READABLE = 1;
    public static final int MODE_WORLD_WRITEABLE = 2;
    public static final int MODE_MULTI_PROCESS = 4;
    public static final int MODE_APPEND = 32768;

    public static final String WINDOW_SERVICE = "window";
    public static final String LAYOUT_INFLATER_SERVICE = "layout_inflater";
    public static final String ACTIVITY_SERVICE = "activity";
    public static final String POWER_SERVICE = "power";
    public static final String ALARM_SERVICE = "alarm";
    public static final String NOTIFICATION_SERVICE = "notification";
    public static final String KEYGUARD_SERVICE = "keyguard";
    public static final String LOCATION_SERVICE = "location";
    public static final String SEARCH_SERVICE = "search";
    public static final String VIBRATOR_SERVICE = "vibrator";
    public static final String CONNECTIVITY_SERVICE = "connectivity";
    public static final String WIFI_SERVICE = "wifi";
    public static final String AUDIO_SERVICE = "audio";
    public static final String TELEPHONY_SERVICE = "phone";
    public static final String INPUT_METHOD_SERVICE = "input_method";
    public static final String UI_MODE_SERVICE = "uimode";
    public static final String DOWNLOAD_SERVICE = "download";
    public static final String SENSOR_SERVICE = "sensor";
    public static final String STORAGE_SERVICE = "storage";
    public static final String USB_SERVICE = "usb";
    public static final String CLIPBOARD_SERVICE = "clipboard";
    public static final String DEVICE_POLICY_SERVICE = "device_policy";

    /** 沙盒根（HostContext 注入；null 时回退 Environment 工作目录）。 */
    protected File baseDir;
    protected File assetsDir;
    private ContentResolver contentResolver;
    private Resources resources;

    protected File base() {
        File dir = baseDir != null ? baseDir
                : new File(Environment.getDataDirectory(), "files");
        if (!dir.exists()) dir.mkdirs();
        return dir;
    }

    public File getFilesDir() {
        File dir = new File(base(), "files");
        if (!dir.exists()) dir.mkdirs();
        return dir;
    }

    public File getNoBackupFilesDir() {
        File dir = new File(base(), "no_backup");
        if (!dir.exists()) dir.mkdirs();
        return dir;
    }

    public File getCacheDir() {
        File dir = new File(base(), "cache");
        if (!dir.exists()) dir.mkdirs();
        return dir;
    }

    public File getExternalFilesDir(String type) {
        File dir = new File(new File(base(), "external-files"),
                type == null ? "" : type);
        if (!dir.exists()) dir.mkdirs();
        return dir;
    }

    public File getExternalCacheDir() {
        File dir = new File(base(), "external-cache");
        if (!dir.exists()) dir.mkdirs();
        return dir;
    }

    public File getDir(String name, int mode) {
        File dir = new File(base(), "app_" + name);
        if (!dir.exists()) dir.mkdirs();
        return dir;
    }

    public File getFileStreamPath(String name) {
        return new File(getFilesDir(), name);
    }

    public String[] fileList() {
        String[] names = getFilesDir().list();
        return names == null ? new String[0] : names;
    }

    public FileInputStream openFileInput(String name) throws FileNotFoundException {
        return new FileInputStream(getFileStreamPath(name));
    }

    public FileOutputStream openFileOutput(String name, int mode)
            throws FileNotFoundException {
        return new FileOutputStream(getFileStreamPath(name),
                (mode & MODE_APPEND) != 0);
    }

    public boolean deleteFile(String name) {
        return getFileStreamPath(name).delete();
    }

    public SharedPreferences getSharedPreferences(String name, int mode) {
        // HostContext 覆盖为文件-backed 实现；此处给内存降级以防裸用
        return com.marcomovie.host.FileSharedPreferences.forName(
                new File(base(), "shared_prefs"), name);
    }

    public String getPackageName() {
        return "com.marcomovie.host";
    }

    public String getPackageCodePath() {
        return base().getAbsolutePath();
    }

    public Context getApplicationContext() {
        return this;
    }

    public AssetManager getAssets() {
        return new AssetManager(assetsDir);
    }

    public Resources getResources() {
        if (resources == null) resources = new Resources(getAssets());
        return resources;
    }

    public ContentResolver getContentResolver() {
        if (contentResolver == null) contentResolver = new ContentResolver();
        return contentResolver;
    }

    /** 按名降级：connectivity 给桩（Init.init 强转并读 isConnected），
     *  未知服务返回 null（插件普遍做 null 判断）。 */
    public Object getSystemService(String name) {
        if (CONNECTIVITY_SERVICE.equals(name)) {
            return new android.net.ConnectivityManager();
        }
        if (WIFI_SERVICE.equals(name)) {
            return new android.net.wifi.WifiManager();
        }
        return null;
    }

    @SuppressWarnings("unchecked")
    public <T> T getSystemService(Class<T> serviceClass) {
        if (serviceClass == android.net.ConnectivityManager.class) {
            return (T) new android.net.ConnectivityManager();
        }
        if (serviceClass == android.net.wifi.WifiManager.class) {
            return (T) new android.net.wifi.WifiManager();
        }
        return null;
    }

    public android.content.pm.PackageManager getPackageManager() {
        return new android.content.pm.PackageManager();
    }

    public android.content.pm.ApplicationInfo getApplicationInfo() {
        android.content.pm.ApplicationInfo info =
                new android.content.pm.ApplicationInfo();
        info.packageName = getPackageName();
        info.dataDir = base().getAbsolutePath();
        info.sourceDir = base().getAbsolutePath();
        return info;
    }

    /** 权限恒授予（沙盒内无系统权限模型；Init.init 查 INTERNET）。 */
    public int checkCallingOrSelfPermission(String permission) {
        return android.content.pm.PackageManager.PERMISSION_GRANTED;
    }

    public int checkSelfPermission(String permission) {
        return android.content.pm.PackageManager.PERMISSION_GRANTED;
    }

    public int checkPermission(String permission, int pid, int uid) {
        return android.content.pm.PackageManager.PERMISSION_GRANTED;
    }

    public ClassLoader getClassLoader() {
        return getClass().getClassLoader();
    }

    public String getString(int resId) {
        return "";
    }

    public String getString(int resId, Object... formatArgs) {
        return "";
    }

    public void startActivity(Intent intent) {
        Log.w("Context", "startActivity degraded (no UI): " + intent);
    }

    public void startActivity(Intent intent, android.os.Bundle options) {
        startActivity(intent);
    }

    public void sendBroadcast(Intent intent) {
        Log.w("Context", "sendBroadcast degraded: " + intent);
    }

    public InputStream openFileInputCompat(String name) throws IOException {
        return openFileInput(name);
    }
}

package android.os;

import java.io.File;

/**
 * android shim：外部存储目录映射到沙盒 csp 目录
 * （系统属性 marcomovie.csp.workdir，由 SpiderHost.configure 注入）。
 */
public class Environment {
    public static final String MEDIA_MOUNTED = "mounted";
    public static final String MEDIA_UNMOUNTED = "unmounted";
    public static final String DIRECTORY_MUSIC = "Music";
    public static final String DIRECTORY_PODCASTS = "Podcasts";
    public static final String DIRECTORY_RINGTONES = "Ringtones";
    public static final String DIRECTORY_ALARMS = "Alarms";
    public static final String DIRECTORY_NOTIFICATIONS = "Notifications";
    public static final String DIRECTORY_PICTURES = "Pictures";
    public static final String DIRECTORY_MOVIES = "Movies";
    public static final String DIRECTORY_DOWNLOADS = "Download";
    public static final String DIRECTORY_DCIM = "DCIM";
    public static final String DIRECTORY_DOCUMENTS = "Documents";

    static File workDir() {
        String prop = System.getProperty("marcomovie.csp.workdir");
        File dir = prop != null ? new File(prop)
                : new File(System.getProperty("user.home"), ".marcomovie-csp");
        if (!dir.exists()) dir.mkdirs();
        return dir;
    }

    public static File getExternalStorageDirectory() {
        File dir = new File(workDir(), "external");
        if (!dir.exists()) dir.mkdirs();
        return dir;
    }

    public static File getDataDirectory() {
        return workDir();
    }

    public static File getDownloadCacheDirectory() {
        File dir = new File(workDir(), "cache");
        if (!dir.exists()) dir.mkdirs();
        return dir;
    }

    public static File getRootDirectory() {
        return workDir();
    }

    public static String getExternalStorageState() {
        return MEDIA_MOUNTED;
    }

    public static String getExternalStorageState(File path) {
        return MEDIA_MOUNTED;
    }

    public static File getExternalStoragePublicDirectory(String type) {
        File dir = new File(getExternalStorageDirectory(), type == null ? "" : type);
        if (!dir.exists()) dir.mkdirs();
        return dir;
    }

    public static boolean isExternalStorageEmulated() { return true; }
    public static boolean isExternalStorageRemovable() { return false; }
}

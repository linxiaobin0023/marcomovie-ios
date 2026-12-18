package android.content.pm;

/** android shim：包管理降级桩（签名/版本查询返回占位信息）。 */
public class PackageManager {
    public static final int GET_SIGNATURES = 64;
    public static final int GET_SIGNING_CERTIFICATES = 134217728;
    public static final int GET_META_DATA = 128;
    public static final int PERMISSION_GRANTED = 0;
    public static final int PERMISSION_DENIED = -1;

    public static class NameNotFoundException extends Exception {
        public NameNotFoundException() { super(); }
        public NameNotFoundException(String name) { super(name); }
    }

    public PackageInfo getPackageInfo(String packageName, int flags)
            throws NameNotFoundException {
        PackageInfo info = new PackageInfo();
        info.packageName = packageName;
        return info;
    }

    public ApplicationInfo getApplicationInfo(String packageName, int flags)
            throws NameNotFoundException {
        ApplicationInfo info = new ApplicationInfo();
        info.packageName = packageName;
        return info;
    }

    public int checkPermission(String permName, String pkgName) {
        return PERMISSION_GRANTED;
    }

    public boolean hasSystemFeature(String name) {
        return false;
    }

    public CharSequence getApplicationLabel(ApplicationInfo info) {
        return "MarcoMovie";
    }
}

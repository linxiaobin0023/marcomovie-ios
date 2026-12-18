package android.content.pm;

/** android shim：包信息占位；signatures 为 null 让签名校验走正常分支。 */
public class PackageInfo {
    public String packageName = "com.marcomovie.host";
    public String versionName = "1.0";
    public int versionCode = 1;
    public long longVersionCode = 1L;
    public Signature[] signatures = null;
    public ApplicationInfo applicationInfo = new ApplicationInfo();
    public String[] requestedPermissions = new String[0];
}

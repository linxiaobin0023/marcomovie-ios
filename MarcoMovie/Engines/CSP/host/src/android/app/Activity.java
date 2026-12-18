package android.app;

import android.content.ContextWrapper;
import android.content.Intent;
import android.os.Bundle;

/**
 * android shim 空桩：仅为类加载不失败；真 UI 不支持
 * （命中方法抛可诊断异常，不静默假成功，见 SHIM-CATALOG §E）。
 */
public class Activity extends ContextWrapper {
    public Activity() {
        super(null);
    }

    protected void onCreate(Bundle savedInstanceState) { }
    protected void onResume() { }
    protected void onPause() { }
    protected void onDestroy() { }

    public Intent getIntent() {
        return new Intent();
    }

    public void finish() {
        throw new UnsupportedOperationException(
                "android.app.Activity UI not supported in MarcoMovie CSP host");
    }

    public void runOnUiThread(Runnable action) {
        if (action != null) action.run();
    }
}

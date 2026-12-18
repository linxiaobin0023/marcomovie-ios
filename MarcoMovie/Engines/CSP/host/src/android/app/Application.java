package android.app;

import android.content.ContextWrapper;
import android.os.Bundle;

/** android shim：Application 占位（插件 Init.context() 返回本类）。
 *  ActivityLifecycleCallbacks 仅为类加载不失败（EasyTip 等实现它），
 *  注册动作降级为无操作。 */
public class Application extends ContextWrapper {

    public interface ActivityLifecycleCallbacks {
        void onActivityCreated(Activity activity, Bundle savedInstanceState);
        void onActivityStarted(Activity activity);
        void onActivityResumed(Activity activity);
        void onActivityPaused(Activity activity);
        void onActivityStopped(Activity activity);
        void onActivitySaveInstanceState(Activity activity, Bundle outState);
        void onActivityDestroyed(Activity activity);
    }

    public Application() {
        super(null);
    }

    public void onCreate() { }
    public void onTerminate() { }

    public void registerActivityLifecycleCallbacks(
            ActivityLifecycleCallbacks callback) { }

    public void unregisterActivityLifecycleCallbacks(
            ActivityLifecycleCallbacks callback) { }
}

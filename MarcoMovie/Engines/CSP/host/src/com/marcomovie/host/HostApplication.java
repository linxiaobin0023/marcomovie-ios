package com.marcomovie.host;

import android.app.Application;
import android.content.Context;

/**
 * 插件拿到的 Application：包装 HostContext。
 * 许多 jar 的 com.github.catvod.spider.Init.init(Context) 会把入参
 * 强转 Application 并存为全局 context()，Spider 方法再经它取
 * getFilesDir 等；SpiderHost 建源时负责调用 Init.init(本类实例)。
 */
public class HostApplication extends Application {
    private final HostContext hostContext;

    public HostApplication(HostContext hostContext) {
        super();
        this.hostContext = hostContext;
        attachBaseContext(hostContext);
    }

    @Override public Context getApplicationContext() {
        return this;
    }

    @Override public ClassLoader getClassLoader() {
        return hostContext.getClassLoader();
    }

    public HostContext hostContext() {
        return hostContext;
    }
}

package com.github.catvod.crawler;

import android.content.Context;

import java.util.HashMap;
import java.util.List;
import java.util.Map;

/**
 * CatVod 契约层（CSP 生态既定签名，全部插件继承本类）：
 * 插件类 com.github.catvod.spider.&lt;api 去 csp_ 前缀&gt;，
 * 方法返回 CatVod JSON 字符串。签名与安卓端 CatVod 原生一致，
 * 不可增删参数（dex2jar 转出的插件按此链接）。
 */
public abstract class Spider {

    public void init(Context context) throws Exception {
    }

    public void init(Context context, String extend) throws Exception {
        init(context);
    }

    public String homeContent(boolean filter) throws Exception {
        return "";
    }

    public String homeVideoContent() throws Exception {
        return "";
    }

    public String categoryContent(String tid, String pg, boolean filter,
                                  HashMap<String, String> extend) throws Exception {
        return "";
    }

    public String detailContent(List<String> ids) throws Exception {
        return "";
    }

    public String searchContent(String key, boolean quick) throws Exception {
        return "";
    }

    public String searchContent(String key, boolean quick, String pg) throws Exception {
        return searchContent(key, quick);
    }

    public String playerContent(String flag, String id,
                                List<String> vipFlags) throws Exception {
        return "";
    }

    public String liveContent(String url) throws Exception {
        return "";
    }

    public boolean manualVideoCheck() throws Exception {
        return false;
    }

    public boolean isVideoFormat(String url) throws Exception {
        return false;
    }

    public void destroy() {
    }

    /** 插件自带 OkHttp 构建时取的 DNS（牛虎 merge.k.b 调用）：
     *  返回系统 DNS 即可，DoH 等特殊解析降级为系统解析。 */
    public static okhttp3.Dns safeDns() {
        return okhttp3.Dns.SYSTEM;
    }

    /** 本地代理回调（TVBox proxy 接口）：宿主暂不提供，返回 null。 */
    public Object[] proxy(Map<String, String> params) throws Exception {
        return null;
    }
}

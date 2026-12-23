package com.marcomovie.host;

import android.os.Environment;

import com.github.catvod.crawler.Spider;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.File;
import java.lang.reflect.Method;
import java.lang.reflect.Modifier;
import java.net.URL;
import java.net.URLClassLoader;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.HashMap;
import java.util.Iterator;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ConcurrentLinkedDeque;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;

/**
 * CSP host 反射调度入口（JNI 契约）。
 *
 * 全部静态方法签名 (String, String) -&gt; String，供 C 桥 mm_jvm_call_host
 * 统一调用；失败抛 RuntimeException（JNI 侧转 errBuf），不返回错误码字符串。
 *
 * 方法表：
 *   configure(workDir, androidId)        设置沙盒目录/指纹，返回 "ok"
 *   ping("", "")                         返回 "ok"（JVM 点火冒烟）
 *   createSpider(convertedJar, payload)  payload 为 JSON
 *       {"className":"com.github.catvod.spider.XPath","ext":"...",
 *        "assetsDir":"可选","workDir":"可选"}
 *       或纯类名字符串（ext 为空）。返回实例句柄 "spider-N"。
 *   invokeSpider(handle, payload)        payload 为 JSON
 *       {"method":"homeContent","args":[true]}
 *       args 按 Spider 签名解包（对齐 Swift CspEngine 的 args 数组）。
 *       返回 CatVod JSON 字符串（manualVideoCheck/isVideoFormat 返回
 *       "true"/"false"）。
 *   destroySpider(handle, "") / destroy(handle, "")
 *       调 Spider.destroy() 并注销句柄，返回 "ok"（句柄不存在也返回 "ok"）。
 *   convertDex(spiderJar, payload)       payload 为 JSON
 *       {"output":"converted.jar 路径","dexEntries":["classes.dex"]}
 *       或纯输出路径（dexEntries 自动探查）。dex2jar 转 class 后过
 *       ASM COMPUTE_FRAMES 修复，多 dex 合并（同名类先到先得，冲突计数），
 *       assets/ 条目原样拷贝进 converted.jar。返回 JSON 统计字符串。
 *   missingClassReport("", "")           返回 JSON 数组字符串：
 *       [{"name":"android.xxx.Yyy","kind":"class|method|field|native",
 *         "count":3}, ...] 按 count 降序（shim 补齐优先级依据）。
 *   resetMissingReport("", "")           清空统计，返回 "ok"。
 *
 * 线程模型：Swift 侧串行队列调用（插件非线程安全）；本类内部注册表
 * 线程安全，但不保证插件方法并发安全。
 * 隔离：一个 converted.jar 一个 URLClassLoader（父=host loader，
 * 能看到 android.* / org.json / okhttp3 垫片），同 jar 多源共享 loader、
 * 每源一个 Spider 实例；loader 不主动关闭（源删除后靠 GC，JVM 永不销毁）。
 */
public final class SpiderHost {

    private SpiderHost() { }

    // ---- 注册表 ----

    private static final class SpiderEntry {
        final Spider spider;
        final String className;
        final String jarPath;

        SpiderEntry(Spider spider, String className, String jarPath) {
            this.spider = spider;
            this.className = className;
            this.jarPath = jarPath;
        }
    }

    /** 标记已由 TrackingClassLoader / LazyDexClassLoader 计数的 ClassNotFoundException，避免重复记两次。 */
    static final class TrackedClassNotFoundException extends ClassNotFoundException {
        TrackedClassNotFoundException(String name, Throwable cause) {
            super(name, cause);
        }
    }

    private static final ThreadLocal<Boolean> SUPPRESS_MISSING = new ThreadLocal<Boolean>();

    static boolean isSuppressingMissing() {
        return Boolean.TRUE.equals(SUPPRESS_MISSING.get());
    }

    /** 记录缺失类的插件 loader（父=host loader）。 */
    private static final class TrackingClassLoader extends URLClassLoader {
        TrackingClassLoader(URL[] urls, ClassLoader parent) {
            super(urls, parent);
        }

        @Override protected Class<?> loadClass(String name, boolean resolve)
                throws ClassNotFoundException {
            try {
                return super.loadClass(name, resolve);
            } catch (TrackedClassNotFoundException e) {
                throw e;
            } catch (ClassNotFoundException e) {
                if (!Boolean.TRUE.equals(SUPPRESS_MISSING.get())) {
                    recordMissing("class", name);
                    throw new TrackedClassNotFoundException(name, e);
                }
                throw e;
            }
        }
    }

    private static final ConcurrentHashMap<String, SpiderEntry> SPIDERS =
            new ConcurrentHashMap<String, SpiderEntry>();
    private static final ConcurrentHashMap<String, ClassLoader> LOADERS =
            new ConcurrentHashMap<String, ClassLoader>();
    /** 每个插件 ClassLoader 的静态 Proxy.proxy(Map) 方法缓存（消除每分片反射查找）。 */
    private static final ConcurrentHashMap<ClassLoader, Method[]> PROXY_METHODS =
            new ConcurrentHashMap<ClassLoader, Method[]>();
    private static final Method[] NO_PROXY_METHODS = new Method[0];
    /** 最近使用的 jar 路径（队头最新），代理路由按此顺序优先命中当前活跃源的 Proxy 类。 */
    private static final ConcurrentLinkedDeque<String> RECENT_JARS =
            new ConcurrentLinkedDeque<String>();
    private static volatile String lastSpiderHandle;
    /** 已同步的网盘凭据（provider -> secret），仅存内存并写入沙盒文件与 SharedPreferences。 */
    private static final ConcurrentHashMap<String, String> CLOUD_SECRETS =
            new ConcurrentHashMap<String, String>();
    private static final Set<String> CLEARED_CLOUD_PROVIDERS =
            Collections.newSetFromMap(new ConcurrentHashMap<String, Boolean>());
    /** 已调用过插件 Init.init 的 jar（每 jar 一次）。 */
    private static final Set<String> INITED_JARS =
            Collections.newSetFromMap(new ConcurrentHashMap<String, Boolean>());
    private static final ConcurrentHashMap<String, AtomicInteger> MISSING =
            new ConcurrentHashMap<String, AtomicInteger>();
    private static final AtomicLong HANDLE_SEQ = new AtomicLong(0);

    // ---- 入口 ----

    public static String configure(String workDir, String androidId) {
        if (workDir != null && !workDir.isEmpty()) {
            System.setProperty("marcomovie.csp.workdir", workDir);
            File dir = new File(workDir);
            if (!dir.exists()) dir.mkdirs();
        }
        if (androidId != null && !androidId.isEmpty()) {
            System.setProperty("marcomovie.csp.androidId", androidId);
        }
        CspProxyServer.ensureStarted();
        return "ok";
    }

    public static String proxyPort(String arg1, String arg2) {
        return String.valueOf(CspProxyServer.getPort());
    }

    /** 供 Swift NativeMediaProxyServer 注册本地原生流媒体代理端口与密钥。 */
    public static String configureNativeProxy(String portText, String secret) {
        int port = -1;
        try {
            if (portText != null && !portText.trim().isEmpty()) {
                port = Integer.parseInt(portText.trim());
            }
        } catch (NumberFormatException ignored) { }
        CspProxyServer.configureNativeProxy(port, secret);
        return "ok";
    }

    public static String ping(String arg1, String arg2) {
        return "ok";
    }

    /**
     * 网盘上游捕获槽：action=clear 清上游（保留 __puus），action=read
     * 返回捕获 JSON（url/provider/headers/puus），无捕获返回 {}。
     * 供 Swift 在播放 chunk lease 前探针触发并交棒原生多连接代理。
     */
    public static String cloudCapture(String action, String ignored) {
        if ("clear".equals(action)) {
            CloudUpstreamCapture.clearUpstream();
            return "ok";
        }
        return CloudUpstreamCapture.snapshotJson();
    }

    public static String createSpider(String convertedJar, String payload) {
        try {
            String className;
            String ext = "";
            String assetsDir = null;
            String workDir = null;
            String trimmed = payload == null ? "" : payload.trim();
            if (trimmed.startsWith("{")) {
                JSONObject json = new JSONObject(trimmed);
                className = json.optString("className", "");
                ext = json.optString("ext", "");
                assetsDir = json.optString("assetsDir", null);
                workDir = json.optString("workDir", null);
            } else {
                className = trimmed;
            }
            if (className.isEmpty()) {
                throw new IllegalArgumentException(
                        "createSpider: className 为空，payload=" + payload);
            }
            File jarFile = new File(convertedJar);
            if (!jarFile.isFile()) {
                throw new IllegalArgumentException(
                        "createSpider: converted jar 不存在: " + convertedJar);
            }
            String jarKey = jarFile.getCanonicalPath();
            ClassLoader loader = LOADERS.get(jarKey);
            if (loader == null) {
                ClassLoader created;
                if (LazyDexClassLoader.isRawDexJar(jarFile)) {
                    File lazyCacheDir = new File(
                            jarFile.getParentFile(),
                            "lazy-classes-" + DexConvert.LAZY_CACHE_VERSION);
                    created = new LazyDexClassLoader(
                            jarFile, lazyCacheDir, SpiderHost.class.getClassLoader());
                } else {
                    created = new TrackingClassLoader(
                            new URL[] {jarFile.toURI().toURL()},
                            SpiderHost.class.getClassLoader());
                }
                ClassLoader raced = LOADERS.putIfAbsent(jarKey, created);
                if (raced != null) {
                    closeLoaderQuietly(created);
                    loader = raced;
                } else {
                    loader = created;
                }
            }
            try {
                // 先不初始化地加载类、构造一次 Context/Application 并注入插件 Init，再触发静态初始化：
                // 避免重复构造 Context/Application 与两次磁盘 prefs 写入。
                Class<?> clazz = Class.forName(className, false, loader);
                File spiderWorkDir = workDir != null && !workDir.isEmpty()
                        ? new File(workDir)
                        : new File(Environment.getDataDirectory(),
                                "jars/" + md5Hex(jarKey));
                File assets = assetsDir != null && !assetsDir.isEmpty()
                        ? new File(assetsDir)
                        : new File(jarFile.getParentFile(), "assets");
                HostContext context = new HostContext(spiderWorkDir,
                        assets.isDirectory() ? assets : null, loader);
                applyCloudCookiesToPrefsDir(new File(spiderWorkDir, "shared_prefs"));
                applyIosPanThreadProxyMode(new File(spiderWorkDir, "shared_prefs"));
                HostApplication application = new HostApplication(context);
                initPlugin(loader, jarKey, application);
                Class.forName(className, true, loader);
                Object instance = clazz.getDeclaredConstructor().newInstance();
                if (!(instance instanceof Spider)) {
                    throw new IllegalArgumentException("createSpider: " + className
                            + " 未继承 com.github.catvod.crawler.Spider");
                }
                Spider spider = (Spider) instance;
                spider.init(application, ext == null ? "" : ext);
                String handle = "spider-" + HANDLE_SEQ.incrementAndGet();
                SPIDERS.put(handle, new SpiderEntry(spider, className, jarKey));
                touchJar(jarKey);
                lastSpiderHandle = handle;
                return handle;
            } catch (Throwable t) {
                releaseLoaderIfUnused(jarKey);
                throw t;
            }
        } catch (Throwable t) {
            throw wrap("createSpider", t);
        }
    }

    /**
     * 调用插件的 com.github.catvod.spider.Init.init(Context)（若存在）。
     * 牛虎/潇洒等 jar 的 Spider 方法经 Init.context() 取全局 Application
     * （getFilesDir 等），宿主不调 init 则 context() 为 null 直接 NPE；
     * TVBox 宿主同样在加载 jar 时调它。每 jar 只调一次，失败只记录不阻断
     * 建源（无 Init 的 jar 或 init 内部降级失败时 Spider 可能仍可用）。
     */
    private static void initPlugin(ClassLoader loader, String jarKey,
                                   HostApplication application) {
        if (!INITED_JARS.add(jarKey)) return;
        // 入口类名各 jar 不一：Init（牛虎/潇洒）/ InitOrigin（王二小）。
        for (String initName : new String[] {
                "com.github.catvod.spider.Init",
                "com.github.catvod.spider.InitOrigin"}) {
            initOnePluginClass(loader, jarKey, application, initName);
        }
        // 触发插件 Proxy/ProxyOrigin 零参 init()（若存在），让其第一时间读取宿主 com.github.catvod.Proxy 端口。
        for (String proxyName : new String[] {
                "com.github.catvod.spider.Proxy",
                "com.github.catvod.spider.ProxyOrigin"}) {
            Class<?> proxyCls = loadClassQuietly(loader, proxyName);
            if (proxyCls == null) continue;
            try {
                Method m = proxyCls.getMethod("init");
                if (Modifier.isStatic(m.getModifiers())) {
                    m.invoke(null);
                }
            } catch (Throwable ignored) { }
        }
    }

    private static void initOnePluginClass(ClassLoader loader, String jarKey,
                                           HostApplication application,
                                           String initName) {
        Class<?> initClass;
        Boolean prevSuppress = SUPPRESS_MISSING.get();
        SUPPRESS_MISSING.set(Boolean.TRUE);
        try {
            initClass = Class.forName(initName, true, loader);
        } catch (ClassNotFoundException e) {
            return; // 无此入口类的 jar：正常路径（不计入缺失类报告）
        } catch (Throwable t) {
            recordLinkage(t);
            System.err.println("W/SpiderHost: Init 类加载失败 jar=" + jarKey
                    + ": " + t);
            return;
        } finally {
            if (prevSuppress == null) SUPPRESS_MISSING.remove();
            else SUPPRESS_MISSING.set(prevSuppress);
        }
        // init 入参形态各 jar 不一（Context / Application），逐个找
        // 单参静态 init 且入参可接受宿主 Application 的重载。
        boolean invoked = false;
        for (java.lang.reflect.Method method : initClass.getMethods()) {
            if (!method.getName().equals("init")
                    || !java.lang.reflect.Modifier.isStatic(
                            method.getModifiers())
                    || method.getParameterCount() != 1
                    || !method.getParameterTypes()[0].isAssignableFrom(
                            application.getClass())) {
                continue;
            }
            try {
                method.invoke(null, application);
                invoked = true;
                break;
            } catch (Throwable t) {
                Throwable cause = t instanceof
                        java.lang.reflect.InvocationTargetException
                        && t.getCause() != null ? t.getCause() : t;
                recordLinkage(cause);
                System.err.println("W/SpiderHost: Init.init 失败 jar="
                        + jarKey + ": " + cause);
            }
        }
        // 王二小 jar 的 Init.init 后 context() 仍为 null（内部校验
        // 提前返回或无匹配重载），DexNative 静态块直接 NPE。兜底：
        // 反射把 Init 的静态 Context/Application 字段注入宿主实例。
        try {
            for (java.lang.reflect.Field field
                    : initClass.getDeclaredFields()) {
                if (!java.lang.reflect.Modifier.isStatic(
                            field.getModifiers())
                        || !field.getType().isAssignableFrom(
                                application.getClass())) {
                    continue;
                }
                field.setAccessible(true);
                if (field.get(null) == null) {
                    field.set(null, application);
                    System.err.println("I/SpiderHost: Init 字段注入 "
                            + field.getName() + " jar=" + jarKey);
                }
            }
        } catch (Throwable t) {
            System.err.println("W/SpiderHost: Init 字段注入失败 jar="
                    + jarKey + ": " + t);
        }
        System.err.println("I/SpiderHost: Init.init invoked=" + invoked
                + " jar=" + jarKey);
    }

    public static String invokeSpider(String handle, String payload) {
        SpiderEntry entry = SPIDERS.get(handle);
        if (entry == null) {
            throw new RuntimeException("invokeSpider: 未知句柄 " + handle
                    + "（已销毁或 JVM 重启）");
        }
        try {
            touchJar(entry.jarPath);
            lastSpiderHandle = handle;
            JSONObject json = new JSONObject(payload);
            String method = json.optString("method", "");
            JSONArray args = json.optJSONArray("args");
            if (args == null) args = new JSONArray();
            String result = dispatch(entry.spider, method, args);
            return result == null ? "" : result;
        } catch (Throwable t) {
            throw wrap("invokeSpider", t);
        }
    }

    private static String dispatch(Spider spider, String method, JSONArray args)
            throws Exception {
        if ("homeContent".equals(method)) {
            return spider.homeContent(args.optBoolean(0, true));
        } else if ("homeVideoContent".equals(method)) {
            return spider.homeVideoContent();
        } else if ("categoryContent".equals(method)) {
            HashMap<String, String> extend = new HashMap<String, String>();
            JSONObject extendJson = args.optJSONObject(3);
            if (extendJson != null) {
                for (Map.Entry<String, Object> e : extendJson.toMap().entrySet()) {
                    extend.put(e.getKey(),
                            e.getValue() == null ? "" : String.valueOf(e.getValue()));
                }
            }
            return spider.categoryContent(
                    args.optString(0, ""), args.optString(1, "1"),
                    args.optBoolean(2, false), extend);
        } else if ("detailContent".equals(method)) {
            return spider.detailContent(stringList(args.optJSONArray(0)));
        } else if ("searchContent".equals(method)) {
            if (args.length() >= 3) {
                return spider.searchContent(args.optString(0, ""),
                        args.optBoolean(1, false), args.optString(2, "1"));
            }
            return spider.searchContent(args.optString(0, ""),
                    args.optBoolean(1, false));
        } else if ("playerContent".equals(method)) {
            return spider.playerContent(args.optString(0, ""),
                    args.optString(1, ""), stringList(args.optJSONArray(2)));
        } else if ("liveContent".equals(method)) {
            return spider.liveContent(args.optString(0, ""));
        } else if ("manualVideoCheck".equals(method)) {
            return String.valueOf(spider.manualVideoCheck());
        } else if ("isVideoFormat".equals(method)) {
            return String.valueOf(spider.isVideoFormat(args.optString(0, "")));
        }
        throw new IllegalArgumentException("invokeSpider: 未知方法 " + method);
    }

    private static List<String> stringList(JSONArray array) {
        List<String> list = new ArrayList<String>();
        if (array != null) {
            for (int i = 0; i < array.length(); i++) {
                list.add(array.optString(i, ""));
            }
        }
        return list;
    }

    public static String destroySpider(String handle, String arg2) {
        SpiderEntry entry = SPIDERS.remove(handle);
        if (entry != null) {
            try {
                entry.spider.destroy();
            } catch (Throwable t) {
                recordLinkage(t);
                System.err.println("W/SpiderHost: destroy 异常 "
                        + entry.className + ": " + t);
            } finally {
                releaseLoaderIfUnused(entry.jarPath);
            }
        }
        return "ok";
    }

    private static void releaseLoaderIfUnused(String jarKey) {
        for (SpiderEntry entry : SPIDERS.values()) {
            if (jarKey.equals(entry.jarPath)) return;
        }
        INITED_JARS.remove(jarKey);
        RECENT_JARS.remove(jarKey);
        ClassLoader loader = LOADERS.remove(jarKey);
        if (loader != null) {
            PROXY_METHODS.remove(loader);
            closeLoaderQuietly(loader);
        }
    }

    private static void closeLoaderQuietly(ClassLoader loader) {
        if (loader instanceof java.io.Closeable) {
            try { ((java.io.Closeable) loader).close(); } catch (Exception ignored) { }
        }
    }

    private static void touchJar(String jarKey) {
        if (jarKey == null || jarKey.isEmpty()) return;
        RECENT_JARS.remove(jarKey);
        RECENT_JARS.addFirst(jarKey);
    }

    // ---- 本地代理分发 ----

    /**
     * CspProxyServer 收到 /proxy 请求后的宿主分发入口：
     * 1. 若 do 参数匹配某活跃 Spider 的简单类名（忽略大小写），先试该实例 proxy(params)；
     * 2. 按最近使用顺序在活跃 jar 的 classloader 中调用 Proxy.proxy(params) / ProxyOrigin.proxy(params)；
     * 3. 仍未处理时，兜底试最近一次调用的 Spider 实例 proxy(params)。
     */
    static Object[] invokeProxy(Map<String, String> params) {
        String doVal = params.get("do");
        if (doVal != null && !doVal.isEmpty()) {
            for (SpiderEntry entry : SPIDERS.values()) {
                if (simpleClassName(entry.className).equalsIgnoreCase(doVal)) {
                    Object[] res = trySpiderProxy(entry.spider, params);
                    if (res != null) return res;
                }
            }
        }

        LinkedHashSet<String> orderedJars = new LinkedHashSet<String>();
        for (String jarKey : RECENT_JARS) orderedJars.add(jarKey);
        for (String jarKey : LOADERS.keySet()) orderedJars.add(jarKey);
        for (String jarKey : orderedJars) {
            ClassLoader loader = LOADERS.get(jarKey);
            if (loader == null) continue;
            Object[] res = tryJarStaticProxy(loader, params);
            if (res != null) return res;
        }

        String last = lastSpiderHandle;
        if (last != null) {
            SpiderEntry entry = SPIDERS.get(last);
            if (entry != null) {
                Object[] res = trySpiderProxy(entry.spider, params);
                if (res != null) return res;
            }
        }
        return null;
    }

    private static String simpleClassName(String full) {
        if (full == null) return "";
        int dot = full.lastIndexOf('.');
        return dot >= 0 ? full.substring(dot + 1) : full;
    }

    private static Object[] trySpiderProxy(Spider spider, Map<String, String> params) {
        try {
            Object[] res = spider.proxy(params);
            if (res != null && res.length > 0) return res;
        } catch (Throwable t) {
            System.err.println("W/SpiderHost: spider.proxy failed "
                    + spider.getClass().getName() + ": " + t);
        }
        return null;
    }

    private static Object[] tryJarStaticProxy(ClassLoader loader, Map<String, String> params) {
        Method[] methods = PROXY_METHODS.get(loader);
        if (methods == null) {
            List<Method> found = new ArrayList<Method>(2);
            for (String proxyClassName : new String[] {
                    "com.github.catvod.spider.Proxy",
                    "com.github.catvod.spider.ProxyOrigin"}) {
                Class<?> cls = loadClassQuietly(loader, proxyClassName);
                if (cls == null) continue;
                try {
                    Method m = cls.getMethod("proxy", Map.class);
                    if (Modifier.isStatic(m.getModifiers())) {
                        found.add(m);
                    }
                } catch (NoSuchMethodException ignored) {
                } catch (Throwable ignored) { }
            }
            methods = found.isEmpty() ? NO_PROXY_METHODS : found.toArray(new Method[0]);
            PROXY_METHODS.put(loader, methods);
        }
        for (Method m : methods) {
            try {
                Object ret = m.invoke(null, params);
                if (ret instanceof Object[] && ((Object[]) ret).length > 0) {
                    return (Object[]) ret;
                }
            } catch (Throwable t) {
                Throwable cause = t instanceof java.lang.reflect.InvocationTargetException
                        && t.getCause() != null ? t.getCause() : t;
                System.err.println("W/SpiderHost: " + m.getDeclaringClass().getName()
                        + ".proxy failed: " + cause);
            }
        }
        return null;
    }

    private static Class<?> loadClassQuietly(ClassLoader loader, String name) {
        Boolean prevSuppress = SUPPRESS_MISSING.get();
        SUPPRESS_MISSING.set(Boolean.TRUE);
        try {
            return Class.forName(name, true, loader);
        } catch (Throwable ignored) {
            return null;
        } finally {
            if (prevSuppress == null) SUPPRESS_MISSING.remove();
            else SUPPRESS_MISSING.set(prevSuppress);
        }
    }

    // ---- 网盘 Cookie / Token 桥接同步 ----

    /**
     * 把宿主 AppStore 已登录的网盘凭据同步到 CSP 沙盒：
     * - 标准文本文件（external/TV/、external/、files/TV/、files/、external/AiWex/）：
     *   quark_cookie.txt / uc_cookie.txt / baidu.txt / 115_cookie.txt / aliyun.txt / token.txt
     * - SharedPreferences（全局 prefers + NewWexFnw_preferences，以及已建 jar 的独立 shared_prefs）
     * 严禁在日志中输出明文凭据，仅记录已同步的 provider 名称。
     */
    public static String syncCloudCookies(String jsonPayload, String ignored) {
        try {
            String trimmed = jsonPayload == null ? "" : jsonPayload.trim();
            if (trimmed.isEmpty()) return "ok";
            JSONObject obj = new JSONObject(trimmed);
            List<String> updatedProviders = new ArrayList<String>();
            Iterator<String> keys = obj.keys();
            while (keys.hasNext()) {
                String provider = keys.next();
                String val = obj.optString(provider, "");
                if (val == null) val = "";
                if (val.isEmpty()) {
                    CLOUD_SECRETS.remove(provider);
                    CLEARED_CLOUD_PROVIDERS.add(provider);
                } else {
                    CLOUD_SECRETS.put(provider, val);
                    CLEARED_CLOUD_PROVIDERS.remove(provider);
                    updatedProviders.add(provider);
                }
                writeCloudCookieFiles(provider, val);
            }

            File dataDir = Environment.getDataDirectory();
            applyCloudCookiesToPrefsDir(new File(dataDir, "shared_prefs"));
            File jarsRoot = new File(dataDir, "jars");
            File[] jarDirs = jarsRoot.listFiles();
            if (jarDirs != null) {
                for (File jarDir : jarDirs) {
                    if (jarDir.isDirectory()) {
                        applyCloudCookiesToPrefsDir(new File(jarDir, "shared_prefs"));
                    }
                }
            }
            System.err.println("I/SpiderHost: syncCloudCookies providers=" + updatedProviders);
            return "ok";
        } catch (Throwable t) {
            throw wrap("syncCloudCookies", t);
        }
    }

    private static void writeCloudCookieFiles(String provider, String value) {
        String[] fileNames;
        if ("quark".equals(provider)) {
            fileNames = new String[] { "quark_cookie.txt", "quark.txt" };
        } else if ("uc".equals(provider)) {
            fileNames = new String[] { "uc_cookie.txt", "uc.txt" };
        } else if ("baidu".equals(provider)) {
            fileNames = new String[] { "baidu.txt", "baidu_cookie.txt" };
        } else if ("pan115".equals(provider)) {
            fileNames = new String[] { "115_cookie.txt", "115.txt" };
        } else if ("aliyun".equals(provider)) {
            fileNames = new String[] { "aliyun.txt", "token.txt", "ali_token.txt" };
        } else {
            return;
        }
        File extRoot = Environment.getExternalStorageDirectory();
        File filesRoot = com.github.catvod.utils.Path.files();
        File[] targetDirs = new File[] {
                new File(extRoot, "TV"),
                extRoot,
                new File(extRoot, "AiWex"),
                new File(filesRoot, "TV"),
                filesRoot
        };
        for (File dir : targetDirs) {
            for (String fn : fileNames) {
                File f = new File(dir, fn);
                if (value == null || value.isEmpty()) {
                    if (f.exists()) f.delete();
                } else {
                    com.github.catvod.utils.Path.write(f, value);
                }
            }
        }
    }

    /**
     * iOS 平台适配：王二小系 jar 的网盘多线程代理默认走 Go 守护进程
     * （下载 Android 二进制/.so 后本地起服务，见 GoProxyManager），iOS 上
     * 无法执行，play 会直接报「Go 多线程未在启动阶段初始化完成」。
     * 该 jar 自带纯 Java 实现（merge/j 本地 ServerSocket + /chunk 分片代理），
     * 由 SharedPreferences 键 pan.thread_proxy_mode=java|go 切换
     * （NewWexFnw_preferences，merge/e0/l.b() 每次 play 现读）。
     * 宿主在建源前强制写 java：功能等价（多连接 Range 分片），不降级；
     * jar 内配置页若被用户改回 go，下次建源仍会被纠正，因为 go 在 iOS 必失败。
     */
    private static void applyIosPanThreadProxyMode(File prefsDir) {
        try {
            FileSharedPreferences wexPrefs =
                    FileSharedPreferences.forName(prefsDir, "NewWexFnw_preferences");
            String current = wexPrefs.getString("pan.thread_proxy_mode", "");
            if (!"java".equalsIgnoreCase(current)) {
                wexPrefs.edit().putString("pan.thread_proxy_mode", "java").commit();
                System.err.println("I/SpiderHost: pan.thread_proxy_mode "
                        + (current == null || current.isEmpty() ? "(default go)" : current)
                        + " -> java (iOS 无 Go 守护进程，走 jar 内纯 Java 多线程代理)");
            }
        } catch (Throwable t) {
            System.err.println("W/SpiderHost: applyIosPanThreadProxyMode failed: " + t);
        }
    }

    private static void applyCloudCookiesToPrefsDir(File prefsDir) {
        if (CLOUD_SECRETS.isEmpty() && CLEARED_CLOUD_PROVIDERS.isEmpty()) return;
        if (CLOUD_SECRETS.isEmpty() && !prefsDir.exists()) return;
        FileSharedPreferences prefers = FileSharedPreferences.forName(prefsDir, "prefers");
        FileSharedPreferences wexPrefs = FileSharedPreferences.forName(prefsDir, "NewWexFnw_preferences");
        android.content.SharedPreferences.Editor pEd = prefers.edit();
        android.content.SharedPreferences.Editor wEd = wexPrefs.edit();
        boolean changed = false;

        changed |= syncPrefKey(pEd, wEd, "quark", "quark_cookie", "Wex_quark_cookie");
        changed |= syncPrefKey(pEd, wEd, "uc", "uc_cookie", "Wex_ucpan_cookie");
        changed |= syncPrefKey(pEd, wEd, "baidu", "baidu_cookie", "Wex_baidu_cookie");
        changed |= syncPrefKey(pEd, wEd, "pan115", "115_cookie", "Wex_pan115_cookie");
        changed |= syncPrefKey(pEd, wEd, "aliyun", "ali_token", "Wex_ali_token");

        if (changed) {
            pEd.commit();
            wEd.commit();
        }
    }

    private static boolean syncPrefKey(android.content.SharedPreferences.Editor pEd,
                                       android.content.SharedPreferences.Editor wEd,
                                       String provider,
                                       String prefersKey,
                                       String wexKey) {
        String value = CLOUD_SECRETS.get(provider);
        if (value != null && !value.isEmpty()) {
            pEd.putString(prefersKey, value);
            wEd.putString(wexKey, value);
            return true;
        }
        if (CLEARED_CLOUD_PROVIDERS.contains(provider)) {
            pEd.remove(prefersKey);
            wEd.remove(wexKey);
            return true;
        }
        return false;
    }

    /** destroySpider 别名（任务契约名）。 */
    public static String destroy(String handle, String arg2) {
        return destroySpider(handle, arg2);
    }

    // ---- dex 转换 ----

    public static String convertDex(String spiderJar, String payload) {
        long started = System.currentTimeMillis();
        try {
            String output;
            List<String> dexEntries = null;
            String trimmed = payload == null ? "" : payload.trim();
            if (trimmed.startsWith("{")) {
                JSONObject json = new JSONObject(trimmed);
                output = json.optString("output", "");
                JSONArray entries = json.optJSONArray("dexEntries");
                if (entries != null && entries.length() > 0) {
                    dexEntries = stringList(entries);
                }
            } else {
                output = trimmed;
            }
            if (output.isEmpty()) {
                throw new IllegalArgumentException("convertDex: output 为空");
            }
            File outputFile = new File(output);
            DexConvert.Stats stats = DexConvert.convert(
                    new File(spiderJar), dexEntries, outputFile);
            JSONObject result = new JSONObject();
            result.put("output", outputFile.getAbsolutePath());
            result.put("dexCount", stats.dexCount);
            result.put("classCount", stats.classCount);
            result.put("conflictCount", stats.conflictCount);
            result.put("assetCount", stats.assetCount);
            result.put("stackGuardedMethods", stats.stackGuardedMethods);
            result.put("elapsedMs", System.currentTimeMillis() - started);
            return result.toString();
        } catch (Throwable t) {
            throw wrap("convertDex", t);
        }
    }

    // ---- 缺失统计 ----

    public static String missingClassReport(String arg1, String arg2) {
        List<Map.Entry<String, AtomicInteger>> entries =
                new ArrayList<Map.Entry<String, AtomicInteger>>(MISSING.entrySet());
        Collections.sort(entries,
                new Comparator<Map.Entry<String, AtomicInteger>>() {
                    @Override public int compare(
                            Map.Entry<String, AtomicInteger> a,
                            Map.Entry<String, AtomicInteger> b) {
                        return b.getValue().get() - a.getValue().get();
                    }
                });
        JSONArray report = new JSONArray();
        for (Map.Entry<String, AtomicInteger> e : entries) {
            String key = e.getKey();
            int sep = key.indexOf(':');
            JSONObject item = new JSONObject();
            try {
                item.put("kind", sep < 0 ? "class" : key.substring(0, sep));
                item.put("name", sep < 0 ? key : key.substring(sep + 1));
                item.put("count", e.getValue().get());
            } catch (Exception ignored) { }
            report.put(item);
        }
        return report.toString();
    }

    public static String resetMissingReport(String arg1, String arg2) {
        MISSING.clear();
        return "ok";
    }

    static void recordMissing(String kind, String name) {
        if (name == null || name.isEmpty()) return;
        String key = kind + ":" + name;
        AtomicInteger counter = MISSING.get(key);
        if (counter == null) {
            counter = new AtomicInteger(0);
            AtomicInteger raced = MISSING.putIfAbsent(key, counter);
            if (raced != null) counter = raced;
        }
        counter.incrementAndGet();
    }

    /** 从链接错误提取缺失类/方法并记统计（invoke/create 失败路径）。 */
    private static void recordLinkage(Throwable t) {
        Throwable current = t;
        while (current != null) {
            if (current instanceof TrackedClassNotFoundException) {
                // 已由 TrackingClassLoader.loadClass 记过一次，跳过避免重复计数。
                return;
            } else if (current instanceof NoClassDefFoundError) {
                if (!(current.getCause() instanceof TrackedClassNotFoundException)) {
                    String msg = current.getMessage();
                    recordMissing("class",
                            msg == null ? "?" : msg.replace('/', '.'));
                }
            } else if (current instanceof ClassNotFoundException) {
                recordMissing("class", current.getMessage());
            } else if (current instanceof NoSuchMethodError) {
                recordMissing("method", current.getMessage());
            } else if (current instanceof NoSuchFieldError) {
                recordMissing("field", current.getMessage());
            } else if (current instanceof UnsatisfiedLinkError) {
                recordMissing("native", current.getMessage());
            }
            current = current.getCause();
        }
    }

    private static RuntimeException wrap(String stage, Throwable t) {
        recordLinkage(t);
        if (t instanceof RuntimeException
                && t.getMessage() != null
                && t.getMessage().startsWith(stage + ":")) {
            return (RuntimeException) t;
        }
        StringBuilder sb = new StringBuilder(stage).append(": ");
        Throwable current = t;
        boolean first = true;
        while (current != null) {
            if (!first) sb.append(" <- ");
            first = false;
            sb.append(current.getClass().getName());
            if (current.getMessage() != null) {
                sb.append(": ").append(current.getMessage());
            }
            current = current.getCause();
        }
        return new RuntimeException(sb.toString(), t);
    }

    private static String md5Hex(String text) {
        try {
            MessageDigest digest = MessageDigest.getInstance("MD5");
            byte[] bytes = digest.digest(text.getBytes(StandardCharsets.UTF_8));
            StringBuilder sb = new StringBuilder();
            for (byte b : bytes) sb.append(String.format("%02x", b & 0xff));
            return sb.toString();
        } catch (Exception e) {
            return String.valueOf(text.hashCode());
        }
    }
}

package com.marcomovie.host;

import android.os.Environment;

import com.github.catvod.crawler.Spider;
import com.googlecode.d2j.dex.Dex2jar;

import org.json.JSONArray;
import org.json.JSONObject;
import org.objectweb.asm.ClassReader;
import org.objectweb.asm.ClassVisitor;
import org.objectweb.asm.ClassWriter;
import org.objectweb.asm.MethodVisitor;
import org.objectweb.asm.Opcodes;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.URL;
import java.net.URLClassLoader;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;
import java.util.jar.JarEntry;
import java.util.jar.JarFile;
import java.util.jar.JarOutputStream;
import java.util.zip.ZipEntry;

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
 * 每源一个 Spider 实例；最后一个句柄销毁时关闭 loader，JVM 永不销毁。
 */
public final class SpiderHost {

    private SpiderHost() { }

    // ---- 注册表 ----

    private static final class SpiderEntry {
        final Spider spider;
        final String className;
        final TrackingClassLoader loader;

        SpiderEntry(Spider spider, String className, TrackingClassLoader loader) {
            this.spider = spider;
            this.className = className;
            this.loader = loader;
        }
    }

    /** 记录缺失类的插件 loader（父=host loader）。 */
    private static final class TrackingClassLoader extends URLClassLoader {
        final String jarPath;

        TrackingClassLoader(String jarPath) throws IOException {
            super(new URL[] {new File(jarPath).toURI().toURL()}, SpiderHost.class.getClassLoader());
            this.jarPath = jarPath;
        }

        Class<?> optionalInit() throws ClassNotFoundException {
            // 宿主主动探查可选入口，不计入插件缺失类统计；其依赖仍走下方跟踪。
            return super.loadClass("com.github.catvod.spider.Init", false);
        }

        @Override protected Class<?> loadClass(String name, boolean resolve)
                throws ClassNotFoundException {
            try {
                return super.loadClass(name, resolve);
            } catch (ClassNotFoundException e) {
                recordMissing("class", name);
                throw e;
            }
        }
    }

    private static final ConcurrentHashMap<String, SpiderEntry> SPIDERS =
            new ConcurrentHashMap<String, SpiderEntry>();
    private static final Map<String, TrackingClassLoader> LOADERS = new HashMap<>();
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
        return "ok";
    }

    public static String ping(String arg1, String arg2) {
        return "ok";
    }

    public static synchronized String createSpider(String convertedJar, String payload) {
        TrackingClassLoader loader = null;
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
            loader = LOADERS.get(jarKey);
            boolean firstUse = loader == null;
            if (firstUse) {
                loader = new TrackingClassLoader(jarKey);
                LOADERS.put(jarKey, loader);
            }
            Class<?> clazz = Class.forName(className, true, loader);
            Object instance = clazz.getDeclaredConstructor().newInstance();
            if (!(instance instanceof Spider)) {
                throw new IllegalArgumentException("createSpider: " + className
                        + " 未继承 com.github.catvod.crawler.Spider");
            }
            Spider spider = (Spider) instance;
            File spiderWorkDir = workDir != null && !workDir.isEmpty()
                    ? new File(workDir)
                    : new File(Environment.getDataDirectory(),
                            "jars/" + md5Hex(jarKey));
            File assets = assetsDir != null && !assetsDir.isEmpty()
                    ? new File(assetsDir)
                    : new File(jarFile.getParentFile(), "assets");
            HostContext context = new HostContext(spiderWorkDir,
                    assets.isDirectory() ? assets : null, loader);
            HostApplication application = new HostApplication(context);
            if (firstUse) initPlugin(loader, application);
            spider.init(application, ext == null ? "" : ext);
            String handle = "spider-" + HANDLE_SEQ.incrementAndGet();
            SPIDERS.put(handle, new SpiderEntry(spider, className, loader));
            return handle;
        } catch (Throwable t) {
            if (loader != null) closeIfUnused(loader);
            throw wrap("createSpider", t);
        }
    }

    // create / destroy 持同一把锁，直接以存活句柄为准，避免维护第二份引用计数。
    private static void closeIfUnused(TrackingClassLoader loader) {
        for (SpiderEntry entry : SPIDERS.values()) {
            if (entry.loader == loader) return;
        }
        LOADERS.remove(loader.jarPath);
        try {
            loader.close();
        } catch (IOException e) {
            System.err.println("W/SpiderHost: 关闭插件 jar 失败: " + e);
        }
    }

    /**
     * 调用插件的 com.github.catvod.spider.Init.init(Context)（若存在）。
     * 牛虎/潇洒等 jar 的 Spider 方法经 Init.context() 取全局 Application
     * （getFilesDir 等），宿主不调 init 则 context() 为 null 直接 NPE；
     * TVBox 宿主同样在加载 jar 时调它。每 jar 只调一次，失败只记录不阻断
     * 建源（无 Init 的 jar 或 init 内部降级失败时 Spider 可能仍可用）。
     */
    private static void initPlugin(TrackingClassLoader loader, HostApplication application) {
        try {
            Class<?> initClass = loader.optionalInit();
            java.lang.reflect.Method init = initClass.getMethod(
                    "init", android.content.Context.class);
            init.invoke(null, application);
            System.err.println("I/SpiderHost: Init.init ok jar=" + loader.jarPath);
        } catch (ClassNotFoundException | NoSuchMethodException e) {
            // 无 Init 的 jar：正常路径，不记缺失统计
        } catch (Throwable t) {
            Throwable cause = t instanceof java.lang.reflect.InvocationTargetException
                    && t.getCause() != null ? t.getCause() : t;
            recordLinkage(cause);
            System.err.println("W/SpiderHost: Init.init 失败 jar=" + loader.jarPath
                    + ": " + cause);
        }
    }

    public static String invokeSpider(String handle, String payload) {
        SpiderEntry entry = SPIDERS.get(handle);
        if (entry == null) {
            throw new RuntimeException("invokeSpider: 未知句柄 " + handle
                    + "（已销毁或 JVM 重启）");
        }
        try {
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

    public static synchronized String destroySpider(String handle, String arg2) {
        SpiderEntry entry = SPIDERS.remove(handle);
        if (entry != null) {
            try {
                entry.spider.destroy();
            } catch (Throwable t) {
                recordLinkage(t);
                System.err.println("W/SpiderHost: destroy 异常 "
                        + entry.className + ": " + t);
            } finally {
                closeIfUnused(entry.loader);
            }
        }
        return "ok";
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
            File jarFile = new File(spiderJar);
            if (!jarFile.isFile()) {
                throw new IllegalArgumentException(
                        "convertDex: jar 不存在: " + spiderJar);
            }
            File outputFile = new File(output);
            File parent = outputFile.getParentFile();
            if (parent != null && !parent.exists()) parent.mkdirs();

            int dexCount = 0;
            int classCount = 0;
            int conflictCount = 0;
            int assetCount = 0;
            Set<String> written = new HashSet<String>();
            File tmpOut = new File(parent, outputFile.getName() + ".tmp");
            JarOutputStream jos = new JarOutputStream(
                    new FileOutputStream(tmpOut));
            try {
                JarFile jar = new JarFile(jarFile);
                try {
                    if (dexEntries == null) {
                        dexEntries = new ArrayList<String>();
                        java.util.Enumeration<JarEntry> e = jar.entries();
                        while (e.hasMoreElements()) {
                            String name = e.nextElement().getName();
                            if (name.matches("classes[0-9]*\\.dex")) {
                                dexEntries.add(name);
                            }
                        }
                        Collections.sort(dexEntries);
                    }
                    if (dexEntries.isEmpty()) {
                        throw new IllegalArgumentException(
                                "convertDex: jar 内无 dex 条目（非 CSP jar？）: "
                                        + spiderJar);
                    }
                    for (String dexName : dexEntries) {
                        ZipEntry dexEntry = jar.getEntry(dexName);
                        if (dexEntry == null) {
                            throw new IllegalArgumentException(
                                    "convertDex: dex 条目不存在: " + dexName);
                        }
                        byte[] dexBytes = readAll(jar.getInputStream(dexEntry));
                        File tmpJar = File.createTempFile(
                                "mm-dex2jar-", ".jar", parent);
                        try {
                            Dex2jar.from(new CompatibleDexReader(dexBytes)).to(tmpJar.toPath());
                            dexCount++;
                            JarFile converted = new JarFile(tmpJar);
                            try {
                                java.util.Enumeration<JarEntry> ce =
                                        converted.entries();
                                while (ce.hasMoreElements()) {
                                    JarEntry entry = ce.nextElement();
                                    String name = entry.getName();
                                    if (entry.isDirectory()
                                            || !name.endsWith(".class")) {
                                        continue;
                                    }
                                    if (!written.add(name)) {
                                        conflictCount++;
                                        continue;
                                    }
                                    byte[] classBytes = readAll(
                                            converted.getInputStream(entry));
                                    classBytes = fixFrames(classBytes);
                                    jos.putNextEntry(new JarEntry(name));
                                    jos.write(classBytes);
                                    jos.closeEntry();
                                    classCount++;
                                }
                            } finally {
                                converted.close();
                            }
                        } finally {
                            tmpJar.delete();
                        }
                    }
                    // assets/ 原样拷贝（AssetManager classpath 回退）
                    java.util.Enumeration<JarEntry> e = jar.entries();
                    while (e.hasMoreElements()) {
                        JarEntry entry = e.nextElement();
                        String name = entry.getName();
                        if (entry.isDirectory() || !name.startsWith("assets/")
                                || !written.add(name)) {
                            continue;
                        }
                        jos.putNextEntry(new JarEntry(name));
                        jos.write(readAll(jar.getInputStream(entry)));
                        jos.closeEntry();
                        assetCount++;
                    }
                } finally {
                    jar.close();
                }
            } finally {
                jos.close();
            }
            try {
                Files.move(tmpOut.toPath(), outputFile.toPath(),
                        java.nio.file.StandardCopyOption.REPLACE_EXISTING,
                        java.nio.file.StandardCopyOption.ATOMIC_MOVE);
            } catch (Exception atomicFailed) {
                Files.move(tmpOut.toPath(), outputFile.toPath(),
                        java.nio.file.StandardCopyOption.REPLACE_EXISTING);
            }
            JSONObject stats = new JSONObject();
            stats.put("output", outputFile.getAbsolutePath());
            stats.put("dexCount", dexCount);
            stats.put("classCount", classCount);
            stats.put("conflictCount", conflictCount);
            stats.put("assetCount", assetCount);
            stats.put("elapsedMs", System.currentTimeMillis() - started);
            return stats.toString();
        } catch (Throwable t) {
            throw wrap("convertDex", t);
        }
    }

    /**
     * ASM COMPUTE_FRAMES 重写：修 dex2jar 产物 invokedynamic 缺 stackmap
     * （预验证确认必需）。必须用不带 reader 的 ClassWriter 构造器；
     * getCommonSuperClass 失败回退 Object（插件/android 类不在 host loader）。
     */
    private static byte[] fixFrames(byte[] classBytes) {
        ClassReader reader = new ClassReader(classBytes);
        ClassWriter writer = new ClassWriter(ClassWriter.COMPUTE_FRAMES) {
            @Override protected String getCommonSuperClass(String type1,
                                                           String type2) {
                try {
                    return super.getCommonSuperClass(type1, type2);
                } catch (Throwable t) {
                    return "java/lang/Object";
                }
            }
        };
        ClassVisitor visitor = new ClassVisitor(Opcodes.ASM9, writer) {
            @Override public void visit(int version, int access, String name, String signature,
                                        String superName, String[] interfaces) {
                // DEX 035 也可含接口默认方法，dex2jar 默认写成 Java 6 会被 JVM 拒绝。
                if ((access & Opcodes.ACC_INTERFACE) != 0) {
                    version = Math.max(version, Opcodes.V1_8);
                }
                super.visit(version, access, name, signature, superName, interfaces);
            }

            @Override public MethodVisitor visitMethod(int access, String name, String descriptor,
                                                       String signature, String[] exceptions) {
                MethodVisitor method = super.visitMethod(access, name, descriptor, signature, exceptions);
                return new MethodVisitor(Opcodes.ASM9, method) {
                    @Override public void visitMethodInsn(int opcode, String owner, String name,
                                                          String descriptor, boolean isInterface) {
                        // 算法名可能在运行时拼接。只转发单参调用，保留指定 provider 的重载。
                        if (opcode == Opcodes.INVOKESTATIC && "javax/crypto/Cipher".equals(owner)
                                && "getInstance".equals(name)
                                && "(Ljava/lang/String;)Ljavax/crypto/Cipher;".equals(descriptor)) {
                            owner = "com/marcomovie/host/CipherCompat";
                        }
                        super.visitMethodInsn(opcode, owner, name, descriptor, isInterface);
                    }
                };
            }
        };
        reader.accept(visitor, ClassReader.EXPAND_FRAMES);
        return writer.toByteArray();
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
            // ClassNotFoundException 在 loader 中已记录（含插件自行捕获的探针）。
            // JVM 将它包成 NoClassDefFoundError 时仍是同一次查找。
            if (current instanceof NoClassDefFoundError
                    && !(current.getCause() instanceof ClassNotFoundException)) {
                String msg = current.getMessage();
                recordMissing("class",
                        msg == null ? "?" : msg.replace('/', '.'));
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

    private static byte[] readAll(InputStream in) throws Exception {
        try {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buffer = new byte[8192];
            int len;
            while ((len = in.read(buffer)) != -1) out.write(buffer, 0, len);
            return out.toByteArray();
        } finally {
            in.close();
        }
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

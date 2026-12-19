// JNI C 桥实现：JNI_CreateJavaVM 起 OpenJDK Zero，调用 SpiderHost 静态方法。
// 仅 MM_CSP_JVM 开启时编译（project.yml CSP JVM 块注入
// GCC_PREPROCESSOR_DEFINITIONS）；降级剥离时本文件为空。
#ifdef MM_CSP_JVM
#include "JvmBridge.h"
#include "jni.h"
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <pthread.h>
#include <errno.h>
#include <dlfcn.h>
#include <sys/mman.h>

// ---- mprotect 可执行页降级（CodeCache 点火修复，2026-12-18 实测）----
// ios-tools 的 OpenJDK Zero 快照缺 Nucleus jdk-mobile 的 os_bsd.cpp
// 补丁（code cache 改 RW commit）：HotSpot 初始化 CodeCache 时
// os::pd_commit_memory(exec=true) 对 PROT_NONE 预留区 mprotect RWX，
// iOS/模拟器无 JIT entitlement 且映射未带 MAP_JIT，内核一律
// EACCES，于是 JNI_CreateJavaVM 在初始化期退出
// "Could not reserve enough space in CodeCache (160K)"。
// VM options（-Xint/-XX:-UseCompiler/-XX:-SegmentedCodeCache/
// InitialCodeCacheSize 极小/UseCodeCacheFlushing）与 ad-hoc 签名带
// allow-jit/allow-unsigned-executable-memory entitlements 均无效
// （模拟器 harness 逐项实测）；hardened runtime 签名在模拟器直接
// DYLD 崩溃。Zero 纯解释、从不执行 CodeCache 内容，RW 足够。
// 本文件定义 mprotect 拦截主二进制内静态链入代码（HotSpot）的
// 调用：带 PROT_EXEC 的请求被拒时去掉 EXEC 重试；成功路径与
// 非 EXEC 请求原样透传。动态框架（mpv/Python 等）经两级命名空间
// 绑定 libSystem，不受影响。
static int (*g_real_mprotect)(void *, size_t, int) = NULL;
static pthread_once_t g_mprotect_once = PTHREAD_ONCE_INIT;
static void resolve_real_mprotect(void) {
    g_real_mprotect =
        (int (*)(void *, size_t, int))dlsym(RTLD_NEXT, "mprotect");
}
int mprotect(void *addr, size_t len, int prot) {
    pthread_once(&g_mprotect_once, resolve_real_mprotect);
    if (!g_real_mprotect) { errno = ENOSYS; return -1; }
    int rc = g_real_mprotect(addr, len, prot);
    if (rc != 0 && (prot & PROT_EXEC)) {
        int saved = errno;
        if (g_real_mprotect(addr, len, prot & ~PROT_EXEC) == 0) {
            fprintf(stderr,
                    "CSP mprotect RWX 被拒 (errno=%d)，降级 RW len=%zu\n",
                    saved, len);
            return 0;
        }
        errno = saved;
    }
    return rc;
}

// OpenJDK.xcframework 的 symbol_keeper.o：调用它强制保留
// libjava/libnet/libnio/libzip/libjimage 的静态 JNI 注册符号，
// 必须在 JNI_CreateJavaVM 之前调用（scripts/openjdk-接入说明.md）。
extern void loadfunctions(void);

// ---- name-bound JNI native 保活 ----
// libnet 等静态库里一批 native 方法不走 RegisterNatives，而是
// HotSpot 首次调用时按 Java_<类>_<方法> 符号名在主二进制里
// dlsym 绑定；symbol_keeper 的 loadfunctions 只保住注册型符号，
// 这批对象文件没人引用就被链接器丢弃，调用时抛
// UnsatisfiedLinkError（2026-12-19 模拟器 homeContent 实测：
// Inet6AddressImpl.lookupAllHostAddr，DNS 解析第一步）。
// 下表为 libsim.a 与 App 二进制符号差集的全部 26 个 name-bound
// native（Inet4/6AddressImpl、NetworkInterface、sun.net、
// Console）；取地址引用强制拉入对应对象文件。换 OpenJDK 快照时
// 须重算差集（strings libsim.a | grep _Java_ 与 nm App 对比）。
#define MM_KEEP_JNI_SYMBOL(name) extern char name; 
MM_KEEP_JNI_SYMBOL(Java_java_io_Console_ttyStatus)
MM_KEEP_JNI_SYMBOL(Java_java_net_Inet4AddressImpl_getHostByAddr)
MM_KEEP_JNI_SYMBOL(Java_java_net_Inet4AddressImpl_getLocalHostName)
MM_KEEP_JNI_SYMBOL(Java_java_net_Inet4AddressImpl_isReachable0)
MM_KEEP_JNI_SYMBOL(Java_java_net_Inet4AddressImpl_lookupAllHostAddr)
MM_KEEP_JNI_SYMBOL(Java_java_net_Inet6AddressImpl_getHostByAddr)
MM_KEEP_JNI_SYMBOL(Java_java_net_Inet6AddressImpl_getLocalHostName)
MM_KEEP_JNI_SYMBOL(Java_java_net_Inet6AddressImpl_isReachable0)
MM_KEEP_JNI_SYMBOL(Java_java_net_Inet6AddressImpl_lookupAllHostAddr)
MM_KEEP_JNI_SYMBOL(Java_java_net_NetworkInterface_boundInetAddress0)
MM_KEEP_JNI_SYMBOL(Java_java_net_NetworkInterface_getAll)
MM_KEEP_JNI_SYMBOL(Java_java_net_NetworkInterface_getByIndex0)
MM_KEEP_JNI_SYMBOL(Java_java_net_NetworkInterface_getByInetAddress0)
MM_KEEP_JNI_SYMBOL(Java_java_net_NetworkInterface_getByName0)
MM_KEEP_JNI_SYMBOL(Java_java_net_NetworkInterface_getMTU0)
MM_KEEP_JNI_SYMBOL(Java_java_net_NetworkInterface_getMacAddr0)
MM_KEEP_JNI_SYMBOL(Java_java_net_NetworkInterface_init)
MM_KEEP_JNI_SYMBOL(Java_java_net_NetworkInterface_isLoopback0)
MM_KEEP_JNI_SYMBOL(Java_java_net_NetworkInterface_isP2P0)
MM_KEEP_JNI_SYMBOL(Java_java_net_NetworkInterface_isUp0)
MM_KEEP_JNI_SYMBOL(Java_java_net_NetworkInterface_supportsMulticast0)
MM_KEEP_JNI_SYMBOL(Java_sun_net_PortConfig_getLower0)
MM_KEEP_JNI_SYMBOL(Java_sun_net_PortConfig_getUpper0)
MM_KEEP_JNI_SYMBOL(Java_sun_net_dns_ResolverConfigurationImpl_fallbackDomain0)
MM_KEEP_JNI_SYMBOL(Java_sun_net_spi_DefaultProxySelector_getSystemProxies)
MM_KEEP_JNI_SYMBOL(Java_sun_net_spi_DefaultProxySelector_init)
#undef MM_KEEP_JNI_SYMBOL
// used + 外部链接：static const 表会被编译器整表优化掉
// （2026-12-19 实测，符号仍未拉入）。
__attribute__((used)) void *const g_jni_keepalive[] = {
    &Java_java_io_Console_ttyStatus,
    &Java_java_net_Inet4AddressImpl_getHostByAddr,
    &Java_java_net_Inet4AddressImpl_getLocalHostName,
    &Java_java_net_Inet4AddressImpl_isReachable0,
    &Java_java_net_Inet4AddressImpl_lookupAllHostAddr,
    &Java_java_net_Inet6AddressImpl_getHostByAddr,
    &Java_java_net_Inet6AddressImpl_getLocalHostName,
    &Java_java_net_Inet6AddressImpl_isReachable0,
    &Java_java_net_Inet6AddressImpl_lookupAllHostAddr,
    &Java_java_net_NetworkInterface_boundInetAddress0,
    &Java_java_net_NetworkInterface_getAll,
    &Java_java_net_NetworkInterface_getByIndex0,
    &Java_java_net_NetworkInterface_getByInetAddress0,
    &Java_java_net_NetworkInterface_getByName0,
    &Java_java_net_NetworkInterface_getMTU0,
    &Java_java_net_NetworkInterface_getMacAddr0,
    &Java_java_net_NetworkInterface_init,
    &Java_java_net_NetworkInterface_isLoopback0,
    &Java_java_net_NetworkInterface_isP2P0,
    &Java_java_net_NetworkInterface_isUp0,
    &Java_java_net_NetworkInterface_supportsMulticast0,
    &Java_sun_net_PortConfig_getLower0,
    &Java_sun_net_PortConfig_getUpper0,
    &Java_sun_net_dns_ResolverConfigurationImpl_fallbackDomain0,
    &Java_sun_net_spi_DefaultProxySelector_getSystemProxies,
    &Java_sun_net_spi_DefaultProxySelector_init,
};

static JavaVM *g_vm = NULL;
static jclass g_hostClass = NULL;
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;

// 预缓存 SpiderHost 静态方法 ID，消除每次 JNI 调用的 GetStaticMethodID 查找开销。
typedef struct {
    const char *name;
    jmethodID mid;
} CachedHostMethod;

static CachedHostMethod g_hostMethods[] = {
    {"configure", NULL},
    {"ping", NULL},
    {"proxyPort", NULL},
    {"configureNativeProxy", NULL},
    {"syncCloudCookies", NULL},
    {"convertDex", NULL},
    {"createSpider", NULL},
    {"invokeSpider", NULL},
    {"destroySpider", NULL},
    {"destroy", NULL},
    {"missingClassReport", NULL},
    {"resetMissingReport", NULL},
};
static const size_t g_hostMethodCount = sizeof(g_hostMethods) / sizeof(g_hostMethods[0]);

static void cache_host_methods(JNIEnv *env) {
    const char *sig = "(Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;";
    for (size_t i = 0; i < g_hostMethodCount; i++) {
        jmethodID mid = (*env)->GetStaticMethodID(env, g_hostClass, g_hostMethods[i].name, sig);
        if ((*env)->ExceptionCheck(env)) {
            (*env)->ExceptionClear(env);
            mid = NULL;
        }
        g_hostMethods[i].mid = mid;
    }
}

static jmethodID lookup_host_method(JNIEnv *env, const char *method) {
    for (size_t i = 0; i < g_hostMethodCount; i++) {
        if (g_hostMethods[i].mid && strcmp(g_hostMethods[i].name, method) == 0) {
            return g_hostMethods[i].mid;
        }
    }
    return (*env)->GetStaticMethodID(
        env, g_hostClass, method, "(Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;");
}

static void set_err(char *buf, int len, const char *msg) {
    if (buf && len > 0) snprintf(buf, len, "%s", msg ? msg : "unknown");
}

// ---- UTF-8 <-> Java String ----
// 不用 NewStringUTF/GetStringUTFChars：那是 modified UTF-8，
// 增补平面字符（emoji 等，ext/标题里常见）会被编成代理对三字节序列，
// 与 Swift 侧标准 UTF-8 不一致。走 UTF-16 中转做标准转换。

static jstring utf8_to_jstring(JNIEnv *env, const char *utf8) {
    if (!utf8) return NULL;
    size_t len = strlen(utf8);
    jchar *buf = (jchar *)malloc((len + 1) * sizeof(jchar));
    if (!buf) return NULL;
    jsize out = 0;
    size_t i = 0;
    while (i < len) {
        unsigned char c = (unsigned char)utf8[i];
        unsigned int cp;
        size_t adv;
        if (c < 0x80) { cp = c; adv = 1; }
        else if ((c & 0xE0) == 0xC0 && i + 1 < len) {
            cp = ((c & 0x1F) << 6) | (utf8[i + 1] & 0x3F); adv = 2;
        } else if ((c & 0xF0) == 0xE0 && i + 2 < len) {
            cp = ((c & 0x0F) << 12) | ((utf8[i + 1] & 0x3F) << 6)
               | (utf8[i + 2] & 0x3F); adv = 3;
        } else if ((c & 0xF8) == 0xF0 && i + 3 < len) {
            cp = ((c & 0x07) << 18) | ((utf8[i + 1] & 0x3F) << 12)
               | ((utf8[i + 2] & 0x3F) << 6) | (utf8[i + 3] & 0x3F); adv = 4;
        } else { cp = 0xFFFD; adv = 1; }
        i += adv;
        if (cp >= 0x10000) {
            cp -= 0x10000;
            buf[out++] = (jchar)(0xD800 + (cp >> 10));
            buf[out++] = (jchar)(0xDC00 + (cp & 0x3FF));
        } else {
            buf[out++] = (jchar)cp;
        }
    }
    jstring s = (*env)->NewString(env, buf, out);
    free(buf);
    return s;
}

static char *jstring_to_utf8(JNIEnv *env, jstring s) {
    if (!s) return strdup("");
    jsize len = (*env)->GetStringLength(env, s);
    const jchar *chars = (*env)->GetStringChars(env, s, NULL);
    if (!chars) return strdup("");
    char *buf = (char *)malloc((size_t)len * 3 + 1);
    if (!buf) { (*env)->ReleaseStringChars(env, s, chars); return NULL; }
    size_t out = 0;
    for (jsize i = 0; i < len; i++) {
        unsigned int cp = chars[i];
        if (cp >= 0xD800 && cp <= 0xDBFF && i + 1 < len
            && chars[i + 1] >= 0xDC00 && chars[i + 1] <= 0xDFFF) {
            cp = 0x10000 + ((cp - 0xD800) << 10) + (chars[i + 1] - 0xDC00);
            i++;
        }
        if (cp < 0x80) {
            buf[out++] = (char)cp;
        } else if (cp < 0x800) {
            buf[out++] = (char)(0xC0 | (cp >> 6));
            buf[out++] = (char)(0x80 | (cp & 0x3F));
        } else if (cp < 0x10000) {
            buf[out++] = (char)(0xE0 | (cp >> 12));
            buf[out++] = (char)(0x80 | ((cp >> 6) & 0x3F));
            buf[out++] = (char)(0x80 | (cp & 0x3F));
        } else {
            buf[out++] = (char)(0xF0 | (cp >> 18));
            buf[out++] = (char)(0x80 | ((cp >> 12) & 0x3F));
            buf[out++] = (char)(0x80 | ((cp >> 6) & 0x3F));
            buf[out++] = (char)(0x80 | (cp & 0x3F));
        }
    }
    buf[out] = '\0';
    (*env)->ReleaseStringChars(env, s, chars);
    return buf;
}

// 异常 -> "类名: 消息 <- cause …" + 前若干栈帧（定位缺失 shim 用）。
static char *exception_to_string(JNIEnv *env) {
    jthrowable ex = (*env)->ExceptionOccurred(env);
    if (!ex) return NULL;
    (*env)->ExceptionClear(env);
    size_t cap = 8192;
    char *out = (char *)malloc(cap);
    if (!out) return strdup("Java exception");
    out[0] = '\0';
    size_t used = 0;
    jobject current = ex;
    for (int depth = 0; current && depth < 4; depth++) {
        jclass cls = (*env)->GetObjectClass(env, current);
        jmethodID toString = (*env)->GetMethodID(env, cls, "toString", "()Ljava/lang/String;");
        jstring s = toString ? (jstring)(*env)->CallObjectMethod(env, current, toString) : NULL;
        if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); s = NULL; }
        char *text = s ? jstring_to_utf8(env, s) : strdup("(no message)");
        int n = snprintf(out + used, cap - used, "%s%s",
                         depth ? " <- " : "", text ? text : "?");
        free(text);
        if (n > 0) used += (size_t)n < cap - used ? (size_t)n : cap - used - 1;
        if (depth == 0) {
            // 顶层异常附前 10 个栈帧
            jmethodID getStack = (*env)->GetMethodID(
                env, cls, "getStackTrace", "()[Ljava/lang/StackTraceElement;");
            jobjectArray frames = getStack
                ? (jobjectArray)(*env)->CallObjectMethod(env, current, getStack) : NULL;
            if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); frames = NULL; }
            if (frames) {
                jsize count = (*env)->GetArrayLength(env, frames);
                if (count > 10) count = 10;
                for (jsize i = 0; i < count && used + 16 < cap; i++) {
                    jobject frame = (*env)->GetObjectArrayElement(env, frames, i);
                    if (!frame) continue;
                    jclass fcls = (*env)->GetObjectClass(env, frame);
                    jmethodID fToString = (*env)->GetMethodID(
                        env, fcls, "toString", "()Ljava/lang/String;");
                    jstring fs = fToString
                        ? (jstring)(*env)->CallObjectMethod(env, frame, fToString) : NULL;
                    if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); fs = NULL; }
                    char *ftext = fs ? jstring_to_utf8(env, fs) : NULL;
                    if (ftext) {
                        int m = snprintf(out + used, cap - used, " | at %s", ftext);
                        if (m > 0) used += (size_t)m < cap - used ? (size_t)m : cap - used - 1;
                        free(ftext);
                    }
                    (*env)->DeleteLocalRef(env, frame);
                }
            }
        }
        jmethodID getCause = (*env)->GetMethodID(
            env, cls, "getCause", "()Ljava/lang/Throwable;");
        jobject cause = getCause
            ? (*env)->CallObjectMethod(env, current, getCause) : NULL;
        if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); cause = NULL; }
        current = cause;
    }
    return out;
}

bool mm_jvm_is_started(void) { return g_vm != NULL; }

// ---- java.util.logging shim 安装（bootstrap 定义）----
// iOS 镜像只有 java.base，无 java.logging 模块：OkHttp TaskRunner
// 静态初始化取 java/util/logging/Logger，缺失时 homeContent 抛
// NoClassDefFoundError（2026-12-19 模拟器实测）。shim 源码在
// host/src/java/util/logging，随 host.jar 分发（app classpath 仅作
// 载体）：java.* 包不能由 app classloader 定义（SecurityException:
// Prohibited package name），-Xbootclasspath/a:logging.jar 又让
// HotSpot 打开 bootstrap zip 崩溃（禁止再用）。正解：点火后从
// host.jar 取 shim 类字节（LoggingShimInstall 供给），以 JNI
// DefineClass(NULL loader) 定义到 bootstrap，OkHttp/插件经父委派
// 命中。镜像将来若自带 java.logging，FindClass 命中即跳过。
static bool install_logging_shim(JNIEnv *env, char *errBuf, int errBufLen) {
    jclass existing = (*env)->FindClass(env, "java/util/logging/Logger");
    if (existing) {
        (*env)->DeleteLocalRef(env, existing);
        fprintf(stderr, "CSP java.util.logging 已存在，跳过 shim 安装\n");
        return true;
    }
    (*env)->ExceptionClear(env);
    jclass installer = (*env)->FindClass(
        env, "com/marcomovie/host/LoggingShimInstall");
    if (!installer) {
        char *e = exception_to_string(env);
        set_err(errBuf, errBufLen,
                e ? e : "LoggingShimInstall class not found");
        free(e);
        return false;
    }
    jmethodID classNames = (*env)->GetStaticMethodID(
        env, installer, "classNames", "()[Ljava/lang/String;");
    jmethodID classBytes = (*env)->GetStaticMethodID(
        env, installer, "classBytes", "(Ljava/lang/String;)[B");
    if (!classNames || !classBytes) {
        char *e = exception_to_string(env);
        set_err(errBuf, errBufLen,
                e ? e : "LoggingShimInstall method not found");
        free(e);
        return false;
    }
    jobjectArray names = (jobjectArray)(*env)->CallStaticObjectMethod(
        env, installer, classNames);
    if ((*env)->ExceptionCheck(env) || !names) {
        char *e = exception_to_string(env);
        set_err(errBuf, errBufLen,
                e ? e : "LoggingShimInstall.classNames failed");
        free(e);
        return false;
    }
    jsize count = (*env)->GetArrayLength(env, names);
    for (jsize i = 0; i < count; i++) {
        jstring name = (jstring)(*env)->GetObjectArrayElement(env, names, i);
        char *internal = name ? jstring_to_utf8(env, name) : NULL;
        jbyteArray bytes = (jbyteArray)(*env)->CallStaticObjectMethod(
            env, installer, classBytes, name);
        if ((*env)->ExceptionCheck(env) || !bytes || !internal) {
            char *e = exception_to_string(env);
            char msg[1024];
            snprintf(msg, sizeof(msg), "logging shim 字节读取失败 %s: %s",
                     internal ? internal : "?", e ? e : "?");
            set_err(errBuf, errBufLen, msg);
            free(e);
            free(internal);
            return false;
        }
        jsize len = (*env)->GetArrayLength(env, bytes);
        jbyte *buf = (*env)->GetByteArrayElements(env, bytes, NULL);
        jclass defined = buf ? (*env)->DefineClass(env, internal, NULL,
                                                    buf, len)
                             : NULL;
        if (buf) (*env)->ReleaseByteArrayElements(env, bytes, buf, JNI_ABORT);
        if ((*env)->ExceptionCheck(env) || !defined) {
            char *e = exception_to_string(env);
            char msg[1024];
            snprintf(msg, sizeof(msg), "logging shim DefineClass 失败 %s: %s",
                     internal, e ? e : "?");
            set_err(errBuf, errBufLen, msg);
            free(e);
            free(internal);
            return false;
        }
        (*env)->DeleteLocalRef(env, defined);
        (*env)->DeleteLocalRef(env, bytes);
        (*env)->DeleteLocalRef(env, name);
        free(internal);
    }
    fprintf(stderr, "CSP java.util.logging shim 已定义 %d 类 (bootstrap)\n",
            (int)count);
    return true;
}

bool mm_jvm_start(const char *javaHome, const char *hostJar, const char *workDir,
                  char *errBuf, int errBufLen) {
    pthread_mutex_lock(&g_lock);
    if (g_vm) { pthread_mutex_unlock(&g_lock); return true; }
    char optHome[1024], optClasspath[1024], optUserHome[1024], optTmp[1024];
    snprintf(optHome, sizeof(optHome), "-Djava.home=%s", javaHome);
    snprintf(optClasspath, sizeof(optClasspath), "-Djava.class.path=%s", hostJar);
    // java.logging 不在镜像内：shim 随 host.jar 分发，点火后由
    // install_logging_shim 以 DefineClass(NULL) 定义到 bootstrap。
    // 禁止 -Xbootclasspath/a:logging.jar（HotSpot 打开 bootstrap
    // zip 崩溃，2026-12-19 模拟器实测）。
    snprintf(optUserHome, sizeof(optUserHome), "-Duser.home=%s", workDir);
    snprintf(optTmp, sizeof(optTmp), "-Djava.io.tmpdir=%s/tmp", workDir);
    JavaVMOption options[] = {
        {optHome, NULL}, {optClasspath, NULL},
        {optUserHome, NULL}, {optTmp, NULL},
        {"-Xms32m", NULL}, {"-Xmx256m", NULL}, {"-Xss2m", NULL},
        // Zero 纯解释：关分层编译。CodeCache 大小与点火无关
        // （160K 默认值与 32m 同样在 commit RWX 时被拒，修复见文件头
        // mprotect 降级）；显式给足免得 dex 转换期频繁扩容 commit。
        {"-Xint", NULL}, {"-XX:-TieredCompilation", NULL},
        // 花卷站 SIGABRT(2026-12-19 模拟器): -Xint 下热方法仍进
        // CompilationPolicy::compile_if_required 并在 PAC 指针上崩。
        // 显式关编译器/后台编译/分层上限, 彻底不走 compile 路径。
        {"-XX:-UseCompiler", NULL}, {"-XX:-BackgroundCompilation", NULL},
        {"-XX:TieredStopAtLevel=0", NULL},
        // compile_if_required 仍被热计数触发(Zero 内部路径, -Xint/
        // -UseCompiler 都拦不住, hs_err os_bsd_zero ShouldNotCall):
        // 阈值拉满让计数永不溢出触发编译判定。
        {"-XX:CompileThreshold=100000000", NULL},
        // AiNew/花卷实锤（2026-12-19 .ips 原生栈）：LinkResolver
        // 虚调用解析 -> CompilationPolicy::compile_if_required 内
        // PAC 指针解引用崩溃，信号处理再撞 ucontext_get_pc
        // ShouldNotCall 叠加 abort。-Xint/-UseCompiler 下
        // must_be_compiled 本应早退，但崩溃就发生在该判定内部
        // （can_be_compiled/CompilerOracle 匹配路径）。
        // CompileOnly 限定到不存在的方法 + CompileCommand 全排除，
        // 让 can_be_compiled 对一切方法最短路径返回 false，
        // compile_if_required 不再触碰问题方法表。
        {"-XX:CompileOnly=com/marcomovie/host/NeverCompile.never", NULL},
        {"-XX:CompileCommand=exclude,*.*", NULL},
        {"-XX:-ProfileInterpreter", NULL},
        // Zero 纯解释绝不生成 JIT 机器码，将 CodeCache 收缩至 8MB（原 32MB），省下 ~24MB RSS。
        {"-XX:ReservedCodeCacheSize=8m", NULL},
        {"-XX:InitialCodeCacheSize=2m", NULL},
        {"-XX:NonNMethodCodeHeapSize=4m", NULL},
        {"-XX:NonProfiledCodeHeapSize=2m", NULL},
        {"-XX:ProfiledCodeHeapSize=2m", NULL},
        {"-XX:+UseSerialGC", NULL},
        // ios-tools XCFramework 合并库不含 libverify，类验证时
        // verify_byte_codes 符号缺失抛 VerifyError: Could not link
        // verifier（2026-12-18 模拟器 convertDex 12s 后实测）。
        // 插件 jar 本就是用户自备代码、且经 dex2jar+ASM 重写，
        // 关验证绕过；正解是换带 verify 的运行时（Nucleus jdk-mobile
        // 链接清单含 libverify.a）或自建补 libverify。
        {"-XX:+UnlockDiagnosticVMOptions", NULL},
        {"-XX:-BytecodeVerificationLocal", NULL},
        {"-XX:-BytecodeVerificationRemote", NULL},
        // jdk.unsupported 类（sun.misc.Unsafe 等）合并进 host.jar 后
        // 落在 unnamed module，java.base 对 jdk.unsupported 的限定
        // exports 不覆盖 unnamed：Unsafe 静态初始化访问
        // jdk.internal.reflect.Reflection 抛 IllegalAccessError
        // （2026-12-19 模拟器 homeContent 实测，DNS 修复后暴露）。
        // 插件/Gson/Kotlin 反射面一并放开常用包。
        {"--add-exports=java.base/jdk.internal.reflect=ALL-UNNAMED", NULL},
        {"--add-exports=java.base/jdk.internal.misc=ALL-UNNAMED", NULL},
        {"--add-opens=java.base/java.lang=ALL-UNNAMED", NULL},
        {"--add-opens=java.base/java.util=ALL-UNNAMED", NULL},
        {"--add-opens=java.base/java.io=ALL-UNNAMED", NULL},
        {"--add-opens=java.base/java.nio=ALL-UNNAMED", NULL},
        {"--add-opens=java.base/sun.nio.ch=ALL-UNNAMED", NULL},
        {"--add-opens=java.base/jdk.internal.misc=ALL-UNNAMED", NULL},
        {"--add-opens=java.base/jdk.internal.reflect=ALL-UNNAMED", NULL},
        {"-Dfile.encoding=UTF-8", NULL},
        {"-Duser.language=zh", NULL}, {"-Duser.country=CN", NULL},
        {"-Djava.awt.headless=true", NULL},
    };
    JavaVMInitArgs args;
    args.version = JNI_VERSION_1_8;
    args.nOptions = sizeof(options) / sizeof(options[0]);
    args.options = options;
    args.ignoreUnrecognized = JNI_FALSE;
    loadfunctions();
    // 保活表防 dead-strip（见文件头 name-bound JNI native 说明）
    if (!g_jni_keepalive[0]) {
        set_err(errBuf, errBufLen, "JNI keepalive table empty");
        pthread_mutex_unlock(&g_lock);
        return false;
    }
    JNIEnv *env = NULL;
    jint rc = JNI_CreateJavaVM(&g_vm, (void **)&env, &args);
    if (rc != JNI_OK || !g_vm) {
        char msg[256];
        snprintf(msg, sizeof(msg),
                 "JNI_CreateJavaVM failed rc=%d java.home=%s host.jar=%s",
                 (int)rc, javaHome, hostJar);
        set_err(errBuf, errBufLen, msg);
        g_vm = NULL;
        pthread_mutex_unlock(&g_lock);
        return false;
    }
    if (!install_logging_shim(env, errBuf, errBufLen)) {
        pthread_mutex_unlock(&g_lock);
        return false;
    }
    jclass cls = (*env)->FindClass(env, "com/marcomovie/host/SpiderHost");
    if (!cls) {
        char *e = exception_to_string(env);
        set_err(errBuf, errBufLen, e ? e : "SpiderHost class not found");
        free(e);
        pthread_mutex_unlock(&g_lock);
        return false;
    }
    g_hostClass = (jclass)(*env)->NewGlobalRef(env, cls);
    cache_host_methods(env);
    pthread_mutex_unlock(&g_lock);
    return true;
}

char *mm_jvm_call_host(const char *method, const char *arg1, const char *arg2,
                       char *errBuf, int errBufLen) {
    if (!g_vm || !g_hostClass) { set_err(errBuf, errBufLen, "JVM not started"); return NULL; }
    JNIEnv *env = NULL;
    jint rc = (*g_vm)->GetEnv(g_vm, (void **)&env, JNI_VERSION_1_8);
    bool attached = false;
    if (rc == JNI_EDETACHED) {
        if ((*g_vm)->AttachCurrentThread(g_vm, (void **)&env, NULL) != JNI_OK) {
            set_err(errBuf, errBufLen, "AttachCurrentThread failed");
            return NULL;
        }
        attached = true;
    }
    char *result = NULL;
    // 本地引用帧：单次调用内创建的 jstring/异常对象统一释放，
    // 长驻串行队列线程不累积 local ref。
    if ((*env)->PushLocalFrame(env, 64) != JNI_OK) {
        (*env)->ExceptionClear(env);
        set_err(errBuf, errBufLen, "PushLocalFrame failed");
        goto done;
    }
    {
        jmethodID mid = lookup_host_method(env, method);
        if (!mid) {
            char *e = exception_to_string(env);
            set_err(errBuf, errBufLen, e ? e : "host method not found");
            free(e);
        } else {
            jstring j1 = utf8_to_jstring(env, arg1 ? arg1 : "");
            jstring j2 = utf8_to_jstring(env, arg2 ? arg2 : "");
            jstring jr = (jstring)(*env)->CallStaticObjectMethod(env, g_hostClass, mid, j1, j2);
            if ((*env)->ExceptionCheck(env)) {
                char *e = exception_to_string(env);
                set_err(errBuf, errBufLen, e ? e : "Java exception");
                free(e);
            } else {
                result = jr ? jstring_to_utf8(env, jr) : strdup("");
            }
        }
    }
    (*env)->PopLocalFrame(env, NULL);
done:
    if (attached) (*g_vm)->DetachCurrentThread(g_vm);
    return result;
}
#endif

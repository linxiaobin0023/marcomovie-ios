// CSPRuntime.framework JNI C 桥：按需 dlopen 加载 OpenJDK Zero JVM（冷启动零预加载、零静态构造器）。
// 所有内部拦截（dlopen / mprotect）均声明为 hidden，仅作用于本框架内静态链入的 libdevice.a / libsim.a，
// 绝不污染宿主进程或其他框架。
#ifdef MM_CSP_JVM
#include "jni.h"
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <stdbool.h>
#include <pthread.h>
#include <errno.h>
#include <dlfcn.h>
#include <sys/mman.h>

// 导出函数前向声明（供 dladdr 定位本框架路径）
bool mm_jvm_start(const char *javaHome, const char *hostJar, const char *workDir,
                  char *errBuf, int errBufLen);
bool mm_jvm_is_started(void);
char *mm_jvm_call_host(const char *method, const char *arg1, const char *arg2,
                       char *errBuf, int errBufLen);
void mm_jvm_free_str(char *ptr);
void mm_jvm_set_self_handle(void *handle);

// ---- dlopen(NULL, ...) 重定向到 CSPRuntime 自身句柄 ----
// OpenJDK Zero 的 os::get_default_process_handle()（os_posix.o）与
// _getProcessHandle()（jni_util_md.o）硬编码调用 dlopen(NULL, RTLD_FIRST)。
// 在 Darwin dyld4 上 dlopen(NULL, RTLD_FIRST) 返回 RTLD_MAIN_ONLY，仅搜索主程序、
// 即使宿主以 RTLD_GLOBAL 加载框架也绝对搜不到框架内的 _JIMAGE_* / _JNI_OnLoad_* / _Java_*！
// 优先返回宿主 dlopen CSPRuntime.framework 后直传的原始句柄（完全免疫 LiveContainer 路径重映射），
// 回退使用 dladdr + RTLD_NOLOAD 获取自身句柄，确保全部 JNI/JIMAGE/ZIP 符号零延迟命中。
static void *g_self_handle = NULL;
static void *(*g_real_dlopen)(const char *, int) = NULL;
static pthread_once_t g_dlopen_once = PTHREAD_ONCE_INIT;
static void *resolve_system_symbol(const char *name, const void *self_fn) {
    // 本框架内的 dlopen/mprotect 均为 hidden（不进导出表），先查 RTLD_DEFAULT
    // 再回退 RTLD_NEXT，可 100% 命中 libSystem/libdyld 真实现（避免后置 dlopen 时 RTLD_NEXT 返回 NULL）。
    void *fn = dlsym(RTLD_DEFAULT, name);
    if (fn && fn != self_fn) return fn;
    fn = dlsym(RTLD_NEXT, name);
    if (fn && fn != self_fn) return fn;
    return NULL;
}

__attribute__((visibility("hidden")))
void *dlopen(const char *path, int mode);
__attribute__((visibility("hidden")))
int mprotect(void *addr, size_t len, int prot);

static void resolve_real_dlopen(void) {
    g_real_dlopen = (void *(*)(const char *, int))resolve_system_symbol("dlopen", (const void *)&dlopen);
}

__attribute__((visibility("default")))
void mm_jvm_set_self_handle(void *handle) {
    if (handle) g_self_handle = handle;
}

__attribute__((visibility("hidden")))
void *dlopen(const char *path, int mode) {
    pthread_once(&g_dlopen_once, resolve_real_dlopen);
    if (!g_real_dlopen) return NULL;
    if (path == NULL) {
        if (g_self_handle) return g_self_handle;
        Dl_info info;
        if (dladdr((const void *)&mm_jvm_start, &info) && info.dli_fname) {
            void *self_handle = g_real_dlopen(info.dli_fname, RTLD_NOLOAD | RTLD_LAZY);
            if (self_handle) {
                g_self_handle = self_handle;
                return self_handle;
            }
        }
    }
    return g_real_dlopen(path, mode);
}

// ---- mprotect 可执行页降级（CodeCache 点火修复，仅框架内部生效）----
// Zero 纯解释、从不执行 CodeCache 内容，RW 足够；iOS/模拟器无 JIT 权限时 RWX 被拒 EACCES，
// 拦截后去掉 PROT_EXEC 重试即可正常点火。
static int (*g_real_mprotect)(void *, size_t, int) = NULL;
static pthread_once_t g_mprotect_once = PTHREAD_ONCE_INIT;
static void resolve_real_mprotect(void) {
    g_real_mprotect = (int (*)(void *, size_t, int))resolve_system_symbol("mprotect", (const void *)&mprotect);
}
__attribute__((visibility("hidden")))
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

// OpenJDK.xcframework 的 symbol_keeper.o：强制保留静态 JNI 注册符号。
extern void loadfunctions(void);

// ---- name-bound JNI native 保活（全部 26 个 libnet/Console 按名绑定符号）----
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

__attribute__((visibility("default")))
bool mm_jvm_is_started(void) { return g_vm != NULL; }

__attribute__((visibility("default")))
void mm_jvm_free_str(char *ptr) {
    if (ptr) free(ptr);
}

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

__attribute__((visibility("default")))
bool mm_jvm_start(const char *javaHome, const char *hostJar, const char *workDir,
                  char *errBuf, int errBufLen) {
    pthread_mutex_lock(&g_lock);
    if (g_vm) { pthread_mutex_unlock(&g_lock); return true; }
    char optHome[1024], optClasspath[1024], optUserHome[1024], optTmp[1024];
    snprintf(optHome, sizeof(optHome), "-Djava.home=%s", javaHome);
    snprintf(optClasspath, sizeof(optClasspath), "-Djava.class.path=%s", hostJar);
    snprintf(optUserHome, sizeof(optUserHome), "-Duser.home=%s", workDir);
    snprintf(optTmp, sizeof(optTmp), "-Djava.io.tmpdir=%s/tmp", workDir);
    JavaVMOption options[] = {
        {optHome, NULL}, {optClasspath, NULL},
        {optUserHome, NULL}, {optTmp, NULL},
        {"-Xms32m", NULL}, {"-Xmx256m", NULL}, {"-Xss2m", NULL},
        {"-Xint", NULL}, {"-XX:-TieredCompilation", NULL},
        {"-XX:-UseCompiler", NULL}, {"-XX:-BackgroundCompilation", NULL},
        {"-XX:TieredStopAtLevel=0", NULL},
        {"-XX:CompileThreshold=100000000", NULL},
        {"-XX:CompileOnly=com/marcomovie/host/NeverCompile.never", NULL},
        {"-XX:CompileCommand=exclude,*.*", NULL},
        {"-XX:-ProfileInterpreter", NULL},
        {"-XX:ReservedCodeCacheSize=8m", NULL},
        {"-XX:InitialCodeCacheSize=2m", NULL},
        {"-XX:NonNMethodCodeHeapSize=4m", NULL},
        {"-XX:NonProfiledCodeHeapSize=2m", NULL},
        {"-XX:ProfiledCodeHeapSize=2m", NULL},
        {"-XX:+UseSerialGC", NULL},
        {"-XX:+UnlockDiagnosticVMOptions", NULL},
        {"-XX:-BytecodeVerificationLocal", NULL},
        {"-XX:-BytecodeVerificationRemote", NULL},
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

__attribute__((visibility("default")))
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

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

static JavaVM *g_vm = NULL;
static jclass g_hostClass = NULL;
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;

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

bool mm_jvm_is_started(void) { return g_vm != NULL && g_hostClass != NULL; }

bool mm_jvm_start(const char *javaHome, const char *hostJar, const char *workDir,
                  char *errBuf, int errBufLen) {
    pthread_mutex_lock(&g_lock);
    if (g_vm) {
        bool ready = g_hostClass != NULL;
        if (!ready) set_err(errBuf, errBufLen, "SpiderHost 加载失败，请检查 host.jar 后重启应用");
        pthread_mutex_unlock(&g_lock);
        return ready;
    }
    char optHome[1024], optClasspath[1024], optUserHome[1024], optTmp[1024];
    char optModules[1024];
    snprintf(optHome, sizeof(optHome), "-Djava.home=%s", javaHome);
    snprintf(optClasspath, sizeof(optClasspath), "-Djava.class.path=%s", hostJar);
    // logging 和 Unsafe 使用 java.base 内部 API，需由 bootstrap 加载。
    // 使用展开目录避免 ios-tools 在 bootstrap 阶段打开额外 ZIP 时崩溃。
    snprintf(optModules, sizeof(optModules),
             "--patch-module=java.base=%s/lib/csp-modules", javaHome);
    snprintf(optUserHome, sizeof(optUserHome), "-Duser.home=%s", workDir);
    snprintf(optTmp, sizeof(optTmp), "-Djava.io.tmpdir=%s/tmp", workDir);
    JavaVMOption options[] = {
        {optHome, NULL}, {optClasspath, NULL}, {optModules, NULL},
        {"--add-exports=java.base/java.util.logging=ALL-UNNAMED", NULL},
        {"--add-opens=java.base/sun.misc=ALL-UNNAMED", NULL},
        {"--add-opens=java.base/sun.reflect=ALL-UNNAMED", NULL},
        {optUserHome, NULL}, {optTmp, NULL},
        {"-Xms32m", NULL}, {"-Xmx256m", NULL}, {"-Xss2m", NULL},
        // Zero 纯解释：关分层编译。CodeCache 大小与点火无关
        // （160K 默认值与 32m 同样在 commit RWX 时被拒，修复见文件头
        // mprotect 降级）；显式给足免得 dex 转换期频繁扩容 commit。
        {"-Xint", NULL}, {"-XX:-UseCompiler", NULL},
        {"-XX:-TieredCompilation", NULL},
        {"-XX:ReservedCodeCacheSize=32m", NULL},
        {"-XX:InitialCodeCacheSize=32m", NULL},
        {"-XX:NonNMethodCodeHeapSize=16m", NULL},
        {"-XX:NonProfiledCodeHeapSize=8m", NULL},
        {"-XX:ProfiledCodeHeapSize=8m", NULL},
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
    jclass cls = (*env)->FindClass(env, "com/marcomovie/host/SpiderHost");
    if (cls) {
        g_hostClass = (jclass)(*env)->NewGlobalRef(env, cls);
        (*env)->DeleteLocalRef(env, cls);
    }
    if (!g_hostClass) {
        char *e = exception_to_string(env);
        set_err(errBuf, errBufLen, e ? e : "SpiderHost class not found");
        free(e);
        pthread_mutex_unlock(&g_lock);
        return false;
    }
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
    } else if (rc != JNI_OK || !env) {
        set_err(errBuf, errBufLen, "GetEnv failed");
        return NULL;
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
        jmethodID mid = (*env)->GetStaticMethodID(
            env, g_hostClass, method, "(Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;");
        if (!mid) {
            char *e = exception_to_string(env);
            set_err(errBuf, errBufLen, e ? e : "host method not found");
            free(e);
        } else {
            jstring j1 = utf8_to_jstring(env, arg1 ? arg1 : "");
            jstring j2 = j1 ? utf8_to_jstring(env, arg2 ? arg2 : "") : NULL;
            jstring jr = j2 ? (jstring)(*env)->CallStaticObjectMethod(env, g_hostClass, mid, j1, j2) : NULL;
            if ((*env)->ExceptionCheck(env)) {
                char *e = exception_to_string(env);
                set_err(errBuf, errBufLen, e ? e : "Java exception");
                free(e);
            } else if (!j2) {
                set_err(errBuf, errBufLen, "JNI 参数内存不足");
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

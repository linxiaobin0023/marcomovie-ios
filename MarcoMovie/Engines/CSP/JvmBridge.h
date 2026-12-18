// JNI C 桥：Swift <-> 内嵌 OpenJDK Zero JVM（CSP 线）。
// 由 project.yml 的 SWIFT_OBJC_BRIDGING_HEADER 引入（CSP JVM 块内，
// Vendor 缺失降级剥离时 bridging header 一并去掉）。
// 声明本身不加 MM_CSP_JVM 守卫：Swift 侧调用点已有 #if MM_CSP_JVM，
// 声明可见但未用时无害；实现 JvmBridge.c 仍由 MM_CSP_JVM 守卫，
// 未开启时编译为空文件、不产生符号。
#pragma once
#include <stdbool.h>
#ifdef __cplusplus
extern "C" {
#endif
// 点火 JVM（幂等，进程内单实例）。成功返回 true，失败把原因写入 errBuf。
bool mm_jvm_start(const char *javaHome, const char *hostJar, const char *workDir,
                  char *errBuf, int errBufLen);
bool mm_jvm_is_started(void);
// 调用 com.marcomovie.host.SpiderHost 的静态方法 (String,String)->String。
// 返回 malloc 的 UTF-8 字符串（调用方 free），失败返回 NULL 并写 errBuf。
char *mm_jvm_call_host(const char *method, const char *arg1, const char *arg2,
                       char *errBuf, int errBufLen);
#ifdef __cplusplus
}
#endif

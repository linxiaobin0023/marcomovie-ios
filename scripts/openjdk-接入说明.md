# OpenJDK iOS 预构建产物盘点与接入说明（CSP 线）

日期：2026-12-18。来源：`openjdk-mobile/ios-tools`（Gluon 主导）snapshot 预发布。
获取：`scripts/fetch-openjdk.sh`（sha256 钉死，见脚本头注释）。本线未改
`project.yml`、未推送；本文是接线时的依据。

## 结论先行

- **有现成产物，不需要 Nucleus 备选，也不需要自建**：snapshot 里有
  `OpenJDK.xcframework.zip` + `java_bundle-{device,simulator}.zip`，
  2026-03-15 同一次构建的配对产物，真机 arm64 + 模拟器 arm64 齐全。
- 内容是 **OpenJDK 27-internal**（openjdk/mobile master，class major 71，
  Zero 解释器无 JIT），**只有 `java.base` 一个模块**。
- 上游每日 cron 其后失败/停摆（最近一次 run 2026-09-23 失败），snapshot
  资产冻结在 2026-03-15；脚本按 sha256 钉死，上游恢复覆盖时会校验失败停下。

## 产物清单（已下载到 Vendor/OpenJDK/，gitignored）

| 资产 | zip 大小 | sha256（前 16） | 解包后 |
|---|---|---|---|
| OpenJDK.xcframework.zip | 14,533,754 | ae8e22142e45e5c1 | 52MB |
| java_bundle-device.zip | 9,887,836 | 37387a48bdd7f1ce | 30MB |
| java_bundle-simulator.zip | 9,887,538 | b88598422fad02b0 | 30MB |
| java.base-device.zip | 14,917,791 | af099f41010c4cef | 47MB（展开式，旧构建） |
| java.base-simulator.zip | 14,917,907 | 5b0e75dbd88dd4f3 | 47MB（展开式，旧构建） |

哈希与 GitHub API 返回的 asset digest 一致（2026-12-18 核实）。

### OpenJDK.xcframework

```
OpenJDK.xcframework/
  Info.plist
  ios-arm64/                          真机
    libdevice.a                       26,836,280 字节，957 个 .o
    Headers/{jni.h,jni_md.h,ios/jni_md.h,classfile_constants.h,jvmticmlr.h}
  ios-arm64_x86_64-simulator/         模拟器
    libsim.a                          26,874,888 字节，fat
    Headers/（与真机切片相同）
```

- 单个合并静态库：上游 `build-xcframework.sh` 用 libtool 把
  `libjvm.a`(Zero) + `libffi.a` + `libjava.a` + `libzip.a` + `libnet.a` +
  `libnio.a` + `libjimage.a` 合成一个 `.a`，没有分开的 libjvm/libjava 等。
  含 `symbol_keeper.o`（定义 `loadfunctions()`）与 12 个 libffi 对象。
- 导出符号确认：`JNI_CreateJavaVM`、`JNI_GetCreatedJavaVMs`、
  `loadfunctions`、`JNI_OnLoad_{java,net,nio,zip,jimage}` 及 480 个
  `Java_*` JNI 符号。
- `jni.h` 在每切片 `Headers/` 下（另有 `Headers/ios/jni_md.h` 副本），
  JNI 版本宏到 `JNI_VERSION_24`；Xcode 链 XCFramework 时头文件搜索路径
  自动带上，`#include "jni.h"` 即可（上游示例即如此）。
- ⚠️ **模拟器 x86_64 切片是空壳**：fat 里 x86_64 部分只有 12 个 libffi
  对象（129,840 字节），没有 JVM，链 x86_64 模拟器会 undefined
  `JNI_CreateJavaVM`。arm64 模拟器切片完整（与真机成员清单一致）。
  本工程 `ARCHS: arm64`，不受影响；CI 模拟器须用 arm64。
- ⚠️ **最低 iOS 版本**：对象文件 LC_BUILD_VERSION minos 真机 **17.5**、
  模拟器 **18.2**（sdk 17.5；libffi 对象 minos 8.0）。工程部署目标
  16.0 链接时 ld 会警告 "built for newer iOS version"。上游示例工程
  deploymentTarget 15.0 照样链并上 TestFlight，说明警告不阻断；
  但 iOS 16.x 真机上 JVM 是否真能跑（是否用到 17.5 才有的 API）
  未实测——接线后真机冒烟要覆盖，或把部署目标提到 17.5。
  未定义符号里没看到明显的新 API（多为 POSIX/pthread/mach/CF 老面孔）。

### java_bundle（java.home 形态，推荐用这个）

```
java_bundle-device/          java_bundle-simulator/ 同构
  release                    内容仅 MODULES="java.base"
  lib/modules                31,193,509 字节 jimage（模拟器 31,196,211）
```

- 这就是 java.home：jlink 产出的最小镜像，但只有 `release` +
  `lib/modules`，**没有** `conf/`、`lib/security/cacerts`、
  `lib/tzdb.dat`、`lib/*.properties`。影响待真机验证：
  - HTTPS 信任库：无 cacerts 文件，靠 java.base 内的
    `apple.security.KeychainStore` 是否被默认 TrustManager 采用，
    决定 OkHttp 直连 https 能否过证书校验；
  - `java.time` 时区数据：无 tzdb.dat 时的回退行为；
  - `java.security` 配置：无文件时用内置默认。
  若有问题，兜底是从展开式 java.base 或自建 jlink 补文件。
- device/simulator 的 modules 内容几乎相同但不逐字节一致，按平台选。
- 上游示例的放法：把 `lib/modules` 放到 bundle 的 `lib/lib/modules`
  且不传 `-Djava.home`（JVM 内 `os.o` 有 `%/lib/modules`、
  `%/modules/java.base` 探测路径）。我们建议显式传
  `-Djava.home=<bundle>/java_bundle-<platform>` 并整目录作资源拷贝，
  真机冒烟时两种放法都试，以能起为准。

### java.base 展开式（--with-exploded，默认不下）

- `java.base/` 下 7,439 个文件（30,654,729 字节逻辑大小，磁盘 47MB），
  含构建残留 `_the.java.base_*` 文件；device/simulator 仅 8 个构建
  元数据文件不同，class 完全一致。
- ⚠️ 是 **2026-02-10 旧构建**，与 3 月的 XCFramework/bundle 不同批；
  现 workflow 已不再上传展开式（只上传 xcframework + bundle）。
  仅作对照或 jimage 路径走不通时的兜底（放 bundle 的
  `modules/java.base`，JVM 有对应探测路径），不要与 bundle 混用。

### 模块面（CSP 影响）

只有 `java.base`：含 `java.*` 核心、`javax.net.ssl`、`javax.crypto`、
`java.net`（HttpURLConnection）、NIO、zip、logging 内部实现等；
**没有** `java.net.http`、`java.sql`、`java.xml`、`java.desktop`、
`java.logging`、`java.management`、`jdk.unsupported`（sun.misc.Unsafe
在 java.base 内有 `jdk.internal.misc.Unsafe`，`sun.misc.Unsafe` 本体
在 jdk.unsupported——插件若直接用需 shim）。OkHttp/Gson/Jsoup/dex2jar
均为纯 java.base 依赖，不受影响；用 `javax.xml.*` 的 spider 会缺类。

## 链接所需系统库（未定义符号分析，真机切片）

401 个外部未定义符号，归属：

- **libz**：`adler32/crc32/deflate*/inflate*` → 需 `sdk: libz.tbd`
- **libc++**：`__cxa_*`、`operator new/delete`、typeinfo → 需 `-lc++`
- **CoreFoundation**：`CF*`（locale/calendar/formatter）→ 系统自动链
  （Foundation 已链时更无问题），无需显式添加
- **libSystem**：pthread/mach/dlopen/socket/POSIX 其余全部 → 自动
- 无 Foundation ObjC 类、无 Security/SystemConfiguration 依赖

与上游示例工程 `app/project.xml` 一致：XCFramework `embed: false,
link: true` + `libz.tbd` + `OTHER_LDFLAGS: -lc++` +
`ENABLE_DEBUG_DYLIB: No`。

## 接线清单（改 project.yml 时照此，参考 DESIGN.md §7）

```yaml
dependencies:
  - framework: Vendor/OpenJDK/OpenJDK.xcframework
    embed: false
    link: true
  - sdk: libz.tbd
settings:
  base:
    OTHER_LDFLAGS: ["$(inherited)", "-lc++"]
    ENABLE_DEBUG_DYLIB: NO
# 资源：按平台把 java_bundle-device / java_bundle-simulator 整目录
# 作 folder 资源拷贝进 bundle（或 postbuild 按 SDKROOT 二选一，
# 避免两个 30MB 都进包）；host.jar 同理
```

C 桥要点：`extern void loadfunctions(void);` 在
`JNI_CreateJavaVM` **之前**调用（强制保留静态 JNI 注册符号，
替代 `-ObjC` 全量拉取）；`vm_args.version = JNI_VERSION_1_8`；
options 至少 `-Djava.home=...`、`-Djava.class.path=<host.jar>`，
内存 `-Xms32m -Xmx256m`（DESIGN.md §2）。JVM 永不销毁
（上游示例 DestroyJavaVM 仅为演示）。

## 体积账（进包增量估计）

- 静态库链入后：libdevice.a 26.8MB 是未 strip 的对象总和，实际链入
  主二进制增量需链接后实测（死代码消除 + strip 后通常显著小于此）；
- java_bundle：lib/modules 31.2MB 原样进包（jimage 已压缩 class，
  IPA zip 再压一层约 9.9MB 量级）；
- 合计 IPA 增量粗估 20–35MB，链接后以实测为准。

## 未验证项（真机冒烟时逐项销）

1. iOS 16.x 真机能否起 JVM（minos 17.5 警告的实际影响）；
2. `-Djava.home` 显式传参 vs 上游 `lib/lib/modules` 放法；
3. 无 cacerts/tzdb.dat 时 HTTPS 与 java.time 行为；
4. LiveContainer 宿主下起 JVM（内存额度、信号处理、fork/exec 相关
   代码路径——未定义符号含 fork/posix_spawn，插件触发 ProcessBuilder
   时在 iOS 上必然失败，需 shim 拦截）；
5. 模拟器 arm64 起 JVM（minos 18.2，CI runner 模拟器版本需 ≥18.2）。

## 模拟器点火实测与缺件补齐（2026-12-18，Mac 模拟器 iOS 27.2）

ios-tools 快照能链能装，但直接点火即退，逐层缺件如下，均已在
工程内补齐并模拟器实测（CspTest ping=ok、convertDex 全程跑通）：

1. **CodeCache commit RWX 被拒**：`JNI_CreateJavaVM` 初始化退出
   `Could not reserve enough space in CodeCache (160K)`。根因是
   HotSpot `os::pd_commit_memory(exec)` 对 PROT_NONE 预留区
   mprotect RWX，而映射未带 MAP_JIT（os_bsd.cpp 里 MAP_JIT 是
   MACOS_ONLY，`__IOS__` 分支不带）、进程无 JIT entitlement，
   内核 EACCES。与大小无关：160K/256K/32m 全灭；-Xint、
   -XX:-UseCompiler、-XX:-SegmentedCodeCache、
   -XX:+UseCodeCacheFlushing、ad-hoc 签名带 allow-jit /
   allow-unsigned-executable-memory entitlements 均无效
   （harness 探针：mprotect RWX errno=13、MAP_JIT mmap 可用、
   非 MAP_JIT RWX mmap EACCES）；hardened runtime 签名在模拟器
   直接 DYLD 崩溃（DYLD_ROOT_PATH not set）。上游示例工程是
   真机专用（只下 java_bundle-device、archive generic iOS、
   无 entitlements、VM options 仅 classpath），模拟器从未验证。
   Nucleus jdk-mobile 的 openjdk-mobile.patch 明确把 code cache
   改 RW commit（"iOS refuses executable pages without the JIT
   entitlement, and Zero never executes them"），ios-tools 缺此
   补丁。工程修复：JvmBridge.c 定义 mprotect 拦截主二进制静态
   链入代码的调用，带 PROT_EXEC 被拒时降级去掉 EXEC 重试
   （Zero 不执行 CodeCache 内容；动态框架两级命名空间不受影响）。
   真机同理受益（LiveContainer guest 拿不到 allow-jit）。
2. **缺 conf/security/java.security**：java_bundle 无 conf/，
   `sun.security.jca.Providers` 初始化抛 InternalError
   (Error loading java.security file)。补 scripts/csp-java.security
   （openjdk/mobile 模板裁剪到 java.base 内六个 provider：
   SUN/SunRsaSign/SunEC/SunJSSE/SunJCE/Apple），postbuild 装入
   bundle conf/security/。
3. **缺 jdk.zipfs / java.logging / jdk.unsupported 模块**：
   dex2jar 的 Dex2jar.to(Path) 内部走 zipfs，抛 IOException:
   cant find zipfs support；OkHttp TaskRunner 静态初始化要
   java/util/logging/Logger，缺失时 homeContent 抛
   NoClassDefFoundError。build-host-jar.sh 从构建 JDK 的 jmods
   提取 zipfs 类进 host.jar（另以 META-INF/services 注册
   provider）；jdk.unsupported 不走 jmod（见 8）；
   java.logging 是 java.* 包，放普通 classpath 会抛
   SecurityException: Prohibited package name，
   -Xbootclasspath/a:logging.jar 又让 HotSpot 打开 bootstrap
   zip 崩溃（2026-12-19 模拟器实测，禁止再用）。正解：精简
   shim 源码在 host/src/java/util/logging，随 host.jar 分发，
   JvmBridge 点火后经 LoggingShimInstall 取类字节，以 JNI
   DefineClass(NULL loader) 定义到 bootstrap。
4. **缺 libverify**：合并静态库不含 libverify，类验证抛
   VerifyError: Could not link verifier。暂以
   -XX:+UnlockDiagnosticVMOptions -XX:-BytecodeVerificationLocal
   -XX:-BytecodeVerificationRemote 绕过（插件为用户自备代码且经
   dex2jar+ASM 重写）；正解是换带 verify 的运行时
   （Nucleus 链接清单含 libverify.a）或自建补齐。
5. **缺 lib/tzdb.dat 与 lib/security/cacerts**：缺 tzdb 时
   java.time 初始化抛 Error: FileNotFoundException。
   build-host-jar.sh 从构建 JDK staging 到 build/，postbuild
   装入 bundle lib/。
6. **crypto.policy 占位符**：csp-java.security 模板的
   crypto.policy=crypto.policydir-tbd 未替换，JCE 初始化抛
   SecurityException: Can't read cryptographic policy
   directory。改 unlimited + scripts/csp-crypto-policy/
   unlimited/*.policy 随包装入 conf/security/policy/unlimited/
   （2026-12-19 模拟器实测）。
7. **name-bound JNI native 被 dead-strip**：libnet 一批 native
   不走 RegisterNatives，HotSpot 按 Java_<类>_<方法> 符号名
   dlsym 绑定；symbol_keeper 只保注册型符号，Inet6AddressImpl.
   lookupAllHostAddr 等 26 个符号被链接器丢弃，DNS 抛
   UnsatisfiedLinkError。JvmBridge.c 以 used 保活表引用全部
   26 个符号强制拉入（换快照须重算 libsim.a 与 App 符号差集）。
8. **sun.misc.Unsafe 版本错位**：iOS 快照为 JDK 27（class
   major 71），构建 JDK 17 jmod 提取的 sun.misc 类内部字段
   已变更（ARRAY_BOOLEAN_BASE_OFFSET 被移除）抛
   NoSuchFieldError。改自有 shim host/src/sun/misc（反射委托
   jdk.internal.misc，方法名双时代回退）；host.jar 类在
   unnamed module，JvmBridge 另加 --add-exports/--add-opens
   （jdk.internal.reflect/misc、java.lang/util/io/nio 等）。
   以上修复后 2026-12-19 模拟器 niuhu csp_Douban homeContent
   出数据：categories=9、items=20、homeMs=2144、missing=[]。

未验证项 3、5 已销（模拟器）；真机仍待冒烟（见上 1、4 与
minos 17.5）。Nucleus jdk-mobile 预构建（ios-simulator/device
tar.gz，含 verify、exploded modules、conf 全套）是现成备选，
迁移成本在链接方式（-force_load + -export_dynamic）与
java.home 布局（<exe dir>/lib、-Djava.home 被忽略）。

# CSP host.jar 契约层（线 C）

设计见上级目录 `DESIGN.md` / `SHIM-CATALOG.md`。本目录是随 App 打包的
Java 宿主层源码，编译为单个 `host.jar` 在内嵌 OpenJDK Zero JVM 内运行。

## 布局

```
host/
  src/
    com/marcomovie/host/     SpiderHost（JNI 入口）/ HostContext / FileSharedPreferences
    com/github/catvod/       契约层：crawler.Spider(+SpiderDebug) / net.OkHttp+OkResult
                             / utils.Util,Json,Path,Prefers,Notify
    org/json/                JSONObject/JSONArray/JSONTokener/JSONStringer/
                             JSONException/JSONString（自写，AOSP 语义）
    android/                 P0/P1 shim：content.Context(+Wrapper)/SharedPreferences/
                             Intent/ContentResolver、content.res.AssetManager/Resources、
                             util.Log/Base64/Pair/DisplayMetrics、text.TextUtils、
                             net.Uri、os.Build/Handler/Looper/Message/Bundle/
                             Environment/SystemClock、webkit.CookieManager/ValueCallback、
                             provider.Settings、app.Activity/Application（空桩）
  test/                      合成 spider + TestMain（桌面 JVM 验证，不进 host.jar）
```

三方库真身在 `Vendor/host-deps/`（gitignore，构建脚本缺失自动下载）：
OkHttp 4.12.0 + Okio 3.9.0 + Kotlin stdlib 1.9.24 + JetBrains annotations 13.0、
Gson 2.11.0、Jsoup 1.18.1、ASM 9.7.1（core/tree/commons/analysis/util）、
dex2jar 2.4 核心 7 jar（dex-tools/translator/reader/reader-api/ir/writer/
d2j-base-cmd，取自 GitHub release dex-tools-v2.4.zip，排除 dx/icu4j/antlr）。

## 构建与验证

```bash
bash scripts/build-host-jar.sh   # javac --release 8 -> build/host.jar（MM_HOST_JAR 可改）
bash scripts/test-host-jar.sh    # 合成 spider home/category/detail/search/play
                                 # + 缺失类统计；有 build/dx-30.0.2.jar 时加跑
                                 # dx 生成 dex -> convertDex -> 加载全管线
```

JDK 查找顺序：`JAVA_HOME` → PATH → macOS `java_home` → `~/.local/jdk17`
（VM 与 Mac 均无系统 JDK，2026-12-18 已各装 Temurin 17.0.21.1 到
`~/.local/jdk17`；Mac 为 `~/.local/jdk17/Contents/Home`）。

## JNI 契约（SpiderHost）

全部静态方法 `(String, String) -> String`，供 C 桥 `mm_jvm_call_host`
统一调用；失败抛 `RuntimeException`（JNI 侧转 errBuf），不返回错误码。

| 方法 | arg1 | arg2 | 返回 |
|---|---|---|---|
| `configure` | 沙盒 csp 工作目录 | androidId（可空） | `ok` |
| `ping` | — | — | `ok` |
| `createSpider` | converted.jar 路径 | JSON `{"className","ext","assetsDir"?,"workDir"?}` 或纯类名 | 句柄 `spider-N` |
| `invokeSpider` | 句柄 | JSON `{"method","args":[...]}`（args 对齐 Swift CspEngine 数组） | CatVod JSON 字符串 |
| `destroySpider` / `destroy` | 句柄 | — | `ok` |
| `convertDex` | spider.jar 路径 | JSON `{"output","dexEntries"?}` 或纯输出路径 | JSON 统计（dex/class/conflict/asset/elapsedMs） |
| `missingClassReport` | — | — | JSON 数组 `[{kind,name,count}]` 降序 |
| `resetMissingReport` | — | — | `ok` |

要点：

- 一个 converted.jar 一个 `URLClassLoader`（父=host loader），同 jar
  多源共享 loader、每源一个 Spider 实例；loader 记录
  `ClassNotFoundException`，invoke/create 失败再从链接错误
  （NoClassDefFound/NoSuchMethod/NoSuchField/UnsatisfiedLink）提取
  缺失项计数——shim 补齐优先级的数据来源。
- `convertDex`：逐 dex `Dex2jar.from(bytes).to(tmpJar)` 后 ASM
  `COMPUTE_FRAMES` 重写（不带 reader 的 ClassWriter 构造器，
  `getCommonSuperClass` 失败回退 Object），多 dex 合并同名类先到先得
  并计冲突，`assets/` 原样拷贝，原子落盘。无 dex 明确报错。
- 每 jar 独立工作目录 `<workDir>/jars/<jar路径md5>/`（files/cache/
  shared_prefs 隔离）；`Path`/`Prefers`/`Environment` 走全局工作目录
  （系统属性 `marcomovie.csp.workdir`，`configure` 注入）。
- 线程模型：Swift 侧串行队列调用；注册表线程安全，插件方法不保证并发。
- JVM 启动参数需含 `-Dfile.encoding=UTF-8`（见 DESIGN.md §2），
  否则中文日志/字符串在默认编码下乱码。

## 明确不支持

`android.webkit.WebView` 真渲染、UI 控件、媒体播放类、`.so`
（Phase 3b Unicorn 前命中 native 明确报错并记入缺失统计 kind=native）。

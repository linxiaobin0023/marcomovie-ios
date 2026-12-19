# Android / 宿主 shim 清单（CSP 线 C）

原则：纯 Java 三方库打包真身（不写垫片）；只有 `android.*` 与 CatVod 宿主契约类自写。
优先级 P0=没有就跑不起来，P1=常见 spider 会命中，P2=长尾命中再补。
补齐顺序由 host 侧缺失类/方法统计驱动（见 DESIGN.md §4），本清单是首版面。

## A. CatVod 宿主契约层（自写，P0）

| 类 | 说明 |
|---|---|
| `com.github.catvod.crawler.Spider` | 抽象基类，全部插件继承。方法：init(Context,String)、homeContent(boolean)、homeVideoContent()、categoryContent(String,String,boolean,HashMap<String,String>)、detailContent(List<String>)、searchContent(String,boolean)、searchContent(String,boolean,String)、playerContent(String,String,List<String>)、liveContent(String)、destroy()、manualVideoCheck()、isVideoFormat(String) |
| `com.github.catvod.crawler.SpiderDebug` | log(Throwable/String) 静态日志 |
| `com.github.catvod.net.OkHttp` | 插件最常用静态封装：string(url[,headers])、post(url,params[,headers])、newCall、client()、dns()、getHeaders、cancel(tag)。内部转真 OkHttp |
| `com.github.catvod.net.OkResult` | code/body/headers 载体 |
| `com.github.catvod.utils.Util` | md5、base64、getSize 等工具（按命中补方法） |
| `com.github.catvod.utils.Json` | isJson / parse 等（转 org.json/Gson） |
| `com.github.catvod.utils.Path` | files/cache 目录、读写文件（映射沙盒 csp 目录） |
| `com.github.catvod.utils.Prefers` | get/put 键值（文件-backed，与 SharedPreferences 共用存储） |
| `com.github.catvod.utils.Notify` | toast 降级为日志（P1） |
| `com.github.catvod.bean.*` | 部分插件自带 bean 时不需宿主提供；宿主版 Result/Vod/Class 按命中补（P1） |

## B. org.json（自写实现，语义对齐 AOSP，P0）

`JSONObject / JSONArray / JSONTokener / JSONException / JSONString / JSONStringer` 全套
（host/src/org/json 自写，非 AOSP 源码移植）。注意安卓版 org.json 与桌面版行为差异
（opt* 语义、NULL 哨兵、Integer 优先数字解析、checked JSONException），不能用
org.json:json 的 Maven 版凑。2026-12-19 第二轮补齐 append/increment/putOnce/
toJSONArray、JSONTokener.nextTo/skipPast/skipTo/next(int)、JSONArray.put wrap 与
join 嵌套、optString 数字格式化。

## B2. dalvik.system（自写垫片，2026-12-19 第二轮）

| 类 | 实现要点 |
|---|---|
| `dalvik.system.BaseDexClassLoader` | dexPath（冒号分隔）逐个经 DexConvert（dex2jar+ASM）转 class jar，md5 缓存到 optimizedDirectory/workdir/dexopt，URLClassLoader 语义加载；findLibrary 恒 null（无 .so 能力） |
| `dalvik.system.DexClassLoader` | Android 构造签名，内部走 BaseDexClassLoader 运行时转换 |
| `dalvik.system.PathClassLoader` | 同上 |
| `dalvik.system.InMemoryDexClassLoader` | 内存 dex 字节落盘缓存后同一管线 |
| `dalvik.system.DexFile` | loadDex/entries/loadClass 经转换 jar |

注意：王二小类 native 守卫壳（壳 dex + assets 加密真 dex + .so 解密后 native
构造 DexClassLoader）在 .so 不可运行（Phase 3b Unicorn）时仍全灭，本垫片解决
纯 Java 插件运行时释放 dex 加载与 dalvik.* 引用缺类。摸鱼儿加密 ext 站
（App88/FishHxq 等）依赖 jar 内 bridge 解密/FishGuard native，ext 原样透传，
host 侧无法代解密，失败归类 bridge 不可用。

## C. android.*（自写垫片）

### P0
| 类 | 实现要点 |
|---|---|
| `android.content.Context` | 抽象类 + HostContext 实现：getFilesDir/getCacheDir/getExternalFilesDir→沙盒目录；getSharedPreferences→文件实现；getPackageName→固定值；getSystemService→按名降级返回 null 或桩；getAssets→jar 内 assets 目录；getContentResolver/getResources→桩 |
| `android.content.SharedPreferences` + Editor | 接口 + 文件-backed 实现（JSON 落盘，按 name 分文件） |
| `android.util.Log` | d/e/i/w/v 转 host 日志 |
| `android.util.Base64` | encode/decode/decode(String,int) 转 java.util.Base64（注意 NO_WRAP/URL_SAFE 标志） |
| `android.text.TextUtils` | isEmpty/equals/join/split 等常用子集 |
| `android.net.Uri` | parse/getScheme/getHost/getPath/getQueryParameter 等解析子集（内部转 java.net.URI + 手写 query 解析） |
| `android.os.Build` | 静态字段：MODEL/MANUFACTURER/SDK_INT（给合理固定值，部分 spider 做 UA/风控判断）+ VERSION 子类 |

### P1
| 类 | 实现要点 |
|---|---|
| `android.util.Pair` | first/second 泛型对 |
| `android.os.Handler / Looper / Message` | post/postDelayed 转单线程 executor；myLooper/getMainLooper 返回桩；sendMessage 降级执行 |
| `android.os.Bundle` | HashMap 载体子集 |
| `android.content.Intent` | 字段载体子集（action/data/extras），startActivity 降级日志 |
| `android.content.res.AssetManager` | open(name) 读 jar assets |
| `android.webkit.CookieManager` | 内存 cookie 表（部分 spider 存登录态） |
| `android.webkit.WebView` | **不实现**：命中即抛可诊断异常（WebView 嗅探走独立引擎线） |
| `android.app.Activity / Application` | 空桩类（仅为类加载不失败；方法命中抛异常） |
| `android.graphics.Bitmap / BitmapFactory` | 桩（验证码类 spider 会命中；真实现需图片编解码桥，P2 评估） |
| `android.util.Xml` | 转 javax.xml 或手写 pull 解析子集（P2） |
| `android.provider.Settings` | Secure.ANDROID_ID 给固定派生值（P1，风控指纹） |
| `android.telephony.TelephonyManager` | 桩（getDeviceId 等返回空） |
| `android.net.ConnectivityManager / NetworkInfo` | 恒报已连接 |
| `android.os.Environment` | getExternalStorageDirectory→沙盒目录 |
| `android.system.Os / StructStat` | 按命中补（P2） |

## D. 纯 Java 三方库（打包真身进 host.jar）

| 库 | 理由 |
|---|---|
| OkHttp 4.x + Okio + Kotlin stdlib | 插件直接 import okhttp3 极普遍；版本与安卓端对齐 |
| Gson | 插件常用 |
| Jsoup | XPath/HTML 类 spider 重度依赖 |
| dex2jar 核心 + ASM 9.x | 转换管线（DESIGN.md §3） |
| （按命中）Rhino / BouncyCastle / commons-lang3 / guava 子集 | 统计驱动，不预装大包 |

注意：Kotlin stdlib 与 OkHttp 的 `kotlin.Metadata` 等在 Zero 上无特殊问题；
OkHttp 的平台探测（Platform）走 Android 分支会找 android.* 类，需在 host 侧
预置系统属性或补齐其探测的类（集成时实测）。

## E. 明确不支持（命中明确报错，不静默假成功）

- `android.webkit.WebView` 真渲染、UI 控件类（android.view.* / android.widget.*）
- `android.media.*` 播放类（播放归 AVPlayer/mpv 线）
- 任何 `System.loadLibrary` 的 .so（Phase 3b Unicorn 前明确标注 needsNative）
- `java.desktop`/AWT（headless 未构建）

## E. JDK 缺失模块 shim（iOS 镜像只有 java.base，2026-12-19）

| 类 | 说明 |
|---|---|
| `java.util.logging.*` | 自写精简 shim（Logger/Level/LogManager/Handler 系/Formatter 系/LogRecord 等 18 类），随 host.jar 分发，JvmBridge 点火后 JNI DefineClass(NULL) 定义到 bootstrap；禁止 -Xbootclasspath/a（bootstrap zip 崩溃），app classpath 直载抛 Prohibited package name |
| `sun.misc.Unsafe/Signal/SignalHandler` | 自写 shim 反射委托 jdk.internal.misc（方法名双时代回退）；构建 JDK 17 jmod 类与 iOS JDK 27 快照内部字段错位，不可用 |
| `jdk.nio.zipfs.*` | 构建 JDK jmod 提取进 host.jar + META-INF/services 注册（dex2jar zipfs 依赖） |

# Codex 继续研究清单（2026-12-19）

背景：MarcoMovie iOS 纯本地版，仓库 linxiaobin0023/marcomovie-ios，main 已含六大引擎（CMS/JS/drpy/Python/WebView/CSP JVM）、BT、网盘、AI。Codex 分支 codex/csp-269c299 的三处改进（play 成对数组、parse=1 嗅探、CipherCompat）已由 Muse 挑拣移植到 main，请基于最新 main 研究，不要基于旧基线 aef0369。

## 未解决问题（按优先级）

1. **AiNew/AiPan/AiQw 类 CSP 站 PAC 崩溃根治**
   现状：OpenJDK Zero CompilationPolicy::compile_if_required 对 merge.y3.m.c 虚调用解析 PAC 崩溃；-Xint/-UseCompiler/CompileThreshold 拦不住。现预检隔离跳过，站不可用。
   方向：换带修复的 OpenJDK 构建（自建/Nucleus jdk-mobile）、或转换层改写高危类形态、或定位 Zero 判定逻辑补丁。

2. **摸鱼儿 FishGuard 加密 ext**
   现状：FishGuard-v8.so 708KB 约 50 native 方法（extDe/AES/honHon 签名/host guard lease），加密 ext 站不可用，摸鱼儿 12/30。
   方向：优先逆 extDe/aesDec 纯函数（静态逆向或 Unicorn 模拟提取算法），纯 Swift/Java 复现，不引入服务端。

3. **王二小内层 libwex MyCrypto**
   现状：守卫壳已 S-box 解密（cipher=rol1(plain) XOR 0x5F），16/30；内层 MyCrypto 27 native 方法影响少数站。
   方向：同上，逆 MyCrypto 纯函数；同时做 S-box 轮换兜底（内嵌模拟通用解或定期提取新表）。

4. **Pan/Push 运行时下载 .so 的 CSP 站**
   现状：插件运行时下载 arm64 ELF .so 并 System.load，iOS 无法加载，降级报错。
   方向：识别常见 .so 功能（多为加密/签名），纯代码复现或 shim 拦截。

5. **CSP home items=0 的 APP 类源**（厂长/粉猪/咸鱼等约 16 站）
   现状：home 只回分类、条目为空，三级兜底后仍无条目。
   方向：逐站看 categoryContent 入参形态与 ext 依赖，补宿主兼容。

6. **drpy 官方站 detail 入参形态异常**（vod_url.split 异常）

## 约束
- 纯本地，不接受服务端方案；按原生 iOS App 开发，LiveContainer 只是安装容器，不依赖特殊 entitlement/App Extensions。
- Mac 构建串行限并发（MM_SERIAL），跑完 simctl shutdown all，防拖卡 Mac。
- 提交到新分支并附自测数据（单测数、五配置试跑通过率），不要直接改 main；Muse 核实后挑拣合并。
- 自测口径：单测全过；五配置 牛虎/潇洒/摸鱼儿/王二小/用户补充 前30站试跑。

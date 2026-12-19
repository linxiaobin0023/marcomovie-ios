# 王二小/摸鱼儿 native 守卫壳纯本地解法报告（2026-12-19）

## 结论先行
- **王二小已打通（PoC 成功）**：守卫壳解密只是固定字节替换表，纯代码可复现，不需要 Unicorn、不需要服务端。解密后是标准 jar（classes.dex 1210 类），可直接进现有 dex2jar 管线。
- **摸鱼儿部分可解**：dex 本身是真身（1661 类），只有部分站依赖 FishGuard native 加密/bridge；.so 为 C 实现、无 svc 系统调用，Unicorn 模拟路线可行但工作量明显大于王二小。

## 王二小 PoC 过程
1. 样本：配置 `https://9280.kstore.vip/wex.json`，spider jar 1,073,701 字节，md5 与配置一致。jar 内：壳 classes.dex（148 类，148 个 *Guard 桩 + DexNative/Init）、`assets/wexguard_v8.so`（48KB）、`assets/wexshinidie.guard`（1,009,990 字节加密真 jar）。
2. .so 分析：仅导出 JNI_OnLoad + `.datadiv_decode…`（init_array，OLLVM 数据分割混淆，字符串 XOR 0x70 存储、init 时原地解码）；导入仅 13 个 libc 函数。RegisterNatives 注册 DexNative.proxyInvoke/getSpider/getLoader 三个方法。
3. Unicorn 模拟（VM x86 上模拟 aarch64，假 JNIEnv/JavaVM + libc 桩）：init → JNI_OnLoad → getLoader(context) 全程跑通。native 流程：Init.classLoader().getResourceAsStream("assets/wexshinidie.guard") → 8192 字节分块读 → GetByteArrayElements 原地解密 → 写出 `sharedb/config.db` → DexClassLoader 加载。拦截 OutputStream.write 捕获解密产物。
4. 解密产物：标准 zip（PK 头），含 classes.dex（2,199,376 字节，1210 类，真 spider 全在）、`assets/libwex_v7/v8.so`（内层 native，MyCrypto 等 27 个 native 方法，属下一层问题）。
5. **算法逆向**：明密文逐字节对照证明是固定 S-box 替换（同一明文字节永远映射同一密文字节）。公式：`cipher = rol1(plain) XOR 0x5F`，仅 4 个字节例外（0x2B/0xAB/0xAD/0xAE 两两交换，疑似故意扰动）。用完整 256 字节表（sbox.json）解密与模拟产物逐字节一致。

## iOS 落地方式（推荐）
- 导入 CSP jar 时探查：若含 `assets/*.guard` + DexNative 壳类，先用 S-box 表解密 guard 文件得真 jar，再走现有转换管线。纯 Swift 十几行，零新依赖。
- 风险：S-box 可能随版本轮换（jar 每日更新，md5 变化）。兜底方案是把本次 Unicorn harness 思路移植为 iOS 内嵌模拟（Unicorn TCI），通用解所有同类壳；或每次更新时在开发侧重跑 harness 提取新表。建议先上 S-box 快路径 + 解密后 zip 魔数校验，失败再提示。
- 内层 libwex.so：真 dex 里 MyCrypto（aesCbc/extDe/签名等 27 个 native 方法）被部分站调用，这部分站仍会降级；多数站纯 Java 可跑。后续可对 MyCrypto 做同样的模拟/逆向（AES 类方法大概率可纯代码复现）。

## 摸鱼儿评估
- spider jar 2,998,750 字节，classes.dex 5.7MB/1661 类为真身，`assets/FishGuard-v8.so` 708KB。
- FishNative 约 50 个 native 方法：extDe/extEn、urlDe、aesEnc/Dec、_secAesCbc*、honHon 签名、guardLease/hostInit 等宿主守卫（lease/防篡改/popup）。
- .so 为 C 实现（非 Go 运行时本体，startGo 只是命名），导入约 60 个 libc 函数（含 pthread/file IO），无 svc 直调。Unicorn 模拟需补文件系统/pthread 桩并绕过 host guard 校验，估计数天工作量；且 guardLease 类校验可能绑定宿主环境，成功率不确定。
- 现状影响有限：摸鱼儿 12/30 已通，失败多为加密 ext/bridge 站。建议排在王二小落地之后，优先模拟 extDe/aesDec 等纯函数型方法（无状态、易验证）。

## 产物
- `docs/guard-poc/emu.py`：Unicorn 模拟 harness（假 JNI + libc 桩 + write 捕获），VM 上 `pip install unicorn` 后可复跑。
- `docs/guard-poc/sbox.json`：王二小 guard 解密替换表（密文→明文方向需取逆表，见报告公式）。
- 未做 Mac 构建（按要求避开过载的 Mac）；未改工程代码。

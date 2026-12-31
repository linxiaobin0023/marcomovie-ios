# AGENTS.md — 缤果TV（BingTV）iOS

自用原生 iOS App，LiveContainer 只是安装容器，按原生标准开发。
不内置内容源；纯本地，无伴侣服务、无服务端解析。

## 先读顺序

1. 本文件（纪律与索引）
2. 改哪个子系统，先读 `docs/subsystems/` 对应页（只写当前实际行为）
3. 动手前扫 `docs/lessons.md` 里与本批相关的教训
4. 跨源收藏/聚合搜索接线读 `docs/跨源收藏与聚合搜索治理设计.md`

## 子系统页

- `docs/subsystems/播放.md` — 双引擎（mpv+AV）、选线、首帧、强制硬解
- `docs/subsystems/源引擎.md` — CMS/JS/drpy/Python/CSP/WebView/源插件
- `docs/subsystems/网盘扫码.md` — 五家扫码、缺 cookie 弹窗
- `docs/subsystems/存储凭据.md` — store、Keychain、凭据边界
- `docs/subsystems/UI规格.md` — D4 Muse Glass 定调与硬要求
- `docs/subsystems/短剧.md` — 短剧数据层、信号识别、供给探针
- `docs/subsystems/构建发布.md` — Mac 串行、模拟器预览、IPA、推送纪律

## 纪律

- **改行为必改对应子系统页**，同批提交；造成回归的教训追加 `docs/lessons.md`。
- 完整功能 + 完整测试后才交付，不让用户测半成品；模拟器先行，IPA 后置。
- 验收通过后先汇报验收证据并问用户要不要出 IPA，不要自动出包（2026-12-27 用户新规矩）。
- Mac 构建/模拟器串行限并发，跑完 shutdown，不冻结用户机器。
- 推送攒批；推送前先拉远端对账三方合并，禁止快照覆盖；发起推送立刻提醒批准卡。
- 其他 agent（Codex/Gemini/Antigravity）产出先汇报解决了什么、未解决什么、是否值得采纳，并核实声称数字，再合并。
- 强制硬件解码开启是用户明确要求，永不提议摘掉；解不了自动软解兜底。
- 凭据（源包 ticket、订阅私有参数、Cookie、UUID 配置）不进仓库、不进日志、不转发。
- 第三方插件格式只借鉴思路与格式兼容（clean-room），不复制代码（PolyForm Noncommercial）；用户可见文案一律中性表述，不出现第三方产品名，以免误解为官方合作。

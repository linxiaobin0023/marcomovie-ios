# 短剧 Feed（线 C）整合说明

入口：`ShortDramaView`（`MarcoMovie/Features/ShortDrama/`）。
本线只做了 Feed 视图与播放控制，未改 RootView / 我的页 / 下载迁移（线 B），
未改供给数据层（线 A），未跑 Mac 构建/模拟器（主线串行），未推送、未出 IPA。

## 文件

- `ShortDramaView.swift` — 全屏竖屏沉浸流 UI（分页手势、右侧操作栏、
  底部标题简介+集数选集 chip+可拖进度、底部选集面板、剧集信息浮层、海报选片入口、空/失败/加载态、双击爱心）。
- `ShortDramaFeedModel.swift` — Feed 状态机 + 播放控制
  （复用现有 `PlayerSession` 三引擎与 `PlayerEngineSelection` 选引擎/
  失败兜底/失败记忆；网盘线走原 load 路径吃多连接加速；强制硬解不触碰）。
- `ShortDramaFeedModels.swift` — 数据契约 `ShortDramaFeedProviding`、
  `ShortDramaFeedItem`、动作注入 `ShortDramaActions`、纯逻辑
  `ShortDramaFeedLogic`（切条/预取/失败跳过/进度/画幅/双击取舍/选集分组）
  与剧集锁定状态机 `ShortDramaSeriesLockMachine`。
- `MarcoMovieTests/ShortDramaFeedLogicTests.swift` — 纯逻辑 + 模型失败链单测。

## 线 B 整合（Tab）

```swift
// 无供给时先这样放，空态引导导入；线 A provider 落地后替换 provider。
ShortDramaView(actions: ShortDramaActions(
    isFavorite: ShortDramaActions.live.isFavorite,
    toggleFavorite: ShortDramaActions.live.toggleFavorite,
    openPosterPicker: nil,           // nil = 内置海报网格兜底；线 A 注入选片页时传回调
    importSource: { /* 跳源管理/导入页，务必接上，否则空态只有文案 */ },
    recordProgress: ShortDramaActions.live.recordProgress))
```

注意：

- 视图自带 `ignoresSafeArea` + 深色外观；底部控件按
  `safeAreaInsets.bottom` 自动避让 TabBar，视频在玻璃 TabBar 下透出。
- 切 Tab 靠 `onDisappear`/`scenePhase` 暂停、回来续播（用户手动暂停过不擅自起播）。
  若线 B 用自绘 dock 且不触发 `onDisappear`，需在切 Tab 时显式调用
  模型 `hide()/show()`——目前模型是视图私有，届时把模型提升为外部持有再传。
- 不跳影视海报详情页：剧集信息走 Feed 内信息浮层（线 A
  `ShortDramaInfoSheet` 落地后主线整合替换），选集走底部面板。
- 海报选片：顶栏网格「选片」按钮。注入 `openPosterPicker` 时外部
  负责呈现选片页，点选后调用视图层传入的回调
  `(ShortDramaFeedItem) -> Void`（选片页关闭时调用），Feed 直接
  进入该剧剧集模式；未选关闭不要调用。未注入时用已加载条目
  海报网格兜底，点选同样进剧集模式。

## 线 A 整合（供给）

实现 `ShortDramaFeedProviding` 三个方法：

```swift
final class MyShortDramaProvider: ShortDramaFeedProviding {
    func loadFeed(cursor: String?) async throws -> ShortDramaFeedPage {
        // 决定 Feed 放哪些剧（短剧分类/聚合/推荐），一页若干条。
        // 无供给返回空 items（不要抛错，空态≠失败态）。
        // item.id 建议 "\(source.id)|\(item.id)|\(episode.id)"，分页去重靠它。
        // episode 可为 nil（只给剧目），但给了 episode+lineName+totalEpisodes
        // 首帧更快、集数文案更准；resumeSeconds 可填历史进度。
    }
    func resolvePlayable(_ item: ShortDramaFeedItem) async throws -> PlayResult {
        try await ShortDramaEngineResolver.resolve(item)  // 现有引擎 play()
    }
    // episodes(for:) 有默认实现（引擎 detail 选线），可不写。
}
```

纪律：

- 纯本地、不打包源；provider 只用用户已导入的源。
- `PlayResult` 可能含 ticket/直链/cookie：视图层只内存缓存（上限 6 条、
  失败淘汰），不落盘、不进日志；provider 抛错文案也不要拼直链/参数
  （视图层已做人话化兜底，但别依赖它）。
- 预取只预解析下一条（不预拉媒体），provider 的 resolve 若有副作用
  （如网盘转存）需能承受「预解析了但用户没滑到」。
- 分页：`nextCursor` 非 nil 时视图滑到倒数第二条自动补页并按 id 去重。

## 已实现行为清单

- 推荐模式上下滑切不同短剧自动播放（一次手势最多一格，甩动预测位移生效，首尾橡皮筋）；连续播放≥15 秒或进度≥30% 自动锁定当前剧集进剧集模式，上下滑改切同剧上一集/下一集，底部徽标退出回推荐原位置（同集不自动重锁）。
- 单击暂停/继续（无延迟）；双击收藏只加不减（防误触刷掉收藏，
  取消走右侧心形按钮），爱心动画。
- 当前集进度条可拖（叶节点订阅时间轴），时间标签 tabular。
- 底部标题区集数 chip「第 N 集 · 共 M 集 · 选集」点按打开底部选集面板（5 列集数网格、30 集分组区间、当前集高亮+打开定位、本会话已看标记、加载/失败重试、点集即播并进/保持剧集模式）。
- 追剧收藏（接 AppStore 跨源收藏）、剧集信息、静音、刷新、海报选片。
- 底部标题/集数/源名/年份·类型·备注/简介（点按展开）。
- 下一条/剧集模式下一集预解析；播完自动下一集并锁定（推荐模式无下一集才回下一条，最新集停住提示退出回推荐）。
- 解析/引擎失败：引擎先兜底换一次（mpv↔FS 互兜不落 AV），
  仍失败推荐模式自动跳过（连续上限 8 次并提示），剧集模式停错误卡给重试/跳过这一集；
  手动滑回失败条停错误卡。
- 横屏片完整装框不裁切 + 海报模糊底衬；竖屏片裁切 ≤25% 才铺满。
- 切 Tab/退后台暂停并写历史进度，回来续播；暂停/切条/失败重置锁定连续计时。
- 无供给空态引导导入；供给失败态重试；加载/缓冲态玻璃胶囊。
- D4 黑白灰毛玻璃（`mmGlass(dark:)`），无蓝紫、无彩色强调
  （收藏心形为白色填充，不用红色）；Dynamic Type 上限 AX2；
  VoiceOver 标签 + 上/下一条自定义动作；Reduce Motion 降级动画。

## 已知取舍 / 待整合

1. **静音**：AV 引擎原生静音；mpv/FS 基线无公开静音 API
   （FS 运行时无 volume 符号），暂走系统音量压 0 + 取消/离页恢复原值
   （用户中途自调音量则不覆盖）。整合项：mpv 补 `mute` 属性、
   FS 运行时补 volume 符号后改三引擎原生静音，删系统音量路径。
2. **未编译验证**：按纪律未跑 Mac 构建/模拟器。整合第一步串行构建，
   重点看：`SystemVolume`（PlayerControlsOverlay 内部符号）可见性、
   三引擎 `$state` 等发布者、底部选集面板/信息浮层/海报网格布局。
3. **手感未实测**：分页跟手/吸附、单击双击并存的实际触发、
   进度拖动与分页手势冲突、选集面板滑出与定位、TabBar 避让高度、
   横屏片底衬观感、真机硬解（模拟器软解）、网盘线在 Feed 里的
   多连接加速吞吐、切 Tab 续播时延。须模拟器逐项点按 + 真机确认。
4. 子系统页（`docs/subsystems/UI规格.md`/`播放.md`）未改——本线范围
   限定 Features/ShortDrama；整合时按 AGENTS 纪律同批补记短剧 Feed 行为。
5. 合成预览 provider 解析恒失败（只验布局与失败跳过），
   SwiftUI Preview 里会很快跳到错误卡，属预期。

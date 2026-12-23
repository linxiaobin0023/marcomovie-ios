# UI 规格（当前行为）

- D4 Muse Glass 定调：简单毛玻璃、黑白灰、浅色暖灰（底 #F5F3F0 卡 #FBF9F6，非纯白）、无蓝紫 AI 味；设计标准在 workspace/design-system/MUSE-GLASS-DESIGN-STANDARD.md。
- 官方 iOS Liquid Glass TabBar（iOS 26+ 官方 TabView，低版本回退自绘），不自绘大胶囊。
- 首页 Hero 贴顶是用户需求不是 bug，测试不得「修复」；Hero 轮播+历史横滑+切源胶囊；首页媒体库区块已按用户要求移除（入口在「我的-网盘与媒体库」）。
- 全 App 弃系统 Form/List 换自绘卡片（Section supplementary view 白块根因）；播放器深色 Liquid Glass、高频操作在进度条底栏、选集右抽屉（横屏 26%）、更多面板只保留外层 X 关闭。
- 品牌：缤果TV / BingTV，0.1.0，作者 Bing，图标为用户 Gemini 设计，不再 AI 生成迭代。
- 验收：逐页截图+实际点按路径（转场/旋转/切集），截图通过不等于手感通过；P2 清单见 docs/UI验收问题清单.md。
- 收藏/历史跨源合并：facet 筛选条（全部/各源/已删除的源）+按时间倒序；点现存源条目先切当前源再进详情，失效源条目行尾「找同名」跳聚合搜索，不进死详情。
- 聚合搜索出聚合卡网格（同名多源一张卡，卡序增量稳定不打乱已读），点卡进健康最优源，「N 个源」角标选源；部分失败顶部明示「X 个源无响应，其余结果如下」，与真空态分开。
- 无障碍与大字体（2026-12-23）：设计系统字体按 Dynamic Type 缩放（UIFontMetrics 按文本样式缩放 D4 基准字号，token 为计算属性避免缓存旧字号）；主要控件有效热区不小于 44pt；空状态/chip/带标签字段统一收敛到 Core（EmptyStateView/MMChip/MMLabeledFieldRow），不再保留页面私有副本；底部净空与空状态尺寸走 MMDesign.Layout token。
- Dynamic Type 上限是有意取舍：详情 AX3、详情小窗 AX1、全屏播放器根层 AX1（顶栏/toast/错误卡/控制栏同步）、选集抽屉 AX2、播放器更多与云盘/AI/插件 sheet AX3、首页 Hero AX2。VoiceOver 标签不受字号上限影响。
- Reduce Motion / Reduce Transparency / Increase Contrast：RootView 监听系统通知并递增环境 revision，玻璃/chip/微光组件订阅刷新；字幕底衬在减少透明度/增强对比时提高不透明度并加描边。系统设置运行中切换的刷新时机未在模拟器自动证明，需真机确认。
- iPad regular：主页面与表单内容限宽居中（mmReadableContentWidth），Hero 文案限宽 760；2026-12-23 iPad Pro 11 模拟器抽查首页/设置/播放器无白块与明显错位，详情因该模拟器无当前源只验到无源兜底态。

# MarcoMovie UI 验收问题清单（2026-12-19）

验收范围：五 Tab / 详情 / 播放器 / 搜索 / 源管理 / 设置 / 网盘 / AI / 下载 / 收藏 / 引导 / 调试 / 日志，浅+深截图（`build/screenshots/ui-acceptance/`，38 张）+ 代码逐页审计。基准：D4 Muse Glass 标准（20pt 边距、卡圆角 26、行高 54、图标槽 28、字阶 28/20/15/13.5/12.5）。

## 根因（用户截图的纯白方块）

三层叠加：① SwiftUI `Form/List` 的 Section header/footer 是系统 supplementary view，自带纯白（浅）/纯黑（深）背景，`.listRowBackground` 只刷行、永远刷不到 header/footer——设置每节标题+长脚注、我的「关于」、源管理「订阅/内容源」、导入页脚注全是这样白的；② `mmPageBackground()` 只藏滚动底，暖灰 canvas（#F5F3F0）反而衬得冷白块更明显；③ 多页整节/整页漏刷行背景（备份节、在线弹幕/字幕、调试五页、源管理两个 sheet、收藏 plain List）。

**根治**：用户面页面全部弃用 Form/List，改自绘卡片体系 `Core/FormComponents.swift`（MMFormPage/MMFormSection/MMNavRow/MMActionRow/MMToggleRow/MMTextFieldRow/MMSegmented/MMInfoSection）。删除全局 `UITableViewCell/UICollectionViewCell.appearance()` 背景 hack 与系统 segmented 外观注入（无效且污染）。收藏保留 plain List（滑动删除）但行底透明+hairline 分隔+20 内缩。

## P0 阻断级（已修复）

1. 设置/我的/源管理/导入/备份/在线搜索/调试/下载/播放器 sheet 的 Section header/footer 纯白（深色纯黑）方块与暖灰卡割裂 → 全迁自绘卡片。
2. 首页 Hero 海报不填充、左右大黑柱（PosterView scaledToFill 无 frame 约束）→ Color.clear overlay 填充模式。
3. 首页/AI/榜单推入搜索是嵌套 NavigationStack、返回路径可疑 → SearchView embedded 推入版（无栈、系统返回、无重复页眉）。
4. 详情导航黑带+标题重复+双收藏钮 → 导航栏透明压头图、删工具栏标题与心形，保留正文 38pt 标题+玻璃心形。
5. 播放器错误卡黑底不可见+系统 bordered 按钮割裂 → mmGlass 深色卡圆角 26+46 高胶囊按钮（主白底黑字/次玻璃）。
6. 续播 Toast 浅色下黑字压黑胶囊不可见（动态 token 用在恒黑底）→ 恒白。
7. 迁出 List 后滑动删除丢失、删除/编辑藏进长按 → 源/订阅/下载行尾显式「…」菜单（44pt 热区），刷新钮 44 热区。
8. MMFormPage 在 sheet 里底部 120pt 空白 → bottomInset 参数化（页 120 / sheet 32）+ 键盘交互收起。
9. Toggle VoiceOver 无标签、分段无选中 trait → accessibilityLabel + isSelected。
10. 首页右上铃铛误链源管理（语义错）→ antenna 图标+无障碍标签。

## P1 明显不一致（已修复）

11. 我的页标题下大空档、行高约 76、图标宽不一、chevron 过淡 → 自绘页眉+行高 54+图标槽 28/19pt+chevron 13 semibold。
12. 系统 segmented 深色选中态与轨道同色不可见、高度失控约 64 → 自绘 MMSegmented（滑动指示块 matchedGeometry、深色选中 #3A3A3C、总高 44）。
13. 分隔线从图标底下穿过 → MMFormDivider(inset:) 图标行 56 / 文本行 16。
14. 行按压缩放整行露卡底 → MMRowPressStyle 背景高亮不缩放。
15. 日志页系统白/黑底、padding 8、按钮无热区 → mmPageBackground+20 边距+44 热区。
16. 在线弹幕/字幕 sheet 无关闭钮、搜索错误被配置提示遮蔽 → 「完成」钮+错误优先。
17. 搜索框两套规格（首页 50/25 vs 搜索页 44/22）→ 统一 50/25/18；「加载更多」系统 bordered → 46 胶囊玻璃。
18. 收藏空状态星标与详情心形语义错位 → 心形+文案；空状态圆 84→72。
19. 浅色 textTertiary #9A9AA0 对比 2.53:1 小字糊 → #76767E。
20. 源行标题 13.5 小于表单行 15、「设为当前」小钮热区 28 → 标题 15 semibold、操作收进「…」菜单。
21. 下载说明卡过米黄、标题过大、文字墙 → bgCard 圆角 26+标题 15 semibold；列表改自绘卡、删除可见入口。
22. 云盘/AI/日志页导航标题层级不一 → 统一 mmNavigationBar（canvas 底+墨色返回）；云盘首页补齐。
23. AI 挑片重复导航标题 → 删除，保留正文标题。

## P2 细节（已修复部分 / 记录待续）

24. 圆角 circular 非 continuous → mmCard/玻璃统一 .continuous。
25. 收藏 List 行左 inset 系统默认 → 20。
26. 截图验证模式 fullScreenCover 下沉/与引导 cover 竞争、设置页截不全 → 改根视图直达。

### 记录未修（下一轮）

- 五 Tab 页眉高度：首页问候头与 MMRootHeader 52 标题顶差约 36pt，切 Tab 跳动。
- 空状态五处位置不一（偏低）、主按钮 46 vs 标准 54；下载空状态+说明卡层级倒置。
- 云盘首页与浏览页两套行规格；云盘空/载/错三态临时文本；添加账号 7 类型网格末行孤儿、图标不分、field 每框阴影卡。
- AI 页字号脱离字阶（24/16.5/13.5 tertiary）、输入区 disabled/loading 态跳变、气泡圆角三档。
- 详情分区间距双重计数（实际 50/50/42 vs 标准 30）、已看集无状态样式、线路 pill 绿点假状态致宽度跳。
- 浅色骨架屏对比 1.10 近乎消失；深色卡无描边靠阴影无效。
- 底部净空五页五样（110/120/20/无），统一 token 待做；sheet detents/背景规格不一。
- 播放器底栏分布空洞、进度钮越界、顶栏钮 38 vs 标准 42；字幕与面板重叠。
- 引导页主次倒置（跳过是主按钮）、上下大空洞。
- 全站固定字号无 Dynamic Type；Theme 旧 token 层与 MMDesign 并存。
- 设置长脚注墙（弹幕/AI 节 90–110 字）；文本行 placeholder 即标签；备份恢复无确认。

## 复验

- Mac 串行构建成功，IPA 更新 `~/MarcoMovie-IPA/MarcoMovie.ipa`（73M）。
- 模拟器浅+深 38 张截图目视：我的页「关于」白块消除、行高 54、分隔线对齐图标槽、官方 Tab 栏与内容间距正常；设置/源管理/云盘/AI/下载/收藏/搜索/引导/调试/导入/播放器逐页无白块、无黑带（截图模式根直达后复拍确认）。
- 手感类（Tab 滑动扭曲、过渡、分段滑动块）模拟器无法验证，需真机确认。

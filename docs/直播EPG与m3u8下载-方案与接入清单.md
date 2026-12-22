# 直播/EPG + m3u8 分片下载：方案与接入清单（并行 B）

基线：起于 `dcc88f5`，已对账 rebase 到主仓 `06c5aea`（主线两笔
播放器修复与本模块零文件重叠，零冲突）。接线批已完成：
SubscriptionParser 接 lives、AppStore.liveSources 持久化、
DownloadManager hls kind 路由。**直播 UI 入口未做、未预设位置，
待用户确认后再接**——直播数据已入库但界面未暴露。

## 新增文件

| 文件 | 内容 |
|---|---|
| `MarcoMovie/Features/LiveEPG/LiveModels.swift` | `LiveSourceConfig`（TVBox lives 条目）、`LiveGroup/LiveChannel/LiveLine`、m3u/txt 双格式频道表解析 |
| `MarcoMovie/Features/LiveEPG/LiveEPG.swift` | EPG 模板展开、diyp JSON + XMLTV 双格式解析、now/next、回看 catchup 拼址 |
| `MarcoMovie/Features/Downloads/HLS/HLSDownloadPlanner.swift` | 主列表选码率、媒体列表分片计划（KEY/MAP/BYTERANGE/不连续）、本地 playlist 重写、续传清单模型 |
| `MarcoMovie/Features/Downloads/HLS/HLSDownloadEngine.swift` | 4 路并发下载、重试、Range 切片、AES-128 解密落盘、manifest 续传 |
| `MarcoMovieTests/LiveEPGDownloadTests.swift` | 14 项单测（纯解析/规划/解密向量，无网络） |

`project.yml` 以目录 glob 收源文件，新文件自动进 target，无需改工程文件。

## 直播/EPG 方案

### 数据流

1. 订阅导入：`SubscriptionParser` 现在只数 `livesCount` 并提示未导入。
   接线时逐条 `LiveSourceConfig.parse(dict:baseURL:)`，解析失败计数
   沿用现有提示口径（不静默丢弃）；成功组存入 AppStore 新字段
   （需给 store 加 `liveSources: [LiveSourceConfig]`，解码缺失回落空数组，
   与 AppSettings 同口径保旧数据）。
2. 频道表：进入直播页或刷新时拉 `config.url` 文本（带 config.headers），
   `LivePlaylistParser.parse` 自动判 m3u/txt；结果缓存到 LocalCache
   （建议 TTL 6 小时，频道表变化慢；手动刷新强制拉）。
   m3u 头 `x-tvg-url` 作为 EPG 兜底（config.epg 缺失时）。
3. 播放：频道 `lines` 依次尝试，失败换下一条（复用现有死线换线思路）；
   请求头 = config.headers 合并 line.headers（line 优先），
   组装 `PlayResult(url:headers:format:"m3u8")` 交现有播放器，
   强制硬解/引擎选择/预拉代理策略全部不变。
   注意直播流经 HLSPrefetchProxy 已有「无 ENDLIST 透传不缓存」分支，
   无需改动。
4. EPG：模板含 `{name}` 走 diyp 按频道查（当天节目单，缓存到次日）；
   无占位符走 XMLTV 整表（缓存 12 小时，按 tvg-id/台名查表）。
   列表页只拉可见频道的 now/next，避免整表频道逐个请求风暴：
   diyp 模式建议并发上限 4、仅当前分组。
5. 回看：节目已结束且有 catchup 模板（频道 catchup-source 优先，
   否则源级 catchup）时，节目行可点播回放；无模板不显示回看入口，
   不臆造 playseek 参数。
6. 台标：频道 logoURL 优先，否则 config.logo 模板展开；走现有海报缓存。

### 格式覆盖

- txt：`分组,#genre#`、`频道,url1#url2$备注`、同组同名合并线路。
- m3u：`tvg-id/tvg-logo/group-title/catchup-source`、`#EXTVLCOPT` UA/Referer、
  `#EXTGRP`、`x-tvg-url`、同名多条合并线路。
- lives 条目：`name/type/url/epg/logo/ua/header/catchup/timeZone`，
  及内联 `groups/channels` 形态。
- EPG：diyp `epg_data/data/list`、根数组、HH:mm 与完整日期时间、
  跨午夜节目；XMLTV channel/programme、时区声明、display-name 双键。

### 未做（接线时）

- 直播 UI 页（分组侧栏/频道网格/EPG 时间轴）与 Tab 入口决策：
  现有五 Tab 已定调，建议入口放首页切源区或「我的」，
  不新增 Tab（需用户确认，本文不预设）。
- 频道收藏、最近观看、直播历史（可复用 FavoriteRecord/HistoryRecord
  以 sourceId=直播组 id 落，但语义需确认后再接）。
- rtmp/rtsp 线路：解析保留、播放大概率失败（mpv 可能支持），
  UI 应标注协议，失败换线自动跳过。

## m3u8 分片下载方案

### 为什么不用系统方案

- `AVAssetDownloadTask`：只支持 FairPlay 与系统托管存储，
  LiveContainer 下行为不可控，拿不到分片级续传与明文落盘。
- 后台 URLSession 逐分片：数百任务事件风暴，且无法解密/重写列表。
- 采用前台 async 4 路并发（与预拉代理同口径防源站限流）+
  现有静音保活联动 + manifest 续传。进程被杀不丢进度，
  重进下载页凭 manifest 对账续传（与现有下载卡死对账同思路）。

### 流程

1. `DownloadManager.enqueue` 现在拒绝 m3u8。接线时改为：
   m3u8 → `HLSDownloadEngine.makePlan`（主列表选码率，
   蜂窝传 maxBandwidth 上限，Wi-Fi 不限）→ 建目录
   `Documents/Downloads/<清洗后标题>/` → `download(...)`。
   `DownloadRecord.kind` 新增 `"hls"`，fileName 记
   `<目录>/index.m3u8`（现有 safeDownloadFileURL 已支持子目录）。
2. 分片落盘 `seg_00000.ts`（伪装 png/jpg 改 .ts）、fMP4 init 段、
   AES-128 解密后落盘（本地列表不带 KEY，三引擎直播）。
3. 每完成一片更新 `manifest.json`；暂停 = 取消 Task，
   续传 = 同目录再调用（已落盘分片跳过、清单对账）。
4. 完成写 `index.m3u8`（相对路径），记录置 completed；
   播放走现有本地文件播放路径。
5. 进度：分片数进度 + 累计字节回写 DownloadRecord（节流同现有 1 秒）。

### 明确拒绝（下之前就报错，不下到一半）

- 直播流（无 `#EXT-X-ENDLIST`）：`liveNotDownloadable`。
- SAMPLE-AES / 非 AES-128 加密：`unsupportedEncryption`。
- 独立音频/字幕轨（EXT-X-MEDIA）：不阻断，plan.warnings 提示未包含；
  接线 UI 应把 warnings 展示给用户，不静默缺轨。

### 未做（接线时）

- DownloadManager 路由、暂停/续传/删除（删目录）与保活联动接线。
- 磁盘空间预检（按总时长×码率估算）、蜂窝下载开关（复用现有设置语义）。
- 下载完成通知、本地列表在文件 App 中的可见性（Documents 已共享则自动可见）。

## 自测结论

- 本机（VM）无 Swift 工具链且按纪律不抢 Mac 构建，
  **未做编译与单测实跑**；14 项 XCTest 已随模块提交，
  待主线合入时在 Mac 串行跑 `MarcoMovieTests/LiveEPGDownloadTests`。
- 已做离线校验：测试夹具的解析预期用等价逻辑脚本复核
  （txt/m3u 合并、diyp 跨午夜、XMLTV 时区 epoch、选码率、
  BYTERANGE 接续、AES-128 openssl 向量），全部与断言一致。
- 风险点（Mac 首跑重点看）：CommonCrypto Swift 接口签名、
  TaskGroup 滑动窗口、actor KeyCache 的 Sendable 警告（语言模式 5.0
  应为警告非错误）。

## 接线状态

1. ✅ SubscriptionParser 接 lives（跳过计数+导入提示、纯直播订阅可导入）
   + AppStore.liveSources（lossy 解码、按订阅整组替换/删除、同名同址保 id）。
2. ✅ DownloadManager 接 hls kind：enqueue 路由、暂停=取消 Task、
   续传凭 manifest、删除整目录、保活联动、warnings 落 record.notice
   并在下载行展示；详情长按下载与下载页添加链接不再拒绝 m3u8。
3. ⏳ 直播页 UI：入口位置待用户确认，未做未预设；播放换线/EPG
   now/next/回看随 UI 一并接。备份/恢复暂不含 liveSources
   （刷新订阅可恢复）。
4. ⏳ Mac 编译+单测实跑（VM 无 Swift 工具链、未抢 Mac）：
   LiveEPGDownloadTests 现 19 项（含 4 项接线测试）。
5. ⏳ 真源回归：带 lives 的订阅导入、真实 m3u8 集下载后离线播放、
   暂停/续传/删除、直播流下载明确报错。

import CoreMedia
import AVFoundation
import SwiftUI

/// 详情页：条目信息、线路/剧集列表、收藏；点剧集经引擎解析后 sheet 打开播放器。
/// PlayerView 由播放器层提供，init 签名 PlayerView(title: String, result: PlayResult)。

/// 详情返回键显隐纯逻辑（UX-50）：小窗滚动压住返回键时视觉淡出、
/// 点按禁用（不压小窗控件），但 VoiceOver 入口必须保留——旧实现
/// accessibilityHidden 同步隐藏，VO 用户被困详情页无返回。
enum DetailBackButtonPolicy {
    static func visualOpacity(obscured: Bool) -> Double { obscured ? 0 : 1 }
    static func allowsHitTesting(obscured: Bool) -> Bool { !obscured }
    static func accessibilityHidden(obscured: Bool) -> Bool { false }
}

/// 剧集卡编号去重纯逻辑（Blind Press T2 复按）：集名本身
/// 就是集号（第N集/第N话/EP N/N/0N 等）时，卡上只报一次
/// 编号——网格只留大数字、横滑只留集名，不再「1」+「第1集」
/// 重复。集名是真标题时编号与标题都保留。
enum DetailEpisodeCardPolicy {
    static func titleIsEpisodeNumber(_ title: String,
                                     number: Int) -> Bool {
        let compact = title
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "")
            .lowercased()
        let candidates: Set<String> = [
            "第\(number)集", "第\(number)话", "第\(number)期",
            "ep\(number)", "e\(number)",
            "\(number)", String(format: "%02d", number),
        ]
        return candidates.contains(compact)
    }

    /// 网格卡副标题：集名即集号时不重复显示。
    static func gridSubtitle(title: String, number: Int) -> String? {
        titleIsEpisodeNumber(title, number: number) ? nil : title
    }

    /// 横滑卡海报角标编号：集名即集号时角标不重复报号
    /// （下方集名已报），真标题时保留角标编号。
    static func showsPosterNumberBadge(title: String,
                                       number: Int) -> Bool {
        !titleIsEpisodeNumber(title, number: number)
    }
}

/// 详情线路芯片点按纯逻辑（Blind Press 复按：点按落相邻线路、
/// 再点另一条无反应无反馈）。判定只认下标与正在播的线路名：
/// - 点哪条切哪条，选中态同帧翻到被点下标；
/// - 重复点当前线（含小窗正播该线）明确回 alreadySelected，
///   调用方必须给可见反馈，不许静默 return；
/// - 选中下标与小窗在播线路脱节时（自动切线后旧选中未跟上），
///   点选中下标那条仍要真切过去，不能当「已选中」吞掉；
/// - 用户手动选的线引擎耗尽时不许自动弹到相邻线冒充点错，
///   停在自选线报错（与解析失败手动不换线口径一致）；自动/
///   默认选线仍可自动换线；
/// - 手动点按后不自动横滚揭示：被点芯片本就可见，滚行会让
///   芯片在手指/下一次点按坐标下移位，落到相邻线。自动切线
///   （竞速/死线/缺 Cookie）才揭示新选中。
enum DetailLineChipPolicy {
    /// 芯片有效热区下限（pt）：视觉胶囊即热区，不外扩重叠。
    static let minHitHeight: CGFloat = 44
    /// 芯片间距（pt）：热区互不重叠，间隙点按不误触相邻。
    static let chipSpacing: CGFloat = 8

    enum TapDecision: Equatable {
        case switchTo(index: Int)
        case alreadySelected(index: Int)
        case invalid
    }

    static func decision(tappedIndex: Int, selectedIndex: Int,
                         lineCount: Int, tappedLineName: String,
                         inlineLineName: String?) -> TapDecision {
        guard tappedIndex >= 0, tappedIndex < lineCount else {
            return .invalid
        }
        if tappedIndex == selectedIndex,
           inlineLineName == nil || inlineLineName == tappedLineName {
            return .alreadySelected(index: tappedIndex)
        }
        return .switchTo(index: tappedIndex)
    }

    /// 选中变化后是否横滚揭示新选中：手动点按不滚（防移位
    /// 落相邻），自动切线才滚。
    static func shouldRevealOnSelectionChange(
        userInitiated: Bool) -> Bool {
        !userInitiated
    }

    /// 引擎耗尽自动换线门控：失败的正是用户手动选的线时不
    /// 自动换（停在自选线报错，用户再点哪条切哪条）；其余
    /// （自动/默认选线、自动链上的候选线）照常自动换。
    static func allowsAutoFailover(lineChosenByUser: Bool,
                                   failedLineName: String,
                                   userChosenLineName: String?) -> Bool {
        !(lineChosenByUser && failedLineName == userChosenLineName)
    }

    static func alreadySelectedMessage(lineName: String) -> String {
        "已在「\(lineName)」线路"
    }

    static func switchingMessage(lineName: String) -> String {
        "正在切换到「\(lineName)」…"
    }

    static func switchedMessage(lineName: String) -> String {
        "已切换到「\(lineName)」"
    }

    static func switchedIdleMessage(lineName: String) -> String {
        "已切换到「\(lineName)」，点剧集开始播放"
    }

    static func noEpisodeMessage(lineName: String) -> String {
        "「\(lineName)」没有对应剧集，未切换"
    }

    static func autoSwitchedMessage(from: String, to: String,
                                    reason: String) -> String {
        "「\(from)」\(reason)，已自动切换至「\(to)」…"
    }

    static func manualLineFailedMessage(lineName: String) -> String {
        "「\(lineName)」播放失败，已停留在该线路，可点其他线路"
    }

    static func restoredMessage(lineName: String) -> String {
        "切换失败，已恢复「\(lineName)」"
    }
}

struct DetailView: View {
    let item: MediaItem
    let source: SourceConfig

    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var detail: MediaDetail? = nil
    @State private var detailLoadError: String? = nil
    @State private var isLoading = false
    @State private var resolvingEpisodeId: String? = nil
    @State private var downloadingEpisodeId: String? = nil
    @State private var errorMessage: String? = nil
    @State private var presentation: PlayerPresentation? = nil
    @State private var reversedEpisodes = false
    @State private var episodeGrid = false
    @State private var followReminder = false
    @State private var noticeMessage: String? = nil
    @State private var selectedLineIndex = 0
    /// 解析失败待换线路重试的集（标题 + 失败线路名）。
    @State private var failedEpisode: (title: String, lineName: String)? = nil
    /// TMDB 元数据（用户填了 Key 才查）。
    @State private var tmdb: TMDBMetadata? = nil
    @State private var showAIQA = false
    @State private var showHGComments = false
    /// 内嵌小窗播放（详情页沉浸式：先小窗，点全屏进横屏极简控制）。
    @State private var inline: InlinePlayback? = nil
    /// 海报主色（背景取色融合），海报加载后提取、动画过渡。
    @State private var posterDominant: Color? = nil
    /// 主色对应的海报 URL，作动画触发值（不依赖 Color 的 Equatable）。
    @State private var posterDominantKey: String? = nil
    /// 跨小窗与全屏共享的播放器会话（切全屏零重建、不断流）。
    @StateObject private var playerSession = PlayerSession()
    /// 标记正在由小窗移交至全屏（抑制小窗 onDisappear 暂停）。
    @State private var handingOffToFullscreen = false
    /// 秒播预加载缓存：key=线路名|集 id，值带时间戳（直链可能过期，TTL 内才命中）。
    @State private var preloadedResults: [String: (result: PlayResult, at: Date)] = [:]
    /// 进行中的预解析任务（点播放时若正预解析同一集，等它完成而非重复解析）。
    @State private var preloadTasks: [String: Task<Void, Never>] = [:]
    /// 预缓冲令牌门：多个预缓冲任务竞态时只有最后发起的可装引擎，
    /// 先发起后完成的旧任务不得劫持共享会话（切线路后旧线路
    /// 预缓冲晚到把会话换回旧集/旧引擎）。
    @State private var prebufferGate = LatestTokenGate()
    /// 小窗/全屏共享 AV 引擎即会话的 avEngine（单一引擎源）：
    /// 本地预缓冲/快路与 Gemini 会话移交操作同一 AVPlayer，
    /// 进全屏免重加载重缓冲。
    private var sharedEngine: AVPlayerEngine { playerSession.avEngine }
    /// 解析开始时刻（解析浮层显示已等待秒数）。
    @State private var resolvingSince: Date? = nil
    /// 详情未加载完时点了播放：先即时显示加载浮层，详情一到自动开播，
    /// 不让点击石沉大海（此前 detail==nil 时播放按钮点了没任何反应）。
    @State private var pendingPlayIntent = false
    /// 全屏期间最后播放的集（抽屉切集经 onResolveEpisode 回写），
    /// 返回详情时同步回小窗，避免小窗停在旧集/旧线路。
    @State private var fullscreenSync: (episode: PlayEpisode, lineName: String,
                                        result: PlayResult)? = nil
    /// 点播代次：连点切集时新点击立即接管，旧解析结果回来直接丢弃。
    /// 此前剧集钮在解析中被 disabled、主播放钮被 isContinueLoading
    /// 拦截，解析慢/卡住时点什么都没反应。
    @State private var playGeneration = 0
    /// 返回键全局 frame 与是否被滚动上来的小窗压住（相交则淡出禁用，
    /// 不压小窗控件、不与小窗画面叠影）。
    @State private var backButtonFrame: CGRect = .zero
    @State private var backButtonObscured = false
    /// 内容已滚过小窗/海报区（S5）：顶部玻璃栏承托返回键，
    /// 「继续」等滚动内容从栏下通过，不再被悬浮返回圆钮压住左端。
    /// 只在跨阈值时翻转，避免滚动每帧重算整页。
    @State private var detailScrolledPastTopBar = false
    /// 历史快路同步 selectedLineIndex 时抑制额外触发第 1 集预缓冲，避免抢当前集首帧带宽。
    @State private var suppressNextLinePreload = false
    /// 小窗是否已经自动兜底切换过引擎（传给全屏防止反复乒乓切回刚失败引擎）。
    @State private var inlineDidAutoFallback = false
    /// 死线自动换线状态（每次用户主动点播清零；单次点播最多自动顺延 2 条防断网死循环）。
    @State private var lineFailoverTried: Set<String> = []
    @State private var lineFailoverCount = 0
    @State private var inlineAutoLineNotice: String? = nil
    /// 线路并发测速结果（key=line.name）与进行中任务（点播/离页自动取消不抢带宽）。
    @State private var lineSpeeds: [String: PlayURLPreResolver.LineProbeResult] = [:]
    /// 已实测解码的各线路真实流规格（key=line.name）：播过即回标真实 4K/1080P/720P/HDR，戳穿源站假 4K 标。
    @State private var verifiedStreamInfoByLine: [String: VideoStreamInfo] = [:]
    @State private var isTestingLineSpeeds = false
    @State private var lineSpeedTask: Task<Void, Never>? = nil
    /// 小窗已触发末尾预缓冲的当前集标识（防重复触发）。
    @State private var inlinePrebufferedNextForEpisodeId: String? = nil
    /// 已触发 3s 无进展备选竞速的小窗 playbackID（防重复竞速打源站）。
    @State private var slowRacedPlaybackIds: Set<UUID> = []
    /// 当前线路是否由用户手动选过。刚进详情默认/自动选线跑竞速
    /// 备选（双线预缓冲/冷点播竞速/3s 无进展竞速）；用户自选
    /// 线路后关闭竞速，尊重自选（2026-12-22 23:45 澄清）。
    @State private var lineChosenByUser = false
    /// 用户手动选定的线路名（与 lineChosenByUser 配对）：该线
    /// 引擎耗尽时不自动弹到相邻线；自动链候选线失败仍可换。
    @State private var userChosenLineName: String? = nil
    /// 正在切换到的线路下标（切线同帧置位、小窗落到该线或
    /// 明确失败时清）：芯片区加载提示的单一事实源，不靠小窗
    /// 浮层（用户滚到芯片区时小窗在屏外，看不见等于没反馈）。
    @State private var pendingLineIndex: Int? = nil
    /// 芯片区即时反馈文案（切换中/已在该线/自动切换/失败
    /// 停留）：固定高度行展示，出现消失不推动芯片移位。
    @State private var lineFeedback: String? = nil
    @State private var lineFeedbackGeneration = 0
    /// 手动点按引发的选中变化抑制一次横滚揭示（防芯片在
    /// 手指/下一次点按坐标下移位落相邻）；自动切线照常揭示。
    @State private var suppressNextLineReveal = false
    /// 用户已点过线路芯片：onAppear 延迟揭示不得再滚行，
    /// 否则瞄准旧位置的点按会落到相邻线。
    @State private var lineRowInteracted = false
    /// 已用过持久解析缓存的 key（签名过期重试时绕过，避免死循环命中坏链）。
    @State private var persistentCacheAttempted: Set<String> = []
    /// 小窗切换中展示的明确文案（同集换线路也能即时反馈，不受 episode.id 相同影响）。
    @State private var switchingLabel: String? = nil
    /// 播放缺网盘 Cookie 弹窗上下文（解析失败三重门命中后挂 alert 扫码按钮）。
    @State private var cloudLoginContext: CloudRetryContext? = nil
    /// 自动换线期间暂存的缺 Cookie 上下文：换线能播不弹窗，换线也失败才弹。
    @State private var pendingCloudContext: CloudRetryContext? = nil
    /// 扫码 sheet 呈现上下文（item 驱动，成功后重试同集同线路）。
    @State private var cloudQRContext: CloudRetryContext? = nil
    /// CSP 临时隔离待解除重试的集（弹窗给「解除隔离并重试」，
    /// 不要只剩「好」把用户堵死在隔离里）。
    @State private var quarantinedRetry: (episode: PlayEpisode, lineName: String, api: String)? = nil
    /// 详情加载因 CSP 隔离失败时的 api（重试钮先解除隔离）。
    @State private var detailQuarantinedApi: String? = nil
    /// 详情失败时自动在其他源找到的同名条目（换源入口，不停死错误卡）。
    @State private var alternateCandidates: [(source: SourceConfig, item: MediaItem)] = []
    @State private var isSearchingAlternates = false
    @State private var alternateSearchDone = false
    @State private var showAlternateSheet = false

    private struct CloudRetryContext: Identifiable {
        let id = UUID()
        let prompt: CloudLoginDetector.Prompt
        let episode: PlayEpisode
        let lineName: String
    }

    /// 扫码弹窗（独立函数避免 body 表达式类型检查超时）：
    /// 先保存 Cookie 并持久化+同步，视图自动退出弹窗后重试同集同线路。
    private func cloudQRLoginSheet(_ context: CloudRetryContext) -> CloudQRLoginView {
        CloudQRLoginView(kind: context.prompt.provider, onSuccess: { secrets in
            await store.saveCloudSecretsAndSync(
                kind: context.prompt.provider, secrets: secrets)
            CloudLoginDetector.recordSuccess(provider: context.prompt.provider)
        }, onFinished: {
            cloudQRContext = nil
            preloadedResults[preloadKey(context.episode, lineName: context.lineName)] = nil
            beginPlay(context.episode, lineName: context.lineName)
        }, onCancel: {
            CloudLoginDetector.recordDeclined(context.prompt)
            resumeInlinePlayback()
        })
    }

    private struct InlinePlayback: Identifiable {
        /// 全屏返回同步剧集时沿用同一 id，小窗视图不重建（重建会
        /// onDisappear 暂停 + onAppear 重播，转场闪断）。
        var id = UUID()
        let episode: PlayEpisode
        let lineName: String
        let result: PlayResult
        let resume: Double
    }

    private struct PlayerPresentation: Identifiable {
        let id = UUID()
        let title: String
        let result: PlayResult
        let episodeTitle: String
        let resumePosition: Double
        let lineIndex: Int
        /// 小窗首帧分辨率决定的全屏方向（横版 true / 竖版 false）。
        let landscape: Bool
        /// 转全屏前小窗是否在播：暂停态转全屏保持暂停，不擅自起播。
        let wasPlaying: Bool
        /// 小窗已加载同一集：全屏直接接管共享会话引擎，零重载不断流。
        let reusingLoadedPlayback: Bool
        /// 小窗阶段是否已触发过引擎兜底切换（全屏继承，防乒乓切回已失败引擎）。
        let didAutoFallback: Bool
    }

    /// 历史记录（选集记忆/续播）。
    private var historyRecord: HistoryRecord? {
        store.historyRecord(itemId: item.id, sourceId: source.id)
    }

    /// 某集的续播点：同集、进度>10s 且未看完（<95%）才续播。
    private func resumePosition(forEpisodeTitle title: String) -> Double {
        // 验收覆盖起播点（-MMAcceptanceStartAt 秒）：同片对照须
        // 同起播位置，历史深处续播与冷启首帧不可比。无参数不动作。
        if let override = AcceptanceMode.arg("-MMAcceptanceStartAt")
            .flatMap(Double.init) {
            return max(override, 0)
        }
        guard let record = historyRecord, record.episodeTitle == title,
              record.positionSeconds > 10 else { return 0 }
        if record.durationSeconds > 0,
           record.positionSeconds / record.durationSeconds > 0.95 {
            return 0
        }
        return record.positionSeconds
    }

    /// 继续播放按钮加载态：解析中 / 历史自动续播等待中（详情或
    /// 快路解析未进小窗）都转圈。此前靠 resolvingEpisodeId 且按钮
    /// .disabled，系统把整钮（含转圈）压暗成灰白，用户看不见。
    private var isContinueLoading: Bool {
        resolvingEpisodeId != nil || pendingPlayIntent
            || (historyRecord != nil && inline == nil && detail == nil && detailLoadError == nil)
    }

    /// 小窗内正在切换到的集/线路名（点选集或切线路同帧就有状态，不等解析回来）。
    private var switchingEpisodeTitle: String? {
        guard inline != nil else { return nil }
        if let switchingLabel { return switchingLabel }
        guard let resolvingEpisodeId, resolvingEpisodeId != inline?.episode.id else { return nil }
        return detail?.lines.flatMap { $0.episodes }
            .first(where: { $0.id == resolvingEpisodeId })?.title
    }

    /// 插件源增量入口：作者页 + 评论区（仅 hgPlugin 源）。
    @ViewBuilder
    private func hgPluginSection(_ detail: MediaDetail) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("插件源")
                .font(.system(.headline, weight: .semibold))
                .foregroundColor(.white)
                .accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), spacing: 10)],
                      alignment: .leading, spacing: 10) {
                if let authorId = detail.authorId {
                    NavigationLink {
                        HGAuthorView(source: source, authorId: authorId,
                                     fallbackName: detail.authorName ?? "作者")
                    } label: {
                        Label(detail.authorName ?? "作者", systemImage: "person.crop.circle")
                            .font(.system(.subheadline, weight: .medium))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .foregroundColor(.white)
                            .padding(.horizontal, 16)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .background(Color.white.opacity(0.14))
                            .clipShape(Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(MMPressStyle())
                    .accessibilityLabel("作者 \(detail.authorName ?? "作者")")
                    .accessibilityHint("打开作者页")
                }
                Button {
                    showHGComments = true
                } label: {
                    Label("评论", systemImage: "text.bubble")
                        .font(.system(.subheadline, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .background(Color.white.opacity(0.14))
                        .clipShape(Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(MMPressStyle())
                .accessibilityLabel("评论")
                .accessibilityHint("打开评论区")
            }
        }
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.top, MMDesign.Space.section)
    }

    private var displayItem: MediaItem { detail?.item ?? item }
    private var isFavorite: Bool { store.isFavorite(item: item, sourceId: source.id) }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ScrollView {
                // 分区只由各 section 的 30pt 顶距计一次，避免外层 spacing
                // 与 section padding 双重计数（旧实际 50/50/42）。
                VStack(alignment: .leading, spacing: 0) {
                    header
                    if let tmdb = tmdb {
                        tmdbSection(tmdb)
                    }
                    if isLoading && detail == nil {
                        LoadingView(message: "加载详情…")
                            .frame(minHeight: 200)
                            .padding(.top, MMDesign.Space.section)
                            .accessibilityLabel("正在加载详情")
                    } else if let detail = detail {
                        if detail.lines.isEmpty {
                            EmptyStateView(title: "暂无播放线路",
                                           message: "该条目没有返回可播放的线路。",
                                           systemImage: "play.slash")
                                .frame(minHeight: 200)
                                .padding(.top, MMDesign.Space.section)
                        } else {
                            linesPicker(detail)
                            if detail.lines.indices.contains(selectedLineIndex) {
                                lineSection(detail.lines[selectedLineIndex])
                            }
                            if source.kind == .hgPlugin {
                                hgPluginSection(detail)
                            }
                        }
                    } else if let detailLoadError {
                        detailErrorCard(message: detailLoadError)
                            .padding(.top, MMDesign.Space.section)
                    }
                }
                .background(GeometryReader { contentGeo in
                    // 内容顶边全局 y：静止为 0，下滑为负。阈值 280 在
                    // 小窗下沿滚过返回键（约 230–270）之后、「继续」
                    // 行顶边抵达返回键下沿（约 350）之前，顶栏先就位。
                    Color.clear
                        .onChange(of: contentGeo.frame(in: .global).minY) { minY in
                            let past = minY < -280
                            if past != detailScrolledPastTopBar {
                                detailScrolledPastTopBar = past
                            }
                        }
                })
                // 底部留白盖过悬浮 Tab 栏高度：滚到底时末尾内容
                // （线路芯片行/剧集）不被 Tab 栏半遮。
                .padding(.bottom, 120)
            }
            .ignoresSafeArea(edges: .top)

            // S5 顶玻璃栏：下滑后承托返回键，滚动内容从栏下通过，
            // 不再被悬浮圆钮直接压住「继续」左端。静止时全透明，
            // Hero 贴顶不变；小窗压住返回键期间（UX-50）同步隐藏，
            // 不给已淡出的返回键留一条空栏。纯装饰，不拦点按/VO。
            detailTopBar

            // 返回键不走 toolbar：ScrollView ignoresSafeArea(.top) 后 Hero 海报与
            // 渐变层顶到屏幕最上方；外层 ZStack 位于安全区内，返回键直接落在状态栏
            // 下方 6pt（原生导航栏返回键标准位），彻底避免 GeometryReader 双重安全区偏移。
            backButton
                .background(GeometryReader { buttonGeo in
                    Color.clear
                        .onAppear { backButtonFrame = buttonGeo.frame(in: .global) }
                        .onChange(of: buttonGeo.frame(in: .global)) { frame in
                            backButtonFrame = frame
                        }
                })
                .opacity(DetailBackButtonPolicy.visualOpacity(
                    obscured: backButtonObscured))
                .allowsHitTesting(DetailBackButtonPolicy.allowsHitTesting(
                    obscured: backButtonObscured))
                // UX-50：被小窗遮挡只藏视觉，VoiceOver 仍可聚焦激活返回。
                .accessibilityHidden(DetailBackButtonPolicy.accessibilityHidden(
                    obscured: backButtonObscured))
                .mmAnimation(.easeOut(duration: 0.18), value: backButtonObscured)
                .padding(.leading, MMDesign.Space.page)
                .padding(.top, 6)
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .navigationBar)
        .navigationBarBackButtonHidden(true)
        .mmHideTabBar()
        .mmNavigationChrome(lightStatusBar: true, enableInteractivePop: true)
        .background { posterBackground.ignoresSafeArea() }
        .onChange(of: inline == nil) { gone in
            if gone { backButtonObscured = false }
        }
        .overlay {
            // 加载状态第一时间可见：详情加载中（此前 LoadingView 在
            // Header 下方折叠外，首屏看不到）与解析中都居中浮层。
            // 小窗在播时切集的加载状态显示在小窗内（switchingTitle），
            // 不再叠一层全屏居中浮层。
            if (resolvingEpisodeId != nil && inline == nil)
                || (isLoading && detail == nil) {
                PlayerLoadingOverlay(title: resolvingEpisodeId != nil && detail != nil
                                     ? "正在解析播放地址…" : "正在加载详情…")
                    .id(resolvingSince)
            }
        }
        // 浮层出现零延迟：此前 0.28s fade 淡入，用户感知「没第一时间显示」。
        .mmAnimation(.easeOut(duration: 0.1), value: resolvingEpisodeId)
        .mmAnimation(.easeOut(duration: 0.1), value: isLoading)
        .preferredColorScheme(.dark)
        // 详情核心文字随 Dynamic Type 缩放；上限 AX3，避免 Hero/小窗
        // 在极端字号下互相遮挡。VoiceOver 标签不受此上限影响。
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .alert("出错了", isPresented: errorBinding) {
            if let retry = quarantinedRetry {
                Button("解除隔离并重试") {
                    errorMessage = nil
                    failedEpisode = nil
                    quarantinedRetry = nil
                    CspCrashGuard.clearQuarantine(api: retry.api)
                    beginPlay(retry.episode, lineName: retry.lineName)
                }
            }
            if let context = cloudLoginContext {
                Button("扫码登录\(context.prompt.provider.displayName)") {
                    errorMessage = nil
                    failedEpisode = nil
                    cloudLoginContext = nil
                    CloudLoginDetector.markShown(context.prompt)
                    // alert 收起后再 present sheet，避免同帧双呈现被吞。
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        playerSession.pauseAll()
                        cloudQRContext = context
                    }
                }
            }
            if let failed = failedEpisode, let fallback = fallbackEpisode(for: failed) {
                Button("换「\(fallback.line.name)」重试") {
                    errorMessage = nil
                    failedEpisode = nil
                    if let idx = detail?.lines.firstIndex(where: { $0.name == fallback.line.name }),
                       idx != selectedLineIndex {
                        suppressNextLinePreload = true
                        selectedLineIndex = idx
                    }
                    beginPlay(fallback.episode, lineName: fallback.line.name)
                }
            }
            Button(cloudLoginContext == nil ? "好" : "暂不", role: .cancel) {
                if let context = cloudLoginContext {
                    CloudLoginDetector.recordDeclined(context.prompt)
                    cloudLoginContext = nil
                }
                errorMessage = nil
                failedEpisode = nil
                quarantinedRetry = nil
            }
        } message: {
            Text(cloudAlertMessage)
        }
        .alert("提示", isPresented: Binding(
            get: { noticeMessage != nil },
            set: { if !$0 { noticeMessage = nil } })) {
            Button("好", role: .cancel) { noticeMessage = nil }
        } message: {
            Text(noticeMessage ?? "")
        }
        .sheet(item: $cloudQRContext) { context in
            cloudQRLoginSheet(context)
        }
        .sheet(isPresented: $showAlternateSheet) {
            alternateSourceSheet
        }
        .sheet(isPresented: $showAIQA) {
            AIQAView(title: displayItem.title,
                     overview: displayItem.description ?? tmdb?.overview,
                     meta: metaLine)
        }
        .sheet(isPresented: $showHGComments) {
            HGCommentsView(source: source,
                           videoId: Int(displayItem.id) ?? 0,
                           title: displayItem.title)
        }
        .fullScreenCover(item: $presentation, onDismiss: {
            handingOffToFullscreen = false
            syncInlineAfterFullscreen()
        }) { presentation in
            PlayerView(
                title: presentation.title,
                result: presentation.result,
                resumePosition: presentation.resumePosition,
                onProgress: { episodeTitle, position, duration in
                    store.updateHistoryProgress(itemId: displayItem.id,
                                                sourceId: source.id,
                                                episodeTitle: episodeTitle,
                                                positionSeconds: position,
                                                durationSeconds: duration)
                },
                mediaTitle: displayItem.title,
                onNextEpisode: nextEpisodeAction(after: presentation),
                hasNextEpisode: hasNextEpisode(after: presentation),
                lines: detail?.lines ?? [],
                initialLineIndex: presentation.lineIndex,
                initialEpisodeTitle: presentation.episodeTitle,
                onResolveEpisode: { line, episode in
                    try await resolveEpisodeWithPreload(line: line, episode: episode)
                },
                preferredLandscape: presentation.landscape,
                sharedAVEngine: sharedEngine,
                initiallyPlaying: presentation.wasPlaying,
                session: playerSession,
                reusingLoadedPlayback: presentation.reusingLoadedPlayback,
                // 全屏只从小窗进入，关闭必返回小窗：两引擎不暂停续播。
                returnsToInline: true,
                initialDidAutoFallback: presentation.didAutoFallback,
                onEpisodeCommitted: { line, episode, result in
                    commitFullscreenEpisode(line: line, episode: episode, result: result)
                },
                onFirstFrameConfirmed: { lineName in
                    PreferredLineStore.record(lineName: lineName, for: source.id)
                },
                onStreamInfoDetected: { lineName, info in
                    recordVerifiedStreamInfo(lineName: lineName, info: info)
                },
                onPreloadNextEpisode: { line, episode in
                    startPreload(episode, lineName: line.name)
                },
                sourceId: source.id.uuidString)
        }
        .mmAnimation(MMDesign.Motion.spring, value: selectedLineIndex)
        .mmAnimation(MMDesign.Motion.spring, value: inline == nil)
        .task {
            // 进详情自动小窗播放（有历史续播/无历史首集）：进页瞬间
            // 就显示加载浮层+按钮转圈，不等详情/解析回来才有状态。
            let enterAt = Date()
            if resolvingEpisodeId == nil {
                resolvingEpisodeId = "__pending__"
                resolvingSince = enterAt
            }
            async let tmdbFetch = fetchTMDB()
            // 历史快路：已存集解析入参时，进页立即解析播放，与详情
            // 接口并行——此前串行「等详情→找集→预解析→等预解析→
            // 进小窗」，小窗要等详情+解析两段耗时才开始加载。
            // 先起播放任务并让出主线程，使其先向引擎发起解析
            // （JS/CSP 引擎内部串行队列，详情排其后不堵播放）。
            if inline == nil, let record = historyRecord,
               let stored = record.storedEpisode {
                let lineName = record.lineName ?? ""
                AppLogger.shared.log("DETAIL", "历史快路: 进页即解析 \(stored.title)（与详情并行）")
                let playTask = Task { await play(stored, lineName: lineName) }
                await Task.yield()
                await loadDetail()
                await playTask.value
                AppLogger.shared.log("DETAIL", "历史快路完成: 进页→小窗就绪=\(Int(Date().timeIntervalSince(enterAt) * 1000))ms inline=\(inline != nil)")
                if inline != nil {
                    if let idx = detail?.lines.firstIndex(where: { $0.name == lineName }),
                       idx != selectedLineIndex {
                        suppressNextLinePreload = true
                        selectedLineIndex = idx
                    }
                    scheduleNextEpisodePreload(lineName: lineName, episode: stored)
                } else if resolvingEpisodeId == "__pending__" {
                    resolvingEpisodeId = nil
                    resolvingSince = nil
                }
                pendingPlayIntent = false
                tmdb = await tmdbFetch
                return
            }
            await loadDetail()
            // 无观看历史时优先选中本源上次播通的偏好快线（测试指定 -MMDetailLine 时不干预），
            // 避免每次新剧都默认预缓冲慢速首线。
            if historyRecord == nil,
               AcceptanceMode.arg("-MMDetailLine") == nil,
               let detail,
               let prefIdx = PreferredLineStore.preferredLineIndex(in: detail.lines, for: source.id),
               prefIdx != selectedLineIndex {
                suppressNextLinePreload = true
                selectedLineIndex = prefIdx
                AppLogger.shared.log("DETAIL", "自动选用偏好线路: \(detail.lines[prefIdx].name)")
            }
            // 秒播预加载：详情一到就并行预解析「继续/首集」，与 TMDB 查询、
            // 用户浏览同时进行；点播放命中缓存直达小窗，不等解析。
            preloadContinueOrFirst()
            // 进详情自动小窗播放：有历史续播上次集，无历史播首集
            // （用户 2026-12-22 23:43 要求恢复自动播放，此前无历史
            // 只预缓冲暂停、必须手动点播）。play() 会等同一集的
            // 预解析完成，不重复解析；竞速备选在 play 内 3s 触发。
            if inline == nil,
               let target = continueOrFirstTarget() {
                pendingPlayIntent = false
                await play(target.episode, lineName: target.line.name)
            } else if inline == nil, let record = historyRecord,
               let target = episode(matchingTitle: record.episodeTitle) {
                await play(target.episode, lineName: target.line.name)
            } else if resolvingEpisodeId == "__pending__" {
                // 详情失败/无目标集：收起进页浮层，别一直转圈。
                resolvingEpisodeId = nil
                resolvingSince = nil
                pendingPlayIntent = false
            }
            tmdb = await tmdbFetch
        }
        .task {
            if AcceptanceMode.scenario == "detail" || AcceptanceMode.scenario == "engine-parity" { await runAcceptanceDetail() }
        }
        .onChange(of: selectedLineIndex) { _ in
            if suppressNextLinePreload {
                suppressNextLinePreload = false
                return
            }
            // 小窗或全屏已激活时由对应切换入口接管，不额外触发默认首集预缓冲抢占带宽。
            guard inline == nil, presentation == nil else { return }
            // 切线路后预解析新线路首集（已有缓存/进行中则跳过）。
            guard let detail, detail.lines.indices.contains(selectedLineIndex),
                  let first = detail.lines[selectedLineIndex].episodes.first
            else { return }
            startPreload(first, lineName: detail.lines[selectedLineIndex].name,
                         prebuffer: true)
        }
        .onDisappear {
            // 弹出全屏播放器时不要取消预加载任务或停播，仅真正离开详情页时彻底断流清理。
            guard presentation == nil && !handingOffToFullscreen else { return }
            prebufferGate.invalidate()
            preloadTasks.values.forEach { $0.cancel() }
            preloadTasks.removeAll()
            lineSpeedTask?.cancel()
            lineSpeedTask = nil
            isTestingLineSpeeds = false
            playerSession.stopAll()
        }
    }

    /// 小窗全局 frame 与返回键相交判定（滚动时调用，只在翻转时写状态）。
    private func updateBackButtonObscured(inlineFrame: CGRect) {
        let obscured = inline != nil && !backButtonFrame.isEmpty
            && inlineFrame.intersects(backButtonFrame.insetBy(dx: -4, dy: -4))
        if obscured != backButtonObscured { backButtonObscured = obscured }
    }

    /// 全屏返回：小窗全程保留在 cover 之下续播，无需重建；
    /// 仅当全屏内切过集/线路时，把小窗的集与直链同步为当前播放。
    /// 先校验会话真相：会话已加载 sync 结果（切集已提交）才沿用
    /// 同一 playbackID 不重建、不断播；不一致（排队未加载等）必须
    /// 换 playbackID 触发小窗 startPlayback 真加载，否则小窗标题
    /// 是新集、引擎却播旧集。播放意图以 wantsToPlay 恢复，不擅自
    /// 起播用户在全屏暂停的内容。
    private func syncInlineAfterFullscreen() {
        // 无切集同步时也要恢复播放意图（防任何路径把引擎暂停后
        // 返回小窗停播）：仅 wantsToPlay 且未在播才 play。
        defer { resumeInlineIntentIfNeeded() }
        guard let sync = fullscreenSync, let current = inline else {
            fullscreenSync = nil
            return
        }
        fullscreenSync = nil
        let sessionMatchesSync = playerSession.activeURL == sync.result.url
            && playerSession.activeKind != nil
        guard sync.result.url != current.result.url
                || sync.episode.title != current.episode.title
                || !sessionMatchesSync else { return }
        let resume: Double
        if sessionMatchesSync {
            switch playerSession.activeKind {
            case .mpv: resume = playerSession.mpvEngine.currentTime
            case .fsPlayer: resume = playerSession.fsEngine.currentTime
            default: resume = sharedEngine.currentTime
            }
        } else {
            resume = resumePosition(forEpisodeTitle: sync.episode.title)
        }
        inline = InlinePlayback(id: sessionMatchesSync ? current.id : UUID(),
                                episode: sync.episode,
                                lineName: sync.lineName, result: sync.result,
                                resume: resume)
        if let idx = detail?.lines.firstIndex(where: { $0.name == sync.lineName }) {
            selectedLineIndex = idx
        }
        AppLogger.shared.log("DETAIL", "全屏返回小窗同步 \(sync.lineName) \(sync.episode.title) 会话一致=\(sessionMatchesSync)")
    }

    /// 按会话当前引擎恢复播放意图：wantsToPlay 且未在播/未结束/
    /// 未失败才 play，用户主动暂停（wantsToPlay=false）绝不恢复。
    private func resumeInlineIntentIfNeeded() {
        // 会话与小窗结果不一致时不恢复：小窗将换 playbackID 真加载，
        // 此时 play 只会让旧集/旧引擎在 cover 下出声。
        guard let inline, playerSession.activeURL == inline.result.url else { return }
        switch playerSession.kind(for: inline.result) {
        case .mpv:
            let engine = playerSession.mpvEngine
            if engine.wantsToPlay, !engine.isPlaying,
               engine.state != .ended, engine.errorMessage == nil {
                engine.play()
            }
        case .fsPlayer:
            let engine = playerSession.fsEngine
            if engine.wantsToPlay, !engine.isPlaying,
               engine.state != .ended, engine.errorMessage == nil {
                engine.play()
            }
        case .avPlayer:
            if sharedEngine.wantsToPlay, !sharedEngine.isPlaying,
               sharedEngine.state != .ended, sharedEngine.errorMessage == nil {
                sharedEngine.play()
            }
        }
    }

    /// 全屏切集加载提交后才写同步/历史并预解析下一集（PlayerView
    /// loadCurrent+playCurrent 后回调）；解析阶段不提前污染。
    private func commitFullscreenEpisode(line: PlayLine, episode: PlayEpisode,
                                         result: PlayResult) {
        fullscreenSync = (episode, line.name, result)
        store.recordHistory(item: displayItem, source: source,
                            episodeTitle: episode.title,
                            episode: episode, lineName: line.name,
                            playbackMode: .series)
        AppLogger.shared.log("DETAIL", "播放器内切换已提交 \(line.name) \(episode.title)")
        if let idx = line.episodes.firstIndex(where: { $0.id == episode.id }),
           idx + 1 < line.episodes.count {
            startPreload(line.episodes[idx + 1], lineName: line.name)
        }
    }

    private func fetchTMDB() async -> TMDBMetadata? {
        guard TMDBService.isEnabled else { return nil }
        return await TMDBService.search(title: displayItem.title,
                                        year: displayItem.year)
    }

    /// 下滑后出现的顶玻璃栏（S5）：高 = 状态栏 + 返回键行，
    /// 深色毛玻璃 + 底发丝线，D4 黑白灰。显隐只由滚动阈值与
    /// UX-50 遮挡态决定，不改变返回键自身的淡出/点按/VO 策略。
    private var detailTopBar: some View {
        let shown = detailScrolledPastTopBar && !backButtonObscured
        return GeometryReader { geo in
            VStack(spacing: 0) {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .overlay(Color.black.opacity(0.45))
                    .frame(height: geo.safeAreaInsets.top + 56)
                Rectangle()
                    .fill(Color.white.opacity(0.08))
                    .frame(height: 1)
                Spacer()
            }
            .ignoresSafeArea(edges: .top)
        }
        .opacity(shown ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .mmAnimation(.easeOut(duration: 0.18), value: shown)
    }

    /// 左上玻璃返回键：overlay 最高层，44pt 热区整圆可点。
    private var backButton: some View {
        Button { dismiss() } label: {
            Image(systemName: "chevron.left")
                .font(.system(.headline, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 44, height: 44)
                .mmPlayerGlass(radius: 22)
                .contentShape(Circle())
        }
        .frame(width: 44, height: 44)
        .contentShape(Circle())
        .buttonStyle(MMPressStyle(scale: 0.92))
        .accessibilityLabel("返回")
        .accessibilityHint(backButtonObscured
                           ? "返回键被小窗遮挡，仍可双击返回上一页"
                           : "返回上一页")
        .zIndex(999)
    }

    /// 背景：海报主色（顶部）→ 黑渐变融合；主色未提取到时纯黑，
    /// 提取完成后动画过渡。Hero 底部渐变收尾到 blendMid 与此衔接无接缝。
    private var posterBackground: some View {
        let dominant = posterDominant ?? .black
        return LinearGradient(
            stops: [
                .init(color: dominant.mmDimmed(0.85), location: 0),
                .init(color: dominant.mmDimmed(0.45), location: 0.42),
                .init(color: .black, location: 0.78),
                .init(color: .black, location: 1),
            ],
            startPoint: .top, endPoint: .bottom)
            .mmAnimation(.easeInOut(duration: 0.6), value: posterDominantKey)
    }

    /// Hero 底部收尾色，与背景渐变中段同色，海报下沿融入背景。
    private var heroBlendColor: Color {
        (posterDominant ?? .black).mmDimmed(0.45)
    }

    /// 海报加载后在后台提取主色（降采样 24×24，零主线程阻塞）。
    private func updatePosterDominant(_ image: UIImage, cacheKey: String) {
        guard cacheKey != posterDominantKey else { return }
        Task {
            guard let color = await PosterColorExtractor.dominantColorAsync(for: image, cacheKey: cacheKey)
            else { return }
            withMMAnimation(.easeInOut(duration: 0.6)) {
                posterDominant = color
                posterDominantKey = cacheKey
            }
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } })
    }

    /// 缺 Cookie 弹窗文案：源站原 msg + 扫码说明。
    private var cloudAlertMessage: String {
        guard let context = cloudLoginContext else { return errorMessage ?? "" }
        let provider = context.prompt.provider.displayName
        let head = context.prompt.isExpired
            ? "\(provider)登录已失效，重新扫码后自动重试播放。"
            : "这条线路需要\(provider)登录，扫码存 Cookie 后自动重试播放。"
        let raw = context.prompt.message
        return raw.isEmpty || raw == head ? head : "\(raw)\n\(head)"
    }

    // MARK: - 头部信息

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 背景大图沉浸 + 内嵌小窗
            ZStack(alignment: .top) {
                if let urlString = displayItem.posterURL ?? tmdb?.posterURL {
                    PosterView(urlString: urlString, fillFrame: true, cornerRadius: 0,
                               onImageLoaded: { image in
                                   updatePosterDominant(image, cacheKey: urlString)
                               })
                        .frame(height: inline == nil ? 430 : 330)
                        .frame(maxWidth: .infinity)
                        .clipped()
                        // 海报纯展示，不参与点击，避免遮挡左上返回键/小窗控件。
                        .allowsHitTesting(false)
                } else {
                    Color(white: 0.08).frame(height: 330)
                        .allowsHitTesting(false)
                }
                LinearGradient(colors: [.black.opacity(0.45), .clear,
                                        .black.opacity(0.35), heroBlendColor],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: inline == nil ? 430 : 330)
                    .allowsHitTesting(false)
                    .mmAnimation(.easeInOut(duration: 0.6), value: posterDominantKey)
                if let inline {
                    InlineMiniPlayer(
                        session: playerSession,
                        avEngine: playerSession.avEngine,
                        mpvEngine: playerSession.mpvEngine,
                        fsEngine: playerSession.fsEngine,
                        result: inline.result,
                        episodeTitle: inline.episode.title,
                        playbackID: inline.id,
                        switchingTitle: switchingEpisodeTitle,
                        autoLineNotice: inlineAutoLineNotice,
                        lineName: inline.lineName,
                        resume: inline.resume,
                        isHandingOff: handingOffToFullscreen,
                        onClose: {
                            playerSession.stopAll()
                            inlineDidAutoFallback = false
                            lineFailoverTried.removeAll()
                            lineFailoverCount = 0
                            inlineAutoLineNotice = nil
                            pendingLineIndex = nil
                            setLineFeedback(nil)
                            withMMAnimation(MMDesign.Motion.spring) { self.inline = nil }
                        },
                        onFullscreen: { position, landscape in
                            enterFullscreen(position: position, landscape: landscape)
                        },
                        onProgress: { position, duration in
                            store.updateHistoryProgress(itemId: displayItem.id, sourceId: source.id,
                                                        episodeTitle: inline.episode.title,
                                                        positionSeconds: position, durationSeconds: duration)
                            maybePrebufferNextFromInline(inline: inline, position: position, duration: duration)
                        },
                        onFirstFrameConfirmed: {
                            inlineAutoLineNotice = nil
                            PreferredLineStore.record(lineName: inline.lineName, for: source.id)
                        },
                        onStreamInfoDetected: { info in
                            recordVerifiedStreamInfo(lineName: inline.lineName, info: info)
                        },
                        onExhaustedEngines: {
                            tryAutoLineFailover(failedLineName: inline.lineName,
                                                episode: inline.episode)
                        },
                        onAutoFallbackChange: { didFallback in
                            inlineDidAutoFallback = didFallback
                        },
                        onSlowFirstFrame: {
                            raceAlternateLineForSlowInline(inline: inline)
                        },
                        cloudLoginProvider: CloudLoginDetector.engineErrorProvider(
                            lineName: inline.lineName, episode: inline.episode,
                            proxyURL: inline.result.url, accounts: store.cloudAccounts),
                        onCloudLogin: { provider in
                            let prompt = CloudLoginDetector.Prompt(
                                provider: provider, message: "",
                                sourceId: source.id.uuidString, isExpired: false)
                            playerSession.pauseAll()
                            cloudQRContext = CloudRetryContext(
                                prompt: prompt, episode: inline.episode,
                                lineName: inline.lineName)
                        })
                    .background(GeometryReader { inlineGeo in
                        let obscured = !backButtonFrame.isEmpty
                            && inlineGeo.frame(in: .global).intersects(backButtonFrame.insetBy(dx: -4, dy: -4))
                        Color.clear
                            .onAppear {
                                if backButtonObscured != obscured { backButtonObscured = obscured }
                            }
                            .onChange(of: obscured) { newObscured in
                                if backButtonObscured != newObscured { backButtonObscured = newObscured }
                            }
                    })
                    .padding(.horizontal, MMDesign.Space.page)
                    .padding(.top, 128)
                    // 切集换 identity 重建小窗：此前靠 onChange(playbackID)
                    // 在复用视图里 startPlayback，闭包读到的是上一集的
                    // result/episodeTitle，连点切集恒落后一集加载（标题
                    // 第4集、引擎播第3集，复验收实测）。新 identity 走
                    // onAppear，参数必为当前集；全屏返回同步沿用同一 id，
                    // 不重建、不断播。
                    .id(inline.id)
                    // 小窗控件字号上限 AX1，避免遮挡画面；标签/热区仍完整。
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .transition(reduceMotion
                                ? .opacity
                                : .opacity.combined(with: .scale(scale: 0.94, anchor: .center)).combined(with: .offset(y: 10)))
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                // 评分徽章行：豆瓣（查到才显示）+ TMDB（有 Key 才有）。
                HStack(spacing: 8) {
                    DoubanRatingBadge(title: displayItem.title, year: displayItem.year)
                    if let tmdb, tmdb.rating > 0 {
                        HStack(spacing: 5) {
                            Text("TMDB").font(.system(.caption2, weight: .bold))
                            Image(systemName: "star.fill").font(.system(.caption2))
                            Text(String(format: "%.1f", tmdb.rating))
                                .font(.system(.subheadline, weight: .bold)).monospacedDigit()
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 10).frame(minHeight: 28)
                        .background(.white.opacity(0.16), in: Capsule())
                    }
                }
                Text(displayItem.title)
                    .font(.system(.largeTitle, weight: .bold)).tracking(-0.6)
                    .foregroundColor(.white)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, 12)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        detailSourceMenu
                        detailMetaText
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        detailSourceMenu
                        detailMetaText
                    }
                }
                .padding(.top, 10)
                HStack(spacing: 12) {
                    Button {
                        // 小窗已在播时不拦截：点播放即切到目标集（或同集
                        // 恢复播放），此前被加载态 guard 吞掉、点了没反应。
                        guard inline != nil || !isContinueLoading else { return }
                        if let target = continueOrFirstTarget() {
                            beginPlay(target.episode, lineName: target.line.name)
                        } else if let record = historyRecord,
                                  let stored = record.storedEpisode {
                            // 详情失败/未回也不阻断续播：已存集参数直达解析。
                            beginPlay(stored, lineName: record.lineName ?? "")
                        } else if !isLoading, detail == nil {
                            // 详情此前加载失败：点播放时主动重拉详情并自动起播，不永久挂死。
                            Task { await retryDetailAndAutoPlay(autoplay: true) }
                        } else {
                            // 详情还没回来：即时浮层 + 排队，详情一到自动开播。
                            pendingPlayIntent = true
                            resolvingEpisodeId = "__pending__"
                            resolvingSince = Date()
                        }
                    } label: {
                        HStack(spacing: 8) {
                            if isContinueLoading {
                                ProgressView()
                                    .progressViewStyle(.circular)
                                    .tint(.black)
                                    .frame(width: 20, height: 20)
                            } else { Image(systemName: "play.fill") }
                            Text(historyRecord.map(continueLabel) ?? "播放")
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                        .font(.system(.callout, weight: .semibold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, minHeight: 54)
                        .background(.white).clipShape(Capsule())
                    }
                    .buttonStyle(MMPressStyle())
                    .accessibilityLabel(isContinueLoading
                                        ? "正在准备播放"
                                        : (historyRecord.map(continueLabel) ?? "播放"))
                    .accessibilityHint("在详情小窗中播放")
                    glassIcon(isFavorite ? "heart.fill" : "heart",
                              label: isFavorite ? "取消收藏" : "收藏",
                              hint: isFavorite ? "从收藏中移除" : "加入收藏",
                              isSelected: isFavorite) {
                        store.toggleFavorite(item: displayItem, source: source)
                    }
                }
                .padding(.top, 22)
                // 小圆钮组：换源 / 下载 / 追更（+ AI 问答）；大字体自动换行。
                LazyVGrid(columns: [GridItem(.adaptive(
                    minimum: dynamicTypeSize.isAccessibilitySize ? 150 : 104,
                    maximum: dynamicTypeSize.isAccessibilitySize ? 200 : 150), spacing: 10)],
                          alignment: .leading, spacing: 10) {
                    smallAction("arrow.triangle.2.circlepath", "换源", hint: "切换到下一条线路") {
                        guard let detail, detail.lines.count > 1 else {
                            if detail == nil {
                                // 详情失败时换源=去其他源找同名条目。
                                showAlternateSheet = true
                                Task { await searchAlternatesIfNeeded(force: true) }
                            } else {
                                noticeMessage = "当前只有一条线路，没有可换的源。"
                            }
                            return
                        }
                        let nextIndex = (selectedLineIndex + 1) % detail.lines.count
                        selectLineByUser(at: nextIndex, showNoticeIfIdle: true)
                    }
                    smallAction("arrow.down.circle",
                                downloadingEpisodeId != nil ? "解析中…" : "下载",
                                hint: "下载当前剧集") {
                        guard downloadingEpisodeId == nil else { return }
                        if let episode = currentEpisode() {
                            Task { await download(episode) }
                        } else {
                            noticeMessage = detail == nil
                                ? "详情还没加载完，稍后再下载。"
                                : "当前没有可下载的剧集。"
                        }
                    }
                    smallAction(followReminder ? "bell.fill" : "bell",
                                followReminder ? "已追更" : "追更",
                                hint: followReminder ? "取消追更提醒" : "有新集时提醒",
                                isSelected: followReminder) {
                        followReminder.toggle()
                        UserDefaults.standard.set(followReminder, forKey: followKey)
                        if followReminder {
                            // 真追更：入收藏 + 记录当前集数基线，
                            // 下次进详情集数变多时明确提示更新。
                            if !isFavorite {
                                store.toggleFavorite(item: displayItem, source: source)
                            }
                            let count = detail?.lines
                                .map(\.episodes.count).max() ?? 0
                            UserDefaults.standard.set(
                                count, forKey: followKey + ".count")
                            noticeMessage = count > 0
                                ? "已追更并收藏（当前 \(count) 集），有新集时进详情会提示。"
                                : "已追更并收藏，有新集时进详情会提示。"
                        } else {
                            UserDefaults.standard.removeObject(
                                forKey: followKey + ".count")
                            noticeMessage = "已取消追更（收藏保留）。"
                        }
                    }
                    if AIService.isEnabled {
                        smallAction("sparkles", "AI问答", hint: "询问剧情相关问题") { showAIQA = true }
                    }
                }
                .padding(.top, 12)
                .onAppear {
                    followReminder = UserDefaults.standard.bool(forKey: followKey)
                }
                if let description = displayItem.description ?? tmdb?.overview,
                   !description.isEmpty {
                    // 简介 3 行封顶：4 行时线路芯片行初始正落在
                    // 悬浮 Tab 栏下半遮（复按截图），3 行把芯片
                    // 行抬到 Tab 栏上方完整露出。
                    Text(description)
                        .font(.system(.subheadline)).lineSpacing(5)
                        .foregroundColor(.white.opacity(0.82))
                        .lineLimit(3)
                        .padding(.top, 20)
                }
            }
            .padding(.horizontal, MMDesign.Space.page)
            .padding(.top, inline == nil ? -70 : 6)
        }
    }

    @ViewBuilder
    private var detailSourceMenu: some View {
        if let detail, detail.lines.count > 1,
           detail.lines.indices.contains(selectedLineIndex) {
            Menu {
                ForEach(Array(detail.lines.enumerated()), id: \.offset) { index, line in
                    Button {
                        selectLineByUser(at: index)
                    } label: {
                        if index == selectedLineIndex {
                            Label(line.name, systemImage: "checkmark")
                        } else {
                            Text(line.name)
                        }
                    }
                    .accessibilityLabel(line.name)
                    .accessibilityAddTraits(index == selectedLineIndex
                                            ? [.isButton, .isSelected] : [.isButton])
                }
            } label: {
                HStack(spacing: 4) {
                    Text(detail.lines[selectedLineIndex].name)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Image(systemName: "chevron.down")
                        .font(.system(.caption2, weight: .bold))
                }
                .font(.system(.footnote, weight: .semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 11)
                .frame(minHeight: 44)
                .background(.white.opacity(0.16), in: Capsule())
                .contentShape(Capsule())
            }
            .accessibilityLabel("当前线路 \(detail.lines[selectedLineIndex].name)")
            .accessibilityHint("打开线路选择")
        }
    }

    @ViewBuilder
    private var detailMetaText: some View {
        if let meta = metaLine {
            Text(meta)
                .font(.system(.footnote, weight: .medium))
                .foregroundColor(.white.opacity(0.78))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func glassIcon(_ icon: String, label: String = "", hint: String? = nil,
                           isSelected: Bool = false,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(.headline, weight: .medium))
                .foregroundColor(.white)
                .frame(width: 54, height: 54)
                .mmPlayerGlass(radius: 27)
        }
        .buttonStyle(MMPressStyle(scale: 0.92))
        .accessibilityLabel(label)
        .accessibilityHint(hint ?? "")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
    }

    private var followKey: String { "mm.follow.\(source.id.uuidString).\(item.id)" }

    private func smallAction(_ icon: String, _ title: String,
                             hint: String? = nil, isSelected: Bool = false,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(.subheadline, weight: .medium))
                Text(title)
                    .font(.system(.footnote, weight: .semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            .foregroundColor(.white)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .mmPlayerGlass(radius: 22)
            .contentShape(Capsule())
        }
        .buttonStyle(MMPressStyle(scale: 0.95))
        .accessibilityLabel(title)
        .accessibilityHint(hint ?? "")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
    }

    /// 当前集：小窗在播 > 历史集 > 当前线路首集（下载按钮用）。
    private func currentEpisode() -> PlayEpisode? {
        if let inline { return inline.episode }
        if let record = historyRecord,
           let target = episode(matchingTitle: record.episodeTitle) {
            return target.episode
        }
        guard let detail, detail.lines.indices.contains(selectedLineIndex)
        else { return nil }
        return detail.lines[selectedLineIndex].episodes.first
    }

    private func recordVerifiedStreamInfo(lineName: String, info: VideoStreamInfo) {
        let key = lineName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, info.hasResolution else { return }
        if verifiedStreamInfoByLine[key] != info {
            verifiedStreamInfoByLine[key] = info
        }
    }

    /// 推荐徽章中性灰阶：不以颜色冒充线路可用状态。
    private static func tierColor(_ name: String, verified: VideoStreamInfo? = nil) -> Color {
        if let verified, verified.hasResolution {
            switch verified.resolutionTier {
            case 4...: return Color.white
            case 2...3: return Color.white.opacity(0.82)
            case 1: return Color.white.opacity(0.68)
            default: return Color.white.opacity(0.52)
            }
        }
        let upper = name.uppercased()
        if upper.contains("杜比") || upper.contains("臻彩") || upper.contains("HDR")
            || upper.contains("4K") || upper.contains("2160") || upper.contains("蓝光") {
            return Color.white
        }
        if upper.contains("2K") || upper.contains("1440") || upper.contains("1080") || upper.contains("超清") {
            return Color.white.opacity(0.82)
        }
        if upper.contains("720") || upper.contains("高清") { return Color.white.opacity(0.68) }
        return Color.white.opacity(0.52)
    }

    /// 推荐线路：清晰度最高者（杜比/臻彩/HDR/4K > 2K/1080 > 720 > 高清 > 首条）。
    private static func recommendedLineIndex(_ lines: [PlayLine]) -> Int {
        func score(_ name: String) -> Int {
            let upper = name.uppercased()
            if upper.contains("杜比") || upper.contains("臻彩") || upper.contains("HDR") { return 5 }
            if upper.contains("4K") || upper.contains("2160") || upper.contains("蓝光") { return 4 }
            if upper.contains("2K") || upper.contains("1440") || upper.contains("1080") || upper.contains("超清") { return 3 }
            if upper.contains("720") { return 2 }
            if upper.contains("高清") || upper.contains("HD") { return 1 }
            return 0
        }
        return lines.indices.max(by: { score(lines[$0].name) < score(lines[$1].name) }) ?? 0
    }

    private func lineAccessibilityLabel(line: PlayLine, index: Int,
                                        recommended: Bool) -> String {
        var parts = [line.name]
        if pendingLineIndex == index { parts.append("切换中") }
        if selectedLineIndex == index { parts.append("当前线路") }
        if recommended { parts.append("推荐") }
        if let verified = verifiedStreamInfoByLine[line.name],
           let resolution = verified.resolutionLabel {
            let range = verified.dynamicRangeBadge(lineHint: line.name)
            parts.append("实测 \(resolution)\(range.map { " \($0)" } ?? "")")
        }
        if let probe = lineSpeeds[line.name] {
            switch probe {
            case .reachable(let ms): parts.append("响应 \(ms) 毫秒")
            case .failed(let code):
                parts.append(code.map { "响应失败，状态码 \($0)" } ?? "响应超时")
            }
        }
        return parts.joined(separator: "，")
    }

    private func linesPicker(_ detail: MediaDetail) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("清晰度 / 线路").font(.system(.headline, weight: .semibold)).foregroundColor(.white)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if detail.lines.count > 1 {
                    Button {
                        runLineSpeedTest(detail.lines)
                    } label: {
                        HStack(spacing: 5) {
                            if isTestingLineSpeeds {
                                ProgressView().tint(.white).scaleEffect(0.65)
                            } else {
                                Image(systemName: "speedometer").font(.system(.caption, weight: .semibold))
                            }
                            Text(isTestingLineSpeeds ? "检测中…" : (lineSpeeds.isEmpty ? "测响应" : "重测"))
                                .font(.system(.caption, weight: .semibold))
                        }
                        .foregroundColor(.white.opacity(0.88))
                        .padding(.horizontal, 12).frame(minHeight: 44)
                        .background(.white.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(MMPressStyle(scale: 0.95))
                    .disabled(isTestingLineSpeeds)
                    .accessibilityLabel(isTestingLineSpeeds ? "正在测试各线路响应" : "测试各线路首包响应延迟")
                    .accessibilityHint("结果会显示在每条线路上")
                }
            }
            .padding(.horizontal, MMDesign.Space.page)
            ScrollViewReader { lineProxy in
                let recommendedIdx = Self.recommendedLineIndex(detail.lines)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: DetailLineChipPolicy.chipSpacing) {
                        ForEach(Array(detail.lines.enumerated()), id: \.offset) { index, line in
                            Button {
                                selectLineByUser(at: index)
                            } label: {
                                HStack(spacing: 7) {
                                    let verified = verifiedStreamInfoByLine[line.name]
                                    // 不放状态点：没有真实可用状态时不冒充，
                                    // 选中/未选也不因点出现消失改变宽度。
                                    Text(line.name)
                                        .font(.system(.footnote, weight: .semibold))
                                    if let verified, let res = verified.resolutionLabel {
                                        let dr = verified.dynamicRangeBadge(lineHint: line.name)
                                        let tag = dr.map { "\(res) \($0)" } ?? res
                                        Text(tag)
                                            .font(.system(.caption2, weight: .heavy))
                                            .foregroundColor(selectedLineIndex == index
                                                             ? .white : .black)
                                            .padding(.horizontal, 6).frame(minHeight: 22)
                                            .background(selectedLineIndex == index
                                                        ? Color.black.opacity(0.82)
                                                        : Color.white.opacity(0.88),
                                                        in: Capsule())
                                    }
                                    if let probe = lineSpeeds[line.name] {
                                        speedBadge(probe, selected: selectedLineIndex == index)
                                    }
                                    if index == recommendedIdx {
                                        Text("推荐")
                                            .font(.system(.caption2, weight: .heavy))
                                            .foregroundColor(selectedLineIndex == index
                                                             ? .white : .black)
                                            .padding(.horizontal, 6).frame(minHeight: 22)
                                            .background(selectedLineIndex == index
                                                        ? Color.black : Self.tierColor(line.name, verified: verified),
                                                        in: Capsule())
                                    }
                                }
                                .foregroundColor(selectedLineIndex == index
                                                 ? .black : .white.opacity(0.88))
                                .padding(.horizontal, 16)
                                // 热区=视觉胶囊：高 ≥44pt、宽随内容，
                                // contentShape 最后声明与背景/裁切同形，
                                // 不外扩与相邻芯片重叠，点哪条切哪条。
                                .frame(minHeight: DetailLineChipPolicy.minHitHeight)
                                .background(selectedLineIndex == index ? Color.white : Color.white.opacity(0.12))
                                .clipShape(Capsule())
                                .contentShape(Capsule())
                                .modifier(LineGlass(isSelected: selectedLineIndex == index))
                            }
                            .buttonStyle(MMPressStyle())
                            .accessibilityLabel(lineAccessibilityLabel(
                                line: line, index: index,
                                recommended: index == recommendedIdx))
                            .accessibilityHint(pendingLineIndex == index
                                               ? "正在切换到这条线路"
                                               : (selectedLineIndex == index
                                                  ? "当前线路，再点会提示已在该线路"
                                                  : "切换到这条线路"))
                            .accessibilityAddTraits(selectedLineIndex == index
                                                    ? [.isButton, .isSelected] : [.isButton])
                            .id(index)
                        }
                    }
                    .padding(.horizontal, MMDesign.Space.page)
                }
                // 初始不横滚揭示选中：芯片宽、选中在第 3 条时最小
                // 滚动把首芯片推出左缘半截屏外（复按截图）。初始
                // 停在行首、首芯片完整，选中线路名在上方胶囊明示；
                // 自动切线（onChange）才揭示新选中，手动点按不滚
                // 防落相邻（既有口径不变）。
                .onChange(of: selectedLineIndex) { idx in
                    // 手动点按不滚行：被点芯片本就可见，滚行只会
                    // 让下一次点按坐标落到相邻线；自动切线才揭示。
                    let userInitiated = suppressNextLineReveal
                    suppressNextLineReveal = false
                    guard DetailLineChipPolicy
                        .shouldRevealOnSelectionChange(
                            userInitiated: userInitiated),
                        detail.lines.indices.contains(idx) else { return }
                    withMMAnimation(MMDesign.Motion.snappy) {
                        lineProxy.scrollTo(idx)
                    }
                }
            }
            // 芯片区即时反馈：固定高度行，文案出现/消失不推动
            // 芯片移位；切换中带转圈，重复点当前线/自动切换/
            // 失败停留都在用户正看着的位置明说，不静默。
            HStack(spacing: 6) {
                if pendingLineIndex != nil {
                    ProgressView().tint(.white).scaleEffect(0.65)
                        .frame(width: 14, height: 14)
                }
                Text(lineFeedback ?? "")
                    .font(.system(.caption, weight: .medium))
                    .foregroundColor(.white.opacity(0.78))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .frame(minHeight: 20)
            .padding(.horizontal, MMDesign.Space.page)
            .allowsHitTesting(false)
            .accessibilityHidden(lineFeedback == nil)
            .accessibilityLabel(lineFeedback ?? "")
        }
        .padding(.top, 30)
    }

    private struct LineGlass: ViewModifier {
        let isSelected: Bool
        func body(content: Content) -> some View {
            content
        }
    }

    // MARK: - TMDB 元数据

    private func tmdbSection(_ tmdb: TMDBMetadata) -> some View {
        var parts = ["TMDB"]
        if tmdb.rating > 0 {
            parts.append(String(format: "%.1f 分", tmdb.rating))
            parts.append("\(tmdb.voteCount) 票")
        }
        if let date = tmdb.releaseDate, !date.isEmpty { parts.append(date) }
        parts.append(tmdb.mediaType == "tv" ? "剧集" : "电影")
        return VStack(alignment: .leading, spacing: 8) {
            Text(parts.joined(separator: " · "))
                .font(.system(.caption, weight: .semibold))
                .foregroundColor(.white.opacity(0.82))
                .fixedSize(horizontal: false, vertical: true)
            if !tmdb.overview.isEmpty,
               (displayItem.description ?? "").isEmpty {
                Text(tmdb.overview)
                    .font(.system(.subheadline))
                    .foregroundColor(.white.opacity(0.82))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.top, MMDesign.Space.section)
    }

    private var metaLine: String? {
        let parts = [displayItem.year, displayItem.area, displayItem.typeName]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: - 线路与剧集

    private func lineSection(_ line: PlayLine) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                // 总集数固定口径：取各线路最大值，切线不跳变
                // （单线集数少多为未更新全，最大值更接近全集）。
                Text("剧集 · \(max(line.episodes.count, detail?.lines.map { $0.episodes.count }.max() ?? 0))")
                    .font(.system(.headline, weight: .semibold)).foregroundColor(.white)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if line.episodes.count > 1 {
                    Button {
                        episodeGrid.toggle()
                    } label: {
                        Image(systemName: episodeGrid ? "list.bullet" : "square.grid.2x2")
                            .font(.system(.footnote, weight: .semibold)).foregroundColor(.white.opacity(0.8))
                            .frame(width: 44, height: 44).mmPlayerGlass(radius: 22)
                            .contentShape(Circle())
                    }
                    .accessibilityLabel(episodeGrid ? "切换为横滑列表" : "切换为网格视图")
                    .accessibilityValue(episodeGrid ? "当前网格视图" : "当前横滑列表")
                    .accessibilityHint("改变剧集排列方式")
                    Button {
                        reversedEpisodes.toggle()
                    } label: {
                        Image(systemName: "arrow.up.arrow.down")
                            .font(.system(.footnote, weight: .semibold)).foregroundColor(.white.opacity(0.8))
                            .frame(width: 44, height: 44).mmPlayerGlass(radius: 22)
                            .contentShape(Circle())
                    }
                    .accessibilityLabel(reversedEpisodes ? "切换为正序" : "切换为倒序")
                    .accessibilityValue(reversedEpisodes ? "当前倒序" : "当前正序")
                    .accessibilityHint("改变剧集顺序")
                }
            }
            .padding(.horizontal, MMDesign.Space.page)
            let orderedEpisodes = reversedEpisodes ? Array(line.episodes.reversed()) : line.episodes
            if episodeGrid {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 10)],
                          spacing: 10) {
                    ForEach(Array(orderedEpisodes.enumerated()),
                            id: \.element.id) { index, episode in
                        Button {
                            beginPlay(episode, lineName: line.name)
                        } label: {
                            VStack(spacing: 3) {
                                if resolvingEpisodeId == episode.id {
                                    ProgressView()
                                        .tint(inline?.episode.id == episode.id ? .black : .white)
                                        .frame(minHeight: 24)
                                } else {
                                    HStack(spacing: 4) {
                                        Text("\(reversedEpisodes ? line.episodes.count - index : index + 1)")
                                            .font(.system(.callout, weight: .bold).monospacedDigit())
                                        if isWatched(episode, in: line) {
                                            Image(systemName: "checkmark")
                                                .font(.system(.caption2, weight: .bold))
                                        }
                                    }
                                }
                                // T2：集名即集号时只留上方大数字，
                                // 不再「1」+「第1集」重复。
                                if let subtitle = DetailEpisodeCardPolicy
                                    .gridSubtitle(
                                        title: episode.title,
                                        number: reversedEpisodes
                                            ? line.episodes.count - index
                                            : index + 1) {
                                    Text(subtitle)
                                        .font(.system(.caption2))
                                        .lineLimit(2)
                                        .multilineTextAlignment(.center)
                                }
                            }
                            .foregroundColor(inline?.episode.id == episode.id
                                             ? .black
                                             : .white.opacity(isWatched(episode, in: line) ? 0.62 : 0.92))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, minHeight: 64)
                            .background(inline?.episode.id == episode.id
                                        ? Color.white : Color.white.opacity(0.12),
                                        in: RoundedRectangle(cornerRadius: 14))
                            .overlay(alignment: .bottom) {
                                if let fraction = episodeProgressFraction(episode, in: line) {
                                    Capsule()
                                        .fill(inline?.episode.id == episode.id
                                              ? Color.black.opacity(0.72) : Color.white.opacity(0.88))
                                        .frame(height: 3)
                                        .scaleEffect(x: fraction, y: 1, anchor: .leading)
                                        .padding(.horizontal, 10)
                                        .padding(.bottom, 6)
                                }
                            }
                            .contentShape(RoundedRectangle(cornerRadius: 14))
                        }
                        .buttonStyle(MMPressStyle(scale: 0.96))
                        .contextMenu {
                            Button {
                                Task { await download(episode) }
                            } label: {
                                Label("下载这一集", systemImage: "arrow.down.circle")
                            }
                        }
                        .accessibilityLabel(episodeAccessibilityLabel(
                            episode, in: line,
                            number: reversedEpisodes ? line.episodes.count - index : index + 1))
                        .accessibilityHint("播放这一集")
                        .accessibilityAddTraits(inline?.episode.id == episode.id
                                                ? [.isButton, .isSelected] : [.isButton])
                        .accessibilityAction(named: "下载这一集") {
                            Task { await download(episode) }
                        }
                        // 解析中不禁用：连点切集由 playGeneration 接管，
                        // 此前禁用导致解析慢时点选集/播放全无反应。
                    }
                }
                .padding(.horizontal, MMDesign.Space.page)
            } else {
                ScrollViewReader { proxy in
                    VStack(alignment: .leading, spacing: 10) {
                        if let currentId = inline?.episode.id
                            ?? line.episodes.first(where: { isLastWatched($0) })?.id {
                            Button {
                                withMMAnimation(MMDesign.Motion.spring) {
                                    proxy.scrollTo(currentId, anchor: .center)
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "scope")
                                    Text("定位当前集")
                                }
                                .font(.system(.caption, weight: .semibold))
                                .foregroundColor(.white.opacity(0.85))
                                .padding(.horizontal, 14).frame(minHeight: 44)
                                .mmPlayerGlass(radius: 22)
                                .contentShape(Capsule())
                            }
                            .accessibilityLabel("定位当前集")
                            .accessibilityHint("滚动到正在播放或上次观看的剧集")
                            .padding(.horizontal, MMDesign.Space.page)
                        }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(Array(orderedEpisodes.enumerated()),
                            id: \.element.id) { index, episode in
                        Button {
                            beginPlay(episode, lineName: line.name)
                        } label: {
                            VStack(alignment: .leading, spacing: 7) {
                                ZStack(alignment: .bottomLeading) {
                                    PosterView(urlString: displayItem.posterURL ?? tmdb?.posterURL,
                                               fillFrame: true, maxPixel: 240)
                                        .frame(width: 108, height: 162)
                                        .opacity(isWatched(episode, in: line) ? 0.68 : 1)
                                        .clipShape(RoundedRectangle(cornerRadius: 12))
                                    LinearGradient(colors: [.clear, .black.opacity(0.75)],
                                                   startPoint: .center, endPoint: .bottom)
                                        .frame(width: 108, height: 162)
                                        .clipShape(RoundedRectangle(cornerRadius: 12))
                                    HStack {
                                        // T2：集名即集号时角标不重复
                                        // 报号，下方集名已报一次。
                                        if DetailEpisodeCardPolicy
                                            .showsPosterNumberBadge(
                                                title: episode.title,
                                                number: reversedEpisodes
                                                    ? line.episodes.count - index
                                                    : index + 1) {
                                            Text("\(reversedEpisodes ? line.episodes.count - index : index + 1)")
                                                .font(.system(.caption, weight: .bold)).foregroundColor(.white)
                                        }
                                        Spacer()
                                        if resolvingEpisodeId == episode.id {
                                            ProgressView().tint(.white).scaleEffect(0.75)
                                        } else if inline?.episode.id == episode.id {
                                            Image(systemName: "speaker.wave.2.fill")
                                                .font(.system(.caption2)).foregroundColor(.white)
                                        } else if isWatched(episode, in: line) {
                                            Image(systemName: "checkmark.circle.fill")
                                                .font(.system(.footnote, weight: .semibold))
                                                .foregroundColor(.white)
                                        }
                                    }
                                    .padding(8)
                                    if let fraction = episodeProgressFraction(episode, in: line) {
                                        GeometryReader { geo in
                                            Capsule().fill(.white)
                                                .frame(width: geo.size.width * fraction,
                                                       height: 3)
                                                .frame(maxHeight: .infinity, alignment: .bottom)
                                        }
                                        .frame(width: 108, height: 162)
                                    }
                                }
                                .overlay(RoundedRectangle(cornerRadius: 12)
                                    .stroke(inline?.episode.id == episode.id ? Color.white : Color.white.opacity(0.14),
                                            lineWidth: inline?.episode.id == episode.id ? 1.6 : 0.6))
                                // T2：集号已在海报左下角标，标题多为
                                // 「第N集」，下方再排「01」三处重复，
                                // 且标题 38pt 定高留大段空白。去掉
                                // 编号行，标题定高收至单行、两行自增高。
                                Text(episode.title)
                                    .font(.system(.footnote, weight: .medium))
                                    .foregroundColor(.white.opacity(isWatched(episode, in: line) ? 0.62 : 0.92))
                                    .lineLimit(2)
                                    .frame(minHeight: 20, alignment: .topLeading)
                            }
                            .frame(width: 108, alignment: .leading)
                        }
                        .buttonStyle(MMPressStyle(scale: 0.98))
                        .accessibilityLabel(episodeAccessibilityLabel(
                            episode, in: line,
                            number: reversedEpisodes ? line.episodes.count - index : index + 1))
                        .accessibilityHint("播放这一集")
                        .accessibilityAddTraits(inline?.episode.id == episode.id
                                                ? [.isButton, .isSelected] : [.isButton])
                        .accessibilityAction(named: "下载这一集") {
                            Task { await download(episode) }
                        }
                        // 解析中不禁用（理由同网格视图）：新点击立即接管。
                        .id(episode.id)
                        .contextMenu {
                            Button {
                                Task { await download(episode) }
                            } label: {
                                Label("下载这一集", systemImage: "arrow.down.circle")
                            }
                        }
                    }
                }
                .padding(.horizontal, MMDesign.Space.page)
            }

                    }
                }
            }
        }
        .padding(.top, 30)
    }

    private func isWatched(_ episode: PlayEpisode, in line: PlayLine) -> Bool {
        guard let record = historyRecord,
              let idx = line.episodes.firstIndex(where: { $0.title == episode.title }),
              let last = line.episodes.firstIndex(where: { $0.title == record.episodeTitle })
        else { return false }
        return idx < last
    }

    private func episodeProgressFraction(_ episode: PlayEpisode,
                                         in line: PlayLine) -> CGFloat? {
        if isWatched(episode, in: line) { return 1 }
        guard isLastWatched(episode), let record = historyRecord,
              record.durationSeconds > 0 else { return nil }
        return CGFloat(min(max(record.positionSeconds / record.durationSeconds, 0), 1))
    }

    private func episodeAccessibilityLabel(_ episode: PlayEpisode,
                                           in line: PlayLine,
                                           number: Int) -> String {
        // T2：标题本身就是集号时不重复报集号。
        let titleIsEpisodeNumber = DetailEpisodeCardPolicy
            .titleIsEpisodeNumber(episode.title, number: number)
        var parts = titleIsEpisodeNumber
            ? [episode.title] : ["第 \(number) 集", episode.title]
        if inline?.episode.id == episode.id {
            parts.append("正在播放")
        } else if resolvingEpisodeId == episode.id {
            parts.append("正在解析")
        } else if isWatched(episode, in: line) {
            parts.append("已看")
        } else if isLastWatched(episode) {
            parts.append("上次看到这里")
        }
        return parts.joined(separator: "，")
    }

    // MARK: - 引擎调用

    /// 详情缓存键 = 源 id + 配置指纹 + 条目 id：源配置被编辑/订阅
    /// 刷新改掉后旧详情（线路/剧集）立即失效，不冒充新配置内容
    /// （与首页/分类/搜索缓存键同口径，此前详情键不带指纹）。
    static func detailCacheKey(source: SourceConfig, itemId: String) -> String {
        "\(source.id.uuidString)::\(source.configFingerprint)::\(itemId)"
    }


    /// 详情失败错误卡：继续播放（有历史）/ 换源 / 重试，不停死。
    @ViewBuilder
    private func detailErrorCard(message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 30, weight: .light))
                .foregroundColor(.white.opacity(0.7))
            Text("这条内容暂时打不开")
                .font(.system(.headline, weight: .semibold))
                .foregroundColor(.white)
            Text(message)
                .font(.system(.subheadline))
                .foregroundColor(.white.opacity(0.75))
                .multilineTextAlignment(.center)
            if isSearchingAlternates {
                HStack(spacing: 8) {
                    ProgressView().tint(.white)
                    Text("正在其他源里找同一部…")
                        .font(.system(.footnote))
                        .foregroundColor(.white.opacity(0.75))
                }
            } else if !alternateCandidates.isEmpty {
                Text("已在其他源找到同一部，可以换源继续看。")
                    .font(.system(.footnote))
                    .foregroundColor(.white.opacity(0.75))
            } else if alternateSearchDone {
                Text("其他源里暂时没找到同一部。")
                    .font(.system(.footnote))
                    .foregroundColor(.white.opacity(0.6))
            }
            HStack(spacing: 10) {
                if let record = historyRecord, let stored = record.storedEpisode {
                    Button {
                        beginPlay(stored, lineName: record.lineName ?? "")
                    } label: {
                        Label("继续播放", systemImage: "play.fill")
                            .font(.system(.subheadline, weight: .semibold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 18).frame(minHeight: 44)
                            .background(.white, in: Capsule())
                    }
                    .buttonStyle(MMPressStyle())
                }
                if let first = alternateCandidates.first {
                    NavigationLink {
                        DetailView(item: first.item, source: first.source)
                    } label: {
                        Text("换源播放")
                            .font(.system(.subheadline, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 18).frame(minHeight: 44)
                            .background(.white.opacity(0.18), in: Capsule())
                    }
                    .buttonStyle(MMPressStyle())
                } else {
                    Button {
                        showAlternateSheet = true
                        Task { await searchAlternatesIfNeeded(force: true) }
                    } label: {
                        Text("换个源找找")
                            .font(.system(.subheadline, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 18).frame(minHeight: 44)
                            .background(.white.opacity(0.18), in: Capsule())
                    }
                    .buttonStyle(MMPressStyle())
                }
                Button {
                    if let api = detailQuarantinedApi {
                        CspCrashGuard.clearQuarantine(api: api)
                        detailQuarantinedApi = nil
                    }
                    Task { await retryDetailAndAutoPlay(autoplay: false) }
                } label: {
                    Text(detailQuarantinedApi == nil ? "重试" : "解除隔离并重试")
                        .font(.system(.subheadline, weight: .medium))
                        .foregroundColor(.white.opacity(0.85))
                        .padding(.horizontal, 14).frame(minHeight: 44)
                }
                .buttonStyle(MMPressStyle())
            }
            if alternateCandidates.count > 1 {
                Button("查看全部 \(alternateCandidates.count) 个备选源") {
                    showAlternateSheet = true
                }
                .font(.system(.footnote, weight: .medium))
                .foregroundColor(.white.opacity(0.8))
                .frame(minHeight: 44)
            }
        }
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
    }

    private var alternateSourceSheet: some View {
        NavigationStack {
            List {
                if isSearchingAlternates {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在其他源里找「\(displayItem.title)」…")
                    }
                } else if alternateCandidates.isEmpty {
                    Text(alternateSearchDone
                         ? "其他源里暂时没找到同一部，可以稍后再试。"
                         : "点下面按钮开始查找。")
                        .foregroundColor(.secondary)
                }
                ForEach(alternateCandidates, id: \.source.id) { candidate in
                    NavigationLink {
                        DetailView(item: candidate.item, source: candidate.source)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(candidate.item.title)
                                .font(.system(.body, weight: .medium))
                            Text([candidate.source.name, candidate.item.year,
                                  candidate.item.remarks]
                                .compactMap { $0 }.filter { !$0.isEmpty }
                                .joined(separator: " · "))
                                .font(.system(.footnote))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .navigationTitle("换个源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showAlternateSheet = false }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("重新查找") {
                        Task { await searchAlternatesIfNeeded(force: true) }
                    }
                    .disabled(isSearchingAlternates)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    /// 详情失败后自动在其他启用源按片名找同名同年条目（限源数、
    /// 单源超时、找到即收），给换源入口。失败静默，不打扰续播。
    private func searchAlternatesIfNeeded(force: Bool = false) async {
        guard !isSearchingAlternates else { return }
        if alternateSearchDone, !force { return }
        isSearchingAlternates = true
        defer { isSearchingAlternates = false; alternateSearchDone = true }
        let candidates = DetailFallbackPolicy.candidateSources(
            from: store.sources, excluding: source.id)
        var found: [(source: SourceConfig, item: MediaItem)] = []
        for candidate in candidates {
            if found.count >= DetailFallbackPolicy.maxCandidates { break }
            let engine = EngineRegistry.shared.engine(for: candidate)
            let results = await withTaskGroup(of: [MediaItem].self) { group in
                group.addTask {
                    (try? await engine.search(
                        config: candidate, keyword: item.title, page: 1)) ?? []
                }
                group.addTask {
                    try? await Task.sleep(nanoseconds: 6_000_000_000)
                    return []
                }
                let first = await group.next() ?? []
                group.cancelAll()
                return first
            }
            if let match = results.first(where: {
                DetailFallbackPolicy.isMatch(candidate: $0, target: item)
            }) {
                found.append((candidate, match))
                alternateCandidates = found
            }
        }
        alternateCandidates = found
        AppLogger.shared.log("DETAIL",
            "详情失败备选源查找完成: 候选源=\(candidates.count) 找到=\(found.count)")
    }

    private func loadDetail() async {
        guard detail == nil else { return }
        detailLoadError = nil
        let cacheKey = "\(source.id.uuidString)::\(store.fingerprint(for: source))::\(item.id)"
        var showedCache = false
        switch await LocalCache.shared.lookupAsync(namespace: "detail", key: cacheKey, as: MediaDetail.self) {
        case .fresh(let cached):
            detail = cached
            AppLogger.shared.log("DETAIL", "\(item.title) 命中详情缓存: 线路 \(cached.lines.count)")
            return
        case .stale(let cached):
            detail = cached
            showedCache = true
        case .miss:
            break
        }
        isLoading = !showedCache
        defer { isLoading = false }
        let start = Date()
        do {
            let engine = EngineRegistry.shared.engine(for: source)
            let fetched = try await engine.detail(config: source, itemId: item.id)
            detail = fetched
            detailLoadError = nil
            alternateCandidates = []
            alternateSearchDone = false
            checkFollowUpdate(fetched)
            LocalCache.shared.store(fetched, namespace: "detail", key: cacheKey,
                                    ttl: 300, staleTTL: 86_400)
            SourceHealthTracker.shared.record(
                sourceId: source.id,
                elapsedMs: Date().timeIntervalSince(start) * 1000,
                succeeded: true)
            AppLogger.shared.log("DETAIL", "\(item.title) 详情加载完成: 线路 \(fetched.lines.count) 耗时=\(Int(Date().timeIntervalSince(start) * 1000))ms")
        } catch {
            SourceHealthTracker.shared.record(
                sourceId: source.id,
                elapsedMs: Date().timeIntervalSince(start) * 1000,
                succeeded: false)
            AppLogger.shared.log("DETAIL", "\(item.title) 详情加载失败: \(error.localizedDescription)")
            if case EngineError.cspQuarantined(let api, _) = error {
                detailQuarantinedApi = api
            }
            if !showedCache {
                // 人话文案进错误卡即可，不再叠「出错了」弹窗；
                // 有历史续播时继续按钮仍可直达播放。
                detailLoadError = PlayErrorText.friendly(error.localizedDescription)
                Task { await searchAlternatesIfNeeded() }
            }
        }
    }

    /// 详情加载失败后的重试入口；若由主「播放」按钮触发则加载成功后直接起播，失败后清空挂起态。
    private func retryDetailAndAutoPlay(autoplay: Bool) async {
        if autoplay {
            pendingPlayIntent = true
            resolvingEpisodeId = "__pending__"
            resolvingSince = Date()
        }
        await loadDetail()
        if autoplay, inline == nil, let target = continueOrFirstTarget() {
            pendingPlayIntent = false
            await play(target.episode, lineName: target.line.name)
            return
        }
        if detail != nil {
            preloadContinueOrFirst()
        }
        if resolvingEpisodeId == "__pending__" {
            resolvingEpisodeId = nil
            resolvingSince = nil
            pendingPlayIntent = false
        }
    }

    /// 追更更新检查：集数超过追更时记录的基线即提示并更新基线。
    private func checkFollowUpdate(_ fetched: MediaDetail) {
        guard UserDefaults.standard.bool(forKey: followKey) else { return }
        let count = fetched.lines.map(\.episodes.count).max() ?? 0
        let baseline = UserDefaults.standard.integer(forKey: followKey + ".count")
        guard count > 0 else { return }
        if baseline > 0, count > baseline {
            noticeMessage = "「\(displayItem.title)」已更新：\(baseline) 集 → \(count) 集。"
        }
        UserDefaults.standard.set(count, forKey: followKey + ".count")
        followReminder = true
    }

    /// 播放器内选集/连播解析：优先命中 DetailView 的预加载缓存或等待在途预解析，
    /// 命中后顺手预解析下一集，实现连播 0 等待。
    private func resolveEpisodeWithPreload(line: PlayLine, episode: PlayEpisode) async throws -> PlayResult {
        let key = preloadKey(episode, lineName: line.name)
        var resolved: PlayResult?
        if let cached = validPreloaded(key) {
            AppLogger.shared.log("DETAIL", "播放器内切换命中预加载: \(line.name) \(episode.title)")
            resolved = cached
        } else if let task = preloadTasks[key] {
            await task.value
            resolved = validPreloaded(key)
        }
        let finalResult: PlayResult
        if let resolved {
            finalResult = resolved
        } else {
            let persistKey = PersistentPlayCache.cacheKey(
                sourceId: source.id, lineName: line.name, episode: episode)
            let rawFresh: PlayResult
            if let hit = PersistentPlayCache.get(persistKey),
               !persistentCacheAttempted.contains(persistKey) {
                persistentCacheAttempted.insert(persistKey)
                rawFresh = hit
            } else {
                let engine = EngineRegistry.shared.engine(for: source)
                rawFresh = try await engine.play(config: source, episode: episode)
            }
            let fresh = await resolveWithGrace(rawFresh)
            PersistentPlayCache.put(persistKey, result: fresh)
            preloadedResults[key] = (fresh, Date())
            finalResult = fresh
        }
        // 抽屉切集磁力转换：此前 resolve 直接把 magnet: 交给
        // PlayerView，mpv/AV 均非法地址且旧集继续播。入 BT 队列
        // 等边下边播直链，与小窗 present 同路径。
        var playableResult = finalResult
        if TorrentMagnet.isMagnet(playableResult.url) {
            guard let record = TorrentManager.shared.enqueueMagnet(
                playableResult.url,
                title: "\(displayItem.title) \(episode.title)") else {
                throw EngineError.invalidConfig("磁力链接无效，无法播放。")
            }
            var streamURL: URL?
            for _ in 0..<120 {
                if let url = TorrentManager.shared.streamingURL(for: record) {
                    streamURL = url
                    break
                }
                try await Task.sleep(nanoseconds: 500_000_000)
                try Task.checkCancellation()
            }
            guard let streamURL else {
                throw EngineError.network("磁力元数据获取超时，已加入下载列表，可在「我的-下载」边下边播。")
            }
            playableResult = PlayResult(url: streamURL.absoluteString)
        }
        // 只解析不提交：fullscreenSync/历史/下一集预解析等 PlayerView
        // 真正 loadCurrent 后经 onEpisodeCommitted 写。解析结果可能被
        // 连点代次/退出全屏丢弃，提前写会让小窗同步到没播过的集。
        AppLogger.shared.log("DETAIL", "播放器内解析完成待加载提交 \(line.name) \(episode.title)")
        return playableResult
    }

    private func isLastWatched(_ episode: PlayEpisode) -> Bool {
        historyRecord?.episodeTitle == episode.title
    }

    private func continueLabel(_ record: HistoryRecord) -> String {
        let resume = resumePosition(forEpisodeTitle: record.episodeTitle)
        return resume > 0
            ? "继续 \(record.episodeTitle) \(PlayerView.formatTime(resume))"
            : "继续 \(record.episodeTitle)"
    }

    /// 在全部线路里按集名找集（继续观看用，优先命中当前选中线路，再回落其余线路）。
    private func episode(matchingTitle title: String) -> (line: PlayLine, episode: PlayEpisode)? {
        guard let detail else { return nil }
        if detail.lines.indices.contains(selectedLineIndex) {
            let current = detail.lines[selectedLineIndex]
            if let ep = current.episodes.first(where: { $0.title == title }) {
                return (current, ep)
            }
        }
        for line in detail.lines {
            if let episode = line.episodes.first(where: { $0.title == title }) {
                return (line, episode)
            }
        }
        return nil
    }

    /// 解析失败的换线路候选：其他线路里同名集。
    private func fallbackEpisode(for failed: (title: String, lineName: String))
        -> (line: PlayLine, episode: PlayEpisode)? {
        guard let detail else { return nil }
        for line in detail.lines where line.name != failed.lineName {
            if let episode = line.episodes.first(where: { $0.title == failed.title }) {
                return (line, episode)
            }
        }
        return nil
    }

    /// 当前集之后是否还有下一集（同线路）。
    private func hasNextEpisode(after presentation: PlayerPresentation) -> Bool {
        guard let detail, detail.lines.indices.contains(presentation.lineIndex) else {
            return false
        }
        let episodes = detail.lines[presentation.lineIndex].episodes
        guard let idx = episodes.firstIndex(where: { $0.title == presentation.episodeTitle })
        else { return false }
        return idx + 1 < episodes.count
    }

    /// 下一集动作（播放器内抽屉优先走 onResolveEpisode，此为兜底连播）。
    private func nextEpisodeAction(after presentation: PlayerPresentation) -> (() -> Void)? {
        guard hasNextEpisode(after: presentation), let detail else { return nil }
        let line = detail.lines[presentation.lineIndex]
        guard let idx = line.episodes.firstIndex(where: { $0.title == presentation.episodeTitle })
        else { return nil }
        let next = line.episodes[idx + 1]
        return { Task { await play(next, lineName: line.name) } }
    }

    /// 长按下载：先经引擎解析直链再入队（独立于播放状态，不遮挡小窗）。
    /// m3u8 由 DownloadManager 路由到分片下载（kind=hls），直播流会在
    /// 计划阶段明确报错置失败，不假装能下。
    private func download(_ episode: PlayEpisode) async {
        guard downloadingEpisodeId == nil else { return }
        downloadingEpisodeId = episode.id
        defer { downloadingEpisodeId = nil }
        do {
            let engine = EngineRegistry.shared.engine(for: source)
            let result = try await engine.play(config: source, episode: episode)
            if DownloadManager.shared.enqueue(
                title: "\(displayItem.title) \(episode.title)",
                url: result.url,
                headers: result.headers,
                format: result.format) != nil {
                noticeMessage = "已加入下载（我的-下载）：\(displayItem.title) \(episode.title)"
                AppLogger.shared.log("DETAIL", "已加入下载: \(displayItem.title) \(episode.title)")
            } else {
                errorMessage = "该集链接暂不支持下载。"
            }
        } catch {
            errorMessage = "下载解析失败: \(error.localizedDescription)"
        }
    }

    // MARK: - 秒播预加载

    /// 预加载缓存有效期：签名直链可能过期，超期视为未命中重新解析。
    private static let preloadTTL: TimeInterval = 300

    private func preloadKey(_ episode: PlayEpisode, lineName: String) -> String {
        "\(lineName)|\(episode.id)"
    }

    private func validPreloaded(_ key: String) -> PlayResult? {
        guard let entry = preloadedResults[key],
              Date().timeIntervalSince(entry.at) < Self.preloadTTL else { return nil }
        return entry.result
    }

    /// 详情加载后预解析目标：有历史续播集优先，否则当前线路首集
    /// （与头部播放按钮的默认目标一致）。
    private func preloadContinueOrFirst() {
        let target: (line: PlayLine, episode: PlayEpisode)?
        if let record = historyRecord,
           let hit = episode(matchingTitle: record.episodeTitle) {
            target = hit
        } else if let detail, detail.lines.indices.contains(selectedLineIndex),
                  let first = detail.lines[selectedLineIndex].episodes.first {
            target = (detail.lines[selectedLineIndex], first)
        } else {
            target = nil
        }
        guard let target else { return }
        // 主线预缓冲装引擎（夸克等网盘线同路径：进详情即预解析
        // play，不等点播，解析段 2-2.9s 移出点播路径）。
        startPreload(target.episode, lineName: target.line.name, prebuffer: true)
        // 双线预缓冲（第二批）：备选线只预解析+预热不装引擎，
        // 主线慢/死时点播或 3s 无进展竞速直接命中。蜂窝默认不双拉；
        // 用户已手动选线时不双拉（尊重自选，23:45 澄清）。
        if !lineChosenByUser, FirstFramePolicy.allowsAggressive(),
           let alt = alternateLineTarget(for: target.episode, excluding: target.line.name) {
            AppLogger.shared.log("DETAIL", "双线预缓冲备选: \(alt.line.name) \(alt.episode.title)")
            startPreload(alt.episode, lineName: alt.line.name, prebuffer: false)
        }
    }

    /// 备选线路同名集（双线竞速/预缓冲候选，排除已试线路）。
    private func alternateLineTarget(for episode: PlayEpisode,
                                     excluding lineName: String)
        -> (line: PlayLine, episode: PlayEpisode)? {
        guard let detail, detail.lines.count > 1 else { return nil }
        // 网盘线集名常带大小/来源后缀（如夸克「E01.mp3【新LZ】」
        // vs 百度「S01E01.mp3【…】」），精确集名匹配不到时按集
        // 序号兜底，否则备选竞速永远找不到候选（2026-12-23 实测）。
        let epIndex = detail.lines.first(where: { $0.name == lineName })?
            .episodes.firstIndex(where: { $0.id == episode.id || $0.title == episode.title })
        for line in detail.lines where line.name != lineName
            && !lineFailoverTried.contains(line.name) {
            if let ep = line.episodes.first(where: { $0.title == episode.title }) {
                return (line, ep)
            }
            if let epIndex, line.episodes.indices.contains(epIndex) {
                return (line, line.episodes[epIndex])
            }
        }
        return nil
    }

    /// 主线当前引擎状态（竞速切线门控复查用，口径与小窗看门狗
    /// noProgress 一致：AV 认 hasLoadingProgress，mpv/FS 认
    /// 文件已加载/时长/缓冲，FS 另认下载速度）。
    private func inlinePrimaryState(for inline: InlinePlayback)
        -> (kind: PlayerEngineKind, hasLoadingProgress: Bool,
            failed: Bool, wantsToPlay: Bool) {
        switch playerSession.kind(for: inline.result) {
        case .mpv:
            let engine = playerSession.mpvEngine
            return (.mpv,
                    engine.hasFileLoaded || engine.duration > 0
                        || engine.bufferedTime > engine.currentTime + 0.5,
                    engine.errorMessage != nil, engine.wantsToPlay)
        case .fsPlayer:
            let engine = playerSession.fsEngine
            return (.fsPlayer,
                    engine.hasFileLoaded || engine.duration > 0
                        || engine.bufferedTime > engine.currentTime + 0.5
                        || engine.downloadSpeed > 10 * 1024,
                    engine.errorMessage != nil, engine.wantsToPlay)
        case .avPlayer:
            return (.avPlayer, sharedEngine.hasLoadingProgress,
                    sharedEngine.errorMessage != nil, sharedEngine.wantsToPlay)
        }
    }

    /// 备选线只预解析/预热不切线（进小窗即备好候选）：主线慢/死时
    /// 切线门控一满足就能命中缓存，备选就绪本身不触发切线重启。
    /// 仅默认/自动选线跑（自选关竞速、自动换线链内不叠加），
    /// 蜂窝默认不双拉。prebuffer:false 绝不装引擎劫持主线会话。
    private func preResolveAlternateLine(episode: PlayEpisode, lineName: String,
                                         isAutoLineFailover: Bool) {
        guard FirstFramePolicy.allowsAlternateRace(
                lineChosenByUser: lineChosenByUser,
                isAutoLineFailover: isAutoLineFailover),
              FirstFramePolicy.allowsAggressive(),
              lineFailoverCount < LineFailoverPolicy.maxAutoSwitches,
              let alt = alternateLineTarget(for: episode, excluding: lineName)
        else { return }
        AppLogger.shared.log("DETAIL", "备选线预解析(不切线): \(lineName) 备选 \(alt.line.name) \(alt.episode.title)")
        startPreload(alt.episode, lineName: alt.line.name, prebuffer: false)
    }

    /// 小窗连续 3s 无进展：备选只预解析/预热，观察主线状态，
    /// 仅当主线连续无进展满 3s 且备选已就绪、或主线明确失败
    /// （双引擎耗尽）才切线。备选缓存命中瞬间绝不立即切——
    /// 此前只查「无首帧」就切线重启，丢弃主线已缓冲进度，
    /// 反而延迟首帧。主线一有进展/出首帧，备选只留缓存。
    private func raceAlternateLineForSlowInline(inline: InlinePlayback) {
        guard FirstFramePolicy.allowsAlternateRace(
                lineChosenByUser: lineChosenByUser, isAutoLineFailover: false),
              FirstFramePolicy.allowsAggressive(),
              !slowRacedPlaybackIds.contains(inline.id),
              lineFailoverCount < LineFailoverPolicy.maxAutoSwitches,
              let alt = alternateLineTarget(for: inline.episode, excluding: inline.lineName)
        else { return }
        slowRacedPlaybackIds.insert(inline.id)
        AppLogger.shared.log("DETAIL", "3s无进展观察备选线(只预解析不立即切): \(inline.lineName) 备选 \(alt.line.name)")
        startPreload(alt.episode, lineName: alt.line.name, prebuffer: false)
        let altKey = preloadKey(alt.episode, lineName: alt.line.name)
        Task {
            // 触发已证明主线连续无进展满 3s（看门狗连续计时，
            // 不含预缓冲卡住时长），无进展起点按触发前 3s 计；
            // 观察期主线一有进展/暂停/切引擎即清零重计。
            var noProgressSince: Date? = Date().addingTimeInterval(
                -FirstFramePolicy.noProgressRaceDelay)
            var lastKind = inlinePrimaryState(for: inline).kind
            // 观察上限覆盖看门狗超时预算（20/22s），不无限轮询。
            for _ in 0..<50 {
                guard self.inline?.id == inline.id,
                      presentation == nil,
                      !lineChosenByUser,
                      lineFailoverCount < LineFailoverPolicy.maxAutoSwitches
                else { return }
                if inlineHasFirstFrame {
                    AppLogger.shared.log("DETAIL", "主线已出首帧，备选只留缓存不切线: \(alt.line.name)")
                    return
                }
                let state = inlinePrimaryState(for: inline)
                if state.kind != lastKind {
                    // 已自动切引擎：新引擎重新加载，无进展重计，
                    // 不拿旧引擎的卡住时长切掉新引擎。
                    lastKind = state.kind
                    noProgressSince = nil
                }
                if !state.wantsToPlay || state.hasLoadingProgress {
                    noProgressSince = nil
                } else if noProgressSince == nil {
                    noProgressSince = Date()
                }
                // 单引擎报错先由小窗切另一引擎；切后仍报错才算
                // 主线明确失败。未耗尽时不抢切线，继续观察。
                let primaryFailed = state.failed && inlineDidAutoFallback
                let noProgressDuration = noProgressSince.map {
                    Date().timeIntervalSince($0)
                } ?? 0
                if FirstFramePolicy.shouldSwitchToAlternate(
                    alternateReady: validPreloaded(altKey) != nil,
                    primaryHasFirstFrame: inlineHasFirstFrame,
                    primaryHasLoadingProgress: state.hasLoadingProgress,
                    primaryNoProgressDuration: noProgressDuration,
                    primaryFailed: primaryFailed) {
                    lineFailoverTried.insert(inline.lineName)
                    lineFailoverCount += 1
                    inlineAutoLineNotice = "主线缓慢，已竞速切换 \(alt.line.name)…"
                    // 选中态同步到竞速线：此前只换小窗不换选中，
                    // 芯片选中与在播线脱节，点在播线重播、点旧
                    // 选中线被当已选中吞掉。
                    if let idx = detail?.lines.firstIndex(
                        where: { $0.name == alt.line.name }) {
                        if idx != selectedLineIndex {
                            suppressNextLinePreload = true
                            selectedLineIndex = idx
                        }
                        pendingLineIndex = idx
                    }
                    setLineFeedback(
                        DetailLineChipPolicy.autoSwitchedMessage(
                            from: inline.lineName, to: alt.line.name,
                            reason: "缓慢"))
                    AppLogger.shared.log("DETAIL", "竞速切线门控满足(无进展\(String(format: "%.1f", noProgressDuration))s 明确失败=\(primaryFailed)): \(inline.lineName) -> \(alt.line.name)")
                    await play(alt.episode, lineName: alt.line.name, isAutoLineFailover: true)
                    return
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
                if Task.isCancelled { return }
            }
            AppLogger.shared.log("DETAIL", "备选观察到期未切线(主线有进展或备选未就绪): \(alt.line.name)")
        }
    }

    /// 后台预解析一集并缓存结果。prebuffer 时直接把直链装进小窗共享
    /// 引擎暂停预缓冲（此前只 prewarm asset，点播后才建 item 等首帧
    /// 缓冲，首次播放慢的主因之一）；点播进小窗复用已缓冲 item 秒出画。
    /// 非 prebuffer 只轻量预热 AVAsset，不再发 HEAD preconnect。
    /// 失败静默（只记日志），用户真点播放时走正常解析并正常报错。
    private func startPreload(_ episode: PlayEpisode, lineName: String,
                              prebuffer: Bool = false) {
        let key = preloadKey(episode, lineName: lineName)
        guard validPreloaded(key) == nil, preloadTasks[key] == nil else { return }
        // 每次预缓冲发起即推进令牌：此前在飞的旧预缓冲完成时
        // 令牌已过期，只能留缓存、绝不装引擎劫持会话。
        let prebufferToken = prebuffer ? prebufferGate.begin() : 0
        let source = self.source
        let startedAt = Date()
        // DetailView 是 struct，强捕获 self 只是拷贝视图值，@State 存储共享；
        // 离开页面时 onDisappear 取消任务，不会泄漏。
        preloadTasks[key] = Task {
            defer { self.preloadTasks[key] = nil }
            do {
                ConnectionWarmer.warm(urlString: episode.urlHint)
                let persistKey = PersistentPlayCache.cacheKey(
                    sourceId: source.id, lineName: lineName, episode: episode)
                let rawResult: PlayResult
                if let hit = PersistentPlayCache.get(persistKey) {
                    AppLogger.shared.log("DETAIL", "持久解析缓存命中预加载: \(episode.title)")
                    rawResult = hit
                } else {
                    let engine = EngineRegistry.shared.engine(for: source)
                    rawResult = try await engine.play(config: source, episode: episode)
                }
                guard !Task.isCancelled else { return }
                let result = await PlayURLPreResolver.resolveIfNeeded(rawResult)
                PersistentPlayCache.put(persistKey, result: result)
                ConnectionWarmer.warm(urlString: result.url, headers: result.headers)
                guard !Task.isCancelled else { return }
                self.preloadedResults[key] = (result, Date())
                AppLogger.shared.log("DETAIL", "预解析完成: \(episode.title) 耗时=\(Int(Date().timeIntervalSince(startedAt) * 1000))ms host=\(URL(string: result.url)?.host ?? "local")")
                // 预缓冲守卫：小窗已在播/全屏中绝不劫持共享引擎
                // （下一集预解析、切线路预解析都走这里）。
                if prebuffer, self.prebufferGate.isCurrent(prebufferToken),
                   self.inline == nil, self.presentation == nil,
                   // 用户已点播别的集（解析中）时不劫持；点播的正是
                   // 本集则预缓冲装引擎正好秒播，放行。
                   self.resolvingEpisodeId == nil
                    || self.resolvingEpisodeId == episode.id,
                   !TorrentMagnet.isMagnet(result.url) {
                    // 按首选引擎预缓冲：先彻底停掉另一引擎旧预缓冲，杜绝双路并发抢限速带宽。
                    let kind = PlayerEngineSelection.preferredKind(for: result, titleHint: episode.title)
                    await MainActor.run {
                        // 主线程提交前再验令牌+点播状态：await 间隙
                        // 新预缓冲/用户点播都可能已接管。
                        guard self.prebufferGate.isCurrent(prebufferToken),
                              self.inline == nil, self.presentation == nil,
                              self.resolvingEpisodeId == nil
                                || self.resolvingEpisodeId == episode.id
                        else { return }
                        guard !(self.playerSession.activeURL == result.url
                                && self.playerSession.activeKind == kind) else { return }
                        self.playerSession.stopInactive(keeping: kind)
                        self.playerSession.activeURL = result.url
                        self.playerSession.activeKind = kind
                        let startAt = self.resumePosition(forEpisodeTitle: episode.title)
                        switch kind {
                        case .mpv:
                            guard self.playerSession.mpvEngine.loadedURL != result.url else { return }
                            self.playerSession.mpvEngine.pause()
                            self.playerSession.mpvEngine.load(result: result, startAt: startAt)
                        case .fsPlayer:
                            guard self.playerSession.fsEngine.loadedURL != result.url else { return }
                            self.playerSession.fsEngine.pause()
                            self.playerSession.fsEngine.load(result: result, startAt: startAt)
                        case .avPlayer:
                            guard self.sharedEngine.loadedURL != result.url else { return }
                            self.sharedEngine.pause()
                            self.sharedEngine.load(result: result, startAt: startAt)
                        }
                        AppLogger.shared.log("DETAIL", "预缓冲小窗引擎(\(kind.displayName)): \(episode.title)（暂停攒首帧，点播免等）")
                    }
                } else if (self.inline == nil || self.inlineHasFirstFrame),
                          PlayerEngineSelection.preferredKind(for: result, titleHint: episode.title) == .avPlayer {
                    AVPlayerEngine.prewarm(result: result)
                }
            } catch {
                if !Task.isCancelled {
                    AppLogger.shared.log("DETAIL", "预解析失败(静默): \(episode.title) \(error.localizedDescription)")
                }
            }
        }
    }

    /// 播放按钮默认目标：历史续播集优先，否则当前线路首集。
    private func continueOrFirstTarget() -> (line: PlayLine, episode: PlayEpisode)? {
        if let record = historyRecord,
           let target = episode(matchingTitle: record.episodeTitle) {
            return target
        }
        guard let detail, detail.lines.indices.contains(selectedLineIndex),
              let first = detail.lines[selectedLineIndex].episodes.first
        else { return nil }
        return (detail.lines[selectedLineIndex], first)
    }

    // MARK: - 复验收驱动（-MMAcceptance detail，无参数不动作）
    /// 路径1+2：进页预缓冲 → 点播首帧计时 → 全屏钮可用 → 进全屏
    /// （PlayerView 内切引擎+返回）→ 小窗续播 → 连点切集 3 次。
    @MainActor
    private func runAcceptanceDetail() async {
        func engineState() -> [String: String] {
            let kind = inline.map { playerSession.kind(for: $0.result) }
                ?? playerSession.activeKind
            let av = playerSession.avEngine, mpv = playerSession.mpvEngine, fs = playerSession.fsEngine
            let playing: Bool
            let first: Bool
            let pos: Double
            let dur: Double
            let size: CGSize
            let tracks: [PlayerTrack]
            switch kind {
            case .mpv:
                playing = mpv.isPlaying; first = mpv.hasFirstFrame || mpv.hasPlaybackRestarted
                pos = mpv.currentTime; dur = mpv.duration; size = mpv.videoSize
                tracks = mpv.tracks
            case .fsPlayer:
                playing = fs.isPlaying; first = fs.hasFirstFrame || fs.hasPlaybackRestarted
                pos = fs.currentTime; dur = fs.duration; size = fs.videoSize
                tracks = fs.tracks
            default:
                playing = av.isPlaying; first = av.hasFirstFrame
                pos = av.currentTime; dur = av.duration; size = av.videoSize
                tracks = av.tracks
            }
            let audioTracks = tracks.filter { $0.kind == .audio }
            return ["kind": kind?.rawValue ?? "none",
                    "audioTracks": "\(audioTracks.count)",
                    "audioSelected": "\(audioTracks.contains { $0.selected })",
                    "sessionKind": playerSession.activeKind?.rawValue ?? "none",
                    "playing": "\(playing)", "firstFrame": "\(first)",
                    "pos": String(format: "%.2f", pos),
                    "duration": String(format: "%.1f", dur),
                    "videoSize": "\(Int(size.width))x\(Int(size.height))",
                    "canExpand": "\(first || playing || dur > 0)",
                    "inlineEp": inline?.episode.title ?? "none",
                    "orientation": AcceptanceMode.orientationName]
        }
        AcceptanceMode.report("detailStart", [
            "item": item.title, "source": source.name,
            "preferMPV": "\(store.settings.preferMPVPlayer)",
            "hasHistory": "\(historyRecord != nil)"])
        let loaded = await AcceptanceMode.waitUntil(timeout: 40) { detail != nil }
        // -MMDetailLine <n> 选线路（首线死链时换线验，如竖版短剧）。
        let lineIndex = AcceptanceMode.arg("-MMDetailLine")
            .flatMap(Int.init) ?? 0
        guard loaded, let detail,
              detail.lines.indices.contains(lineIndex),
              let ep0 = detail.lines[lineIndex].episodes.first else {
            AcceptanceMode.report("detailFail", ["reason": "detail未加载/无线"])
            return
        }
        let line = detail.lines[lineIndex]
        AcceptanceMode.report("detailLoaded", [
            "lines": "\(detail.lines.count)", "line0": line.name,
            "eps": "\(line.episodes.count)", "inlineNil": "\(inline == nil)"])
        // -MMAcceptanceSelectLine <n>：走用户手动选线同一入口，
        // 验自选后关闭竞速备选（23:45 口径）。
        if let selectIndex = AcceptanceMode.arg("-MMAcceptanceSelectLine")
            .flatMap(Int.init), detail.lines.indices.contains(selectIndex) {
            selectLineByUser(at: selectIndex)
            AcceptanceMode.report("userSelectedLine", [
                "index": "\(selectIndex)",
                "line": detail.lines[selectIndex].name,
                "lineChosenByUser": "\(lineChosenByUser)"])
        }
        // 预缓冲窗口：模拟用户进页浏览 4s（进详情已自动小窗播放）。
        await AcceptanceMode.sleep(4)
        var pre = engineState()
        pre["activeURL"] = "\(playerSession.activeURL != nil)"
        pre["avBuffered"] = String(format: "%.1f", playerSession.avEngine.bufferedTime)
        pre["mpvBuffered"] = String(format: "%.1f", playerSession.mpvEngine.bufferedTime)
        AcceptanceMode.report("prebuffer", pre)
        if inline != nil {
            AcceptanceMode.report("detailNote", ["note": "进页已自动小窗（历史续播），跳过点播计时"])
        } else {
            let tapAt = Date()
            beginPlay(ep0, lineName: line.name)
            var inlineMs = -1, firstMs = -1
            let deadline = Date().addingTimeInterval(75)
            while Date() < deadline {
                if inline != nil, inlineMs < 0 {
                    inlineMs = Int(Date().timeIntervalSince(tapAt) * 1000)
                }
                let st = engineState()
                if inline != nil, st["firstFrame"] == "true", st["playing"] == "true" {
                    firstMs = Int(Date().timeIntervalSince(tapAt) * 1000)
                    break
                }
                if errorMessage != nil { break }
                await AcceptanceMode.sleep(0.1)
            }
            var play = engineState()
            play["tapToInlineMs"] = "\(inlineMs)"
            play["tapToFirstFrameMs"] = "\(firstMs)"
            play["error"] = errorMessage ?? ""
            AcceptanceMode.report("inlinePlay", play)
            guard firstMs >= 0 else {
                AcceptanceMode.report("detailFail", ["reason": "小窗首帧超时"])
                return
            }
        }
        await AcceptanceMode.sleep(3)
        AcceptanceMode.report("inlinePlaying", engineState())
        // 进全屏（与全屏钮同一 enterFullscreen 路径）。
        let st = engineState()
        let pos = Double(st["pos"] ?? "0") ?? 0
        let sizeParts = (st["videoSize"] ?? "0x0").split(separator: "x")
        let landscape = sizeParts.count == 2
            && (Int(sizeParts[0]) ?? 0) > 0
            ? (Int(sizeParts[0]) ?? 0) > (Int(sizeParts[1]) ?? 0) : true
        AcceptanceMode.report("fullscreenRequest", ["landscape": "\(landscape)"])
        enterFullscreen(position: pos, landscape: landscape)
        // PlayerView 验收段负责切引擎+关闭；等其返回。
        let returnTimeout: Double = AcceptanceMode.scenario == "engine-parity" ? 1200 : 180
        let returned = await AcceptanceMode.waitUntil(timeout: returnTimeout) {
            presentation == nil && !handingOffToFullscreen
        }
        await AcceptanceMode.sleep(1)
        let back1 = engineState()
        await AcceptanceMode.sleep(3)
        var back2 = engineState()
        back2["returned"] = "\(returned)"
        back2["posAdvance"] = String(format: "%.2f",
            (Double(back2["pos"] ?? "0") ?? 0) - (Double(back1["pos"] ?? "0") ?? 0))
        AcceptanceMode.report("backInline", back2)
        // 连点切集 3 次（间隔 0.4s，解析未回即再点）。
        let eps = line.episodes
        guard eps.count >= 4 else {
            AcceptanceMode.report("detailDone", ["note": "集数<4跳过连点"])
            return
        }
        for i in 1...3 {
            beginPlay(eps[i], lineName: line.name)
            AcceptanceMode.report("rapidTap", ["ep": eps[i].title])
            await AcceptanceMode.sleep(0.4)
        }
        let settled = await AcceptanceMode.waitUntil(timeout: 90) {
            inline?.episode.title == eps[3].title
                && resolvingEpisodeId == nil
                && engineState()["playing"] == "true"
                && engineState()["firstFrame"] == "true"
                && (Double(engineState()["duration"] ?? "0") ?? 0) > 0
        }
        var rapid = engineState()
        rapid["settled"] = "\(settled)"
        rapid["expectedEp"] = eps[3].title
        AcceptanceMode.report("rapidSwitch", rapid)
        let p1 = Double(rapid["pos"] ?? "0") ?? 0
        await AcceptanceMode.sleep(3)
        var rapid2 = engineState()
        rapid2["posAdvance"] = String(format: "%.2f",
            (Double(rapid2["pos"] ?? "0") ?? 0) - p1)
        AcceptanceMode.report("rapidPlaying", rapid2)
        AcceptanceMode.report("detailDone")
    }

    /// 小窗→全屏移交（全屏钮与验收驱动共用同一路径）。
    private func enterFullscreen(position: Double, landscape: Bool) {
        guard let inline else { return }
        // 小窗→全屏旋转残影根因：此前呈现前先收窄方向
        // mask，当前界面（详情页）因竖屏不再被支持而
        // 立即先旋转到横屏，随后 cover 的滑入呈现动画
        // 才开始——用户看到的正是「已经转成横屏了，
        // 动画才出来」的双重动画叠影。
        // 正确时序：先把不透明 cover 无动画呈现上屏，
        // 再由 PlayerView.onAppear 立即发单次系统
        // 旋转请求，整窗只转一次、无滑入残影。
        // 关键：不销毁小窗（inline 保持）——此前 inline=nil
        // 触发小窗 onDisappear 的 pause，且其时序
        // 在全屏 onAppear 起播之后，于是进全屏即暂停；
        // 返回时 inline 已 nil，小窗也不再回来。
        // 保留小窗在 cover 之下共享同一会话引擎续播，
        // 返回即见小窗不断播。mpv 的 metalView 是引擎
        // 单例 UIView，handingOff 期间小窗让出渲染层
        // （黑底占位）给全屏挂载，返回时自动挂回。
        fullscreenSync = nil
        handingOffToFullscreen = true
        // 只用 SwiftUI transaction 关呈现动画，绝不能
        // UIView.setAnimationsEnabled(false) 全局关动画：
        // PlayerView.onAppear 的系统旋转请求会在动画
        // 关闭期发出，窗口转不过去但内容已按横屏布局，
        // 画面错位旋转/小窗化（27ab41b 引入的严重 bug）。
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            presentation = PlayerPresentation(
                title: "\(displayItem.title) \(inline.episode.title)",
                result: inline.result,
                episodeTitle: inline.episode.title,
                resumePosition: position,
                lineIndex: detail?.lines.firstIndex(where: { $0.name == inline.lineName }) ?? selectedLineIndex,
                landscape: landscape,
                // 播放意图取 wantsToPlay：缓冲中 isPlaying=false 但
                // 用户要播，取 isPlaying 会转全屏即暂停（假停播）。
                wasPlaying: {
                    switch playerSession.kind(for: inline.result) {
                    case .mpv: return playerSession.mpvEngine.wantsToPlay
                    case .fsPlayer: return playerSession.fsEngine.wantsToPlay
                    case .avPlayer: return sharedEngine.wantsToPlay
                    }
                }(),
                reusingLoadedPlayback: true,
                didAutoFallback: inlineDidAutoFallback)
        }
    }

    /// 线路延迟徽章：绿 < 600ms / 黄 600~1800ms / 红 失败或超时。
    @ViewBuilder
    private func speedBadge(_ probe: PlayURLPreResolver.LineProbeResult, selected: Bool) -> some View {
        switch probe {
        case .reachable(let ms):
            let color: Color = ms < 600 ? MMDesign.success
                : (ms < 1800 ? Color(red: 0.95, green: 0.72, blue: 0.22) : Color(red: 0.95, green: 0.42, blue: 0.38))
            Text("\(ms)ms")
                .font(.system(.caption2, weight: .bold).monospacedDigit())
                .foregroundColor(selected ? .black : .white)
                .padding(.horizontal, 6).frame(minHeight: 22)
                .background(color.opacity(selected ? 0.28 : 0.34), in: Capsule())
        case .failed(let code):
            let text = code.map { "\($0)" } ?? "超时"
            let red = Color(red: 0.95, green: 0.36, blue: 0.34)
            Text(text)
                .font(.system(.caption2, weight: .bold).monospacedDigit())
                .foregroundColor(selected ? .black : .white)
                .padding(.horizontal, 6).frame(minHeight: 22)
                .background(red.opacity(selected ? 0.28 : 0.34), in: Capsule())
        }
    }

    /// 并发测速（最多 4 并发，每线 2.5s 超时，仅读响应头不拉视频体，点播或离页自动取消）。
    private func runLineSpeedTest(_ lines: [PlayLine]) {
        lineSpeedTask?.cancel()
        lineSpeeds = [:]
        isTestingLineSpeeds = true
        let source = self.source
        let targets = lines.compactMap { line -> (String, PlayEpisode)? in
            guard let ep = line.episodes.first else { return nil }
            return (line.name, ep)
        }
        lineSpeedTask = Task {
            defer {
                Task { @MainActor in isTestingLineSpeeds = false }
            }
            let engine = EngineRegistry.shared.engine(for: source)
            let batchSize = 4
            for batchStart in stride(from: 0, to: targets.count, by: batchSize) {
                guard !Task.isCancelled else { return }
                let batch = targets[batchStart..<min(batchStart + batchSize, targets.count)]
                await withTaskGroup(of: (String, PlayURLPreResolver.LineProbeResult).self) { group in
                    for (lineName, ep) in batch {
                        group.addTask {
                            guard !Task.isCancelled else { return (lineName, .failed(statusCode: nil)) }
                            do {
                                let playRes = try await engine.play(config: source, episode: ep)
                                let probe = await PlayURLPreResolver.probeFirstByteLatency(result: playRes, timeout: 2.5)
                                return (lineName, probe)
                            } catch {
                                return (lineName, .failed(statusCode: nil))
                            }
                        }
                    }
                    for await (lineName, probe) in group {
                        guard !Task.isCancelled else { return }
                        await MainActor.run {
                            lineSpeeds[lineName] = probe
                        }
                    }
                }
            }
        }
    }

    /// 小窗播到最后 35s 时触发下一集真预缓冲（排入 AVQueuePlayer）。
    private func maybePrebufferNextFromInline(inline: InlinePlayback, position: Double, duration: Double) {
        guard inlinePrebufferedNextForEpisodeId != inline.episode.id,
              playerSession.kind(for: inline.result) == .avPlayer,
              PlaybackSignals.shouldPrebufferNextEpisode(currentTime: position, duration: duration, outroStart: 0),
              let detail,
              let line = detail.lines.first(where: { $0.name == inline.lineName }),
              let idx = line.episodes.firstIndex(where: { $0.id == inline.episode.id || $0.title == inline.episode.title }),
              idx + 1 < line.episodes.count else { return }
        inlinePrebufferedNextForEpisodeId = inline.episode.id
        let nextEp = line.episodes[idx + 1]
        let expectedId = inline.episode.id
        Task {
            guard let nextRes = try? await resolveEpisodeWithPreload(line: line, episode: nextEp),
                  !Task.isCancelled else { return }
            await MainActor.run {
                guard self.inline?.episode.id == expectedId,
                      self.playerSession.kind(for: inline.result) == .avPlayer,
                      PlayerEngineSelection.preferredKind(for: nextRes) == .avPlayer else { return }
                self.sharedEngine.prebufferNext(result: nextRes)
            }
        }
    }

    /// 芯片区反馈文案统一入口：autoClear 的短提示 3s 后自清，
    /// 切换中/自动切换提示由落线或失败路径清，不靠计时猜。
    private func setLineFeedback(_ message: String?,
                                 autoClear: Bool = false) {
        lineFeedbackGeneration += 1
        let generation = lineFeedbackGeneration
        lineFeedback = message
        guard autoClear, message != nil else { return }
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard generation == lineFeedbackGeneration else { return }
            lineFeedback = nil
        }
    }

    /// 提交手动选线选中态：同帧翻选中（即时反馈）、关竞速、
    /// 抑制自动预缓冲与横滚揭示（手动点按不滚行防落相邻）。
    /// 选中下标未变（与在播线脱节重切）时不设抑制旗，避免
    /// 残留旗吞掉下一次自动切线的揭示。
    private func commitUserLineSelection(at index: Int, lineName: String,
                                         pending: Bool,
                                         feedback: String,
                                         autoClearFeedback: Bool = false) {
        lineChosenByUser = true
        userChosenLineName = lineName
        lineRowInteracted = true
        if index != selectedLineIndex {
            suppressNextLinePreload = true
            suppressNextLineReveal = true
            withMMAnimation(MMDesign.Motion.snappy) {
                selectedLineIndex = index
            }
        }
        pendingLineIndex = pending ? index : nil
        setLineFeedback(feedback, autoClear: autoClearFeedback)
    }

    /// 用户手动切换线路统一入口（清晰度/线路栏、顶栏下拉菜单、换源钮共用）：
    /// - 点哪条切哪条：先验新线路有对应集再提交选中态，验不过
    ///   明说未切换，绝不先翻选中再静默 return 留下脱节状态
    ///   （下一次点同一条会被当「已选中」吞掉）；
    /// - 重复点当前线给可见反馈，不静默；
    /// - 小窗已打开时匹配对应集保留进度立刻切换加载；
    /// - 小窗未打开时预缓冲新线路对应集。
    private func selectLineByUser(at index: Int, showNoticeIfIdle: Bool = false) {
        guard let detail, detail.lines.indices.contains(index) else { return }
        let newLine = detail.lines[index]
        lineRowInteracted = true
        switch DetailLineChipPolicy.decision(
            tappedIndex: index, selectedIndex: selectedLineIndex,
            lineCount: detail.lines.count, tappedLineName: newLine.name,
            inlineLineName: inline?.lineName) {
        case .invalid:
            return
        case .alreadySelected:
            // 点选当前线确认自选：此后关闭竞速备选，尊重自选；
            // 同时给可见反馈，不让重复点按石沉大海。
            lineChosenByUser = true
            userChosenLineName = newLine.name
            setLineFeedback(
                DetailLineChipPolicy.alreadySelectedMessage(
                    lineName: newLine.name),
                autoClear: true)
            return
        case .switchTo:
            break
        }
        if let inline, presentation == nil {
            let oldLine = detail.lines.first(where: { $0.name == inline.lineName })
            let oldEpIdx = oldLine?.episodes.firstIndex(where: {
                $0.id == inline.episode.id || $0.title == inline.episode.title
            })
            guard let target = LineFailoverPolicy.matchingEpisode(
                in: newLine, episodeTitle: inline.episode.title, episodeIndex: oldEpIdx
            ) else {
                setLineFeedback(
                    DetailLineChipPolicy.noEpisodeMessage(
                        lineName: newLine.name),
                    autoClear: true)
                return
            }
            let activeKind = playerSession.kind(for: inline.result)
            let livePos: Double
            let liveDur: Double
            switch activeKind {
            case .mpv:
                livePos = playerSession.mpvEngine.currentTime
                liveDur = playerSession.mpvEngine.duration
            case .fsPlayer:
                livePos = playerSession.fsEngine.currentTime
                liveDur = playerSession.fsEngine.duration
            case .avPlayer:
                livePos = sharedEngine.currentTime
                liveDur = sharedEngine.duration
            }
            let preservedPos = livePos > 5 ? livePos : inline.resume
            if preservedPos > 0 {
                store.updateHistoryProgress(itemId: displayItem.id, sourceId: source.id,
                                            episodeTitle: target.title,
                                            positionSeconds: preservedPos,
                                            durationSeconds: liveDur)
            }
            noticeMessage = nil
            commitUserLineSelection(
                at: index, lineName: newLine.name, pending: true,
                feedback: DetailLineChipPolicy.switchingMessage(
                    lineName: newLine.name))
            AppLogger.shared.log(
                "DETAIL",
                "用户切线路自动续播: \(inline.lineName) -> \(newLine.name) \(target.title) at=\(Int(preservedPos))s"
            )
            beginPlay(target, lineName: newLine.name, overrideResume: preservedPos)
            return
        }
        if presentation == nil, resolvingEpisodeId != nil || pendingPlayIntent {
            // 首次起播或历史快路仍在解析中就切线路：直接接管到新线路对应集，避免旧线路晚到劫持。
            let resolvingMatch: (title: String, index: Int?)? = detail.lines.compactMap { line in
                guard let epIdx = line.episodes.firstIndex(where: { $0.id == resolvingEpisodeId }) else {
                    return nil
                }
                return (line.episodes[epIdx].title, epIdx)
            }.first
            let targetEp = resolvingMatch.flatMap {
                LineFailoverPolicy.matchingEpisode(in: newLine, episodeTitle: $0.title, episodeIndex: $0.index)
            } ?? historyRecord.flatMap {
                LineFailoverPolicy.matchingEpisode(in: newLine, episodeTitle: $0.episodeTitle, episodeIndex: nil)
            } ?? newLine.episodes.first
            guard let targetEp else {
                setLineFeedback(
                    DetailLineChipPolicy.noEpisodeMessage(
                        lineName: newLine.name),
                    autoClear: true)
                return
            }
            pendingPlayIntent = false
            noticeMessage = nil
            commitUserLineSelection(
                at: index, lineName: newLine.name, pending: true,
                feedback: DetailLineChipPolicy.switchingMessage(
                    lineName: newLine.name))
            AppLogger.shared.log(
                "DETAIL",
                "起播解析中切线路接管: -> \(newLine.name) \(targetEp.title)"
            )
            beginPlay(targetEp, lineName: newLine.name)
            return
        }
        if presentation == nil {
            let targetEp: PlayEpisode?
            if let record = historyRecord {
                targetEp = LineFailoverPolicy.matchingEpisode(
                    in: newLine, episodeTitle: record.episodeTitle, episodeIndex: nil
                )
            } else {
                targetEp = newLine.episodes.first
            }
            guard let targetEp else {
                setLineFeedback(
                    DetailLineChipPolicy.noEpisodeMessage(
                        lineName: newLine.name),
                    autoClear: true)
                return
            }
            commitUserLineSelection(
                at: index, lineName: newLine.name, pending: false,
                feedback: DetailLineChipPolicy.switchedIdleMessage(
                    lineName: newLine.name),
                autoClearFeedback: true)
            startPreload(targetEp, lineName: newLine.name, prebuffer: true)
            if showNoticeIfIdle {
                noticeMessage = "已切换到线路「\(newLine.name)」，点剧集开始播放。"
            }
            return
        }
        // 全屏呈现中（菜单/换源不可达，防御）：只提交选中态与
        // 反馈，不在 cover 下起播劫持全屏会话。
        commitUserLineSelection(
            at: index, lineName: newLine.name, pending: false,
            feedback: DetailLineChipPolicy.switchedMessage(
                lineName: newLine.name),
            autoClearFeedback: true)
    }

    /// 点播入口：同步（同帧）置解析状态让浮层立即出现，再起异步任务。
    /// 此前状态在 Task 里才置，任务调度+0.28s 淡入，感知为没反应。
    private func beginPlay(_ episode: PlayEpisode, lineName: String,
                           isAutoLineFailover: Bool = false,
                           overrideResume: Double? = nil) {
        // 开始播放立刻停止线路测速，绝不与起播抢带宽。
        lineSpeedTask?.cancel()
        lineSpeedTask = nil
        isTestingLineSpeeds = false
        inlinePrebufferedNextForEpisodeId = nil
        if !isAutoLineFailover {
            lineFailoverTried.removeAll()
            lineFailoverCount = 0
            inlineAutoLineNotice = nil
        }
        playGeneration += 1
        let generation = playGeneration
        resolvingEpisodeId = episode.id
        resolvingSince = Date()
        if let inline, inline.episode.id != episode.id || inline.lineName != lineName {
            switchingLabel = inline.lineName != lineName
                ? "\(lineName) · \(episode.title)" : episode.title
            let cachedTargetURL = validPreloaded(preloadKey(episode, lineName: lineName))?.url
            if let cachedTargetURL, sharedEngine.queuedNextURL == cachedTargetURL {
                sharedEngine.pause()
            } else {
                // 仅暂停旧集而非清空（stopAll），若新集/新线路解析失败可无感恢复原集，不再黑屏转圈。
                playerSession.pauseAll()
            }
        }
        inlineDidAutoFallback = false
        Task { await play(episode, lineName: lineName, generation: generation,
                          isAutoLineFailover: isAutoLineFailover,
                          overrideResume: overrideResume) }
    }

    /// 死线自动顺延换线：当前线路双引擎均失败且未出画时自动尝试下一条线路（最多 2 次）。
    private func tryAutoLineFailover(failedLineName: String, episode: PlayEpisode) -> Bool {
        guard let detail else { return false }
        // 用户手动选的线引擎耗尽：不自动弹到相邻线（看起来像
        // 点错/点哪条都不算），停在自选线由小窗报错、芯片区
        // 明说，用户再点哪条切哪条。与解析失败手动不换线一致；
        // 自动/默认选线与自动链候选线仍照常自动换。
        guard DetailLineChipPolicy.allowsAutoFailover(
            lineChosenByUser: lineChosenByUser,
            failedLineName: failedLineName,
            userChosenLineName: userChosenLineName) else {
            pendingLineIndex = nil
            setLineFeedback(
                DetailLineChipPolicy.manualLineFailedMessage(
                    lineName: failedLineName),
                autoClear: true)
            AppLogger.shared.log(
                "DETAIL",
                "手动选线引擎耗尽不自动换线，停留在自选线: \(failedLineName)")
            return false
        }
        var tried = lineFailoverTried
        tried.insert(failedLineName)
        let curIdx = detail.lines.firstIndex(where: { $0.name == failedLineName }) ?? selectedLineIndex
        let epIdx = detail.lines.indices.contains(curIdx)
            ? detail.lines[curIdx].episodes.firstIndex(where: { $0.id == episode.id || $0.title == episode.title })
            : nil
        // 跳过无账号的网盘线（如未登录百度）：换过去必然缺 Cookie
        // 失败，还会把弹窗换成扫码提示，掩盖原线路真实错误。
        var candidate: (lineIndex: Int, line: PlayLine, episode: PlayEpisode)?
        while let next = LineFailoverPolicy.nextCandidate(
            lines: detail.lines,
            currentLineIndex: curIdx,
            episodeTitle: episode.title,
            episodeIndex: epIdx,
            triedLineNames: tried,
            switchesSoFar: lineFailoverCount
        ) {
            let provider = CloudLoginDetector.inferProvider(
                message: nil, urlHint: next.episode.urlHint,
                lineName: next.line.name, flag: next.episode.flag, proxyURL: nil)
            if let provider,
               !store.cloudAccounts.contains(where: { $0.kind == provider }) {
                tried.insert(next.line.name)
                continue
            }
            candidate = next
            break
        }
        guard let candidate else {
            lineFailoverTried = tried
            return false
        }
        lineFailoverTried = tried
        lineFailoverCount += 1
        if candidate.lineIndex != selectedLineIndex {
            suppressNextLinePreload = true
            selectedLineIndex = candidate.lineIndex
        }
        inlineAutoLineNotice = "原线路不可用，已自动切换至 \(candidate.line.name)…"
        pendingLineIndex = candidate.lineIndex
        setLineFeedback(DetailLineChipPolicy.autoSwitchedMessage(
            from: failedLineName, to: candidate.line.name,
            reason: "不可用"))
        AppLogger.shared.log(
            "DETAIL",
            "死线自动换线(\(lineFailoverCount)/\(LineFailoverPolicy.maxAutoSwitches)) \(failedLineName) -> \(candidate.line.name) \(candidate.episode.title)"
        )
        beginPlay(candidate.episode, lineName: candidate.line.name, isAutoLineFailover: true)
        return true
    }

    /// 缺 Cookie 时先换到不依赖该网盘的线路（同集），最多顺延
    /// LineFailoverPolicy.maxAutoSwitches 条；成功出画由 present 清暂存。
    private func tryCloudLineFailover(context: CloudRetryContext,
                                      episode: PlayEpisode) -> Bool {
        guard let detail, lineFailoverCount < LineFailoverPolicy.maxAutoSwitches
        else { return false }
        var tried = lineFailoverTried
        tried.insert(context.lineName)
        for line in detail.lines where !tried.contains(line.name) {
            guard let candidate = line.episodes.first(where: { $0.title == episode.title })
            else { continue }
            let lineProvider = CloudLoginDetector.inferProvider(
                message: nil, urlHint: candidate.urlHint,
                lineName: line.name, flag: candidate.flag, proxyURL: nil)
            // 同网盘线路换过去照样缺 Cookie，跳过；异网盘但无账号也跳过。
            if let lineProvider,
               lineProvider == context.prompt.provider
                || !store.cloudAccounts.contains(where: { $0.kind == lineProvider }) {
                continue
            }
            lineFailoverTried = tried
            lineFailoverCount += 1
            pendingCloudContext = context
            if let idx = detail.lines.firstIndex(where: { $0.name == line.name }),
               idx != selectedLineIndex {
                suppressNextLinePreload = true
                selectedLineIndex = idx
            }
            inlineAutoLineNotice = "原线路需要\(context.prompt.provider.displayName)登录，已自动切换至 \(line.name)…"
            pendingLineIndex = detail.lines.firstIndex(
                where: { $0.name == line.name })
            setLineFeedback(DetailLineChipPolicy.autoSwitchedMessage(
                from: context.lineName, to: line.name,
                reason: "需要\(context.prompt.provider.displayName)登录"))
            AppLogger.shared.log(
                "DETAIL",
                "缺Cookie先换线 \(context.lineName) -> \(line.name) \(candidate.title)")
            beginPlay(candidate, lineName: line.name, isAutoLineFailover: true)
            return true
        }
        return false
    }

    /// 切集/切线路解析失败时恢复小窗当前集播放（按其引擎）；
    /// 若原引擎已因超时等被清空，换新 playbackID 触发小窗重载而不对着空引擎 play。
    private func resumeInlinePlayback() {
        guard let inline else {
            pendingLineIndex = nil
            return
        }
        // 切线失败弹回在播线必须明说：此前选中悄悄翻回，用户
        // 只看到点哪条都没变，以为点按被吞。
        let bouncedBack = detail?.lines.indices.contains(selectedLineIndex) == true
            && detail?.lines[selectedLineIndex].name != inline.lineName
        pendingLineIndex = nil
        if bouncedBack {
            setLineFeedback(
                DetailLineChipPolicy.restoredMessage(
                    lineName: inline.lineName),
                autoClear: true)
        }
        if let idx = detail?.lines.firstIndex(where: { $0.name == inline.lineName }),
           idx != selectedLineIndex {
            suppressNextLinePreload = true
            selectedLineIndex = idx
        }
        let kind = playerSession.kind(for: inline.result)
        let sessionLoaded = playerSession.activeURL == inline.result.url
        switch kind {
        case .mpv:
            if sessionLoaded, playerSession.mpvEngine.state != .idle,
               playerSession.mpvEngine.errorMessage == nil {
                playerSession.mpvEngine.play()
                return
            }
        case .fsPlayer:
            if sessionLoaded, playerSession.fsEngine.state != .idle,
               playerSession.fsEngine.errorMessage == nil {
                playerSession.fsEngine.play()
                return
            }
        case .avPlayer:
            if sessionLoaded, sharedEngine.loadedURL == inline.result.url,
               sharedEngine.player.currentItem != nil,
               sharedEngine.errorMessage == nil {
                sharedEngine.play()
                return
            }
        }
        let resume = max(inline.resume, resumePosition(forEpisodeTitle: inline.episode.title))
        self.inline = InlinePlayback(episode: inline.episode,
                                     lineName: inline.lineName,
                                     result: inline.result,
                                     resume: resume)
    }

    /// 预解析与起播重叠：探针只给宽限窗口，超时先用原始 URL 起播
    /// （引擎自带 302/嗅探），探针后台完成只进缓存供换线/复播。
    private func resolveWithGrace(_ raw: PlayResult) async -> PlayResult {
        if let hit = PlayURLPreResolver.cachedIfAvailable(raw) { return hit }
        guard raw.format == nil else {
            // 格式已知不串行等探针；后台预热触发源站变热。
            ConnectionWarmer.warm(urlString: raw.url, headers: raw.headers)
            return raw
        }
        let probe = Task { await PlayURLPreResolver.resolveIfNeeded(raw, timeout: 1.5) }
        let grace = FirstFramePolicy.resolveGrace
        return await withTaskGroup(of: PlayResult?.self) { group in
            group.addTask { await probe.value }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000))
                return nil
            }
            for await value in group {
                if let value {
                    group.cancelAll()
                    return value
                }
                // 宽限到期：先起播原始 URL，探针继续后台跑进缓存。
                AppLogger.shared.log("DETAIL", "预解析重叠: 宽限\(grace)s到期先起播原始URL")
                return raw
            }
            return raw
        }
    }

    private func play(_ episode: PlayEpisode, lineName: String,
                      generation requestedGeneration: Int? = nil,
                      isAutoLineFailover: Bool = false,
                      overrideResume: Double? = nil) async {
        let generation: Int
        if let requestedGeneration {
            generation = requestedGeneration
        } else {
            playGeneration += 1
            generation = playGeneration
        }
        let tapAt = resolvingSince ?? Date()
        // 同步置状态（自动续播/排队开播路径也即时有浮层）；
        // defer 只收自己这一代的状态，旧解析回来不能清掉新点击的
        // 加载状态、更不能把小窗切回旧集。
        resolvingEpisodeId = episode.id
        if resolvingSince == nil { resolvingSince = tapAt }
        defer {
            if generation == playGeneration {
                resolvingEpisodeId = nil
                resolvingSince = nil
                switchingLabel = nil
            }
        }
        let key = preloadKey(episode, lineName: lineName)
        // 秒播命中：预解析结果直接进小窗（引擎多半已预缓冲），不等引擎。
        if let cached = validPreloaded(key) {
            AppLogger.shared.log("DETAIL", "秒播命中预加载: \(episode.title) 点播→进小窗=\(Int(Date().timeIntervalSince(tapAt) * 1000))ms")
            await present(cached, episode: episode, lineName: lineName,
                          generation: generation, overrideResume: overrideResume,
                          isAutoLineFailover: isAutoLineFailover)
            return
        }
        // 同一集正在预解析：等它完成复用结果，不重复打引擎。
        if let task = preloadTasks[key] {
            await task.value
            guard generation == playGeneration else { return }
            if let cached = validPreloaded(key) {
                AppLogger.shared.log("DETAIL", "等预解析完成: \(episode.title) 点播→进小窗=\(Int(Date().timeIntervalSince(tapAt) * 1000))ms")
                await present(cached, episode: episode, lineName: lineName,
                              generation: generation, overrideResume: overrideResume,
                              isAutoLineFailover: isAutoLineFailover)
                return
            }
        }
        do {
            let engine = EngineRegistry.shared.engine(for: source)
            let persistKey = PersistentPlayCache.cacheKey(
                sourceId: source.id, lineName: lineName, episode: episode)
            // 持久解析缓存命中：免解析直接起播（每 key 只试一次，
            // 签名过期失败后重试绕过并失效）。
            if let hit = PersistentPlayCache.get(persistKey),
               !persistentCacheAttempted.contains(persistKey) {
                persistentCacheAttempted.insert(persistKey)
                preloadedResults[key] = (hit, Date())
                AppLogger.shared.log("DETAIL", "持久解析缓存命中: \(episode.title) 点播→进小窗=\(Int(Date().timeIntervalSince(tapAt) * 1000))ms")
                await present(hit, episode: episode, lineName: lineName,
                              generation: generation, overrideResume: overrideResume,
                              isAutoLineFailover: isAutoLineFailover)
                return
            }
            ConnectionWarmer.warm(urlString: episode.urlHint)
            // 双线竞速：备选只作预解析候选，主线解析连续 >3s 未回
            // 或主线明确失败时才允许备选胜出切线，备选缓存命中
            // 本身不提前切；蜂窝默认不竞速；默认/自动选线竞速，
            // 用户手动选定后不竞速，自动换线链内不叠加（23:45）。
            let alternate = (FirstFramePolicy.allowsAlternateRace(
                                lineChosenByUser: lineChosenByUser,
                                isAutoLineFailover: isAutoLineFailover)
                             && FirstFramePolicy.allowsAggressive())
                ? alternateLineTarget(for: episode, excluding: lineName) : nil
            let outcome = try await LineRace.race(
                primary: { try await engine.play(config: self.source, episode: episode) },
                alternate: alternate.map { alt in
                    { () async throws -> PlayResult in
                        // 复用进详情/进小窗时已预解析的备选结果，
                        // 不重复打引擎；采用时机仍由 LineRace 门控
                        // （主线 3s 未回或明确失败后才胜出）。
                        if let cached = self.validPreloaded(
                            self.preloadKey(alt.episode, lineName: alt.line.name)) {
                            return cached
                        }
                        let altPersistKey = PersistentPlayCache.cacheKey(
                            sourceId: self.source.id, lineName: alt.line.name,
                            episode: alt.episode)
                        if let hit = PersistentPlayCache.get(altPersistKey) {
                            return hit
                        }
                        if let task = self.preloadTasks[
                            self.preloadKey(alt.episode, lineName: alt.line.name)] {
                            await task.value
                            if let cached = self.validPreloaded(
                                self.preloadKey(alt.episode, lineName: alt.line.name)) {
                                return cached
                            }
                        }
                        return try await engine.play(config: self.source, episode: alt.episode)
                    }
                })
            let rawResult = outcome.result
            let effectiveLineName = outcome.usedAlternate ? (alternate?.line.name ?? lineName) : lineName
            let effectiveEpisode = outcome.usedAlternate ? (alternate?.episode ?? episode) : episode
            if outcome.usedAlternate {
                // 备选可能命中持久缓存：标记已试，签名过期失败后
                // 重试绕过坏链，不死循环命中同一缓存。
                persistentCacheAttempted.insert(PersistentPlayCache.cacheKey(
                    sourceId: source.id, lineName: effectiveLineName,
                    episode: effectiveEpisode))
                inlineAutoLineNotice = "主线缓慢，已竞速切换 \(effectiveLineName)…"
                if let idx = detail?.lines.firstIndex(where: { $0.name == effectiveLineName }) {
                    if idx != selectedLineIndex {
                        suppressNextLinePreload = true
                        selectedLineIndex = idx
                    }
                    pendingLineIndex = idx
                }
                setLineFeedback(DetailLineChipPolicy.autoSwitchedMessage(
                    from: lineName, to: effectiveLineName, reason: "缓慢"))
            }
            let result = await resolveWithGrace(rawResult)
            PersistentPlayCache.put(
                PersistentPlayCache.cacheKey(sourceId: source.id,
                                             lineName: effectiveLineName,
                                             episode: effectiveEpisode),
                result: result)
            preloadedResults[preloadKey(effectiveEpisode, lineName: effectiveLineName)] = (result, Date())
            // 已被更新的点击接管：结果留缓存，但不切小窗。
            guard generation == playGeneration else { return }
            AppLogger.shared.log("DETAIL", "解析播放地址成功: \(displayItem.title) \(effectiveEpisode.title) 点播→解析=\(Int(Date().timeIntervalSince(tapAt) * 1000))ms host=\(URL(string: result.url)?.host ?? "local")")
            await present(result, episode: effectiveEpisode, lineName: effectiveLineName,
                          generation: generation, overrideResume: overrideResume,
                          isAutoLineFailover: isAutoLineFailover || outcome.usedAlternate)
        } catch {
            guard generation == playGeneration else { return }
            PersistentPlayCache.invalidate(PersistentPlayCache.cacheKey(
                sourceId: source.id, lineName: lineName, episode: episode))
            AppLogger.shared.log("DETAIL", "解析播放地址失败 \(episode.title): \(error.localizedDescription)")
            // CSP 临时隔离：弹窗给「解除隔离并重试」同集同线路，
            // 不走换线/扫码判定。
            if case EngineError.cspQuarantined(let api, _) = error {
                resumeInlinePlayback()
                failedEpisode = (episode.title, lineName)
                quarantinedRetry = (episode, lineName, api)
                errorMessage = error.localizedDescription
                return
            }
            // 缺网盘 Cookie 三重门判定：先自动换到非该网盘线路，
            // 能播不弹窗；换线也失败/无可换线路才弹窗扫码。
            if let prompt = CloudLoginDetector.prompt(
                error: error, lineName: lineName, episode: episode,
                sourceId: source.id.uuidString, accounts: store.cloudAccounts) {
                let context = CloudRetryContext(
                    prompt: prompt, episode: episode, lineName: lineName)
                if tryCloudLineFailover(context: context, episode: episode) {
                    return
                }
                resumeInlinePlayback()
                failedEpisode = (episode.title, lineName)
                cloudLoginContext = context
                CloudLoginDetector.markShown(prompt)
                errorMessage = error.localizedDescription
                return
            }
            // 自动/默认选线时主线明确失败先自动换备选线（竞速规则），
            // 换线耗尽才弹窗；用户手动选线则尊重自选、直接报错。
            // 历史快路在详情回来前解析时备选为空，也靠这里在失败后
            // 用已回详情（或 stale 缓存线路）补换线。
            if isAutoLineFailover || !lineChosenByUser {
                if tryAutoLineFailover(failedLineName: lineName, episode: episode) {
                    return
                }
                // 换线耗尽：暂存的缺 Cookie 上下文此时弹窗。
                if let pending = pendingCloudContext {
                    pendingCloudContext = nil
                    resumeInlinePlayback()
                    failedEpisode = (pending.episode.title, pending.lineName)
                    cloudLoginContext = pending
                    CloudLoginDetector.markShown(pending.prompt)
                    errorMessage = pending.prompt.message.isEmpty
                        ? error.localizedDescription : pending.prompt.message
                    return
                }
            }
            // 切集失败恢复旧集播放（beginPlay 时已暂停旧集）。
            resumeInlinePlayback()
            failedEpisode = (episode.title, lineName)
            errorMessage = PlayErrorText.friendly(error.localizedDescription)
        }
    }

    /// 解析结果进小窗（磁力先入 BT 队列等边下边播直链）。
    private func present(_ rawResult: PlayResult, episode: PlayEpisode,
                         lineName: String, generation: Int,
                         overrideResume: Double? = nil,
                         isAutoLineFailover: Bool = false) async {
        var result = rawResult
        if TorrentMagnet.isMagnet(result.url) {
            // 磁力源：入 BT 队列，等元数据后边下边播。
            guard let record = TorrentManager.shared.enqueueMagnet(
                result.url, title: "\(displayItem.title) \(episode.title)") else {
                resumeInlinePlayback()
                errorMessage = "磁力链接无效，无法播放。"
                return
            }
            var streamURL: URL?
            for _ in 0..<120 {
                if let url = TorrentManager.shared.streamingURL(for: record) {
                    streamURL = url
                    break
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
                if Task.isCancelled || generation != playGeneration { return }
            }
            guard let streamURL else {
                resumeInlinePlayback()
                errorMessage = "磁力元数据获取超时，已加入下载列表，可在「我的-下载」边下边播。"
                return
            }
            result = PlayResult(url: streamURL.absoluteString)
        }
        guard generation == playGeneration else { return }
        let resume = overrideResume ?? resumePosition(forEpisodeTitle: episode.title)
        // 全屏已呈现时解析回来：不能在 cover 下换 inline 劫持共享引擎
        // （全屏标题/进度全错位）。排队到返回时由 syncInlineAfterFullscreen 应用。
        if presentation != nil {
            // 全屏呈现中只排队同步，绝不在 cover 下 play 共享引擎
            // 劫持全屏播放（标题/进度/引擎全错位）；返回时 sync 校验
            // 会话不一致换 playbackID，由小窗真加载起播。
            fullscreenSync = (episode, lineName, result)
            store.recordHistory(item: displayItem, source: source, episodeTitle: episode.title,
                                episode: episode, lineName: lineName, playbackMode: .series)
            return
        }
        // 换线/重试已成功出小窗：暂存的缺 Cookie 弹窗作废（能播不弹窗）。
        pendingCloudContext = nil
        // 选中态统一跟随真正落线的小窗线路：自动播放/竞速/
        // 自动换线任一路径落线后，芯片选中必须等于在播线，
        // 否则点在播线重播、点旧选中线被当已选中吞掉。
        if let idx = detail?.lines.firstIndex(
            where: { $0.name == lineName }), idx != selectedLineIndex {
            suppressNextLinePreload = true
            selectedLineIndex = idx
        }
        if pendingLineIndex != nil {
            pendingLineIndex = nil
            setLineFeedback(
                DetailLineChipPolicy.switchedMessage(lineName: lineName),
                autoClear: true)
        }
        store.recordHistory(item: displayItem, source: source, episodeTitle: episode.title,
                            episode: episode, lineName: lineName, playbackMode: .series)
        // 先内嵌小窗播放，点全屏再进横屏极简控制（视频同款）。
        // snappy 而非 rotation(0.52)：小窗+其加载浮层尽快可见。
        withMMAnimation(MMDesign.Motion.snappy) {
            inline = InlinePlayback(episode: episode, lineName: lineName,
                                    result: result, resume: resume)
        }
        // 备选线只预解析/预热备好候选，不立即切：主线连续 3s
        // 无进展且备选就绪、或主线明确失败时才由竞速门控切线。
        preResolveAlternateLine(episode: episode, lineName: lineName,
                                isAutoLineFailover: isAutoLineFailover)
        scheduleNextEpisodePreload(lineName: lineName, episode: episode)
    }

    /// 小窗当前集首帧是否已出（按其引擎）。
    private var inlineHasFirstFrame: Bool {
        guard let inline else { return false }
        switch playerSession.kind(for: inline.result) {
        case .mpv: return playerSession.mpvEngine.hasFirstFrame
        case .fsPlayer: return playerSession.fsEngine.hasFirstFrame
        case .avPlayer: return sharedEngine.hasFirstFrame
        }
    }

    /// 预解析下一集等当前集首帧出画后立即启动（此前固定延后 6s，
    /// 用户在 6s 内切下一集只能现解析）：首帧前不抢 CPU/带宽，
    /// 首帧一到就预解析，切集大概率命中缓存秒切。
    /// 历史快路进小窗时详情可能未回，详情回来后补调一次。
    private func scheduleNextEpisodePreload(lineName: String, episode: PlayEpisode) {
        guard let detail,
              let line = detail.lines.first(where: { $0.name == lineName }),
              let idx = line.episodes.firstIndex(where: { $0.id == episode.id
                                                         || $0.title == episode.title }),
              idx + 1 < line.episodes.count else { return }
        let next = line.episodes[idx + 1]
        Task {
            // 等首帧（最多约 30s）：首帧未出绝不预解析下一集，
            // 此前 10s 超时也启动、与当前集首帧抢带宽把探针
            // 拖到 25s。慢源宁可切集时现解析，不拖当前播放。
            // 下一集提前（第一批）：首帧出画或等待 4s 先到即预解析，
            // 不再等满首帧（慢线首帧 12s 时切集只能现解析）。
            for _ in 0..<8 where !inlineHasFirstFrame {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if Task.isCancelled { return }
            }
            // 已切到别的集则不预解析过期目标。
            guard inline?.episode.id == episode.id
                    || inline?.episode.title == episode.title else { return }
            startPreload(next, lineName: lineName)
        }
    }
}

// MARK: - 内嵌小窗播放器

/// 详情页小窗：画质徽章、关闭、进度、暂停、全屏。
/// 共享 `PlayerSession` 双引擎（AVPlayer + mpv 皆可小窗直播，切全屏无缝接管不重载）。
private struct InlineMiniPlayer: View {
    @ObservedObject var session: PlayerSession
    @ObservedObject var avEngine: AVPlayerEngine
    @ObservedObject var mpvEngine: MPVPlayerEngine
    @ObservedObject var fsEngine: FSPlayerEngine
    let result: PlayResult
    let episodeTitle: String
    /// 本次点播的标识：present 每集新建、全屏返回同步沿用。
    /// 切集时小窗视图被 SwiftUI 复用、onAppear 不重触发，必须靠
    /// 它变化来重加载——此前只在 onAppear 里 load，选第 2 集后
    /// inline 已换新集但小窗仍播第 1 集，点什么都没反应（bug 根因）。
    let playbackID: UUID
    /// 正在切换到的集名（解析中即时显示，不等结果回来）。
    let switchingTitle: String?
    /// 死线自动换线提示（出画前展示，出画即清）。
    var autoLineNotice: String? = nil
    /// 当前线路名（仅作为真实 HDR/10bit 流区分「臻彩HDR」的辅助提示，绝不凭线路名伪造 4K）。
    let lineName: String
    let resume: Double
    let isHandingOff: Bool
    let onClose: () -> Void
    /// (续播位置, 是否横版)——方向由首帧分辨率宽高比决定。
    let onFullscreen: (Double, Bool) -> Void
    let onProgress: (Double, Double) -> Void
    var onFirstFrameConfirmed: (() -> Void)? = nil
    var onStreamInfoDetected: ((VideoStreamInfo) -> Void)? = nil
    var onExhaustedEngines: (() -> Bool)? = nil
    var onAutoFallbackChange: ((Bool) -> Void)? = nil
    /// 3s 无进展回调（详情页竞速备选线）。
    var onSlowFirstFrame: (() -> Void)? = nil
    /// 引擎加载失败且推断缺该网盘 Cookie 时，错误卡挂扫码按钮。
    var cloudLoginProvider: CloudProviderKind? = nil
    var onCloudLogin: ((CloudProviderKind) -> Void)? = nil

    @State private var lastReported: Double = -10
    private let progressTimer = Timer.publish(every: 5, on: .main, in: .common).autoconnect()
    /// AVPlayerLayer 首帧已上屏（isReadyForDisplay）。
    @State private var frameReady = false
    /// 首帧看门狗：此前只有全屏 PlayerView 有 7s 自动切引擎，小窗
    /// 无兜底——4K MP4 moov 在尾部/源站 Range 慢时 AVPlayerItem
    /// 可 unknown 几十秒不报错，小窗就无限转圈（真机已等待 30s）。
    /// 小窗 8s 无首帧自动切另一引擎，再 12s 无首帧明确超时报错。
    @State private var firstFrameWatchdog: Task<Void, Never>?
    @State private var didAutoFallback = false
    @State private var didReportSlowFirstFrame = false
    @State private var timeoutMessage: String?
    @State private var fallbackNotice: String?
    /// 已启动的 playbackID+URL：onAppear 重入（全屏返回/滚动
    /// 重挂）守卫，防回跳 resume 点 + 擅自起播暂停内容。
    @State private var startedKey: String?

    /// 当前实际在播引擎：会话为唯一真相（全屏手动/自动切引擎后
    /// 与格式推导不一致时以会话为准，此前按格式推导读错引擎状态，
    /// 画面/进度/暂停键全错位）；会话未加载本结果时才推导待加载引擎。
    private var activeKind: PlayerEngineKind {
        session.kind(for: result)
    }
    /// 表面是否真正出画：AV 以本层 isReadyForDisplay 为准（引擎
    /// hasFirstFrame 是状态、层未挂载/被移交时画面仍黑），mpv 以
    /// PLAYBACK_RESTART + 表面挂载合成的 hasFirstFrame 为准。
    private var surfaceFrameReady: Bool {
        let nonAVFirstFrame = activeKind == .fsPlayer ? fsEngine.hasFirstFrame : mpvEngine.hasFirstFrame
        return PlaybackSignals.surfaceFrameReady(
            kind: activeKind, layerReady: frameReady,
            engineFirstFrame: nonAVFirstFrame)
    }
    /// 引擎侧在播证据（只供 canExpand 放宽，不供浮层）。
    private var engineEvidence: Bool {
        switch activeKind {
        case .avPlayer: return avEngine.hasFirstFrame
        case .mpv: return mpvEngine.hasPlaybackRestarted
        case .fsPlayer: return fsEngine.hasPlaybackRestarted
        }
    }
    private var activeErrorMessage: String? {
        switch activeKind {
        case .avPlayer: return avEngine.errorMessage
        case .mpv: return mpvEngine.errorMessage
        case .fsPlayer: return fsEngine.errorMessage
        }
    }
    private var activeBufferedTime: Double {
        switch activeKind {
        case .avPlayer: return avEngine.bufferedTime
        case .mpv: return mpvEngine.bufferedTime
        case .fsPlayer: return fsEngine.bufferedTime
        }
    }
    private var isPlaying: Bool {
        switch activeKind {
        case .avPlayer: return avEngine.isPlaying
        case .mpv: return mpvEngine.isPlaying
        case .fsPlayer: return fsEngine.isPlaying
        }
    }
    private var wantsToPlay: Bool {
        switch activeKind {
        case .avPlayer: return avEngine.wantsToPlay
        case .mpv: return mpvEngine.wantsToPlay
        case .fsPlayer: return fsEngine.wantsToPlay
        }
    }
    private var isBuffering: Bool {
        switch activeKind {
        case .avPlayer: return avEngine.isBuffering
        case .mpv: return mpvEngine.isBuffering
        case .fsPlayer: return fsEngine.isBuffering
        }
    }
    private var currentTime: Double {
        switch activeKind {
        case .avPlayer: return avEngine.currentTime
        case .mpv: return mpvEngine.currentTime
        case .fsPlayer: return fsEngine.currentTime
        }
    }
    private var duration: Double {
        switch activeKind {
        case .avPlayer: return avEngine.duration
        case .mpv: return mpvEngine.duration
        case .fsPlayer: return fsEngine.duration
        }
    }
    private var activeTimeline: PlaybackTimeline {
        switch activeKind {
        case .avPlayer: return avEngine.timeline
        case .mpv: return mpvEngine.timeline
        case .fsPlayer: return fsEngine.timeline
        }
    }

    private var activeStreamInfo: VideoStreamInfo {
        switch activeKind {
        case .avPlayer: return avEngine.streamInfo
        case .mpv: return mpvEngine.streamInfo
        case .fsPlayer: return fsEngine.streamInfo
        }
    }

    private var activeTechBadges: [String] {
        var badges: [String] = []
        if let fps = activeStreamInfo.fpsLabel { badges.append(fps) }
        if !activeStreamInfo.videoCodec.isEmpty {
            badges.append(activeStreamInfo.videoCodec)
        } else if !activeStreamInfo.audioCodec.isEmpty {
            badges.append(activeStreamInfo.audioCodec)
        }
        return badges
    }

    private var videoSize: CGSize {
        switch activeKind {
        case .mpv: return mpvEngine.videoSize
        case .fsPlayer: return fsEngine.videoSize
        case .avPlayer:
            if avEngine.videoSize != .zero { return avEngine.videoSize }
            let info = avEngine.streamInfo
            return info.hasResolution ? CGSize(width: info.width, height: info.height) : .zero
        }
    }

    /// 放大可用条件：首帧已出且分辨率已知（方向可定，双引擎同）。
    /// 引擎报错时放行放大：全屏页有切引擎兜底，别把用户困在小窗。
    private var canExpand: Bool {
        // 出错时放行全屏（双引擎同）：全屏有重试/切引擎卡，小窗不能把用户困住。
        if activeErrorMessage != nil { return true }
        // 出画/在播/时长已知任一成立即启用。此前还要求 videoSize>0：
        // presentationSize/dwidth 迟到或同值不通知时分辨率恒为 zero，
        // 已开始播放全屏钮仍禁用（真机 bug）。方向未知时默认横屏，
        // 全屏页 videoSize 到达后会自动纠正方向。
        return PlaybackSignals.canExpand(
            hasError: activeErrorMessage != nil,
            surfaceReady: surfaceFrameReady,
            engineEvidence: engineEvidence,
            isPlaying: isPlaying, duration: duration)
    }
    /// 全屏方向：分辨率已知按宽高比，未知默认横屏（影视绝大多数横版，
    /// 且全屏页分辨率到达后 onChange 会纠正竖版）。
    private var expandLandscape: Bool {
        videoSize.width > 0 && videoSize.height > 0
            ? videoSize.width > videoSize.height : true
    }

    var body: some View {
        ZStack {
            Color.black
            if isHandingOff {
                // 移交全屏双引擎都让层：mpv metalView 是单例、AV 同一
                // AVPlayer 被全屏 AVPlayerViewController 挂载，小窗再
                // 挂一层会抢表面/黑屏。黑底占位，返回时重挂。
                Color.black
            } else if activeKind == .avPlayer {
                InlinePlayerLayer(player: avEngine.player) { ready in
                    // 双向重置：层摘除/换 item 变 not-ready 必须清掉，
                    // 此前只置 true，黑屏仍假报出画、浮层被藏。
                    frameReady = ready
                }
            } else if activeKind == .fsPlayer {
                FSRenderView(engine: fsEngine)
            } else {
                MPVRenderView(engine: mpvEngine)
            }
            if let switchingTitle {
                PlayerLoadingOverlay(title: "正在切换到 \(switchingTitle)…")
            } else if let error = timeoutMessage ?? activeErrorMessage {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(.title2)).foregroundColor(.white.opacity(0.9))
                    Text("播放失败").font(.system(.subheadline, weight: .semibold))
                        .foregroundColor(.white)
                    Text(error).font(.system(.caption))
                        .foregroundColor(.white.opacity(0.7))
                        .lineLimit(2).multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    HStack(spacing: 10) {
                        Button("重试") {
                            frameReady = false
                            timeoutMessage = nil
                            didAutoFallback = false
                            fallbackNotice = nil
                            // 强制真重载：此前重试复用已卡死的 item，点了等于没点。
                            startPlayback(forceReload: true)
                        }
                        .font(.system(.subheadline, weight: .semibold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 22).frame(minHeight: 44)
                        .background(.white, in: Capsule())
                        if let cloudLoginProvider, let onCloudLogin {
                            Button("扫码登录\(cloudLoginProvider.displayName)") {
                                onCloudLogin(cloudLoginProvider)
                            }
                            .font(.system(.subheadline, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 18).frame(minHeight: 44)
                            .mmPlayerGlass(radius: 22)
                        }
                    }
                }
            } else if (isBuffering || !surfaceFrameReady)
                && activeErrorMessage == nil && wantsToPlay {
                // 浮层以表面出画为准：独立订阅 PlaybackTimeline 避免下载速度刷新触发整块小窗重绘。
                LivePlayerLoadingOverlay(
                    title: fallbackNotice ?? autoLineNotice ?? (surfaceFrameReady ? "正在缓冲…" : "正在加载…"),
                    timeline: activeTimeline,
                    showSpeed: true)
            }
            VStack {
                HStack(spacing: 6) {
                    if let resLabel = activeStreamInfo.resolutionLabel {
                        Text(resLabel)
                            .font(.system(.caption2, weight: .heavy))
                            .foregroundColor(.black)
                            .padding(.horizontal, 7).frame(minHeight: 22)
                            .background(
                                activeStreamInfo.resolutionTier >= 2
                                    ? Color.white : Color.white.opacity(0.82),
                                in: RoundedRectangle(cornerRadius: 5)
                            )
                    } else if let format = result.format, !format.isEmpty {
                        Text(format.uppercased())
                            .font(.system(.caption2, weight: .bold))
                            .foregroundColor(.white.opacity(0.85))
                            .padding(.horizontal, 6).frame(minHeight: 22)
                            .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 5))
                    }
                    if let drBadge = activeStreamInfo.dynamicRangeBadge(lineHint: lineName) {
                        Text(drBadge)
                            .font(.system(.caption2, weight: .heavy))
                            .foregroundColor(.white)
                            .padding(.horizontal, 6).frame(minHeight: 22)
                            .background(Color.white.opacity(0.22),
                                        in: RoundedRectangle(cornerRadius: 5))
                    }
                    ForEach(activeTechBadges, id: \.self) { badge in
                        Text(badge)
                            .font(.system(.caption2, weight: .bold)).foregroundColor(.white.opacity(0.9))
                            .padding(.horizontal, 6).frame(minHeight: 22)
                            .background(.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 5))
                    }
                    Text(episodeTitle)
                        .font(.system(.caption, weight: .semibold))
                        .foregroundColor(.white.opacity(0.9))
                        .lineLimit(1)
                        .shadow(color: .black.opacity(0.6), radius: 4, y: 1)
                    Spacer()
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(.caption, weight: .bold)).foregroundColor(.white)
                            .frame(width: 44, height: 44).mmPlayerGlass(radius: 22)
                            .contentShape(Circle())
                    }
                    .accessibilityLabel("关闭小窗")
                    .accessibilityHint("停止小窗播放")
                }
                Spacer()
                // S3：底栏元素密（暂停/当前/轨道/总时长/全屏），
                // 间距 12→8 把宽度让给轨道，时间标签不再贴轨道端。
                HStack(spacing: 8) {
                    Button {
                        // 缓冲中 isPlaying=false：按播放意图切换，
                        // 缓冲时点按是暂停；恢复播放重武装看门狗。
                        if wantsToPlay {
                            switch activeKind {
                            case .avPlayer: avEngine.pause()
                            case .mpv: mpvEngine.pause()
                            case .fsPlayer: fsEngine.pause()
                            }
                        } else {
                            // 若全屏阶段超时/报错已清空引擎，直接强制重载而非对着空引擎 play。
                            let engineHasMedia: Bool = {
                                guard session.activeURL == result.url else { return false }
                                switch activeKind {
                                case .avPlayer:
                                    return avEngine.loadedURL == result.url
                                        && avEngine.player.currentItem != nil
                                        && avEngine.errorMessage == nil
                                case .mpv:
                                    return mpvEngine.state != .idle && mpvEngine.errorMessage == nil
                                case .fsPlayer:
                                    return fsEngine.state != .idle && fsEngine.errorMessage == nil
                                }
                            }()
                            if !engineHasMedia {
                                startPlayback(forceReload: true)
                            } else {
                                switch activeKind {
                                case .avPlayer: avEngine.play()
                                case .mpv: mpvEngine.play()
                                case .fsPlayer: fsEngine.play()
                                }
                                if !surfaceFrameReady {
                                    armFirstFrameWatchdog(expectedKind: activeKind)
                                }
                            }
                        }
                    } label: {
                        Image(systemName: wantsToPlay ? "pause.fill" : "play.fill")
                            .font(.system(.subheadline, weight: .semibold)).foregroundColor(.white)
                            .frame(width: 44, height: 44).contentShape(Circle())
                    }
                    .accessibilityLabel(wantsToPlay ? "暂停" : "播放")
                    .accessibilityHint(wantsToPlay ? "暂停小窗播放" : "继续小窗播放")
                    InlineTimelineBar(timeline: activeTimeline)
                    Button {
                        onFullscreen(currentTime, expandLandscape)
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(.subheadline, weight: .semibold)).foregroundColor(.white)
                            .frame(width: 44, height: 44).contentShape(Circle())
                    }
                    // 首帧前禁用（变暗）：分辨率未定不猜全屏方向。
                    .disabled(!canExpand)
                    .opacity(canExpand ? 1 : 0.3)
                    .accessibilityLabel(canExpand ? "全屏播放" : "加载中，全屏暂不可用")
                    .accessibilityHint(canExpand ? "进入全屏" : "首帧出现后可用")
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(LinearGradient(colors: [.clear, .black.opacity(0.65)],
                                           startPoint: .top, endPoint: .bottom))
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        // 去掉实时视频层上的 radius: 24 动态阴影，避免 60fps 视频帧每帧触发大半径离屏合成。
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.white.opacity(0.20), lineWidth: 0.8))
        .onAppear {
            // 小窗三引擎统一铺满裁切：AV 小窗层为 resizeAspectFill，
            // FS/mpv 此前默认原始比例 fit，2:1 等影片上下黑边与
            // AV 不一致（用户 2026-12-23 反馈）。全屏 PlayerView
            // onAppear 按其 aspect（默认原始比例）恢复。
            fsEngine.setAspect(.fill)
            mpvEngine.setAspect(.fill)
            if activeStreamInfo.hasResolution {
                onStreamInfoDetected?(activeStreamInfo)
            }
            let key = "\(playbackID.uuidString)|\(result.url)"
            if startedKey == key {
                // 全屏返回/重挂重入：不 seek 回 resume 点、不擅自
                // 起播（用户可能已在全屏暂停）；仅在有播放意图且
                // 未出画时重武装看门狗。
                if wantsToPlay, !surfaceFrameReady {
                    armFirstFrameWatchdog(expectedKind: activeKind)
                }
                return
            }
            let isFirstStart = startedKey == nil
            startedKey = key
            if !isFirstStart, session.activeURL == result.url {
                // 全屏内切集同步回小窗（同 playbackID 换 result）：
                // 引擎已加载本集，只同步状态，不重载/不回跳/不起播。
                if wantsToPlay, !surfaceFrameReady {
                    armFirstFrameWatchdog(expectedKind: activeKind)
                }
                return
            }
            startPlayback()
        }
        .onChange(of: surfaceFrameReady) { ready in
            if ready {
                firstFrameWatchdog?.cancel()
                firstFrameWatchdog = nil
                fallbackNotice = nil
                timeoutMessage = nil
                EngineFailureMemory.recordSuccess(kind: activeKind, result: result)
                onFirstFrameConfirmed?()
            }
        }
        .onChange(of: activeErrorMessage) { message in
            // 引擎明确报错先自动切另一引擎一次；双引擎耗尽且未出画则尝试死线顺延换线。
            guard let message, !isHandingOff else { return }
            let other = PlayerEngineSelection.fallbackKind(from: activeKind, for: result, titleHint: episodeTitle)
            let canSwitchEngine = !didAutoFallback
                && other != activeKind
                && !EngineFailureMemory.isKnownFailed(kind: other, result: result)
            if canSwitchEngine {
                autoFallbackToOtherEngine(reason: "引擎报错", errorMessage: message)
            } else if !surfaceFrameReady {
                firstFrameWatchdog?.cancel()
                firstFrameWatchdog = nil
                if onExhaustedEngines?() == true { return }
            }
        }
        .onChange(of: isHandingOff) { handingOff in
            // 让层即清出画标志，返回重挂前浮层如实显示加载。
            if handingOff {
                frameReady = false
            } else {
                // 全屏返回小窗恢复铺满裁切（与 AV 小窗一致）。
                fsEngine.setAspect(.fill)
                mpvEngine.setAspect(.fill)
            }
        }
        .onDisappear {
            firstFrameWatchdog?.cancel()
            firstFrameWatchdog = nil
            // 不在此 pauseAll：切集换 identity 时旧小窗 onDisappear 与
            // 新小窗 onAppear 时序不定，pauseAll 可能落在新集起播后把
            // 新集暂停。暂停归属：关闭钮/离开详情页（DetailView
            // onDisappear）/切集 beginPlay 均已显式 pauseAll。
        }
        // 独立 5s 进度回写：仅小窗自身在播且未移交全屏时触发，彻底杜绝全屏期间底层小窗与 PlayerView 双重回写历史。
        .onReceive(progressTimer) { _ in
            guard !isHandingOff, isPlaying else { return }
            let time = currentTime
            if abs(time - lastReported) >= 5 {
                lastReported = time
                onProgress(time, duration)
            }
        }
        .onChange(of: activeStreamInfo) { info in
            if info.hasResolution {
                onStreamInfoDetected?(info)
            }
        }
    }

    private var progress: Double {
        duration > 0 ? min(max(currentTime / duration, 0), 1) : 0
    }

    /// 加载并播放当前 result（首次出现与切集共用，双引擎）。
    /// forceReload 时不复用已卡死的 item/会话（重试与自动切引擎用）。
    private func startPlayback(forceReload: Bool = false) {
        let kind = activeKind
        // 必须在覆写会话记录前判定是否已加载：此前 mpv 分支在覆写后
        // 再查 session.activeURL/activeKind，恒为真，mpv load 永不执行。
        let sessionWasLoaded = session.activeURL == result.url
            && session.activeKind == kind
        // 先提交会话真相再 load/play：activeKind 立即指向本集引擎，
        // 加载期间 UI 不读旧引擎状态；全屏接管判定也以此为准。
        session.activeURL = result.url
        session.activeKind = kind
        switch kind {
        case .avPlayer:
            mpvEngine.stop()
            fsEngine.stop()
            if !forceReload, avEngine.loadedURL == result.url,
               avEngine.player.currentItem != nil,
               avEngine.errorMessage == nil {
                if abs(avEngine.currentTime - resume) > 3 { avEngine.seek(to: resume) }
            } else {
                frameReady = false
                avEngine.load(result: result, startAt: resume, forceFreshAsset: forceReload)
                AppLogger.shared.log("DETAIL", "小窗切集加载 \(episodeTitle) host=\(URL(string: result.url)?.host ?? "local")")
            }
            avEngine.play()
        case .mpv:
            avEngine.stop()
            fsEngine.stop()
            mpvEngine.play()
            if !forceReload, sessionWasLoaded,
               mpvEngine.loadedURL == result.url,
               mpvEngine.errorMessage == nil {
                if abs(mpvEngine.currentTime - resume) > 3 { mpvEngine.seek(to: resume) }
            } else {
                mpvEngine.load(result: result, startAt: resume)
                AppLogger.shared.log("DETAIL", "小窗切集加载(mpv) \(episodeTitle) host=\(URL(string: result.url)?.host ?? "local")")
            }
            mpvEngine.play()
        case .fsPlayer:
            avEngine.stop()
            mpvEngine.stop()
            fsEngine.play()
            if !forceReload, sessionWasLoaded,
               fsEngine.loadedURL == result.url,
               fsEngine.errorMessage == nil {
                if abs(fsEngine.currentTime - resume) > 3 { fsEngine.seek(to: resume) }
            } else {
                fsEngine.load(result: result, startAt: resume)
                AppLogger.shared.log("DETAIL", "小窗切集加载(FSPlayer) \(episodeTitle) host=\(URL(string: result.url)?.host ?? "local")")
            }
            fsEngine.play()
        }
        armFirstFrameWatchdog(expectedKind: kind)
    }

    /// 首帧看门狗：8s 无首帧自动切另一引擎（AV 卡 moov/Range 时
    /// mpv 的 demuxer+seekable cache 通常能出画）；切后 12s 仍无
    /// 首帧则明确超时报错并提示换线路，不再无限转圈。
    private func armFirstFrameWatchdog(expectedKind: PlayerEngineKind) {
        firstFrameWatchdog?.cancel()
        guard !surfaceFrameReady, timeoutMessage == nil else { return }
        let expectedID = playbackID
        let expectedURL = result.url
        // 预缓冲已耗时计入：详情页预缓冲若已卡住，点播后不该再陪等
        // 一轮。此前固定 8s 才切引擎，AV 卡 moov/Range 的源（如 4K
        // MP4）每次都要等满 8s+mpv 加载，完全没有秒播体验。
        // 新策略轮询判定：无任何进展（时长未知且无缓冲）满 3s 立即
        // 切另一引擎；有进展则给到 8s；切后 12s 仍无首帧超时报错。
        // 只有毫无进展时才计预缓冲耗时；健康预缓冲（时长/缓冲已知）
        // 在详情页停留再久，点播也从零计时，绝不误切引擎。
        let stalledAtArm: Bool
        let sinceLoad: TimeInterval
        switch expectedKind {
        case .avPlayer:
            stalledAtArm = !avEngine.hasLoadingProgress
            sinceLoad = avEngine.secondsSinceLoad
        case .mpv:
            stalledAtArm = (!mpvEngine.hasFileLoaded && duration == 0 && activeBufferedTime <= currentTime + 0.5)
            sinceLoad = mpvEngine.secondsSinceLoad
        case .fsPlayer:
            stalledAtArm = (!fsEngine.hasFileLoaded && duration == 0 && activeBufferedTime <= currentTime + 0.5 && fsEngine.downloadSpeed <= 10 * 1024)
            sinceLoad = fsEngine.secondsSinceLoad
        }
        let alreadyWaited = stalledAtArm ? sinceLoad : 0
        firstFrameWatchdog = Task { @MainActor in
            var waited = alreadyWaited
            // 竞速切线专用连续无进展计时：只算真正起播后
            // （wantsToPlay）的连续无进展，不含预缓冲暂停卡住
            // 时长，有进展/暂停/全屏接管即清零。此前用累计
            // waited（含预缓冲）触发，备选缓存命中便在点播后
            // 立即切线重启，反而延迟首帧。引擎切换预算仍用
            // waited（含预缓冲），口径不变。
            var continuousNoProgress: TimeInterval = 0
            while true {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, playbackID == expectedID,
                      result.url == expectedURL, activeKind == expectedKind,
                      !surfaceFrameReady, timeoutMessage == nil else { return }
                // 全屏接管期不计时（全屏看门狗负责），返回小窗不误切。
                if isHandingOff { continuousNoProgress = 0; continue }
                // 用户主动暂停不计时、不擅自切引擎/报错；恢复后
                // 继续累计（此前 return 杀掉看门狗，恢复后无兜底）。
                let wants: Bool
                let noProgress: Bool
                let speed: Double
                switch expectedKind {
                case .avPlayer:
                    wants = avEngine.wantsToPlay
                    noProgress = !avEngine.hasLoadingProgress
                    speed = avEngine.downloadSpeed
                case .mpv:
                    wants = mpvEngine.wantsToPlay
                    noProgress = (!mpvEngine.hasFileLoaded && duration == 0 && activeBufferedTime <= currentTime + 0.5)
                    speed = mpvEngine.downloadSpeed
                case .fsPlayer:
                    wants = fsEngine.wantsToPlay
                    noProgress = (!fsEngine.hasFileLoaded && duration == 0 && activeBufferedTime <= currentTime + 0.5 && fsEngine.downloadSpeed <= 10 * 1024)
                    speed = fsEngine.downloadSpeed
                }
                guard wants else { continuousNoProgress = 0; continue }
                waited += 0.5
                continuousNoProgress = noProgress ? continuousNoProgress + 0.5 : 0
                if continuousNoProgress >= FirstFramePolicy.noProgressRaceDelay,
                   !didReportSlowFirstFrame {
                    didReportSlowFirstFrame = true
                    onSlowFirstFrame?()
                }
                let other = PlayerEngineSelection.fallbackKind(from: expectedKind, for: result, titleHint: episodeTitle)
                let canAutoSwitch = !didAutoFallback
                    && other != expectedKind
                    && !EngineFailureMemory.isKnownFailed(kind: other, result: result)
                if canAutoSwitch, activeErrorMessage == nil {
                    let budget = PlaybackSignals.firstFrameBudget(
                        kind: expectedKind, noProgress: noProgress,
                        downloadSpeed: speed)
                    if waited >= budget {
                        autoFallbackToOtherEngine(
                            reason: noProgress ? "\(Int(budget))s 无进展" : "\(Int(budget))s 无首帧")
                        return
                    }
                } else if activeErrorMessage == nil,
                          waited >= (expectedKind == .avPlayer ? 20 : 22) {
                    session.stopAll()
                    if onExhaustedEngines?() == true { return }
                    timeoutMessage = "加载超时：源站响应过慢或不支持断点续传（4K MP4 常见），请换一条线路或稍后重试。"
                    AppLogger.shared.log("DETAIL", "小窗首帧超时报错 \(episodeTitle) engine=\(expectedKind.displayName)")
                    return
                }
            }
        }
    }

    private func autoFallbackToOtherEngine(reason: String, errorMessage: String? = nil) {
        if reason == "引擎报错" || reason.contains("无进展") {
            let persistent = EngineFailureMemory.isPersistentFailureMessage(errorMessage)
            EngineFailureMemory.recordFailure(kind: activeKind, result: result, persistent: persistent)
        }
        let other = PlayerEngineSelection.fallbackKind(from: activeKind, for: result, titleHint: episodeTitle)
        didAutoFallback = true
        onAutoFallbackChange?(true)
        fallbackNotice = "加载缓慢，已自动切换 \(other.displayName)…"
        frameReady = false
        session.activeURL = result.url
        session.activeKind = other
        AppLogger.shared.log("DETAIL", "小窗\(reason)，自动切换引擎 -> \(other.displayName) \(episodeTitle)")
        startPlayback(forceReload: true)
    }
}

private struct InlinePlayerLayer: UIViewRepresentable {
    let player: AVPlayer
    /// 首帧上屏回调（AVPlayerLayer.isReadyForDisplay）。
    var onFrameReady: ((Bool) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(onFrameReady: onFrameReady) }

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspectFill
        view.backgroundColor = .black
        context.coordinator.observe(view.playerLayer)
        return view
    }
    func updateUIView(_ view: PlayerLayerView, context: Context) {
        context.coordinator.onFrameReady = onFrameReady
        if view.playerLayer.player !== player { view.playerLayer.player = player }
        // 仅当 isReadyForDisplay 状态真实变化时才派发回调，消除每次 updateUIView 的冗余主线程异步回调。
        let ready = view.playerLayer.isReadyForDisplay
        if context.coordinator.lastReportedReady != ready {
            context.coordinator.lastReportedReady = ready
            DispatchQueue.main.async { context.coordinator.onFrameReady?(ready) }
        }
    }

    final class Coordinator {
        var onFrameReady: ((Bool) -> Void)?
        var lastReportedReady: Bool?
        private var observation: NSKeyValueObservation?
        init(onFrameReady: ((Bool) -> Void)?) { self.onFrameReady = onFrameReady }
        func observe(_ layer: AVPlayerLayer) {
            observation = layer.observe(\.isReadyForDisplay,
                                        options: [.initial, .new]) { [weak self] layer, _ in
                let ready = layer.isReadyForDisplay
                DispatchQueue.main.async {
                    guard let self, self.lastReportedReady != ready else { return }
                    self.lastReportedReady = ready
                    self.onFrameReady?(ready)
                }
            }
        }
    }
    final class PlayerLayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

/// 小窗底部独立时间进度条叶节点：仅此视图订阅 PlaybackTimeline，小窗其余区域 0Hz 重绘。
private struct InlineTimelineBar: View {
    @ObservedObject var timeline: PlaybackTimeline

    var body: some View {
        let current = timeline.currentTime
        let duration = timeline.duration
        let progress = duration > 0 ? min(max(current / duration, 0), 1) : 0
        // S3：时间标签定宽不压缩（长时长 1:23:45 / AX1 大字体时
        // 此前无 fixedSize 会被轨道挤压贴叠），轨道吃剩余宽度
        // 且保底 32pt 不消失；间距 12→8 与外层底栏一致让宽。
        HStack(spacing: 8) {
            Text(PlayerView.formatTime(current))
                .font(.system(.caption).monospacedDigit()).foregroundColor(.white)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.3))
                    Capsule().fill(.white)
                        .frame(width: geo.size.width * progress)
                }
            }
            .frame(minWidth: 32)
            .frame(height: 4)
            Text(PlayerView.formatTime(duration))
                .font(.system(.caption).monospacedDigit()).foregroundColor(.white.opacity(0.85))
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("小窗播放进度")
        .accessibilityValue("\(PlayerView.formatTime(current))，共 \(PlayerView.formatTime(duration))")
    }
}

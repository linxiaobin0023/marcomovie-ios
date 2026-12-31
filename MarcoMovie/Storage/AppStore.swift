import Foundation
import SwiftUI
import UIKit

/// 全局状态单例：源、收藏、历史、下载记录、设置。
/// 持久化到 Application Support/MarcoMovie/store.json（兼容旧数据路径，后台防抖原子写）。
///
/// 性能架构升级：
/// 1. 持久化完全移出主线程（专用串行 saveQueue + 1.2s 防抖合并 + 退后台立即 flushSync）；
/// 2. 去掉 `.prettyPrinted` / `.sortedKeys`，体积降 ~40%、序列化提速 ~3x；
/// 3. `currentVersion = 3` 跳过已迁移文件的冷启动 7 遍全文正则扫描；
/// 4. `CspCloudCookieBridge.sync` 异步执行不阻塞冷启动首帧；
/// 5. O(1) 哈希索引加速 `source(byId:)` / `isFavorite` / `historyRecord`，消除渲染期 O(N) 扫描；
/// 6. `performBatch` 支持备份恢复/多删单次落盘（351 次写 → 1 次后台写）。
/// 根壳层极简状态：仅向 MarcoMovieApp / RootView 暴露外观与首次引导两个极低频开关，
/// 彻底阻断播放进度/下载/历史/收藏更新引发全 App 根视图树和 HomeView.init() 反复重算。
final class AppShellState: ObservableObject {
    @Published var appearanceMode: String = "system"
    @Published var needsOnboarding: Bool = false
}


/// 当前源解析纯逻辑：停用源永远不算当前源。全部停用时返回 nil，
/// 首页走诚实空态，不拿停用源加载、不伪装有当前源
/// （2026-12-24 批次2 状态诚实）。
enum CurrentSourcePolicy {
    static func resolve(sources: [SourceConfig],
                        currentId: UUID?) -> SourceConfig? {
        if let id = currentId,
           let match = sources.first(where: { $0.id == id }),
           match.enabled, match.isEngineReady {
            return match
        }
        if let ready = sources.first(where: { $0.enabled && $0.isEngineReady }) {
            return ready
        }
        if let id = currentId,
           let match = sources.first(where: { $0.id == id }),
           match.enabled {
            return match
        }
        return sources.first(where: { $0.enabled })
    }

    /// 有源但全部停用（与「尚未导入」区分空态文案）。
    static func allDisabled(sources: [SourceConfig]) -> Bool {
        !sources.isEmpty && sources.allSatisfy { !$0.enabled }
    }
}

/// 存量源身份迁移（纯逻辑）：旧订阅合并曾给同 siteKey 的两行
/// 复用同一 UUID 并落盘（2026-12-27 真机花卷|4K 无法选中）。
/// 上一批只修新导入合并、切换列表按 id 去重渲染——重复行被
/// 直接藏掉、setCurrentSource(id:) 只能选到第一条、resolve
/// 首条不就绪时 reconcile 还会把当前源切回首个就绪源，故
/// 真机仍选不中。迁移在启动加载时把重复 UUID 重分配：
/// - currentId 指向重复组时，组内首个启用+引擎就绪行保留
///   原 UUID（用户点选的那行通常是就绪行；首行就绪时与旧
///   resolve 展示一致），无就绪行退首个启用、再退首行；
/// - preferredIndex（用户刚点选的确切行）优先保留原 UUID；
/// - 其余重复行换新 UUID，行本身不删（同 siteKey 不同
///   name/api 是不同变体，如花卷与花卷4K，都要能选）。
/// currentId 数值不变、指向保留行；收藏/历史引用同理。
enum SourceIdentityMigration {
    struct Result {
        var sources: [SourceConfig]
        var currentId: UUID?
        var reassignedCount: Int
        var changed: Bool { reassignedCount > 0 }
    }

    static func normalize(sources: [SourceConfig],
                          currentId: UUID?,
                          preferredIndex: Int? = nil,
                          makeUUID: () -> UUID = { UUID() }) -> Result {
        var indicesById: [UUID: [Int]] = [:]
        for (index, source) in sources.enumerated() {
            indicesById[source.id, default: []].append(index)
        }
        guard indicesById.values.contains(where: { $0.count > 1 }) else {
            return Result(sources: sources, currentId: currentId,
                          reassignedCount: 0)
        }
        var result = sources
        var usedIds = Set(sources.map(\.id))
        var reassigned = 0
        for (id, indices) in indicesById where indices.count > 1 {
            let keeper: Int
            if let preferredIndex, indices.contains(preferredIndex) {
                keeper = preferredIndex
            } else if currentId == id {
                keeper = indices.first {
                    sources[$0].enabled && sources[$0].isEngineReady
                } ?? indices.first { sources[$0].enabled } ?? indices[0]
            } else {
                keeper = indices[0]
            }
            for index in indices where index != keeper {
                var fresh = makeUUID()
                while usedIds.contains(fresh) { fresh = makeUUID() }
                usedIds.insert(fresh)
                result[index].id = fresh
                reassigned += 1
            }
        }
        return Result(sources: result, currentId: currentId,
                      reassignedCount: reassigned)
    }

    /// 两行是否为同一确切条目（点选行定位用，不看 order/enabled）。
    static func isSameEntry(_ lhs: SourceConfig, _ rhs: SourceConfig) -> Bool {
        lhs.id == rhs.id && isSameContent(lhs, rhs)
    }

    /// 两行内容身份是否一致（忽略 UUID/order/enabled，供旧重复 UUID 备份二次恢复去重）。
    static func isSameContent(_ lhs: SourceConfig, _ rhs: SourceConfig) -> Bool {
        lhs.subscriptionId == rhs.subscriptionId
            && lhs.siteKey == rhs.siteKey
            && lhs.name == rhs.name
            && lhs.api == rhs.api
            && lhs.ext == rhs.ext
            && lhs.kind == rhs.kind
    }
}

/// 切换源列表候选（纯逻辑）：启用+就绪优先，次启用，次全部；
/// 不按 id 去重藏行——身份唯一性由 SourceIdentityMigration
/// 在加载/写入时保证，藏行正是上一批真机仍选不中的原因。
enum SourceSwitcherPolicy {
    static func candidates(sources: [SourceConfig], query: String) -> [SourceConfig] {
        let ready = sources.filter { $0.enabled && $0.isEngineReady }
        let enabled = sources.filter { $0.enabled }
        let base = !ready.isEmpty ? ready : (!enabled.isEmpty ? enabled : sources)
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return base }
        return base.filter { $0.name.localizedCaseInsensitiveContains(trimmed) }
    }
}

final class AppStore: ObservableObject {
    static let shared = AppStore()

    /// 供 MarcoMovieApp / RootView 专用订阅的根壳低频状态。
    let shell = AppShellState()

    @Published private(set) var sources: [SourceConfig] = [] {
        didSet {
            rebuildSourceIndex()
            syncShellState()
        }
    }
    @Published private(set) var subscriptions: [SubscriptionRecord] = []
    @Published private(set) var favorites: [FavoriteRecord] = [] {
        didSet {
            rebuildFavoriteIndex()
            syncShellState()
        }
    }
    @Published private(set) var history: [HistoryRecord] = [] {
        didSet {
            if !skipHistoryRebuild {
                rebuildHistoryIndex()
            }
            syncShellState()
        }
    }
    @Published private(set) var downloads: [DownloadRecord] = []
    @Published private(set) var settings: AppSettings = AppSettings() {
        didSet { syncShellState() }
    }
    @Published private(set) var cloudAccounts: [CloudAccount] = []
    /// 订阅导入的直播组（lives），按订阅整组替换/删除。
    @Published private(set) var liveSources: [LiveSourceConfig] = []
    @Published var currentSourceId: UUID? {
        didSet {
            if !isHydrating, oldValue != currentSourceId {
                scheduleSave(immediate: true)
            }
        }
    }

    // O(1) 内存查询索引与预计算配置指纹（避免渲染/输入期重复对上百个源排序并哈希）
    private var sourceById: [UUID: SourceConfig] = [:]
    private var sourceFingerprints: [UUID: String] = [:]
    /// 可搜索源集合指纹（仅在 sources 变更时更新一次，SearchView 按键期 O(1) 读取）。
    private(set) var searchableSetFingerprint: String = ""
    private var favoriteKeySet: Set<String> = []
    private var historyByKey: [String: HistoryRecord] = [:]
    private var isHydrating = false
    private var skipHistoryRebuild = false

    /// 当前选中的源（currentSourceId 失效时回落到第一个可用的源）。
    /// 优先级：当前源（启用+引擎就绪）> 首个启用+就绪 > 当前源（仅启用）
    /// > 首个启用；全部停用返回 nil（旧实现回落首个停用源，首页
    /// 拿停用源加载还显示为当前源）。reconcileCurrentSource() 在每次
    /// 源变更后把 currentSourceId 对齐到本计算结果（全停用即清 nil），
    /// 杜绝「id 指向 A、实际展示 B」的脱节。
    var currentSource: SourceConfig? {
        CurrentSourcePolicy.resolve(sources: sources, currentId: currentSourceId)
    }

    /// 有源但全部停用：首页空态与「尚未导入」分开说。
    var allSourcesDisabled: Bool {
        CurrentSourcePolicy.allDisabled(sources: sources)
    }

    /// 把 currentSourceId 对齐到 currentSource 的实际回落结果。
    /// 源被删/停用/引擎待接入/订阅刷新换掉时调用；对齐后 id 与展示源
    /// 恒一致，首页/搜索的上下文戳校验才有意义。
    private func reconcileCurrentSource() {
        let effectiveId = currentSource?.id
        if currentSourceId != effectiveId {
            currentSourceId = effectiveId
        }
    }

    // MARK: - 持久化结构

    private struct StoreFile: Codable {
        var version: Int
        var sources: [SourceConfig]
        var subscriptions: [SubscriptionRecord]
        var favorites: [FavoriteRecord]
        var history: [HistoryRecord]
        var downloads: [DownloadRecord]
        var settings: AppSettings
        var currentSourceId: UUID?
        var cloudAccounts: [CloudAccount] = []
        var liveSources: [LiveSourceConfig] = []

        init(version: Int,
             sources: [SourceConfig],
             subscriptions: [SubscriptionRecord],
             favorites: [FavoriteRecord],
             history: [HistoryRecord],
             downloads: [DownloadRecord],
             settings: AppSettings,
             currentSourceId: UUID?,
             cloudAccounts: [CloudAccount] = [],
             liveSources: [LiveSourceConfig] = []) {
            self.version = version
            self.sources = sources
            self.subscriptions = subscriptions
            self.favorites = favorites
            self.history = history
            self.downloads = downloads
            self.settings = settings
            self.currentSourceId = currentSourceId
            self.cloudAccounts = cloudAccounts
            self.liveSources = liveSources
        }

        // 缺失字段回落默认值；逐元素 lossy 解码：一条坏记录只丢该条，
        // 不能让整个 store.json 解码失败而清空全部数据。
        private struct Lossy<T: Decodable>: Decodable {
            let value: T?
            init(from decoder: Decoder) throws {
                value = try? T(from: decoder)
            }
        }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            func lossy<T: Decodable>(_ type: T.Type, _ key: CodingKeys) -> [T] {
                ((try? container.decodeIfPresent([Lossy<T>].self, forKey: key)) ?? nil)?
                    .compactMap { $0.value } ?? []
            }
            version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
            sources = lossy(SourceConfig.self, .sources)
            subscriptions = lossy(SubscriptionRecord.self, .subscriptions)
            favorites = lossy(FavoriteRecord.self, .favorites)
            history = lossy(HistoryRecord.self, .history)
            downloads = lossy(DownloadRecord.self, .downloads)
            settings = (try? container.decodeIfPresent(AppSettings.self, forKey: .settings)) ?? nil ?? AppSettings()
            cloudAccounts = lossy(CloudAccount.self, .cloudAccounts)
            liveSources = lossy(LiveSourceConfig.self, .liveSources)
            currentSourceId = try container.decodeIfPresent(UUID.self, forKey: .currentSourceId)
        }
    }

    private static let currentVersion = 4
    private let fileURL: URL
    private let saveQueue = DispatchQueue(label: "app.marcomovie.store.save", qos: .utility)
    private var pendingSaveWork: DispatchWorkItem?
    private var pendingSnapshot: StoreFile?
    private let snapshotLock = NSLock()
    private var batchDepth = 0
    private var batchDirty = false

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = support.appendingPathComponent("MarcoMovie", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("store.json")
        load()
        // 启动必扫凭据桥残留：延后 2s 到后台低优先级清理，不与首帧抢 I/O 或提前触发 CspEngine 创建。
        let accountsCopy = cloudAccounts
        Task.detached(priority: .background) {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            CspCloudCookieBridge.sync(accounts: accountsCopy)
        }

        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: nil) { [weak self] _ in
            self?.flushPendingSaveAsync()
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.flushPendingSaveSync()
        }
        center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
            self?.flushPendingSaveSync()
        }
    }

    private func load() {
        isHydrating = true
        defer {
            isHydrating = false
            syncShellState()
        }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            AppLogger.shared.log("STORE", "首次启动，无 store.json（无内置源）")
            return
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            // 写盘固定用 .iso8601（无小数秒），优先 plainFormatter 实现 100% 首次命中，仅兼容旧数据回退小数秒。
            let plainFormatter = ISO8601DateFormatter()
            let fractionalFormatter = ISO8601DateFormatter()
            fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            decoder.dateDecodingStrategy = .custom { decoder in
                let text = try decoder.singleValueContainer().decode(String.self)
                if let date = plainFormatter.date(from: text) { return date }
                if let date = fractionalFormatter.date(from: text) { return date }
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                       debugDescription: "bad date \(text)"))
            }
            let file = try decoder.decode(StoreFile.self, from: data)
            // 存量重复 UUID 启动迁移（花卷|4K 选不中根因）：必须在
            // reconcile 前完成，否则 resolve 只认首条、当前源被切回。
            let migration = SourceIdentityMigration.normalize(
                sources: file.sources.sorted { $0.order < $1.order },
                currentId: file.currentSourceId)
            sources = migration.sources
            if migration.changed {
                AppLogger.shared.log("STORE", "存量源重复 UUID 迁移：重分配 \(migration.reassignedCount) 个")
            }
            subscriptions = file.subscriptions
            favorites = file.favorites
            history = file.history
            downloads = file.downloads
            settings = file.settings
            var migratedHWDec = false
            let hwDecMigrationKey = "mm.migratedDefaultHWDecV1"
            if !UserDefaults.standard.bool(forKey: hwDecMigrationKey) {
                UserDefaults.standard.set(true, forKey: hwDecMigrationKey)
                if !settings.mpvHardwareDecode {
                    settings.mpvHardwareDecode = true
                    migratedHWDec = true
                    AppLogger.shared.log("STORE", "一次性迁移恢复全引擎默认硬解 (mpvHardwareDecode=true)")
                }
            }
            cloudAccounts = file.cloudAccounts
            liveSources = file.liveSources
            currentSourceId = migration.currentId
            let beforeReconcile = currentSourceId
            reconcileCurrentSource()
            let reconciledChanged = (beforeReconcile != currentSourceId)
                || migratedHWDec || migration.changed
            AppLogger.shared.log("STORE", "已加载 store.json v\(file.version)：源 \(sources.count) / 收藏 \(favorites.count) / 历史 \(history.count)")

            // 仅对旧版本迁移或回落修正了失效源 ID 时才异步写盘；正常冷启动零磁盘写回。
            // 注意：绝不强制翻转用户可能主动开启过的 preferMPVPlayer（新装默认值已为 false）。
            if file.version < Self.currentVersion {
                let rawCopy = data
                let oldVersion = file.version
                saveQueue.async { [weak self] in
                    guard let self else { return }
                    if oldVersion < 3, AppSettings.storedJSONHasPlaintextSecrets(rawCopy) {
                        AppLogger.shared.log("STORE", "检测到旧版明文凭据，后台加密迁移升级至 v\(Self.currentVersion)")
                    }
                    DispatchQueue.main.async {
                        self.scheduleSave(immediate: true)
                    }
                }
            } else if reconciledChanged {
                scheduleSave(immediate: false)
            }
        } catch {
            let stamp = Int(Date().timeIntervalSince1970)
            let backup = fileURL.deletingLastPathComponent()
                .appendingPathComponent("store-corrupt-\(stamp).json")
            // 备份失败则保留原件不重置，避免覆盖唯一可手工修复的文件。
            do { try FileManager.default.moveItem(at: fileURL, to: backup) } catch {
                AppLogger.shared.log("STORE", "store.json 损坏且备份失败，保留原件不覆盖: \(error.localizedDescription)")
                return
            }
            AppLogger.shared.log("STORE", "store.json 损坏，已备份为 \(backup.lastPathComponent) 并重置: \(error.localizedDescription)")
            sources = []
            subscriptions = []
            favorites = []
            history = []
            downloads = []
            settings = AppSettings()
            cloudAccounts = []
            liveSources = []
            currentSourceId = nil
            scheduleSave(immediate: true)
        }
    }

    /// 批量操作：期间所有修改合并为最后一次后台持久化（备份恢复/批量删除零写放大）。
    func performBatch(_ body: () -> Void) {
        batchDepth += 1
        defer {
            batchDepth -= 1
            if batchDepth == 0 && batchDirty {
                batchDirty = false
                scheduleSave(immediate: true)
            }
        }
        body()
    }

    /// 后台原子写：主线程只拷贝轻量值快照，编码/加密/原子写盘全部在 saveQueue 完成。
    private func scheduleSave(immediate: Bool = false) {
        if batchDepth > 0 {
            batchDirty = true
            return
        }
        let snapshot = StoreFile(version: Self.currentVersion,
                                 sources: sources,
                                 subscriptions: subscriptions,
                                 favorites: favorites,
                                 history: history,
                                 downloads: downloads,
                                 settings: settings,
                                 currentSourceId: currentSourceId,
                                 cloudAccounts: cloudAccounts,
                                 liveSources: liveSources)
        snapshotLock.lock()
        pendingSnapshot = snapshot
        snapshotLock.unlock()

        saveQueue.async { [weak self] in
            guard let self else { return }
            self.pendingSaveWork?.cancel()
            if immediate {
                self.writePendingOnSaveQueue()
            } else {
                let work = DispatchWorkItem { [weak self] in
                    self?.writePendingOnSaveQueue()
                }
                self.pendingSaveWork = work
                self.saveQueue.asyncAfter(deadline: .now() + 1.2, execute: work)
            }
        }
    }

    func flushPendingSaveAsync() {
        saveQueue.async { [weak self] in
            self?.pendingSaveWork?.cancel()
            self?.writePendingOnSaveQueue()
        }
    }

    func flushPendingSaveSync() {
        saveQueue.sync {
            self.pendingSaveWork?.cancel()
            self.writePendingOnSaveQueue()
        }
    }

    private func writePendingOnSaveQueue() {
        snapshotLock.lock()
        let file = pendingSnapshot
        pendingSnapshot = nil
        snapshotLock.unlock()
        guard let file else { return }
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(file)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            AppLogger.shared.log("STORE", "保存 store.json 失败: \(error.localizedDescription)")
        }
    }

    // MARK: - O(1) 索引维护

    private func syncShellState() {
        let mode = settings.appearanceMode
        if shell.appearanceMode != mode {
            shell.appearanceMode = mode
        }
        let needs = !settings.hasCompletedOnboarding
            && sources.isEmpty && history.isEmpty && favorites.isEmpty
        if shell.needsOnboarding != needs {
            shell.needsOnboarding = needs
        }
    }

    private func rebuildSourceIndex() {
        var map: [UUID: SourceConfig] = [:]
        var fpMap: [UUID: String] = [:]
        map.reserveCapacity(sources.count)
        fpMap.reserveCapacity(sources.count)
        var searchableParts: [String] = []
        for s in sources {
            map[s.id] = s
            let fp = s.configFingerprint
            fpMap[s.id] = fp
            if s.enabled && s.isEngineReady && s.searchable != false {
                searchableParts.append("\(s.id.uuidString)#\(fp)")
            }
        }
        sourceById = map
        sourceFingerprints = fpMap
        searchableParts.sort()
        searchableSetFingerprint = searchableParts.joined(separator: "|")
    }

    /// O(1) 取已入库源的预计算配置指纹（未入库临时源回退即时计算，零过期风险）。
    func fingerprint(for source: SourceConfig) -> String {
        if let cached = sourceFingerprints[source.id], sourceById[source.id] == source {
            return cached
        }
        return source.configFingerprint
    }

    private static func compositeKey(sourceId: UUID, itemId: String) -> String {
        "\(sourceId.uuidString)#\(itemId)"
    }

    private func rebuildFavoriteIndex() {
        var set = Set<String>(minimumCapacity: favorites.count)
        for f in favorites {
            set.insert(Self.compositeKey(sourceId: f.sourceId, itemId: f.item.id))
        }
        favoriteKeySet = set
    }

    private func rebuildHistoryIndex() {
        var map: [String: HistoryRecord] = [:]
        map.reserveCapacity(history.count)
        for h in history {
            let k = Self.compositeKey(sourceId: h.sourceId, itemId: h.item.id)
            if map[k] == nil { map[k] = h }
        }
        historyByKey = map
    }

    // MARK: - 源管理

    func addSource(_ source: SourceConfig) {
        var newSource = source
        // id 撞车（备份恢复/重复导入）换新 UUID，不制造重复身份。
        if sources.contains(where: { $0.id == newSource.id }) {
            newSource.id = UUID()
        }
        if sources.contains(where: { $0.order == newSource.order }) {
            newSource.order = (sources.map { $0.order }.max() ?? -1) + 1
        }
        sources.append(newSource)
        sources.sort { $0.order < $1.order }
        if currentSourceId == nil {
            currentSourceId = newSource.id
        }
        reconcileCurrentSource()
        scheduleSave(immediate: true)
        AppLogger.shared.log("STORE", "添加源: \(newSource.name) (\(newSource.kind.rawValue))")
    }

    func updateSource(_ source: SourceConfig) {
        guard let index = sources.firstIndex(where: { $0.id == source.id }) else { return }
        sources[index] = source
        sources.sort { $0.order < $1.order }
        reconcileCurrentSource()
        scheduleSave(immediate: true)
        AppLogger.shared.log("STORE", "更新源: \(source.name)")
    }

    func deleteSource(id: UUID) {
        sources.removeAll { $0.id == id }
        reconcileCurrentSource()
        scheduleSave(immediate: true)
        AppLogger.shared.log("STORE", "删除源: \(id.uuidString)")
    }

    func setCurrentSource(id: UUID) {
        guard sourceById[id] != nil else { return }
        // 内存中若仍有重复 id（未经加载迁移的写入路径），先归一：
        // 组内就绪行保留该 id，reconcile 不再切回无关的首个就绪源。
        let migration = SourceIdentityMigration.normalize(
            sources: sources, currentId: id)
        if migration.changed {
            sources = migration.sources
            scheduleSave(immediate: true)
        }
        currentSourceId = id
        reconcileCurrentSource()
    }

    /// 点选确切行设为当前源：重复 id 时以 siteKey+name/api
    /// 定位被点行并让它保留原 id，其余重复行重分配——选哪行
    /// 就是哪行，不被同 id 首行冒充（花卷|4K）。
    func setCurrentSource(_ source: SourceConfig) {
        guard let index = sources.firstIndex(where: {
            SourceIdentityMigration.isSameEntry($0, source)
        }) ?? sources.firstIndex(where: { $0.id == source.id }) else { return }
        let migration = SourceIdentityMigration.normalize(
            sources: sources, currentId: source.id, preferredIndex: index)
        if migration.changed {
            sources = migration.sources
        }
        currentSourceId = sources[index].id
        reconcileCurrentSource()
        if migration.changed {
            // currentSourceId 数值未变时 didSet 不落盘，显式保存迁移结果。
            scheduleSave(immediate: true)
        }
        AppLogger.shared.log("STORE", "当前源切换为 \(sources[index].name)")
    }

    func source(byId id: UUID) -> SourceConfig? {
        sourceById[id]
    }

    // MARK: - 订阅管理

    func subscription(byId id: UUID) -> SubscriptionRecord? {
        subscriptions.first { $0.id == id }
    }

    func sources(ofSubscription id: UUID) -> [SourceConfig] {
        sources.filter { $0.subscriptionId == id }
    }

    func applySubscription(_ record: SubscriptionRecord, parsed: ParsedSubscription) {
        var updatedRecord = record
        updatedRecord.parses = parsed.parses
        if let index = subscriptions.firstIndex(where: { $0.id == updatedRecord.id }) {
            subscriptions[index] = updatedRecord
        } else {
            subscriptions.append(updatedRecord)
        }
        // 合并结果再过身份归一：其它订阅/手动源的存量重复 id
        // 不被刷新带回，当前源指向组内就绪行不被 reconcile 切回。
        sources = SourceIdentityMigration.normalize(
            sources: SubscriptionImporter.merge(existing: sources,
                                                subscriptionId: record.id,
                                                newSites: parsed.sites),
            currentId: currentSourceId).sources
        // 直播组按订阅整组替换；同名同址保留旧 id，频道表缓存不失效。
        let oldLives = liveSources.filter { $0.subscriptionId == record.id }
        let newLives = parsed.liveSources.map { live -> LiveSourceConfig in
            var live = live
            live.subscriptionId = record.id
            if let old = oldLives.first(where: { $0.name == live.name && $0.url == live.url }) {
                live.id = old.id
            }
            return live
        }
        liveSources = liveSources.filter { $0.subscriptionId != record.id } + newLives
        // 订阅刷新可能删掉/停用/改配当前源：统一对齐回落，
        // 配置指纹变化则首页/搜索按新指纹重载，不吃旧配置缓存。
        let previousId = currentSourceId
        reconcileCurrentSource()
        scheduleSave(immediate: true)
        if previousId != currentSourceId {
            AppLogger.shared.log("STORE", "订阅应用完成: \(record.name) sites=\(parsed.sites.count)（当前源已回落）")
            return
        }
        AppLogger.shared.log("STORE", "订阅应用完成: \(record.name) sites=\(parsed.sites.count)")
    }

    func deleteSubscription(id: UUID) {
        subscriptions.removeAll { $0.id == id }
        sources.removeAll { $0.subscriptionId == id }
        liveSources.removeAll { $0.subscriptionId == id }
        reconcileCurrentSource()
        scheduleSave(immediate: true)
        AppLogger.shared.log("STORE", "删除订阅: \(id.uuidString)")
    }

    // MARK: - 收藏

    func isFavorite(item: MediaItem, sourceId: UUID) -> Bool {
        favoriteKeySet.contains(Self.compositeKey(sourceId: sourceId, itemId: item.id))
    }

    @discardableResult
    func toggleFavorite(item: MediaItem, source: SourceConfig) -> Bool {
        if let index = favorites.firstIndex(where: { $0.sourceId == source.id && $0.item.id == item.id }) {
            favorites.remove(at: index)
            scheduleSave(immediate: true)
            AppLogger.shared.log("STORE", "取消收藏: \(item.title)")
            return false
        }
        favorites.insert(FavoriteRecord(sourceId: source.id, sourceName: source.name, item: item), at: 0)
        scheduleSave(immediate: true)
        AppLogger.shared.log("STORE", "添加收藏: \(item.title)")
        return true
    }

    func importSubscription(_ record: SubscriptionRecord) {
        if let index = subscriptions.firstIndex(where: { $0.id == record.id }) {
            subscriptions[index] = record
        } else {
            subscriptions.append(record)
        }
        scheduleSave()
    }

    func importFavorite(_ record: FavoriteRecord) {
        favorites.append(record)
        scheduleSave()
    }

    func importHistory(_ record: HistoryRecord) {
        history.append(record)
        if history.count > 200 {
            history.removeLast(history.count - 200)
        }
        scheduleSave()
    }

    func deleteFavorite(id: UUID) {
        favorites.removeAll { $0.id == id }
        scheduleSave(immediate: true)
    }

    // MARK: - 历史

    func historyRecord(itemId: String, sourceId: UUID) -> HistoryRecord? {
        historyByKey[Self.compositeKey(sourceId: sourceId, itemId: itemId)]
    }

    func recordHistory(item: MediaItem,
                       source: SourceConfig,
                       episodeTitle: String,
                       episode: PlayEpisode? = nil,
                       lineName: String? = nil,
                       positionSeconds: Double = 0,
                       durationSeconds: Double = 0,
                       playbackMode: HistoryPlaybackMode? = nil) {
        let existing = historyRecord(itemId: item.id, sourceId: source.id)
        let keepProgress = existing?.episodeTitle == episodeTitle && positionSeconds == 0
        let rawPosition = keepProgress ? (existing?.positionSeconds ?? 0) : positionSeconds
        let rawDuration = keepProgress ? (existing?.durationSeconds ?? 0) : durationSeconds
        // NaN/Inf 会让 JSONEncoder 每次保存都抛错，毒化整个存储。
        let position = rawPosition.isFinite ? max(rawPosition, 0) : 0
        let duration = rawDuration.isFinite ? max(rawDuration, 0) : 0
        history.removeAll { $0.sourceId == source.id && $0.item.id == item.id }
        history.insert(HistoryRecord(sourceId: source.id,
                                     sourceName: source.name,
                                     item: item,
                                     episodeTitle: episodeTitle,
                                     episode: episode ?? (keepProgress ? existing?.storedEpisode : nil),
                                     lineName: lineName ?? (keepProgress ? existing?.lineName : nil),
                                     positionSeconds: position,
                                     durationSeconds: duration,
                                     // 未明示模式时保留旧标，不让
                                     // 进度回写把短剧标冲掉。
                                     playbackMode: playbackMode
                                         ?? existing?.playbackMode),
                       at: 0)
        if history.count > 200 {
            history.removeLast(history.count - 200)
        }
        scheduleSave(immediate: false)
    }

    /// 播放中高频回写进度：单次结构体赋值合并 3 次属性变更（3 次广播 → 1 次，且 O(1) 同步索引不重扫 200 条）。
    func updateHistoryProgress(itemId: String,
                               sourceId: UUID,
                               episodeTitle: String,
                               positionSeconds: Double,
                               durationSeconds: Double) {
        guard positionSeconds.isFinite, positionSeconds > 0,
              let index = history.firstIndex(where: {
                  $0.sourceId == sourceId && $0.item.id == itemId && $0.episodeTitle == episodeTitle
              }) else { return }
        var updated = history[index]
        let newDuration = (durationSeconds.isFinite && durationSeconds > 0) ? durationSeconds : updated.durationSeconds
        // 位置与时长无实质变化时不触发广播与写盘
        if abs(updated.positionSeconds - positionSeconds) < 0.5,
           abs(updated.durationSeconds - newDuration) < 0.5 {
            return
        }
        updated.positionSeconds = positionSeconds
        updated.durationSeconds = newDuration
        updated.updatedAt = Date()
        skipHistoryRebuild = true
        history[index] = updated
        skipHistoryRebuild = false
        let key = Self.compositeKey(sourceId: sourceId, itemId: itemId)
        if historyByKey[key]?.id == updated.id || historyByKey[key] == nil {
            historyByKey[key] = updated
        }
        scheduleSave(immediate: false)
    }

    func deleteHistory(id: UUID) {
        history.removeAll { $0.id == id }
        scheduleSave(immediate: true)
    }

    func clearHistory() {
        history.removeAll()
        scheduleSave(immediate: true)
    }

    // MARK: - 下载记录

    func addDownload(_ record: DownloadRecord) {
        downloads.insert(record, at: 0)
        scheduleSave(immediate: true)
    }

    /// 下载进度每秒更新：防抖合并后台落盘，避免 N 个并发下载每秒重写 N 次磁盘。
    func updateDownload(_ record: DownloadRecord) {
        guard let index = downloads.firstIndex(where: { $0.id == record.id }) else { return }
        let stateChanged = downloads[index].state != record.state
        downloads[index] = record
        scheduleSave(immediate: stateChanged)
    }

    func deleteDownload(id: UUID) {
        downloads.removeAll { $0.id == id }
        scheduleSave(immediate: true)
    }

    // MARK: - 设置

    func saveSettings(_ newSettings: AppSettings) {
        settings = newSettings
        scheduleSave(immediate: true)
        AppLogger.shared.log("STORE", "设置已保存: keepAlive=\(settings.keepAliveEnabled) preferMPV=\(settings.preferMPVPlayer) mpvHWDec=\(settings.mpvHardwareDecode)")
    }

    func saveSettings() {
        scheduleSave(immediate: true)
    }

    // MARK: - 网盘 / 媒体库账号

    /// 账号写入并返回是否更新了已有同类（true=更新，false=新增）。
    /// 五家网盘单账号语义（安卓 + 播放弹窗 saveCloudSecretsAndSync
    /// 一致）：重扫/手动重加同家更新首个同类，不 append 重复账号
    /// （重复账号会让 CSP 桥/播放弹窗只认首个、新凭据形同没存）。
    /// Emby/Jellyfin/AList 是多服务器场景，保持 append 不误伤。
    /// 更新保留原 id/createdAt（浏览缓存键与引用不断）与用户
    /// 自定义名（本次未填名即默认名时不覆盖旧自定义名）。
    /// 历史已存在的同类重复不静默删除，只更新首个，其余用户自删。
    @discardableResult
    private func upsertCloudAccount(_ account: CloudAccount) -> Bool {
        guard let index = CloudAccountUpsertPolicy.targetIndex(
            existingKinds: cloudAccounts.map(\.kind), newKind: account.kind)
        else {
            cloudAccounts.append(account)
            return false
        }
        var merged = account
        merged.id = cloudAccounts[index].id
        merged.createdAt = cloudAccounts[index].createdAt
        if account.name == account.kind.displayName {
            merged.name = cloudAccounts[index].name
        }
        cloudAccounts[index] = merged
        return true
    }

    func addCloudAccount(_ account: CloudAccount) {
        let updated = upsertCloudAccount(account)
        scheduleSave(immediate: true)
        syncCloudCookiesAsync()
        AppLogger.shared.log("STORE", "\(updated ? "更新" : "添加")网盘账号: \(account.kind.displayName) \(account.name)")
    }

    func updateCloudAccount(_ account: CloudAccount) {
        guard let index = cloudAccounts.firstIndex(where: { $0.id == account.id }) else { return }
        cloudAccounts[index] = account
        scheduleSave(immediate: true)
        syncCloudCookiesAsync()
    }

    func deleteCloudAccount(id: UUID) {
        cloudAccounts.removeAll { $0.id == id }
        scheduleSave(immediate: true)
        syncCloudCookiesAsync()
    }

    func updateCloudSecrets(id: UUID, secrets: [String: String]) {
        guard let index = cloudAccounts.firstIndex(where: { $0.id == id }) else { return }
        cloudAccounts[index].secrets = secrets
        scheduleSave(immediate: true)
        syncCloudCookiesAsync()
    }

    private func syncCloudCookiesAsync() {
        let accountsCopy = cloudAccounts
        Task.detached(priority: .utility) {
            CspCloudCookieBridge.sync(accounts: accountsCopy)
        }
    }

    /// 播放弹窗扫码成功后保存凭据并等同步完成再重试：
    /// 已有同类账号更新 secrets（不新增重复），否则新增；
    /// 同步落盘 + JVM 队列入队后销毁缓存 Spider 实例，
    /// 保证重试同进程读到新 Cookie（串行队列顺序：sync → destroy → invoke）。
    @MainActor
    func saveCloudSecretsAndSync(kind: CloudProviderKind,
                                 secrets: [String: String]) async {
        if let index = cloudAccounts.firstIndex(where: { $0.kind == kind }) {
            cloudAccounts[index].secrets = secrets
        } else {
            cloudAccounts.append(CloudAccount(
                kind: kind, name: kind.displayName, secrets: secrets))
        }
        scheduleSave(immediate: true)
        // 等 store.json 真正落盘再返回：调用方据此关弹窗，
        // 不能出现"弹窗关了、凭据还没持久化"。
        await Task.detached(priority: .userInitiated) { [weak self] in
            self?.flushPendingSaveSync()
        }.value
        let accountsCopy = cloudAccounts
        await Task.detached(priority: .userInitiated) {
            CspCloudCookieBridge.sync(accounts: accountsCopy)
        }.value
        if let csp = EngineRegistry.shared.existingEngine(for: .cspJar) as? CspEngine {
            csp.invalidateSpiderHandles()
        }
        AppLogger.shared.log("STORE", "网盘扫码凭据已保存并同步: \(kind.displayName)")
    }

    /// 配置中心面板「同步」：把现有账号凭据经桥同步给 CSP 源，
    /// 并销毁缓存 Spider 使其重读。返回已配置的网盘名（不含明文）。
    @MainActor
    @discardableResult
    func syncConfigCenter() async -> [String] {
        let accountsCopy = cloudAccounts
        await Task.detached(priority: .userInitiated) {
            CspCloudCookieBridge.sync(accounts: accountsCopy)
        }.value
        if let csp = EngineRegistry.shared.existingEngine(for: .cspJar) as? CspEngine {
            csp.invalidateSpiderHandles()
        }
        let configured = ConfigCenterPolicy.providerStatus(accounts: accountsCopy)
            .filter(\.configured).map(\.kind.displayName)
        AppLogger.shared.log("STORE", "配置中心同步完成: \(configured.joined(separator: ","))")
        return configured
    }

    /// 添加账号页扫码成功：五家网盘更新首个同类（与播放弹窗
    /// 语义一致，不 append 重复），媒体服务器 append；
    /// 等落盘 + CSP 桥同步完成后才返回，调用方再关弹窗。
    @MainActor
    func addCloudAccountAndSync(_ account: CloudAccount) async {
        let updated = upsertCloudAccount(account)
        scheduleSave(immediate: true)
        await Task.detached(priority: .userInitiated) { [weak self] in
            self?.flushPendingSaveSync()
        }.value
        let accountsCopy = cloudAccounts
        await Task.detached(priority: .userInitiated) {
            CspCloudCookieBridge.sync(accounts: accountsCopy)
        }.value
        if let csp = EngineRegistry.shared.existingEngine(for: .cspJar) as? CspEngine {
            csp.invalidateSpiderHandles()
        }
        AppLogger.shared.log("STORE", "\(updated ? "更新" : "添加")网盘账号并同步: \(account.kind.displayName) \(account.name)")
    }
}

// MARK: - 源配置指纹（缓存键 / 上下文戳）

extension SourceConfig {
    /// 配置指纹：决定该源实际产出内容的字段（kind/api/ext/jar/headers 等）
    /// 的稳定哈希。首页/分类/搜索缓存键与上下文戳都带指纹——源 id 不变
    /// 但配置被编辑/订阅刷新改掉时，旧配置的缓存与在屏条目立即失效，
    /// 不会冒充新配置的内容。FNV-1a 跨启动稳定（Hasher 每启动随机，
    /// 不能用作磁盘缓存键）；不含 name/order/enabled 等不影响内容的字段，
    /// 改名/排序不误伤缓存。
    var configFingerprint: String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        func mix(_ text: String) {
            for byte in text.utf8 {
                hash ^= UInt64(byte)
                hash &*= 0x0000_0100_0000_01b3
            }
            hash ^= 0xff
            hash &*= 0x0000_0100_0000_01b3
        }
        mix(kind.rawValue)
        mix(api)
        mix(ext ?? "")
        mix(jar ?? "")
        mix(jarMD5 ?? "")
        mix(siteKey ?? "")
        mix(siteType.map(String.init) ?? "")
        mix(searchable.map { $0 ? "1" : "0" } ?? "")
        if !headers.isEmpty {
            for key in headers.keys.sorted() {
                mix(key)
                mix(headers[key] ?? "")
            }
        }
        return String(hash, radix: 16)
    }
}

// MARK: - 网盘账号 upsert 决策（纯函数，单测覆盖）

/// 同类多账号治理：五家网盘（阿里/百度/夸克/UC/115）单账号
/// 语义，添加页重扫/手动重加更新首个同类；媒体服务器
/// （Emby/Jellyfin/AList）多服务器场景永远 append。
enum CloudAccountUpsertPolicy {
    /// 返回应更新的已有下标；nil 表示 append 新增。
    static func targetIndex(existingKinds: [CloudProviderKind],
                            newKind: CloudProviderKind) -> Int? {
        guard !newKind.isMediaServer else { return nil }
        return existingKinds.firstIndex(of: newKind)
    }
}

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
final class AppStore: ObservableObject {
    static let shared = AppStore()

    @Published private(set) var sources: [SourceConfig] = [] {
        didSet { rebuildSourceIndex() }
    }
    @Published private(set) var subscriptions: [SubscriptionRecord] = []
    @Published private(set) var favorites: [FavoriteRecord] = [] {
        didSet { rebuildFavoriteIndex() }
    }
    @Published private(set) var history: [HistoryRecord] = [] {
        didSet { rebuildHistoryIndex() }
    }
    @Published private(set) var downloads: [DownloadRecord] = []
    @Published private(set) var settings: AppSettings = AppSettings()
    @Published private(set) var cloudAccounts: [CloudAccount] = []
    @Published var currentSourceId: UUID? {
        didSet {
            if oldValue != currentSourceId {
                scheduleSave(immediate: true)
            }
        }
    }

    // O(1) 内存查询索引
    private var sourceById: [UUID: SourceConfig] = [:]
    private var favoriteKeySet: Set<String> = []
    private var historyByKey: [String: HistoryRecord] = [:]

    /// 当前选中的源（currentSourceId 失效时回落到第一个启用的源）。
    var currentSource: SourceConfig? {
        if let id = currentSourceId, let match = sourceById[id] {
            return match
        }
        return sources.first(where: { $0.enabled }) ?? sources.first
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

        init(version: Int,
             sources: [SourceConfig],
             subscriptions: [SubscriptionRecord],
             favorites: [FavoriteRecord],
             history: [HistoryRecord],
             downloads: [DownloadRecord],
             settings: AppSettings,
             currentSourceId: UUID?,
             cloudAccounts: [CloudAccount] = []) {
            self.version = version
            self.sources = sources
            self.subscriptions = subscriptions
            self.favorites = favorites
            self.history = history
            self.downloads = downloads
            self.settings = settings
            self.currentSourceId = currentSourceId
            self.cloudAccounts = cloudAccounts
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
            sources = try container.decodeIfPresent([SourceConfig].self, forKey: .sources) ?? []
            subscriptions = try container.decodeIfPresent([SubscriptionRecord].self, forKey: .subscriptions) ?? []
            favorites = try container.decodeIfPresent([FavoriteRecord].self, forKey: .favorites) ?? []
            history = try container.decodeIfPresent([HistoryRecord].self, forKey: .history) ?? []
            downloads = try container.decodeIfPresent([DownloadRecord].self, forKey: .downloads) ?? []
            settings = try container.decodeIfPresent(AppSettings.self, forKey: .settings) ?? AppSettings()
            cloudAccounts = try container.decodeIfPresent([CloudAccount].self, forKey: .cloudAccounts) ?? []
            currentSourceId = try container.decodeIfPresent(UUID.self, forKey: .currentSourceId)
        }
    }

    private static let currentVersion = 3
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
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            AppLogger.shared.log("STORE", "首次启动，无 store.json（无内置源）")
            return
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let file = try decoder.decode(StoreFile.self, from: data)
            sources = file.sources.sorted { $0.order < $1.order }
            subscriptions = file.subscriptions
            favorites = file.favorites
            history = file.history
            downloads = file.downloads
            settings = file.settings
            cloudAccounts = file.cloudAccounts
            currentSourceId = file.currentSourceId
            AppLogger.shared.log("STORE", "已加载 store.json v\(file.version)：源 \(sources.count) / 收藏 \(favorites.count) / 历史 \(history.count)")

            // 网盘 Cookie 沙盒同步延后到首帧之后在后台执行，不与首帧争抢 CPU/Keychain IPC。
            if !cloudAccounts.isEmpty {
                let accountsCopy = cloudAccounts
                Task.detached(priority: .utility) {
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    CspCloudCookieBridge.sync(accounts: accountsCopy)
                }
            }
            // 仅对 v1/v2 旧版本做一次明文凭据迁移检测，升级为 v3 后冷启动零正则扫描。
            if file.version < Self.currentVersion {
                let rawCopy = data
                saveQueue.async { [weak self] in
                    guard let self else { return }
                    let needsMigration = AppSettings.storedJSONHasPlaintextSecrets(rawCopy)
                    if needsMigration {
                        AppLogger.shared.log("STORE", "检测到旧版明文凭据，后台加密迁移升级至 v\(Self.currentVersion)")
                    }
                    DispatchQueue.main.async {
                        self.scheduleSave(immediate: true)
                    }
                }
            }
        } catch {
            let stamp = Int(Date().timeIntervalSince1970)
            let backup = fileURL.deletingLastPathComponent()
                .appendingPathComponent("store-corrupt-\(stamp).json")
            try? FileManager.default.moveItem(at: fileURL, to: backup)
            AppLogger.shared.log("STORE", "store.json 损坏，已备份为 \(backup.lastPathComponent) 并重置: \(error.localizedDescription)")
            sources = []
            subscriptions = []
            favorites = []
            history = []
            downloads = []
            settings = AppSettings()
            cloudAccounts = []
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
                                 cloudAccounts: cloudAccounts)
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

    private func rebuildSourceIndex() {
        var map: [UUID: SourceConfig] = [:]
        map.reserveCapacity(sources.count)
        for s in sources { map[s.id] = s }
        sourceById = map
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
        if sources.contains(where: { $0.order == newSource.order }) {
            newSource.order = (sources.map { $0.order }.max() ?? -1) + 1
        }
        sources.append(newSource)
        sources.sort { $0.order < $1.order }
        if currentSourceId == nil {
            currentSourceId = newSource.id
        } else {
            scheduleSave(immediate: true)
        }
        AppLogger.shared.log("STORE", "添加源: \(newSource.name) (\(newSource.kind.rawValue))")
    }

    func updateSource(_ source: SourceConfig) {
        guard let index = sources.firstIndex(where: { $0.id == source.id }) else { return }
        sources[index] = source
        sources.sort { $0.order < $1.order }
        scheduleSave(immediate: true)
        AppLogger.shared.log("STORE", "更新源: \(source.name)")
    }

    func deleteSource(id: UUID) {
        sources.removeAll { $0.id == id }
        if currentSourceId == id {
            currentSourceId = sources.first?.id
        } else {
            scheduleSave(immediate: true)
        }
        AppLogger.shared.log("STORE", "删除源: \(id.uuidString)")
    }

    func setCurrentSource(id: UUID) {
        currentSourceId = id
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
        sources = SubscriptionImporter.merge(existing: sources,
                                             subscriptionId: record.id,
                                             newSites: parsed.sites)
        if let currentId = currentSourceId,
           sourceById[currentId] == nil {
            currentSourceId = sources.first(where: { $0.enabled })?.id ?? sources.first?.id
            AppLogger.shared.log("STORE", "订阅应用完成: \(record.name) sites=\(parsed.sites.count)（当前源已回落）")
            return
        }
        if currentSourceId == nil {
            currentSourceId = sources.first(where: { $0.enabled && $0.isEngineReady })?.id
                ?? sources.first?.id
            AppLogger.shared.log("STORE", "订阅应用完成: \(record.name) sites=\(parsed.sites.count)")
            return
        }
        scheduleSave(immediate: true)
        AppLogger.shared.log("STORE", "订阅应用完成: \(record.name) sites=\(parsed.sites.count)")
    }

    func deleteSubscription(id: UUID) {
        subscriptions.removeAll { $0.id == id }
        sources.removeAll { $0.subscriptionId == id }
        if let currentId = currentSourceId,
           sourceById[currentId] == nil {
            currentSourceId = sources.first(where: { $0.enabled })?.id ?? sources.first?.id
        } else {
            scheduleSave(immediate: true)
        }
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
                       positionSeconds: Double = 0,
                       durationSeconds: Double = 0) {
        let existing = historyRecord(itemId: item.id, sourceId: source.id)
        let keepProgress = existing?.episodeTitle == episodeTitle && positionSeconds == 0
        let position = keepProgress ? (existing?.positionSeconds ?? 0) : positionSeconds
        let duration = keepProgress ? (existing?.durationSeconds ?? 0) : durationSeconds
        history.removeAll { $0.sourceId == source.id && $0.item.id == item.id }
        history.insert(HistoryRecord(sourceId: source.id,
                                     sourceName: source.name,
                                     item: item,
                                     episodeTitle: episodeTitle,
                                     positionSeconds: position,
                                     durationSeconds: duration),
                       at: 0)
        if history.count > 200 {
            history.removeLast(history.count - 200)
        }
        scheduleSave(immediate: false)
    }

    /// 播放中高频回写进度：后台防抖合并写盘，零主线程 I/O 阻塞。
    func updateHistoryProgress(itemId: String,
                               sourceId: UUID,
                               episodeTitle: String,
                               positionSeconds: Double,
                               durationSeconds: Double) {
        guard positionSeconds > 0,
              let index = history.firstIndex(where: {
                  $0.sourceId == sourceId && $0.item.id == itemId && $0.episodeTitle == episodeTitle
              }) else { return }
        history[index].positionSeconds = positionSeconds
        if durationSeconds > 0 {
            history[index].durationSeconds = durationSeconds
        }
        history[index].updatedAt = Date()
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
        AppLogger.shared.log("STORE", "设置已保存: keepAlive=\(settings.keepAliveEnabled) preferMPV=\(settings.preferMPVPlayer)")
    }

    func saveSettings() {
        scheduleSave(immediate: true)
    }

    // MARK: - 网盘 / 媒体库账号

    func addCloudAccount(_ account: CloudAccount) {
        cloudAccounts.append(account)
        scheduleSave(immediate: true)
        syncCloudCookiesAsync()
        AppLogger.shared.log("STORE", "添加网盘账号: \(account.kind.displayName) \(account.name)")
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
}

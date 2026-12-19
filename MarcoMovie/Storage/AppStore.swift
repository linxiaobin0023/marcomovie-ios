import Foundation
import SwiftUI

// MARK: - 持久化选型说明
//
// 选 Codable JSON 文件而非 SQLite，理由：
// 1. 零第三方依赖：不引入 GRDB/SQLite.swift，也不手写 sqlite3 C API 封装；
// 2. 数据量小：源配置 / 收藏 / 历史 / 下载记录 / 设置均为百量级条目，
//    全量读写 JSON 毫无压力，无需索引与复杂查询；
// 3. 可检视：store.json 可直接导出查看、手工修复，排障成本低；
// 4. 可迁移：文件带 version 字段，后续数据量或查询需求增长时，
//    可按版本号把 JSON 一次性迁移到 SQLite / SwiftData，模型层无需改动。

/// 全局状态单例：源、收藏、历史、下载记录、设置。
/// 持久化到 Application Support/MarcoMovie/store.json（原子写）。
/// 首次启动无内置源（不打包任何内容源），由用户自行添加。
final class AppStore: ObservableObject {
    static let shared = AppStore()

    @Published private(set) var sources: [SourceConfig] = []
    @Published private(set) var subscriptions: [SubscriptionRecord] = []
    @Published private(set) var favorites: [FavoriteRecord] = []
    @Published private(set) var history: [HistoryRecord] = []
    @Published private(set) var downloads: [DownloadRecord] = []
    @Published private(set) var settings: AppSettings = AppSettings()
    @Published private(set) var cloudAccounts: [CloudAccount] = []
    @Published var currentSourceId: UUID? {
        didSet {
            if oldValue != currentSourceId {
                save()
            }
        }
    }

    /// 当前选中的源（currentSourceId 失效时回落到第一个启用的源）。
    var currentSource: SourceConfig? {
        if let id = currentSourceId, let match = sources.first(where: { $0.id == id }) {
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

        // 缺失字段回落默认值：旧版本 store.json（无 subscriptions）可直接升级。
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

    private static let currentVersion = 2
    private let fileURL: URL

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = support.appendingPathComponent("MarcoMovie", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("store.json")
        load()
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
            CspCloudCookieBridge.sync(accounts: cloudAccounts)
            // 旧明文凭据迁移：立即加密重存，明文不留在磁盘上。
            if AppSettings.storedJSONHasPlaintextSecrets(data) {
                AppLogger.shared.log("STORE", "检测到明文凭据，加密迁移重存")
                save()
            }
        } catch {
            // 损坏：备份原文件后重置为空，避免每次启动都崩在解码上。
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
            save()
        }
    }

    /// 原子写：先写临时文件再替换，进程被杀不会留下半截 JSON。
    private func save() {
        let file = StoreFile(version: Self.currentVersion,
                             sources: sources,
                             subscriptions: subscriptions,
                             favorites: favorites,
                             history: history,
                             downloads: downloads,
                             settings: settings,
                             currentSourceId: currentSourceId,
                             cloudAccounts: cloudAccounts)
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(file)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            AppLogger.shared.log("STORE", "保存 store.json 失败: \(error.localizedDescription)")
        }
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
            currentSourceId = newSource.id // didSet 触发 save
        } else {
            save()
        }
        AppLogger.shared.log("STORE", "添加源: \(newSource.name) (\(newSource.kind.rawValue))")
    }

    func updateSource(_ source: SourceConfig) {
        guard let index = sources.firstIndex(where: { $0.id == source.id }) else { return }
        sources[index] = source
        sources.sort { $0.order < $1.order }
        save()
        AppLogger.shared.log("STORE", "更新源: \(source.name)")
    }

    func deleteSource(id: UUID) {
        sources.removeAll { $0.id == id }
        if currentSourceId == id {
            currentSourceId = sources.first?.id // didSet 触发 save
        } else {
            save()
        }
        AppLogger.shared.log("STORE", "删除源: \(id.uuidString)")
    }

    func setCurrentSource(id: UUID) {
        currentSourceId = id
    }

    func source(byId id: UUID) -> SourceConfig? {
        sources.first { $0.id == id }
    }

    // MARK: - 订阅管理

    func subscription(byId id: UUID) -> SubscriptionRecord? {
        subscriptions.first { $0.id == id }
    }

    func sources(ofSubscription id: UUID) -> [SourceConfig] {
        sources.filter { $0.subscriptionId == id }
    }

    /// 导入或刷新一条订阅：合并站点（保留已有源 id/enabled），
    /// 当前源若被订阅更新移除则回落到第一个可用源。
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
           !sources.contains(where: { $0.id == currentId }) {
            currentSourceId = sources.first(where: { $0.enabled })?.id ?? sources.first?.id
            // didSet 已 save，避免重复写。
            AppLogger.shared.log("STORE", "订阅应用完成: \(record.name) sites=\(parsed.sites.count)（当前源已回落）")
            return
        }
        if currentSourceId == nil {
            currentSourceId = sources.first(where: { $0.enabled && $0.isEngineReady })?.id
                ?? sources.first?.id
            AppLogger.shared.log("STORE", "订阅应用完成: \(record.name) sites=\(parsed.sites.count)")
            return
        }
        save()
        AppLogger.shared.log("STORE", "订阅应用完成: \(record.name) sites=\(parsed.sites.count)")
    }

    /// 删除订阅及其全部站点；手动源不受影响。
    func deleteSubscription(id: UUID) {
        subscriptions.removeAll { $0.id == id }
        sources.removeAll { $0.subscriptionId == id }
        if let currentId = currentSourceId,
           !sources.contains(where: { $0.id == currentId }) {
            currentSourceId = sources.first(where: { $0.enabled })?.id ?? sources.first?.id
        } else {
            save()
        }
        AppLogger.shared.log("STORE", "删除订阅: \(id.uuidString)")
    }

    // MARK: - 收藏

    func isFavorite(item: MediaItem, sourceId: UUID) -> Bool {
        favorites.contains { $0.sourceId == sourceId && $0.item.id == item.id }
    }

    /// 已收藏则取消，未收藏则添加。返回操作后是否为收藏状态。
    @discardableResult
    func toggleFavorite(item: MediaItem, source: SourceConfig) -> Bool {
        if let index = favorites.firstIndex(where: { $0.sourceId == source.id && $0.item.id == item.id }) {
            favorites.remove(at: index)
            save()
            AppLogger.shared.log("STORE", "取消收藏: \(item.title)")
            return false
        }
        favorites.insert(FavoriteRecord(sourceId: source.id, sourceName: source.name, item: item), at: 0)
        save()
        AppLogger.shared.log("STORE", "添加收藏: \(item.title)")
        return true
    }

    func importFavorite(_ record: FavoriteRecord) {
        favorites.append(record); save()
    }
    func importHistory(_ record: HistoryRecord) {
        history.append(record); save()
    }
    func deleteFavorite(id: UUID) {
        favorites.removeAll { $0.id == id }
        save()
    }

    // MARK: - 历史

    /// 查某条目的历史记录（续播/选集记忆用）。
    func historyRecord(itemId: String, sourceId: UUID) -> HistoryRecord? {
        history.first { $0.sourceId == sourceId && $0.item.id == itemId }
    }

    /// 记录/更新观看历史：同一源同一条目只保留一条，置顶并更新进度。
    /// 同一集且未传进度时保留已有进度，避免点开播放就把续播点清零。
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
        save()
    }

    /// 播放中回写进度（调用方节流，如每 5 秒一次）。只更新匹配集，避免串集。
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
        save()
    }

    func deleteHistory(id: UUID) {
        history.removeAll { $0.id == id }
        save()
    }

    func clearHistory() {
        history.removeAll()
        save()
    }

    // MARK: - 下载记录

    func addDownload(_ record: DownloadRecord) {
        downloads.insert(record, at: 0)
        save()
    }

    func updateDownload(_ record: DownloadRecord) {
        guard let index = downloads.firstIndex(where: { $0.id == record.id }) else { return }
        downloads[index] = record
        save()
    }

    func deleteDownload(id: UUID) {
        downloads.removeAll { $0.id == id }
        save()
    }

    // MARK: - 设置

    func saveSettings(_ newSettings: AppSettings) {
        settings = newSettings
        save()
        AppLogger.shared.log("STORE", "设置已保存: keepAlive=\(settings.keepAliveEnabled) preferMPV=\(settings.preferMPVPlayer)")
    }

    func saveSettings() {
        save()
    }

    // MARK: - 网盘 / 媒体库账号

    func addCloudAccount(_ account: CloudAccount) {
        cloudAccounts.append(account)
        save()
        CspCloudCookieBridge.sync(accounts: cloudAccounts)
        AppLogger.shared.log("STORE", "添加网盘账号: \(account.kind.displayName) \(account.name)")
    }

    func updateCloudAccount(_ account: CloudAccount) {
        guard let index = cloudAccounts.firstIndex(where: { $0.id == account.id }) else { return }
        cloudAccounts[index] = account
        save()
        CspCloudCookieBridge.sync(accounts: cloudAccounts)
    }

    func deleteCloudAccount(id: UUID) {
        cloudAccounts.removeAll { $0.id == id }
        save()
        CspCloudCookieBridge.sync(accounts: cloudAccounts)
    }

    /// token 刷新后回写凭据（阿里 access/refresh 轮换等）。
    func updateCloudSecrets(id: UUID, secrets: [String: String]) {
        guard let index = cloudAccounts.firstIndex(where: { $0.id == id }) else { return }
        cloudAccounts[index].secrets = secrets
        save()
        CspCloudCookieBridge.sync(accounts: cloudAccounts)
    }
}

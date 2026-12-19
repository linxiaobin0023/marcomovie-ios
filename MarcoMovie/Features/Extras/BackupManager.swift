import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// 备份/恢复：导出全部本地数据（源/订阅/收藏/历史/设置）为 JSON 文件，
/// 支持文件分享导出、文件导入恢复，以及 WebDAV（坚果云等）云同步。
/// 对齐安卓版 WebDAV 云同步与配置导入导出。
struct BackupPayload: Codable {
    var version: Int = 1
    var exportedAt: Date = Date()
    var sources: [SourceConfig]
    var subscriptions: [SubscriptionRecord]
    var favorites: [FavoriteRecord]
    var history: [HistoryRecord]
    var settings: AppSettings
}

enum BackupManager {
    static func makePayload(store: AppStore) -> BackupPayload {
        BackupPayload(sources: store.sources,
                      subscriptions: store.subscriptions,
                      favorites: store.favorites,
                      history: store.history,
                      settings: store.settings)
    }

    static func encode(_ payload: BackupPayload) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(payload)
    }

    static func decode(_ data: Data) throws -> BackupPayload {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(BackupPayload.self, from: data)
    }

    /// 写到临时文件供分享/保存。
    static func exportFile(store: AppStore) throws -> URL {
        let data = try encode(makePayload(store: store))
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("BingTV-backup-\(stamp).json")
        try data.write(to: url, options: .atomic)
        return url
    }

    /// 恢复：合并导入（按 id 去重，备份优先），不清空现有数据。
    @MainActor
    static func restore(_ payload: BackupPayload, into store: AppStore) -> String {
        var addedSources = 0
        var addedFavorites = 0
        var addedHistory = 0
        store.performBatch {
            for source in payload.sources where store.source(byId: source.id) == nil {
                store.addSource(source); addedSources += 1
            }
            let existingFavIds = Set(store.favorites.map(\.id))
            for favorite in payload.favorites where !existingFavIds.contains(favorite.id) {
                store.importFavorite(favorite); addedFavorites += 1
            }
            let existingHistoryIds = Set(store.history.map(\.id))
            for record in payload.history where !existingHistoryIds.contains(record.id) {
                store.importHistory(record); addedHistory += 1
            }
            store.saveSettings(payload.settings)
        }
        AppLogger.shared.log("BACKUP", "恢复完成 sources=+\(addedSources) favorites=+\(addedFavorites) history=+\(addedHistory)")
        return "恢复完成：新增源 \(addedSources) 个、收藏 \(addedFavorites) 条、历史 \(addedHistory) 条，设置已应用。"
    }

    // MARK: - WebDAV 同步

    private static func webdavRequest(settings: AppSettings, method: String) throws -> URLRequest {
        let base = settings.webdavURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, let url = URL(string: base.hasSuffix("/") ? base + "marcomovie-backup.json" : base + "/marcomovie-backup.json") else {
            throw BackupError.message("请先填写 WebDAV 地址（如坚果云 https://dav.jianguoyun.com/dav/MarcoMovie/）")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        let credential = "\(settings.webdavUsername):\(settings.webdavPassword)"
        if let data = credential.data(using: .utf8) {
            request.setValue("Basic \(data.base64EncodedString())", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    static func uploadToWebDAV(store: AppStore) async throws {
        var request = try webdavRequest(settings: store.settings, method: "PUT")
        request.httpBody = try encode(makePayload(store: store))
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw BackupError.message("WebDAV 上传失败（HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)），请检查地址与应用密码。")
        }
        AppLogger.shared.log("BACKUP", "WebDAV 上传成功")
    }

    static func downloadFromWebDAV(store: AppStore) async throws -> BackupPayload {
        let request = try webdavRequest(settings: store.settings, method: "GET")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw BackupError.message("WebDAV 下载失败（HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)），云端可能还没有备份。")
        }
        return try decode(data)
    }
}

enum BackupError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

/// 设置页「备份与同步」区块。
struct BackupSection: View {
    @EnvironmentObject private var store: AppStore
    @State private var exportURL: URL? = nil
    @State private var isImporting = false
    @State private var isWorking = false
    @State private var notice: String? = nil
    @State private var errorMessage: String? = nil

    var body: some View {
        MMFormSection(title: "备份与同步",
                      footer: "备份含源、订阅、收藏、历史与设置。WebDAV 地址/账号在下方填写（坚果云请用应用密码）。") {
            MMActionRow(title: "导出备份文件", systemImage: "square.and.arrow.up") {
                do { exportURL = try BackupManager.exportFile(store: store) }
                catch { errorMessage = error.localizedDescription }
            }
            MMFormDivider(inset: 56)
            MMActionRow(title: "从备份文件恢复", systemImage: "square.and.arrow.down") {
                isImporting = true
            }
            MMFormDivider(inset: 56)
            MMActionRow(title: "上传到 WebDAV", systemImage: "icloud.and.arrow.up",
                        disabled: isWorking) {
                Task { await run { try await BackupManager.uploadToWebDAV(store: store); return "已上传到 WebDAV。" } }
            }
            MMFormDivider(inset: 56)
            MMActionRow(title: "从 WebDAV 恢复", systemImage: "icloud.and.arrow.down",
                        disabled: isWorking) {
                Task { await run {
                    let payload = try await BackupManager.downloadFromWebDAV(store: store)
                    return BackupManager.restore(payload, into: store)
                } }
            }
            if isWorking {
                MMFormDivider(inset: 56)
                HStack(spacing: 10) {
                    ProgressView()
                    Text("处理中…").foregroundColor(MMDesign.textSecondary)
                }
                .mmFormRow()
            }
        }
        .sheet(item: $exportURL) { url in
            ShareSheet(items: [url])
        }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.json]) { result in
            switch result {
            case .success(let url):
                do {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let payload = try BackupManager.decode(Data(contentsOf: url))
                    notice = BackupManager.restore(payload, into: store)
                } catch { errorMessage = "恢复失败：\(error.localizedDescription)" }
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
        .alert("备份", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("好", role: .cancel) { notice = nil }
        } message: { Text(notice ?? "") }
        .alert("出错了", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("好", role: .cancel) { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    private func run(_ work: () async throws -> String) async {
        isWorking = true
        defer { isWorking = false }
        do { notice = try await work() }
        catch { errorMessage = error.localizedDescription }
    }
}

extension URL: @retroactive Identifiable {
    public var id: String { absoluteString }
}

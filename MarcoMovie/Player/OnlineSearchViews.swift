import SwiftUI

/// 在线弹幕搜索（弹弹Play）：关键词搜索 → 命中列表确认 → 拉取渲染。
/// 未配置 AppId/AppSecret 时明确提示去设置填写，并保留本地文件导入入口。
struct DanmakuSearchView: View {
    let episodeTitle: String
    let onLoaded: ([DanmakuItem], DanmakuSearchHit) -> Void
    let onImportFile: () -> Void

    @State private var keyword: String
    @State private var hits: [DanmakuSearchHit] = []
    @State private var isSearching = false
    @State private var loadingId: Int?
    @State private var errorText: String?

    init(keyword: String, episodeTitle: String,
         onLoaded: @escaping ([DanmakuItem], DanmakuSearchHit) -> Void,
         onImportFile: @escaping () -> Void) {
        _keyword = State(initialValue: keyword)
        self.episodeTitle = episodeTitle
        self.onLoaded = onLoaded
        self.onImportFile = onImportFile
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        TextField("片名", text: $keyword)
                            .autocorrectionDisabled()
                            .onSubmit { search() }
                        Button("搜索") { search() }
                            .disabled(isSearching || keyword.isEmpty)
                    }
                    Button {
                        autoLoad()
                    } label: {
                        Label("自动匹配本集弹幕", systemImage: "wand.and.stars")
                    }
                    .disabled(isSearching || loadingId != nil)
                    Button {
                        onImportFile()
                    } label: {
                        Label("导入弹幕文件（XML/JSON）", systemImage: "doc.badge.plus")
                    }
                } footer: {
                    if !DanDanPlayService.isConfigured {
                        Text("尚未配置弹弹Play AppId/AppSecret，请到「设置 → 弹幕与字幕」填写（doc.dandanplay.com 申请）。")
                    } else if let errorText {
                        Text(errorText)
                    }
                }
                if isSearching {
                    HStack { ProgressView(); Text("搜索中…") }
                }
                if !hits.isEmpty {
                    Section("匹配结果（点选加载）") {
                        ForEach(hits) { hit in
                            Button {
                                load(hit)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(hit.animeTitle)
                                            .foregroundColor(MMDesign.textPrimary)
                                        Text(hit.episodeTitle)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if loadingId == hit.id {
                                        ProgressView().scaleEffect(0.8)
                                    } else if hit.episodeNumber == DanDanPlayService.episodeNumber(from: episodeTitle) {
                                        Text("本集")
                                            .font(.caption.weight(.semibold))
                                            .foregroundColor(MMDesign.onInk)
                                            .padding(.horizontal, 8).padding(.vertical, 3)
                                            .background(MMDesign.ink, in: Capsule())
                                    }
                                }
                            }
                            .disabled(loadingId != nil)
                        }
                    }
                }
            }
            .navigationTitle("在线弹幕")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func search() {
        isSearching = true
        errorText = nil
        Task {
            do {
                hits = try await DanDanPlayService.searchEpisodes(keyword: keyword)
                if hits.isEmpty { errorText = "没有匹配结果，换个片名试试" }
            } catch {
                errorText = error.localizedDescription
            }
            isSearching = false
        }
    }

    private func autoLoad() {
        isSearching = true
        errorText = nil
        Task {
            do {
                let (hit, items) = try await DanDanPlayService.autoLoad(
                    keyword: keyword, episodeTitle: episodeTitle)
                onLoaded(items, hit)
            } catch {
                errorText = error.localizedDescription
            }
            isSearching = false
        }
    }

    private func load(_ hit: DanmakuSearchHit) {
        loadingId = hit.id
        errorText = nil
        Task {
            do {
                let items = try await DanDanPlayService.fetchComments(episodeId: hit.id)
                onLoaded(items, hit)
            } catch {
                errorText = error.localizedDescription
            }
            loadingId = nil
        }
    }
}

/// 在线字幕搜索（assrt + OpenSubtitles 双源）：搜索 → 点选下载解析。
struct SubtitleSearchView: View {
    let onLoaded: ([SubtitleCue]) -> Void
    let onImportFile: () -> Void

    @State private var keyword: String
    @State private var hits: [SubtitleSearchHit] = []
    @State private var isSearching = false
    @State private var downloadingId: String?
    @State private var errorText: String?

    init(keyword: String,
         onLoaded: @escaping ([SubtitleCue]) -> Void,
         onImportFile: @escaping () -> Void) {
        _keyword = State(initialValue: keyword)
        self.onLoaded = onLoaded
        self.onImportFile = onImportFile
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        TextField("片名", text: $keyword)
                            .autocorrectionDisabled()
                            .onSubmit { search() }
                        Button("搜索") { search() }
                            .disabled(isSearching || keyword.isEmpty)
                    }
                    Button {
                        onImportFile()
                    } label: {
                        Label("导入字幕文件（SRT/ASS/VTT）", systemImage: "doc.badge.plus")
                    }
                } footer: {
                    if !OnlineSubtitleService.assrtConfigured
                        && !OnlineSubtitleService.openSubtitlesConfigured {
                        Text("尚未配置字幕源，请到「设置 → 弹幕与字幕」填写 assrt Token 或 OpenSubtitles API Key。")
                    } else if let errorText {
                        Text(errorText)
                    }
                }
                if isSearching {
                    HStack { ProgressView(); Text("搜索中…") }
                }
                if !hits.isEmpty {
                    Section("搜索结果（点选下载）") {
                        ForEach(hits) { hit in
                            Button {
                                download(hit)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(hit.title)
                                            .foregroundColor(MMDesign.textPrimary)
                                            .lineLimit(2)
                                        Text("\(hit.provider.rawValue)\(hit.language.isEmpty ? "" : " · \(hit.language)")")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if downloadingId == hit.id {
                                        ProgressView().scaleEffect(0.8)
                                    }
                                }
                            }
                            .disabled(downloadingId != nil)
                        }
                    }
                }
            }
            .navigationTitle("在线字幕")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func search() {
        isSearching = true
        errorText = nil
        Task {
            hits = await OnlineSubtitleService.search(keyword: keyword)
            if hits.isEmpty {
                errorText = "没有结果（确认已配置字幕源，或换个片名）"
            }
            isSearching = false
        }
    }

    private func download(_ hit: SubtitleSearchHit) {
        downloadingId = hit.id
        errorText = nil
        Task {
            do {
                let (data, fileName) = try await OnlineSubtitleService.download(hit)
                let cues = SubtitleParser.parse(data: data, fileName: fileName)
                if cues.isEmpty {
                    errorText = "字幕下载成功但解析为空，换一个试试"
                } else {
                    onLoaded(cues)
                }
            } catch {
                errorText = error.localizedDescription
            }
            downloadingId = nil
        }
    }
}

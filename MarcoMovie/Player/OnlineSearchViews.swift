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
    @Environment(\.dismiss) private var dismiss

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
            MMFormPage(bottomInset: 32) {
                MMFormSection(footer: footerText) {
                    HStack(spacing: 12) {
                        TextField("片名", text: $keyword)
                            .autocorrectionDisabled()
                            .onSubmit { search() }
                        Button("搜索") { search() }
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(MMDesign.textPrimary)
                            .disabled(isSearching || keyword.isEmpty)
                            .opacity(isSearching || keyword.isEmpty ? 0.4 : 1)
                    }
                    .mmFormRow()
                    MMFormDivider(inset: 56)
                    MMActionRow(title: "自动匹配本集弹幕", systemImage: "wand.and.stars",
                                disabled: isSearching || loadingId != nil) { autoLoad() }
                    MMFormDivider(inset: 56)
                    MMActionRow(title: "导入弹幕文件（XML/JSON）", systemImage: "doc.badge.plus") {
                        onImportFile()
                    }
                }
                if isSearching {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("搜索中…").foregroundColor(MMDesign.textSecondary)
                    }
                    .font(.system(size: 15))
                    .padding(.leading, 4)
                }
                if !hits.isEmpty {
                    MMFormSection(title: "匹配结果（点选加载）") {
                        ForEach(Array(hits.enumerated()), id: \.element.id) { index, hit in
                            if index > 0 { MMFormDivider() }
                            Button { load(hit) } label: {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(hit.animeTitle)
                                            .font(.system(size: 15))
                                            .foregroundColor(MMDesign.textPrimary)
                                            .multilineTextAlignment(.leading)
                                        Text(hit.episodeTitle)
                                            .font(.system(size: 12.5))
                                            .foregroundColor(MMDesign.textSecondary)
                                            .multilineTextAlignment(.leading)
                                    }
                                    Spacer(minLength: 12)
                                    if loadingId == hit.id {
                                        ProgressView().scaleEffect(0.8)
                                    } else if hit.episodeNumber == DanDanPlayService.episodeNumber(from: episodeTitle) {
                                        Text("本集")
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundColor(MMDesign.onInk)
                                            .padding(.horizontal, 8).padding(.vertical, 3)
                                            .background(MMDesign.ink, in: Capsule())
                                    }
                                }
                                .mmFormRow()
                                .padding(.vertical, 6)
                            }
                            .buttonStyle(MMPressStyle(scale: 0.99))
                            .disabled(loadingId != nil)
                        }
                    }
                }
            }
            .navigationTitle("在线弹幕")
            .mmNavigationBar()
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private var footerText: String? {
        if let errorText { return errorText }
        if !DanDanPlayService.isConfigured {
            return "尚未配置弹弹Play AppId/AppSecret，请到「设置 → 弹幕与字幕」填写（doc.dandanplay.com 申请）。"
        }
        return nil
    }

    private func search() {
        // 空/纯空白回车提交给明确反馈（T3 同口径），不发空请求。
        guard !AggregateSearchProgress.isEmptyKeyword(keyword) else {
            errorText = "请输入片名再搜索"
            return
        }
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
    @Environment(\.dismiss) private var dismiss

    init(keyword: String,
         onLoaded: @escaping ([SubtitleCue]) -> Void,
         onImportFile: @escaping () -> Void) {
        _keyword = State(initialValue: keyword)
        self.onLoaded = onLoaded
        self.onImportFile = onImportFile
    }

    var body: some View {
        NavigationStack {
            MMFormPage(bottomInset: 32) {
                MMFormSection(footer: footerText) {
                    HStack(spacing: 12) {
                        TextField("片名", text: $keyword)
                            .autocorrectionDisabled()
                            .onSubmit { search() }
                        Button("搜索") { search() }
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(MMDesign.textPrimary)
                            .disabled(isSearching || keyword.isEmpty)
                            .opacity(isSearching || keyword.isEmpty ? 0.4 : 1)
                    }
                    .mmFormRow()
                    MMFormDivider(inset: 56)
                    MMActionRow(title: "导入字幕文件（SRT/ASS/VTT）", systemImage: "doc.badge.plus") {
                        onImportFile()
                    }
                }
                if isSearching {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("搜索中…").foregroundColor(MMDesign.textSecondary)
                    }
                    .font(.system(size: 15))
                    .padding(.leading, 4)
                }
                if !hits.isEmpty {
                    MMFormSection(title: "搜索结果（点选下载）") {
                        ForEach(Array(hits.enumerated()), id: \.element.id) { index, hit in
                            if index > 0 { MMFormDivider() }
                            Button { download(hit) } label: {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(hit.title)
                                            .font(.system(size: 15))
                                            .foregroundColor(MMDesign.textPrimary)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                        Text("\(hit.provider.rawValue)\(hit.language.isEmpty ? "" : " · \(hit.language)")")
                                            .font(.system(size: 12.5))
                                            .foregroundColor(MMDesign.textSecondary)
                                    }
                                    Spacer(minLength: 12)
                                    if downloadingId == hit.id {
                                        ProgressView().scaleEffect(0.8)
                                    }
                                }
                                .mmFormRow()
                                .padding(.vertical, 6)
                            }
                            .buttonStyle(MMPressStyle(scale: 0.99))
                            .disabled(downloadingId != nil)
                        }
                    }
                }
            }
            .navigationTitle("在线字幕")
            .mmNavigationBar()
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private var footerText: String? {
        if let errorText { return errorText }
        if !OnlineSubtitleService.assrtConfigured
            && !OnlineSubtitleService.openSubtitlesConfigured {
            return "尚未配置字幕源，请到「设置 → 弹幕与字幕」填写 assrt Token 或 OpenSubtitles API Key。"
        }
        return nil
    }

    private func search() {
        // 空/纯空白回车提交给明确反馈（T3 同口径），不发空请求。
        guard !AggregateSearchProgress.isEmptyKeyword(keyword) else {
            errorText = "请输入片名再搜索"
            return
        }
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

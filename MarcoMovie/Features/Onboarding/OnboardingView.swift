import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 首次启动引导（对齐安卓无源空状态）：欢迎 + 不内置资源说明 + 导入方式选择。
/// D4 极简毛玻璃：黑白灰、20pt 边距、8pt 节奏、玻璃卡片、墨色主按钮。
struct OnboardingView: View {
    @EnvironmentObject private var store: AppStore
    var onFinish: () -> Void

    @State private var showPasteImport = false
    @State private var showScanner = false
    @State private var showFileImporter = false
    @State private var clipboardURL: String? = nil
    @State private var isImportingClipboard = false
    @State private var errorMessage: String? = nil
    @State private var noticeMessage: String? = nil
    @State private var pendingFinishAfterNotice = false
    @ScaledMetric(relativeTo: .largeTitle) private var welcomeIconSize: CGFloat = 44

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Spacer(minLength: 24)
                Image(systemName: "play.rectangle.on.rectangle")
                    .font(.system(size: min(welcomeIconSize, 64), weight: .light))
                    .foregroundColor(MMDesign.textPrimary)
                    .accessibilityHidden(true)
                MMBlurRevealText(text: "欢迎使用\n缤果TV")
                    .padding(.top, 24)
                Text("缤果TV 不内置任何影视资源，片源由你自己导入。导入订阅后即可浏览、搜索和播放；也可以先跳过，看看推荐榜单。")
                    .font(.subheadline)
                    .lineSpacing(4)
                    .foregroundColor(MMDesign.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 14)

                if clipboardURL != nil {
                    clipboardBanner.padding(.top, 28)
                }

                VStack(spacing: 12) {
                    optionRow(icon: "link", title: "粘贴订阅链接",
                              subtitle: "TVBox / CatVod 风格配置地址") {
                        showPasteImport = true
                    }
                    .mmStaggerAppear(index: 0)
                    optionRow(icon: "qrcode.viewfinder", title: "扫码导入",
                              subtitle: "扫描订阅地址二维码") {
                        showScanner = true
                    }
                    .mmStaggerAppear(index: 1)
                    optionRow(icon: "folder", title: "本地文件",
                              subtitle: "导入手机里的配置文件") {
                        showFileImporter = true
                    }
                    .mmStaggerAppear(index: 2)
                }
                .padding(.top, 32)

                Button { finish() } label: {
                    Text("开始使用")
                        .font(.callout.weight(.semibold))
                        .foregroundColor(MMDesign.onInk)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .frame(minHeight: 54)
                        .background(MMDesign.ink, in: Capsule())
                        .contentShape(Capsule())
                        .mmShine(cornerRadius: 27)
                }
                .buttonStyle(MMPressStyle(scale: 0.98))
                .accessibilityLabel("开始使用")
                .accessibilityHint("进入首页，可稍后再导入片源")
                .mmStaggerAppear(index: 3)
                .padding(.top, 28)

                Button { finish() } label: {
                    Text("跳过导入，先看看")
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(MMDesign.textSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .frame(minHeight: 44)
                        .contentShape(Capsule())
                }
                .buttonStyle(MMPressStyle(scale: 0.98))
                .frame(maxWidth: .infinity)
                .padding(.top, 8)
                Spacer(minLength: 24)
            }
            .padding(.horizontal, MMDesign.Space.page)
            .mmReadableContentWidth(regularMaxWidth: MMDesign.Layout.onboardingContentMaxWidth)
        }
        .mmPageBackground()
        .overlay {
            if isImportingClipboard {
                ZStack {
                    Color.black.opacity(0.32).ignoresSafeArea()
                    VStack(spacing: 12) {
                        ProgressView().tint(.white).scaleEffect(1.2)
                        Text("正在导入订阅配置…")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 18)
                    .mmPlayerGlass(radius: 18)
                }
            }
        }
        .onAppear {
            // 延后到首帧渲染后再读系统剪贴板，避免冷启动首帧阻塞在 UIPasteboard IPC。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                detectClipboard()
            }
        }
        .sheet(isPresented: $showPasteImport) {
            SubscriptionImportView(initialURL: clipboardURL ?? "",
                                   onImported: { finish() })
                .environmentObject(store)
        }
        .sheet(isPresented: $showScanner) {
            QRScannerView { text in
                Task { await importURL(text) }
            }
        }
        .fileImporter(isPresented: $showFileImporter,
                      allowedContentTypes: [.json, .plainText, .data]) { result in
            handleFile(result)
        }
        .alert("导入失败", isPresented: errorBinding) {
            Button("好", role: .cancel) { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
        .alert("完成", isPresented: noticeBinding) {
            Button("好", role: .cancel) {
                noticeMessage = nil
                if pendingFinishAfterNotice {
                    pendingFinishAfterNotice = false
                    finish()
                }
            }
        } message: { Text(noticeMessage ?? "") }
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
    }
    private var noticeBinding: Binding<Bool> {
        Binding(get: { noticeMessage != nil }, set: { if !$0 { noticeMessage = nil } })
    }

    private func optionRow(icon: String, title: String, subtitle: String,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.title3.weight(.medium))
                    .foregroundColor(MMDesign.textPrimary)
                    .frame(width: 44, height: 44)
                    .mmGlass(radius: 22)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.callout.weight(.semibold))
                        .foregroundColor(MMDesign.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundColor(MMDesign.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundColor(MMDesign.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(16)
            .frame(minHeight: 44)
            .mmCard()
            .contentShape(RoundedRectangle(cornerRadius: MMDesign.Radius.card, style: .continuous))
        }
        .buttonStyle(MMPressStyle(scale: 0.98))
        .accessibilityLabel(title)
        .accessibilityHint(subtitle)
    }

    private var clipboardBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "doc.on.clipboard")
                .font(.callout.weight(.medium))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("检测到剪贴板链接")
                    .font(.subheadline.weight(.semibold))
                Text(SensitiveDataRedactor.displayHost(for: clipboardURL))
                    .font(.caption)
                    .foregroundColor(MMDesign.textSecondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            Spacer()
            Button {
                Task { await importURL(clipboardURL ?? "") }
            } label: {
                if isImportingClipboard {
                    ProgressView().frame(minWidth: 76, minHeight: 44)
                } else {
                    Text("一键导入")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(MMDesign.onInk)
                        .padding(.horizontal, 14)
                        .frame(minWidth: 76, minHeight: 44)
                        .background(MMDesign.ink, in: Capsule())
                        .contentShape(Capsule())
                }
            }
            .disabled(isImportingClipboard)
            .accessibilityLabel(isImportingClipboard ? "正在导入剪贴板链接" : "一键导入剪贴板链接")
        }
        .foregroundColor(MMDesign.textPrimary)
        .padding(16)
        .mmGlass(radius: MMDesign.Radius.card)
    }

    // MARK: - 剪贴板 / 导入

    /// 只用 hasURLs 探测，不读内容，避免无谓触发粘贴提示；
    /// 确认是链接后再读字符串校验形态。
    private func detectClipboard() {
        guard UIPasteboard.general.hasURLs || UIPasteboard.general.hasStrings else { return }
        guard let text = UIPasteboard.general.string?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              Self.looksLikeSubscriptionURL(text) else { return }
        clipboardURL = text
    }

    static func looksLikeSubscriptionURL(_ text: String) -> Bool {
        guard text.count < 2048, !text.contains(" "),
              let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else { return false }
        return true
    }

    private func importURL(_ text: String) async {
        let urlString = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.looksLikeSubscriptionURL(urlString) else {
            errorMessage = "这不像一个订阅链接。"
            return
        }
        isImportingClipboard = true
        defer { isImportingClipboard = false }
        do {
            let result = try await SubscriptionImportHelper.importURL(urlString, store: store)
            if !result.noticeSuffix.isEmpty {
                pendingFinishAfterNotice = true
                noticeMessage = "导入成功，共 \(result.siteCount) 个源。" + result.noticeSuffix
            } else {
                finish()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func handleFile(_ result: Result<URL, Error>) {
        switch result {
        case .failure(let error):
            errorMessage = error.localizedDescription
        case .success(let url):
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                guard let text = String(data: data, encoding: .utf8) else {
                    errorMessage = "文件不是 UTF-8 文本配置。"
                    return
                }
                let result = try SubscriptionImportHelper.importText(
                    text, name: url.deletingPathExtension().lastPathComponent, store: store)
                if !result.noticeSuffix.isEmpty {
                    pendingFinishAfterNotice = true
                    noticeMessage = "导入成功，共 \(result.siteCount) 个源。" + result.noticeSuffix
                } else {
                    finish()
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func finish() {
        var settings = store.settings
        settings.hasCompletedOnboarding = true
        store.saveSettings(settings)
        onFinish()
    }
}

/// 订阅导入结果：源数量 + 直播导入/跳过项提示（不能静默丢弃）。
struct SubscriptionImportResult {
    var siteCount: Int
    var noticeSuffix: String
}

/// 订阅导入共享逻辑（引导页/剪贴板/本地文件/源管理共用落库路径）。
enum SubscriptionImportHelper {
    @MainActor
    static func importURL(_ urlString: String, store: AppStore) async throws -> SubscriptionImportResult {
        let existing = store.subscriptions.first { $0.url == urlString }
        let subscriptionId = existing?.id ?? UUID()
        let parsed = try await SubscriptionImporter.fetch(urlString: urlString,
                                                          subscriptionId: subscriptionId)
        let host = URL(string: urlString)?.host ?? "订阅"
        let record = SubscriptionRecord(
            id: subscriptionId, url: urlString,
            name: existing?.name ?? host,
            spiderJar: parsed.spiderJar,
            siteCount: parsed.sites.count,
            updatedAt: Date(),
            createdAt: existing?.createdAt ?? Date())
        store.applySubscription(record, parsed: parsed)
        CspEngine.prewarm(sources: parsed.sites)
        return SubscriptionImportResult(siteCount: parsed.sites.count,
                                        noticeSuffix: parsed.noticeSuffix)
    }

    @MainActor
    static func importText(_ text: String, name: String, store: AppStore) throws -> SubscriptionImportResult {
        let subscriptionId = UUID()
        let parsed = try SubscriptionParser.parse(text: text, baseURL: nil,
                                                  subscriptionId: subscriptionId)
        let record = SubscriptionRecord(
            id: subscriptionId, url: "file://\(name)",
            name: name.isEmpty ? "本地配置" : name,
            spiderJar: parsed.spiderJar,
            siteCount: parsed.sites.count,
            updatedAt: Date(), createdAt: Date())
        store.applySubscription(record, parsed: parsed)
        CspEngine.prewarm(sources: parsed.sites)
        return SubscriptionImportResult(siteCount: parsed.sites.count,
                                        noticeSuffix: parsed.noticeSuffix)
    }
}

// MARK: - 无源首页推荐榜单

/// 无源时首页展示：今日首推大卡 + 各榜单横滑行。
/// 点条目：已导入源则全站搜索该片；无源引导导入。
struct HomeRecommendationsView: View {
    @EnvironmentObject private var store: AppStore
    var onImportTap: () -> Void

    @State private var sections: [RecommendationSection] = HomeRecommendationsView.cachedSections
    @State private var isLoading = HomeRecommendationsView.cachedSections.isEmpty
    /// 进程级缓存：深/浅切换重建视图时不重新拉榜单、不闪空状态。
    private static var cachedSections: [RecommendationSection] = []
    @State private var searchTitle: String? = nil
    @State private var showImportGuide = false
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @ScaledMetric(relativeTo: .body) private var posterWidth: CGFloat = 108

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if isLoading {
                MMSkeletonGrid().padding(.top, 24)
            } else if sections.isEmpty {
                EmptyStateView(
                    title: "尚未导入片源配置",
                    message: "可先导入订阅源或查看推荐榜单",
                    systemImage: "antenna.radiowaves.left.and.right")
                    .frame(minHeight: 280)
            } else {
                ForEach(sections) { section in
                    SectionHeader(title: section.title)
                        .padding(.top, 30)
                        .padding(.bottom, 14)
                    if section.id == "today", let hero = section.items.first {
                        heroCard(hero)
                        posterRow(Array(section.items.dropFirst()))
                            .padding(.top, 14)
                    } else {
                        posterRow(section.items)
                    }
                }
            }
        }
        .task {
            switch RecommendationService.cachedSections() {
            case .fresh(let cached) where !cached.isEmpty:
                sections = cached
                Self.cachedSections = cached
                isLoading = false
                return
            case .stale(let cached) where !cached.isEmpty:
                sections = cached
                Self.cachedSections = cached
                isLoading = false
                let refreshed = await RecommendationService.fetchSections(forceRefresh: true)
                if !refreshed.isEmpty {
                    sections = refreshed
                    Self.cachedSections = refreshed
                }
                return
            default:
                if sections.isEmpty {
                    let fetched = await RecommendationService.fetchSections()
                    if !fetched.isEmpty {
                        sections = fetched
                        Self.cachedSections = fetched
                    }
                }
                isLoading = false
            }
        }
        .background(
            NavigationLink(
                destination: SearchView(initialKeyword: searchTitle ?? "", embedded: true),
                isActive: Binding(get: { searchTitle != nil },
                                  set: { if !$0 { searchTitle = nil } })
            ) { EmptyView() }
            .hidden()
        )
        .alert("先导入片源", isPresented: $showImportGuide) {
            Button("去导入") { onImportTap() }
            Button("先看看", role: .cancel) {}
        } message: {
            Text("尚未导入片源配置，可先导入订阅源或查看推荐榜单。导入后就能搜这部片了。")
        }
    }

    private func tap(_ item: RecommendationItem) {
        if store.sources.isEmpty {
            showImportGuide = true
        } else {
            searchTitle = item.title
        }
    }

    private func heroCard(_ item: RecommendationItem) -> some View {
        Button { tap(item) } label: {
            ZStack(alignment: .bottomLeading) {
                PosterView(urlString: item.posterURL, fillFrame: true, maxPixel: 960)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: horizontalSizeClass == .regular ? 300 : 220)
                    .clipped()
                LinearGradient(colors: [.clear, .black.opacity(0.72)],
                               startPoint: .center, endPoint: .bottom)
                VStack(alignment: .leading, spacing: 4) {
                    if let rating = item.rating, rating > 0 {
                        Text(String(format: "★ %.1f", rating))
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.white.opacity(0.85))
                    }
                    Text(item.title)
                        .font(.title2.weight(.bold))
                        .tracking(-0.5)
                        .foregroundColor(.white)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    if let overview = item.overview, !overview.isEmpty {
                        Text(overview)
                            .font(.footnote)
                            .foregroundColor(.white.opacity(0.85))
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(18)
            }
            .clipShape(RoundedRectangle(cornerRadius: MMDesign.Radius.card))
            .padding(.horizontal, MMDesign.Space.page)
        }
        .buttonStyle(MMPressStyle(scale: 0.98))
        .accessibilityLabel(recommendationAccessibilityLabel(item))
        .accessibilityHint(store.sources.isEmpty ? "先导入片源" : "搜索这部片")
    }

    private func posterRow(_ items: [RecommendationItem]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(items) { item in
                    Button { tap(item) } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            PosterView(urlString: item.posterURL, fillFrame: true, maxPixel: 360)
                                .frame(width: recommendationPosterWidth,
                                       height: recommendationPosterWidth * 152 / 108)
                                .clipShape(RoundedRectangle(cornerRadius: MMDesign.Radius.poster))
                                .accessibilityHidden(true)
                            Text(item.title)
                                .font(.footnote.weight(.semibold))
                                .foregroundColor(MMDesign.textPrimary)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(metaText(item))
                                .font(.caption)
                                .foregroundColor(MMDesign.textSecondary)
                                .lineLimit(2)
                        }
                        .frame(width: recommendationPosterWidth, alignment: .leading)
                    }
                    .buttonStyle(MMPressStyle(scale: 0.97))
                    .accessibilityLabel(recommendationAccessibilityLabel(item))
                    .accessibilityHint(store.sources.isEmpty ? "先导入片源" : "搜索这部片")
                }
            }
            .padding(.horizontal, MMDesign.Space.page)
        }
    }

    private var recommendationPosterWidth: CGFloat {
        min(posterWidth, horizontalSizeClass == .regular ? 168 : 140)
    }

    private func recommendationAccessibilityLabel(_ item: RecommendationItem) -> String {
        var parts = [item.title]
        let meta = metaText(item)
        if !meta.isEmpty { parts.append(meta) }
        if let overview = item.overview, !overview.isEmpty { parts.append(overview) }
        return parts.joined(separator: "，")
    }

    private func metaText(_ item: RecommendationItem) -> String {
        var parts: [String] = []
        if let rating = item.rating, rating > 0 {
            parts.append(String(format: "★ %.1f", rating))
        }
        if let year = item.year, !year.isEmpty { parts.append(year) }
        return parts.joined(separator: " · ")
    }
}

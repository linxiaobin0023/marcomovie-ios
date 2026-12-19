import SwiftUI
import UIKit

/// 首页：当前源分类横滑 + 海报网格 + 下拉刷新；无源时引导添加。
struct HomeView: View {
    @EnvironmentObject private var store: AppStore

    @State private var categories: [MediaCategory] = []
    @State private var homeItems: [MediaItem] = []
    @State private var items: [MediaItem] = []
    @State private var selectedCategoryId: String? = nil // nil = 推荐
    @State private var isLoading = false
    @State private var errorMessage: String? = nil
    @State private var clipboardURL: String? = nil
    @State private var showImport = false
    @State private var isImportingClipboard = false
    @State private var showAIRecommend = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    greetingHeader
                    searchBar
                    if AIService.isEnabled {
                        aiEntry
                    }
                    if !store.history.isEmpty {
                        SectionHeader(title: "接着看", subtitle: "全部")
                            .padding(.top, 30)
                            .padding(.bottom, 14)
                        continueRow
                    }
                    if store.currentSource == nil {
                        // 无源空状态对齐安卓：文案 + 导入入口 + 推荐榜单
                        VStack(alignment: .leading, spacing: 0) {
                            Text("尚未导入片源配置，可先导入订阅源或查看推荐榜单")
                                .font(.system(size: 14))
                                .foregroundColor(MMDesign.textSecondary)
                                .padding(.horizontal, MMDesign.Space.page)
                                .padding(.top, 28)
                            if clipboardURL != nil {
                                clipboardBanner
                                    .padding(.horizontal, MMDesign.Space.page)
                                    .padding(.top, 16)
                            }
                            Button { showImport = true } label: {
                                Text("导入订阅源")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundColor(MMDesign.onInk)
                                    .frame(height: 46)
                                    .padding(.horizontal, 28)
                                    .background(MMDesign.ink)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(MMPressStyle(scale: 0.98))
                            .padding(.horizontal, MMDesign.Space.page)
                            .padding(.top, 16)
                        }
                        HomeRecommendationsView { showImport = true }
                    } else {
                        SectionHeader(title: "为你挑的", subtitle: "换一批")
                            .padding(.top, 30)
                            .padding(.bottom, 14)
                        categoryBar
                        if isLoading && items.isEmpty {
                            MMSkeletonGrid().padding(.top, 18)
                                .transition(.opacity)
                        } else if items.isEmpty {
                            EmptyStateView(title: "暂无内容",
                                           message: "当前源没有返回条目，下拉刷新重试。",
                                           systemImage: "film")
                                .frame(minHeight: 300)
                        } else if let source = store.currentSource {
                            MediaGrid(items: items) { item in
                                DetailView(item: item, source: source)
                            }
                            .padding(.top, 18)
                            .transition(.opacity)
                        }
                    }
                }
                .animation(MMDesign.Motion.fade, value: isLoading)
                .animation(MMDesign.Motion.fade, value: items.isEmpty)
                .padding(.bottom, 110)
            }
            .refreshable { await reload() }
            .navigationBarHidden(true)
            .mmPageBackground()
            .alert("出错了", isPresented: errorBinding) {
                Button("好", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .task(id: store.currentSourceId) { await reload() }
            .onAppear { detectClipboard() }
            .sheet(isPresented: $showAIRecommend) {
                AIRecommendView().environmentObject(store)
            }
            .sheet(isPresented: $showImport) {
                SubscriptionImportView(initialURL: clipboardURL ?? "")
                    .environmentObject(store)
            }
        }
    }

    // MARK: - D4 头部：对话问候 + 玻璃搜索

    private var greetingText: String {
        let hour = Calendar.current.component(.hour, from: Date())
        let weekday = ["周日","周一","周二","周三","周四","周五","周六"][
            Calendar.current.component(.weekday, from: Date()) - 1]
        let period = hour < 6 ? "夜里" : hour < 12 ? "上午" : hour < 18 ? "下午" : "晚上"
        return "\(weekday)\(period)"
    }

    private var greetingTitle: String {
        let hour = Calendar.current.component(.hour, from: Date())
        return hour < 6 ? "还没睡，看点什么？" : hour < 18 ? "今天想看点什么？" : "今晚想看点什么？"
    }

    private var greetingHeader: some View {
        HStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 4) {
                Text(greetingText)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(MMDesign.textTertiary)
                Text(greetingTitle)
                    .font(MMDesign.Typography.greeting)
                    .tracking(-0.8)
                    .foregroundColor(MMDesign.textPrimary)
            }
            Spacer()
            NavigationLink { SourceListView() } label: {
                Image(systemName: "bell")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundColor(MMDesign.textPrimary)
                    .frame(width: 42, height: 42)
                    .mmGlass(radius: 21)
            }
            .buttonStyle(MMPressStyle(scale: 0.92))
        }
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.top, 26)
    }

    private var searchBar: some View {
        NavigationLink { SearchView() } label: {
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 16, weight: .medium))
                Text("搜片名、演员")
                    .font(.system(size: 15))
                Spacer()
                if let source = store.currentSource {
                    HStack(spacing: 6) {
                        Circle().fill(MMDesign.success).frame(width: 6, height: 6)
                        Text(source.name)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(MMDesign.textSecondary)
                            .lineLimit(1)
                    }
                }
            }
            .foregroundColor(MMDesign.textTertiary)
            .frame(height: 50)
            .padding(.horizontal, 18)
            .mmGlass(radius: 25)
        }
        .buttonStyle(MMPressStyle(scale: 0.98))
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.top, 20)
    }

    // MARK: - AI 挑片入口（配置了 Key 才出现）

    private var aiEntry: some View {
        Button { showAIRecommend = true } label: {
            HStack(spacing: 12) {
                Image(systemName: "sparkles")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundColor(MMDesign.textPrimary)
                    .frame(width: 42, height: 42)
                    .mmGlass(radius: 21)
                VStack(alignment: .leading, spacing: 2) {
                    Text("AI 挑片")
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundColor(MMDesign.textPrimary)
                    Text("说说想看什么，我结合你的口味挑")
                        .font(.system(size: 12.5))
                        .foregroundColor(MMDesign.textTertiary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(MMDesign.textTertiary)
            }
            .padding(14)
            .mmGlass(radius: MMDesign.Radius.card)
        }
        .buttonStyle(MMPressStyle(scale: 0.98))
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.top, 14)
    }

    // MARK: - 接着看

    private var continueRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(Array(store.history.prefix(6))) { record in
                    if let source = store.sources.first(where: { $0.id == record.sourceId }) {
                        NavigationLink {
                            DetailView(item: record.item, source: source)
                        } label: {
                            continueCard(record)
                        }
                        .buttonStyle(MMPressStyle(scale: 0.98))
                    }
                }
            }
            .padding(.horizontal, MMDesign.Space.page)
        }
    }

    private func continueCard(_ record: HistoryRecord) -> some View {
        let progress = record.durationSeconds > 0
            ? min(max(record.positionSeconds / record.durationSeconds, 0), 1) : 0
        let remaining = max(record.durationSeconds - record.positionSeconds, 0)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                PosterView(urlString: record.item.posterURL, fillFrame: true)
                    .frame(width: 118, height: 72)
                    .clipShape(RoundedRectangle(cornerRadius: MMDesign.Radius.thumb))
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.item.title)
                        .font(.system(size: 16.5, weight: .semibold))
                        .tracking(-0.25)
                        .foregroundColor(MMDesign.textPrimary)
                        .lineLimit(1)
                    Text(record.episodeTitle)
                        .font(.system(size: 13))
                        .foregroundColor(MMDesign.textTertiary)
                    if remaining > 60 {
                        Text("还剩 \(Int(remaining / 60)) 分钟")
                            .font(.system(size: 13))
                            .foregroundColor(MMDesign.textTertiary)
                    }
                }
                Spacer(minLength: 0)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(MMDesign.bgSubtle)
                    Capsule().fill(MMDesign.ink)
                        .frame(width: geo.size.width * progress)
                }
            }
            .frame(height: 4)
            .padding(.top, 14)
        }
        .padding(14)
        .frame(width: 312)
        .mmCard()
    }

    // MARK: - 剪贴板一键导入

    private var clipboardBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "doc.on.clipboard")
                .font(.system(size: 16, weight: .medium))
            VStack(alignment: .leading, spacing: 2) {
                Text("检测到剪贴板链接")
                    .font(.system(size: 14, weight: .semibold))
                Text(clipboardURL ?? "")
                    .font(.system(size: 12.5))
                    .foregroundColor(MMDesign.textTertiary)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                Task { await importClipboard() }
            } label: {
                if isImportingClipboard {
                    ProgressView().frame(width: 64, height: 34)
                } else {
                    Text("一键导入")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(MMDesign.onInk)
                        .frame(width: 76, height: 34)
                        .background(MMDesign.ink)
                        .clipShape(Capsule())
                }
            }
            .disabled(isImportingClipboard)
        }
        .foregroundColor(MMDesign.textPrimary)
        .padding(16)
        .mmGlass(radius: MMDesign.Radius.card)
    }

    private func detectClipboard() {
        guard store.currentSource == nil,
              UIPasteboard.general.hasURLs || UIPasteboard.general.hasStrings,
              let text = UIPasteboard.general.string?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              OnboardingView.looksLikeSubscriptionURL(text),
              !store.subscriptions.contains(where: { $0.url == text })
        else { return }
        clipboardURL = text
    }

    private func importClipboard() async {
        guard let url = clipboardURL else { return }
        isImportingClipboard = true
        defer { isImportingClipboard = false }
        do {
            _ = try await SubscriptionImportHelper.importURL(url, store: store)
            clipboardURL = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } })
    }

    // MARK: - 分类横滑

    private var categoryBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.spacingS) {
                chip(title: "推荐", isSelected: selectedCategoryId == nil) {
                    selectedCategoryId = nil
                    items = homeItems
                }
                ForEach(categories) { category in
                    chip(title: category.name, isSelected: selectedCategoryId == category.id) {
                        Task { await loadCategory(category) }
                    }
                }
            }
            .padding(.horizontal, MMDesign.Space.page)
        }
    }

    private func chip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        MMChip(title: title, isSelected: isSelected, action: action)
    }

    // MARK: - 数据加载

    private func reload() async {
        guard let source = store.currentSource else {
            categories = []
            homeItems = []
            items = []
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            let engine = EngineRegistry.shared.engine(for: source)
            let result = try await engine.home(config: source)
            categories = result.categories
            homeItems = result.items
            selectedCategoryId = nil
            items = result.items
            AppLogger.shared.log("HOME", "源 \(source.name) 首页加载完成: 分类 \(result.categories.count) / 条目 \(result.items.count)")
        } catch {
            AppLogger.shared.log("HOME", "源 \(source.name) 首页加载失败: \(error.localizedDescription)")
            errorMessage = error.localizedDescription
        }
    }

    private func loadCategory(_ category: MediaCategory) async {
        guard let source = store.currentSource else { return }
        selectedCategoryId = category.id
        isLoading = true
        defer { isLoading = false }
        do {
            let engine = EngineRegistry.shared.engine(for: source)
            items = try await engine.category(config: source, categoryId: category.id, page: 1)
        } catch {
            AppLogger.shared.log("HOME", "分类 \(category.name) 加载失败: \(error.localizedDescription)")
            errorMessage = error.localizedDescription
        }
    }
}

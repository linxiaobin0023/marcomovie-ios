import SwiftUI

// MARK: - HGhubX v1 插件源专属页面：账号中心 / 专题 / 作者 / 评论
//
// 仅当前源为插件源时出现（我的页入口 + 详情页作者/评论入口）。
// 账号表单由 manifest.account 声明驱动，宿主不记录密码；
// 未登录态可完整浏览表单与专题/作者/评论，登录后解锁云收藏/历史与付费集。

/// 插件源中心：账号状态 + 专题/作者入口。
struct HGPluginHubView: View {
    let source: SourceConfig
    @State private var currentUser: HGPluginUser?
    @State private var spec: HGAccountSpec?

    var body: some View {
        MMFormPage {
            accountSection
            discoverSection
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .navigationTitle("插件源")
        .mmNavigationBar()
        .task { await loadState() }
    }

    private func loadState() async {
        spec = HGPluginService.shared.accountSpec(config: source)
        currentUser = HGPluginService.shared.cachedUser(config: source)
        if currentUser != nil,
           let refreshed = await HGPluginService.shared.me(config: source) {
            currentUser = refreshed
        }
    }

    @ViewBuilder
    private var accountSection: some View {
        MMFormSection(title: source.name) {
            if let currentUser {
                HGLoggedInRows(source: source, user: currentUser,
                               spec: spec, currentUser: $currentUser)
            } else if spec != nil {
                MMNavRow(title: "登录 / 注册", systemImage: "person.crop.circle",
                         value: "未登录") {
                    HGAccountFormView(source: source) { loggedIn in
                        currentUser = loggedIn
                    }
                }
            } else {
                Text("该插件源未声明账号能力")
                    .foregroundColor(MMDesign.textSecondary)
                    .mmFormRow()
            }
        }
    }

    private var discoverSection: some View {
        MMFormSection(title: "发现") {
            MMNavRow(title: "专题合集", systemImage: "square.stack.3d.up") {
                HGTopicsView(source: source)
            }
            MMFormDivider(inset: 56)
            MMNavRow(title: "热门作者", systemImage: "person.2") {
                HGAuthorsView(source: source)
            }
        }
    }
}

private struct HGLoggedInRows: View {
    let source: SourceConfig
    let user: HGPluginUser
    let spec: HGAccountSpec?
    @Binding var currentUser: HGPluginUser?

    var body: some View {
        HStack(spacing: 12) {
            avatarCircle(name: user.displayName)
            VStack(alignment: .leading, spacing: 2) {
                Text(user.displayName)
                    .font(.system(.callout, weight: .semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(user.username.isEmpty ? "已登录" : "@\(user.username) · 已登录")
                    .font(.system(.footnote))
                    .foregroundColor(MMDesign.textSecondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            Spacer()
        }
        .mmFormRow()
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(user.displayName)，已登录")
        if spec?.features["favorites"] == true {
            MMFormDivider(inset: 56)
            MMNavRow(title: "云收藏", systemImage: "heart") {
                HGAccountItemsView(source: source, method: "accountFavorites",
                                   title: "云收藏")
            }
        }
        if spec?.features["history"] == true {
            MMFormDivider(inset: 56)
            MMNavRow(title: "云历史", systemImage: "clock.arrow.circlepath") {
                HGAccountItemsView(source: source, method: "accountHistory",
                                   title: "云历史")
            }
        }
        MMFormDivider(inset: 56)
        MMActionRow(title: "退出登录", systemImage: "rectangle.portrait.and.arrow.right") {
            Task {
                await HGPluginService.shared.logout(config: source)
                currentUser = nil
            }
        }
    }
}

private func avatarCircle(name: String) -> some View {
    Text(String(name.prefix(1)))
        .font(.system(.headline, weight: .semibold))
        .foregroundColor(MMDesign.onInk)
        .frame(width: 44, height: 44)
        .background(MMDesign.ink)
        .clipShape(Circle())
}

/// 声明式登录/注册表单（manifest.account.fields 驱动）。
struct HGAccountFormView: View {
    let source: SourceConfig
    var onLoggedIn: (HGPluginUser) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss

    @State private var spec: HGAccountSpec?
    @State private var isRegister = false
    @State private var values: [String: String] = [:]
    @State private var isWorking = false
    @State private var errorMessage: String?

    private var fields: [HGAccountField] {
        guard let spec else { return [] }
        return isRegister ? spec.registerFields : spec.loginFields
    }

    var body: some View {
        MMFormPage(bottomInset: 32) {
            if let spec, spec.loginEnabled, spec.registerEnabled {
                MMSegmented(options: [(value: false, title: "登录"),
                                      (value: true, title: "注册")],
                            selection: $isRegister)
            }
            MMFormSection(
                title: isRegister ? "注册账号" : "登录账号",
                footer: isRegister ? spec?.registerNotice
                    : "账号由插件源站校验，密码只透传给源站，宿主不记录。登录后可看云收藏/云历史与付费集。") {
                ForEach(Array(fields.enumerated()), id: \.element.id) { index, field in
                    if index > 0 { MMFormDivider() }
                    fieldRow(field)
                }
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.system(.footnote))
                    .foregroundColor(MMDesign.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
                    .accessibilityLabel("提交失败，\(errorMessage)")
            }
            Button {
                Task { await submit() }
            } label: {
                HStack(spacing: 8) {
                    if isWorking { ProgressView().tint(MMDesign.onInk) }
                    Text(isWorking ? "处理中…" : (isRegister ? "注册并登录" : "登录"))
                        .font(.system(.callout, weight: .semibold))
                }
                .foregroundColor(MMDesign.onInk)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 54)
                .background(MMDesign.ink)
                .clipShape(Capsule())
                .opacity(isWorking ? 0.62 : 1)
            }
            .buttonStyle(MMPressStyle())
            .disabled(isWorking)
            .accessibilityLabel(isWorking ? "正在处理" : (isRegister ? "注册并登录" : "登录"))
            .accessibilityHint(isWorking ? "请稍等" : "提交账号信息")
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .navigationTitle(source.name)
        .mmNavigationBar()
        .task {
            spec = HGPluginService.shared.accountSpec(config: source)
            if spec?.loginEnabled == false { isRegister = true }
        }
    }

    @ViewBuilder
    private func fieldRow(_ field: HGAccountField) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(field.label)
                .font(.system(.caption, weight: .semibold))
                .foregroundColor(MMDesign.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Group {
                if field.isSecure {
                    SecureField(field.placeholder, text: binding(field.name))
                } else {
                    TextField(field.placeholder, text: binding(field.name))
                        .keyboardType(field.type == "email" ? .emailAddress : .default)
                }
            }
            .font(.system(.subheadline))
            .frame(minHeight: 44)
            .textInputAutocapitalization(.never)
            .disableAutocorrection(true)
            .accessibilityLabel(field.label)
            .accessibilityHint(field.placeholder)
        }
        .mmFormRow()
        .padding(.vertical, 6)
    }

    private func binding(_ name: String) -> Binding<String> {
        Binding(get: { values[name] ?? "" }, set: { values[name] = $0 })
    }

    private func submit() async {
        if let error = HGAccountSpec.validate(fields: fields, values: values) {
            errorMessage = error
            return
        }
        isWorking = true
        defer { isWorking = false }
        do {
            let user = isRegister
                ? try await HGPluginService.shared.register(config: source, fields: values)
                : try await HGPluginService.shared.login(config: source, fields: values)
            onLoggedIn(user)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// 云收藏 / 云历史列表。
struct HGAccountItemsView: View {
    let source: SourceConfig
    let method: String
    let title: String
    @State private var items: [MediaItem] = []
    @State private var errorMessage: String?
    @State private var loaded = false

    var body: some View {
        ScrollView {
            if let errorMessage {
                EmptyStateView(title: "加载失败", message: errorMessage,
                               systemImage: "wifi.exclamationmark") {
                    Task { await load() }
                }
                .frame(minHeight: 320)
            } else if !loaded {
                LoadingView(message: "正在加载…")
                    .frame(minHeight: 320)
                    .accessibilityLabel("正在加载")
            } else if items.isEmpty {
                EmptyStateView(title: "暂无内容", message: "登录账号下还没有记录。",
                               systemImage: "tray")
                    .frame(minHeight: 320)
            } else {
                MediaGrid(items: items) { item in
                    DetailView(item: item, source: source)
                }
                .padding(.top, 12)
            }
        }
        .mmPageBackground()
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .navigationTitle(title)
        .mmNavigationBar()
        .task { await load() }
    }

    private func load() async {
        errorMessage = nil
        do {
            items = try await HGPluginService.shared.accountItems(
                config: source, method: method, page: 1)
        } catch {
            errorMessage = error.localizedDescription
        }
        loaded = true
    }
}

/// 专题合集列表 → 专题详情（作品网格）。
struct HGTopicsView: View {
    let source: SourceConfig
    @State private var topics: [HGTopic] = []
    @State private var errorMessage: String?
    @State private var loaded = false

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                if let errorMessage {
                    EmptyStateView(title: "专题加载失败", message: errorMessage,
                                   systemImage: "wifi.exclamationmark") {
                        Task { await load() }
                    }
                    .frame(minHeight: 320)
                } else if !loaded {
                    LoadingView(message: "正在加载…")
                        .frame(maxWidth: .infinity, minHeight: 280)
                        .accessibilityLabel("正在加载")
                } else if topics.isEmpty {
                    EmptyStateView(title: "暂无专题", systemImage: "square.stack.3d.up")
                        .frame(minHeight: 320)
                }
                ForEach(topics) { topic in
                    NavigationLink {
                        HGTopicDetailView(source: source, topic: topic)
                    } label: {
                        HStack(spacing: 14) {
                            PosterView(urlString: topic.cover, fillFrame: true,
                                       cornerRadius: 14, maxPixel: 300)
                                .frame(width: 64, height: 86)
                                .clipped()
                            VStack(alignment: .leading, spacing: 5) {
                                Text(topic.title)
                                    .font(.system(.callout, weight: .semibold))
                                    .foregroundColor(MMDesign.textPrimary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                if !topic.intro.isEmpty {
                                    Text(topic.intro)
                                        .font(.system(.footnote))
                                        .foregroundColor(MMDesign.textSecondary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                }
                                if topic.videoCount > 0 {
                                    Text("\(topic.videoCount) 部作品")
                                        .font(.system(.caption))
                                        .foregroundColor(MMDesign.textSecondary)
                                }
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right")
                                .font(.system(.footnote, weight: .semibold))
                                .foregroundColor(MMDesign.textSecondary)
                        }
                        .padding(14)
                        .mmCard()
                    }
                    .buttonStyle(MMPressStyle(scale: 0.99))
                    .accessibilityLabel(topic.videoCount > 0
                                        ? "\(topic.title)，\(topic.videoCount) 部作品"
                                        : topic.title)
                    .accessibilityHint("打开这个专题")
                }
            }
            .padding(.horizontal, MMDesign.Space.page)
            .padding(.vertical, 12)
        }
        .mmPageBackground()
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .navigationTitle("专题合集")
        .mmNavigationBar()
        .task { await load() }
    }

    private func load() async {
        errorMessage = nil
        do { topics = try await HGPluginService.shared.topics(config: source) }
        catch { errorMessage = error.localizedDescription }
        loaded = true
    }
}

struct HGTopicDetailView: View {
    let source: SourceConfig
    let topic: HGTopic
    @State private var items: [MediaItem] = []
    @State private var errorMessage: String?
    @State private var loaded = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !topic.intro.isEmpty {
                    Text(topic.intro)
                        .font(.system(.subheadline))
                        .foregroundColor(MMDesign.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, MMDesign.Space.page)
                }
                if let errorMessage {
                    EmptyStateView(title: "加载失败", message: errorMessage,
                                   systemImage: "wifi.exclamationmark") {
                        Task { await load() }
                    }
                    .frame(minHeight: 280)
                } else if !loaded {
                    LoadingView(message: "正在加载作品…")
                        .frame(minHeight: 280)
                        .accessibilityLabel("正在加载作品")
                } else if items.isEmpty {
                    EmptyStateView(title: "专题暂无作品", systemImage: "film")
                        .frame(minHeight: 280)
                } else {
                    MediaGrid(items: items) { item in
                        DetailView(item: item, source: source)
                    }
                }
            }
            .padding(.top, 12)
        }
        .mmPageBackground()
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .navigationTitle(topic.title)
        .mmNavigationBar()
        .task { await load() }
    }

    private func load() async {
        errorMessage = nil
        do {
            items = try await HGPluginService.shared.topic(
                config: source, slug: topic.slug, page: 1).items
        } catch { errorMessage = error.localizedDescription }
        loaded = true
    }
}

/// 热门作者列表 → 作者页。
struct HGAuthorsView: View {
    let source: SourceConfig
    @State private var authors: [HGPluginUser] = []
    @State private var errorMessage: String?
    @State private var loaded = false

    var body: some View {
        MMFormPage {
            MMFormSection {
                if let errorMessage {
                    EmptyStateView(title: "作者加载失败", message: errorMessage,
                                   systemImage: "wifi.exclamationmark") {
                        Task { await load() }
                    }
                    .frame(minHeight: 280)
                } else if !loaded {
                    LoadingView(message: "正在加载…")
                        .frame(maxWidth: .infinity, minHeight: 280)
                        .accessibilityLabel("正在加载")
                } else if authors.isEmpty {
                    EmptyStateView(title: "暂无作者", systemImage: "person.2")
                        .frame(minHeight: 280)
                }
                ForEach(Array(authors.enumerated()), id: \.element.id) { index, author in
                    if index > 0 { MMFormDivider(inset: 72) }
                    NavigationLink {
                        HGAuthorView(source: source, authorId: author.id,
                                     fallbackName: author.displayName)
                    } label: {
                        authorRow(author)
                    }
                    .buttonStyle(MMRowPressStyle())
                    .accessibilityLabel("\(author.displayName)，\(authorSubtitle(author))")
                    .accessibilityHint("打开作者页")
                }
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .navigationTitle("热门作者")
        .mmNavigationBar()
        .task { await load() }
    }

    private func authorRow(_ author: HGPluginUser) -> some View {
        HStack(spacing: 12) {
            avatarCircle(name: author.displayName)
            VStack(alignment: .leading, spacing: 2) {
                Text(author.displayName)
                    .font(.system(.subheadline, weight: .semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(authorSubtitle(author))
                    .font(.system(.footnote))
                    .foregroundColor(MMDesign.textSecondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.system(.footnote, weight: .semibold))
                .foregroundColor(MMDesign.textSecondary)
        }
        .mmFormRow()
        .padding(.vertical, 6)
    }

    private func load() async {
        errorMessage = nil
        do {
            authors = try await HGPluginService.shared.popularAuthors(
                config: source, page: 1)
        } catch { errorMessage = error.localizedDescription }
        loaded = true
    }
}

private func authorSubtitle(_ author: HGPluginUser) -> String {
    var parts: [String] = []
    if author.worksCount > 0 { parts.append("\(author.worksCount) 部作品") }
    if author.followersCount > 0 { parts.append("\(author.followersCount) 粉丝") }
    if parts.isEmpty, !author.sign.isEmpty { parts.append(author.sign) }
    return parts.isEmpty ? "作者" : parts.joined(separator: " · ")
}

/// 作者页：资料 + 关注 + 作品网格。
struct HGAuthorView: View {
    let source: SourceConfig
    let authorId: Int
    var fallbackName: String = ""
    @State private var author: HGPluginUser?
    @State private var items: [MediaItem] = []
    @State private var errorMessage: String?
    @State private var following = false
    @State private var followError: String?
    @State private var loaded = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 14) {
                    avatarCircle(name: author?.displayName ?? fallbackName)
                        .scaleEffect(1.25)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(author?.displayName ?? fallbackName)
                            .font(.system(.title3, weight: .bold))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .accessibilityAddTraits(.isHeader)
                        if let author {
                            Text(authorSubtitle(author))
                                .font(.system(.footnote))
                                .foregroundColor(MMDesign.textSecondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            if !author.sign.isEmpty {
                                Text(author.sign)
                                    .font(.system(.footnote))
                                    .foregroundColor(MMDesign.textSecondary)
                                    .lineLimit(2)
                            }
                        }
                    }
                    Spacer(minLength: 0)
                    Button {
                        Task { await toggleFollow() }
                    } label: {
                        Text(following ? "已关注" : "关注")
                            .font(.system(.subheadline, weight: .semibold))
                            .foregroundColor(following ? MMDesign.textPrimary : MMDesign.onInk)
                            .padding(.horizontal, 18)
                            .frame(minHeight: 44)
                            .background(following ? MMDesign.bgSubtle : MMDesign.ink)
                            .clipShape(Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(MMPressStyle())
                    .accessibilityLabel(following ? "已关注作者" : "关注作者")
                    .accessibilityHint(following ? "取消关注" : "关注这个作者")
                    .accessibilityAddTraits(following ? [.isButton, .isSelected] : [.isButton])
                }
                .padding(.horizontal, MMDesign.Space.page)
                if let followError {
                    Text(followError)
                        .font(.system(.footnote))
                        .foregroundColor(MMDesign.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, MMDesign.Space.page)
                        .accessibilityLabel("关注失败，\(followError)")
                }
                if let errorMessage {
                    EmptyStateView(title: "作品加载失败", message: errorMessage,
                                   systemImage: "wifi.exclamationmark") {
                        Task { await load() }
                    }
                    .frame(minHeight: 260)
                } else if !loaded {
                    LoadingView(message: "正在加载作品…")
                        .frame(minHeight: 260)
                        .accessibilityLabel("正在加载作品")
                } else if items.isEmpty {
                    EmptyStateView(title: "暂无作品", systemImage: "film")
                        .frame(minHeight: 260)
                } else {
                    MediaGrid(items: items) { item in
                        DetailView(item: item, source: source)
                    }
                }
            }
            .padding(.top, 14)
            .padding(.bottom, 40)
        }
        .mmPageBackground()
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .navigationTitle("作者")
        .mmNavigationBar()
        .task { await load() }
    }

    private func load() async {
        errorMessage = nil
        author = try? await HGPluginService.shared.author(config: source, id: authorId)
        do {
            items = try await HGPluginService.shared.authorVideos(
                config: source, id: authorId, page: 1)
        } catch { errorMessage = error.localizedDescription }
        loaded = true
    }

    private func toggleFollow() async {
        followError = nil
        let target = !following
        do {
            try await HGPluginService.shared.follow(
                config: source, uid: authorId, on: target)
            following = target
        } catch {
            followError = HGPluginService.shared.cachedUser(config: source) == nil
                ? "关注需要先登录该插件源账号（我的 → 插件源）"
                : error.localizedDescription
        }
    }
}

/// 评论区（详情页入口 sheet）：列表 + 发表（需登录）。
struct HGCommentsView: View {
    let source: SourceConfig
    let videoId: Int
    let title: String
    @Environment(\.dismiss) private var dismiss
    @State private var comments: [HGComment] = []
    @State private var errorMessage: String?
    @State private var loaded = false
    @State private var draft = ""
    @State private var sending = false
    @State private var sendError: String?

    private var loggedIn: Bool {
        HGPluginService.shared.cachedUser(config: source) != nil
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if let errorMessage {
                            EmptyStateView(title: "评论加载失败", message: errorMessage,
                                           systemImage: "wifi.exclamationmark") {
                                Task { await load() }
                            }
                            .frame(minHeight: 260)
                        } else if !loaded {
                            LoadingView(message: "正在加载评论…")
                                .frame(minHeight: 260)
                                .accessibilityLabel("正在加载评论")
                        } else if comments.isEmpty {
                            EmptyStateView(title: "暂无评论", message: "来发表第一条评论。",
                                           systemImage: "text.bubble")
                                .frame(minHeight: 260)
                        }
                        ForEach(comments) { comment in
                            HStack(alignment: .top, spacing: 10) {
                                Text(String(comment.nickname.prefix(1)))
                                    .font(.system(.subheadline, weight: .semibold))
                                    .foregroundColor(MMDesign.onInk)
                                    .frame(width: 34, height: 34)
                                    .background(MMDesign.ink)
                                    .clipShape(Circle())
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 8) {
                                        Text(comment.nickname)
                                            .font(.system(.footnote, weight: .semibold))
                                            .lineLimit(2)
                                        if !comment.time.isEmpty {
                                            Text(comment.time)
                                                .font(.system(.caption))
                                                .foregroundColor(MMDesign.textSecondary)
                                        }
                                        if comment.likes > 0 {
                                            Label("\(comment.likes)", systemImage: "heart.fill")
                                                .font(.system(.caption))
                                                .foregroundColor(MMDesign.textSecondary)
                                        }
                                    }
                                    Text(comment.text)
                                        .font(.system(.subheadline))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 0)
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(commentAccessibilityLabel(comment))
                        }
                    }
                    .padding(.horizontal, MMDesign.Space.page)
                    .padding(.vertical, 14)
                }
                Divider()
                VStack(spacing: 8) {
                    if let sendError {
                        Text(sendError)
                            .font(.system(.footnote))
                            .foregroundColor(MMDesign.danger)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityLabel("评论发送失败，\(sendError)")
                    }
                    HStack(spacing: 10) {
                        TextField(loggedIn ? "写评论…" : "登录后可发表评论",
                                  text: $draft, axis: .vertical)
                            .lineLimit(1...3)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(MMDesign.bgSubtle)
                            .frame(minHeight: 44)
                            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .disabled(!loggedIn || sending)
                            .accessibilityLabel("写评论")
                            .accessibilityHint(loggedIn ? "输入评论内容" : "登录后可发表评论")
                        Button {
                            Task { await send() }
                        } label: {
                            Text(sending ? "发送中" : "发送")
                                .font(.system(.subheadline, weight: .semibold))
                                .foregroundColor(MMDesign.onInk)
                                .padding(.horizontal, 16)
                                .frame(minWidth: 64, minHeight: 44)
                                .background(MMDesign.ink)
                                .clipShape(Capsule())
                                .contentShape(Capsule())
                        }
                        .disabled(!loggedIn || sending
                                  || draft.trimmingCharacters(in: .whitespaces).isEmpty)
                        .opacity(!loggedIn
                                 || draft.trimmingCharacters(in: .whitespaces).isEmpty
                                 ? 0.52 : 1)
                        .accessibilityLabel(sending ? "正在发送评论" : "发送评论")
                        .accessibilityHint(!loggedIn
                                           ? "登录后可发表评论"
                                           : (draft.trimmingCharacters(in: .whitespaces).isEmpty
                                              ? "先输入评论" : "发表这条评论"))
                    }
                }
                .padding(.horizontal, MMDesign.Space.page)
                .padding(.vertical, 10)
            }
            .mmPageBackground()
            .dynamicTypeSize(...DynamicTypeSize.accessibility3)
            .navigationTitle("评论 · \(title)")
            .mmNavigationBar()
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                }
            }
            .task { await load() }
        }
    }

    private func commentAccessibilityLabel(_ comment: HGComment) -> String {
        var parts = [comment.nickname]
        if !comment.time.isEmpty { parts.append(comment.time) }
        if comment.likes > 0 { parts.append("\(comment.likes) 个赞") }
        parts.append(comment.text)
        return parts.joined(separator: "，")
    }

    private func load() async {
        errorMessage = nil
        do {
            var targetId = videoId
            if targetId <= 0 {
                // 截图直达未给 id 时取首页首条真实作品。
                let home = try await HGPluginEngine().home(config: source)
                targetId = Int(home.items.first?.id ?? "") ?? 0
            }
            comments = try await HGPluginService.shared.comments(
                config: source, videoId: targetId, page: 1)
        } catch { errorMessage = error.localizedDescription }
        loaded = true
    }

    private func send() async {
        let content = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else { return }
        sending = true
        defer { sending = false }
        do {
            try await HGPluginService.shared.sendComment(
                config: source, videoId: videoId, content: content)
            draft = ""
            sendError = nil
            await load()
        } catch {
            sendError = error.localizedDescription
        }
    }
}

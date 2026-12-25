import SwiftUI

// MARK: - 插件源专属页面：账号中心 / 专题 / 作者 / 评论
//
// 仅当前源为插件源时出现（我的页入口 + 详情页作者/评论入口）。
// 账号表单由 manifest.account 声明驱动，宿主不记录密码；
// 未登录态可完整浏览表单与专题/作者/评论，登录后解锁云收藏/历史与付费集。

/// 插件源中心：账号状态 + 更新/回滚 + 专题/作者入口。
struct HGPluginHubView: View {
    let source: SourceConfig
    @EnvironmentObject private var store: AppStore
    @State private var currentUser: HGPluginUser?
    @State private var spec: HGAccountSpec?
    @State private var displayName: String
    @State private var currentVersion = ""
    @State private var previousVersion: String?
    @State private var updateAddressState: HGPluginUpdateAddressState = .none
    @State private var updateState = HGPluginUpdateState()
    @State private var pendingDiff: HGPluginUpdateDiff?
    @State private var updateStatusText = "尚未检查"
    @State private var isCheckingUpdate = false
    @State private var isInstallingUpdate = false
    @State private var isRollingBack = false
    @State private var showUpdatePreview = false
    @State private var showRollbackConfirm = false
    @State private var updateError: String?

    init(source: SourceConfig) {
        self.source = source
        _displayName = State(initialValue: source.name)
    }

    private var isUpdateBusy: Bool {
        isCheckingUpdate || isInstallingUpdate || isRollingBack
    }

    private var canCheckUpdate: Bool {
        if case .secure = updateAddressState { return true }
        return false
    }

    private var rollbackActionTitle: String {
        guard let previousVersion else { return "回滚" }
        return HGPluginVersion.isNewer(candidate: previousVersion, than: currentVersion)
            ? "恢复到 \(previousVersion)"
            : "回滚到 \(previousVersion)"
    }

    var body: some View {
        MMFormPage {
            accountSection
            updateSection
            discoverSection
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .navigationTitle("插件源")
        .mmNavigationBar()
        .task { await loadState() }
        .sheet(isPresented: $showUpdatePreview) {
            if let pendingDiff {
                HGPluginUpdatePreviewView(
                    diff: pendingDiff,
                    isInstalling: isInstallingUpdate,
                    onDecline: declineUpdate,
                    onInstall: installPendingUpdate)
            }
        }
        .alert("\(rollbackActionTitle)？",
               isPresented: $showRollbackConfirm) {
            Button("取消", role: .cancel) {}
            Button(rollbackActionTitle.hasPrefix("恢复") ? "恢复" : "回滚") {
                rollbackPlugin()
            }
        } message: {
            Text("当前版本 \(currentVersion.isEmpty ? "—" : currentVersion) 会保留在可恢复槽位；插件 storage、账号状态、收藏和历史都不删除。回滚后自动检查不会立刻再提示刚离开的版本。")
        }
        .alert("插件更新失败", isPresented: updateErrorBinding) {
            Button("好", role: .cancel) { updateError = nil }
        } message: {
            Text(updateError ?? "已保留当前版本")
        }
    }

    private var updateErrorBinding: Binding<Bool> {
        Binding(get: { updateError != nil },
                set: { if !$0 { updateError = nil } })
    }

    private func loadState() async {
        refreshUpdateState()
        spec = HGPluginService.shared.accountSpec(config: source)
        currentUser = HGPluginService.shared.cachedUser(config: source)
        if currentUser != nil,
           let refreshed = await HGPluginService.shared.me(config: source) {
            currentUser = refreshed
        }
        await checkUpdateIfDue()
    }

    private func refreshUpdateState() {
        currentVersion = HGPluginStore.installedVersion(id: source.api) ?? ""
        previousVersion = HGPluginStore.previousVersion(id: source.api)
        if let loaded = try? HGPluginStore.load(id: source.api) {
            displayName = loaded.manifest["name"] as? String ?? source.name
            updateAddressState = HGPluginPackage.updateAddressState(
                manifest: loaded.manifest)
        }
        updateState = HGPluginUpdateManager.shared.state(id: source.api)
        pendingDiff = HGPluginUpdateManager.shared.pendingDiff(id: source.api)
        if let pendingDiff {
            updateStatusText = "发现新版 \(pendingDiff.candidateVersion)，确认后才会安装"
        } else if let lastError = updateState.lastError,
                  updateState.lastOutcome == "failed" {
            updateStatusText = lastError
        } else if let ignored = updateState.ignoredVersion {
            updateStatusText = "已暂缓 \(ignored)，手动检查可再次查看"
        } else if !canCheckUpdate {
            updateStatusText = updateAddressState.displayText
        } else if updateState.lastCheckedAt != nil {
            updateStatusText = "已是最新版本"
        }
    }

    private func checkUpdateIfDue() async {
        guard canCheckUpdate, updateState.autoCheckEnabled else { return }
        await performUpdateCheck(force: false)
    }

    private func performUpdateCheck(force: Bool) async {
        guard !isUpdateBusy else { return }
        isCheckingUpdate = true
        updateStatusText = "正在检查更新…"
        let outcome = await HGPluginUpdateManager.shared.check(
            config: source, force: force)
        isCheckingUpdate = false
        refreshUpdateState()
        switch outcome {
        case .updateAvailable(let diff):
            pendingDiff = diff
            updateStatusText = "发现新版 \(diff.candidateVersion)，确认后才会安装"
        case .upToDate:
            updateStatusText = "已是最新版本"
        case .notNewer:
            updateStatusText = "更新地址没有更高版本，未提示升级"
        case .ignored(let version):
            updateStatusText = "已暂缓 \(version)，手动检查可再次查看"
        case .disabled:
            updateStatusText = "自动检查已关闭"
        case .notDue:
            if pendingDiff == nil { updateStatusText = "已是最新版本" }
        case .failed(let message):
            updateStatusText = message
        case .noUpdateAddress, .insecureUpdateAddress, .invalidUpdateAddress:
            updateStatusText = updateAddressState.displayText
        }
    }

    private func declineUpdate() {
        HGPluginUpdateManager.shared.declinePending(id: source.api)
        showUpdatePreview = false
        refreshUpdateState()
    }

    private func installPendingUpdate() {
        guard !isUpdateBusy else { return }
        isInstallingUpdate = true
        updateStatusText = "正在升级，旧版会保留…"
        do {
            let updated = try HGPluginUpdateManager.shared.installPending(config: source)
            applyUpdatedSource(updated)
            showUpdatePreview = false
            isInstallingUpdate = false
            refreshAfterPackageChange()
            updateStatusText = "已升级到 \(currentVersion.isEmpty ? "新版" : currentVersion)，上一版可回滚"
            return
        } catch {
            updateError = (error as? LocalizedError)?.errorDescription
                ?? "升级失败，已保留当前版本"
            updateStatusText = updateError ?? "升级失败，已保留当前版本"
        }
        isInstallingUpdate = false
        refreshAfterPackageChange()
    }

    private func rollbackPlugin() {
        guard !isUpdateBusy else { return }
        isRollingBack = true
        updateStatusText = "正在回滚…"
        do {
            let updated = try HGPluginUpdateManager.shared.rollback(config: source)
            applyUpdatedSource(updated)
            isRollingBack = false
            refreshAfterPackageChange()
            updateStatusText = "已切换到 \(currentVersion.isEmpty ? "可恢复版本" : currentVersion)"
            return
        } catch {
            updateError = (error as? LocalizedError)?.errorDescription
                ?? "回滚失败，已保留当前版本"
            updateStatusText = updateError ?? "回滚失败，已保留当前版本"
        }
        isRollingBack = false
        refreshAfterPackageChange()
    }

    private func applyUpdatedSource(_ updated: SourceConfig) {
        displayName = updated.name
        if let latest = store.sources.first(where: { $0.id == updated.id }) {
            var merged = latest
            merged.name = updated.name
            merged.kind = .hgPlugin
            merged.api = updated.api
            merged.siteKey = updated.siteKey
            store.updateSource(merged)
        }
    }

    private func refreshAfterPackageChange() {
        refreshUpdateState()
        spec = HGPluginService.shared.accountSpec(config: source)
        currentUser = HGPluginService.shared.cachedUser(config: source)
    }

    @ViewBuilder
    private var accountSection: some View {
        MMFormSection(title: displayName) {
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

    private var updateSection: some View {
        MMFormSection(
            title: "插件更新",
            footer: "自动检查只下载并静态校验新版，不会静默安装；确认升级后旧版保留，可一键回滚。storage、账号状态、收藏和历史不删除。") {
            updateInfoRow("当前版本", currentVersion.isEmpty ? "—" : currentVersion)
            MMFormDivider()
            updateInfoRow("可恢复版本", previousVersion ?? "无")
            MMFormDivider()
            updateInfoRow("更新地址", updateAddressState.displayText)
            MMFormDivider()
            if canCheckUpdate {
                MMToggleRow(
                    title: "自动检查更新",
                    isOn: Binding(
                        get: { updateState.autoCheckEnabled },
                        set: { enabled in
                            HGPluginUpdateManager.shared.setAutoCheckEnabled(
                                enabled, id: source.api)
                            updateState.autoCheckEnabled = enabled
                            if enabled {
                                Task { await checkUpdateIfDue() }
                            } else {
                                updateStatusText = "自动检查已关闭"
                            }
                        }),
                    accessibilityHint: "开启后每天最多检查一次，发现新版仍需你确认才安装")
                MMFormDivider()
            }
            HStack(spacing: 10) {
                if isCheckingUpdate || isInstallingUpdate || isRollingBack {
                    ProgressView().mmDecorative()
                }
                Text(updateStatusText)
                    .font(MMDesign.Typography.scaled(size: 14, relativeTo: .subheadline))
                    .foregroundColor(MMDesign.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .frame(minHeight: MMDesign.Layout.minimumTouchTarget)
            .mmFormRow()
            .accessibilityElement(children: .combine)
            .accessibilityLabel("更新状态")
            .accessibilityValue(updateStatusText)
            if canCheckUpdate {
                MMFormDivider()
                MMActionRow(
                    title: isCheckingUpdate ? "检查中…" : "立即检查更新",
                    systemImage: "arrow.triangle.2.circlepath",
                    disabled: isUpdateBusy,
                    accessibilityHint: "手动检查会重新显示已暂缓的新版") {
                    Task { await performUpdateCheck(force: true) }
                }
            }
            if let pendingDiff {
                MMFormDivider()
                MMActionRow(
                    title: "查看新版 \(pendingDiff.candidateVersion) 并确认",
                    systemImage: "arrow.down.circle",
                    disabled: isUpdateBusy,
                    accessibilityHint: "查看能力与域名变化，确认后才安装") {
                    showUpdatePreview = true
                }
            }
            if previousVersion != nil {
                MMFormDivider()
                MMActionRow(
                    title: isRollingBack ? "切换中…" : rollbackActionTitle,
                    systemImage: "arrow.uturn.backward.circle",
                    disabled: isUpdateBusy,
                    accessibilityHint: "交换当前版与可恢复版，数据不删除") {
                    showRollbackConfirm = true
                }
            }
        }
    }

    private func updateInfoRow(_ title: String, _ value: String) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            Text(value)
                .foregroundColor(MMDesign.textSecondary)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .mmFormRow()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value)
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

/// 新版确认预览：静态校验结果与权限变化明示，确认后才替换代码。
struct HGPluginUpdatePreviewView: View {
    let diff: HGPluginUpdateDiff
    let isInstalling: Bool
    let onDecline: () -> Void
    let onInstall: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            MMFormPage(bottomInset: MMDesign.Layout.sheetBottomInset) {
                MMFormSection(
                    title: "版本",
                    footer: "新版代码尚未运行。确认升级后，当前版会保留为可恢复版本；插件 storage、账号状态、收藏和历史不删除。") {
                    row("当前版本", diff.currentVersion.isEmpty ? "—" : diff.currentVersion)
                    MMFormDivider()
                    row("新版", diff.candidateVersion)
                    MMFormDivider()
                    row("代码大小变化", codeDeltaText)
                    MMFormDivider()
                    row("更新地址域名", updateHostText)
                }
                MMFormSection(title: "能力变化") {
                    row("新增能力", listText(diff.addedCapabilities))
                    MMFormDivider()
                    row("移除能力", listText(diff.removedCapabilities))
                    MMFormDivider()
                    row("新增频道", listText(diff.addedChannels))
                    MMFormDivider()
                    row("移除频道", listText(diff.removedChannels))
                }
                MMFormSection(
                    title: "域名变化",
                    footer: diff.hasPermissionChanges
                        ? "权限或域名有变化，请确认后再升级。"
                        : "能力与域名没有变化。") {
                    row("新增接口域名", listText(diff.addedOrigins))
                    MMFormDivider()
                    row("移除接口域名", listText(diff.removedOrigins))
                    MMFormDivider()
                    row("新增媒体域名", listText(diff.addedMediaOrigins))
                    MMFormDivider()
                    row("移除媒体域名", listText(diff.removedMediaOrigins))
                }
                Button(action: onDecline) {
                    Text("暂不更新")
                        .font(MMDesign.Typography.scaled(size: 16, weight: .semibold, relativeTo: .body))
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: MMDesign.Layout.primaryButtonHeight)
                        .background(MMDesign.bgSubtle, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(MMPressStyle())
                .disabled(isInstalling)
                .accessibilityHint("自动检查不再提示这一版，手动检查可再次查看")
                Button(action: onInstall) {
                    HStack(spacing: 8) {
                        if isInstalling { ProgressView().tint(MMDesign.onInk).mmDecorative() }
                        Text(isInstalling ? "升级中…" : "确认升级到 \(diff.candidateVersion)")
                            .font(MMDesign.Typography.scaled(size: 16, weight: .semibold, relativeTo: .body))
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .foregroundColor(MMDesign.onInk)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: MMDesign.Layout.primaryButtonHeight)
                    .background(MMDesign.ink, in: Capsule())
                    .contentShape(Capsule())
                    .opacity(isInstalling ? 0.62 : 1)
                }
                .buttonStyle(MMPressStyle())
                .disabled(isInstalling)
                .accessibilityLabel(isInstalling ? "正在升级" : "确认升级到 \(diff.candidateVersion)")
                .accessibilityHint("安装新版并保留当前版用于回滚")
            }
            .dynamicTypeSize(...DynamicTypeSize.accessibility3)
            .navigationTitle("插件新版")
            .mmNavigationBar()
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { dismiss() }
                        .disabled(isInstalling)
                }
            }
        }
    }

    private var codeDeltaText: String {
        let kb = abs(diff.codeBytesDelta) / 1024
        if diff.codeBytesDelta == 0 { return "无变化" }
        return diff.codeBytesDelta > 0 ? "增加约 \(kb) KB" : "减少约 \(kb) KB"
    }

    private var updateHostText: String {
        switch (diff.currentUpdateHost, diff.candidateUpdateHost) {
        case let (.some(current), .some(candidate)) where current == candidate:
            return current
        case let (.some(current), .some(candidate)):
            return "\(current) → \(candidate)"
        case (.some, .none):
            return "新版未声明，后续无自动更新"
        case (.none, .some(let candidate)):
            return "新增 \(candidate)"
        case (.none, .none):
            return "无自动更新"
        }
    }

    private func listText(_ values: [String]) -> String {
        values.isEmpty ? "无" : values.joined(separator: "、")
    }

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private func row(_ title: String, _ value: String) -> some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(MMDesign.Typography.scaled(size: 15, weight: .semibold, relativeTo: .subheadline))
                    Text(value)
                        .foregroundColor(MMDesign.textSecondary)
                }
            } else {
                HStack(spacing: 12) {
                    Text(title)
                    Spacer(minLength: 12)
                    Text(value)
                        .foregroundColor(MMDesign.textSecondary)
                        .multilineTextAlignment(.trailing)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .mmFormRow()
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value)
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
                               systemImage: "wifi.exclamationmark",
                               actionTitle: "重试") {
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
                                   systemImage: "wifi.exclamationmark",
                                   actionTitle: "重试") {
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
                                   systemImage: "wifi.exclamationmark",
                                   actionTitle: "重试") {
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
                                   systemImage: "wifi.exclamationmark",
                                   actionTitle: "重试") {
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
                                   systemImage: "wifi.exclamationmark",
                                   actionTitle: "重试") {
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
                                           systemImage: "wifi.exclamationmark",
                                           actionTitle: "重试") {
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

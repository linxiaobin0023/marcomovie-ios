import CoreImage.CIFilterBuiltins
import Photos
import SwiftUI

/// 网盘页自绘返回钮（T4）：此前走系统导航栏返回钮，App 无
/// zh-Hans 本地化，VoiceOver 标签是英文「Back」。自绘 chevron
/// + 中文「返回」；隐藏系统钮会连带禁用左边缘右滑返回，故复用
/// 详情页同款 mmNavigationChrome 桥接恢复手势，状态栏字色随
/// 当前模式（深色白字/浅色黑字，与 mmNavigationBar 口径一致）。
/// 首页在 sheet 中作根页时此钮即关闭 sheet，标签仍为「返回」。
/// 根治仍是给 App 加 zh-Hans 本地化（全 App 系统文案），不在本文件范围。
private struct CloudBackButtonModifier: ViewModifier {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .navigationBarBackButtonHidden(true)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(.headline, weight: .semibold))
                            .foregroundColor(MMDesign.textPrimary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("返回")
                    .accessibilityHint("返回上一页")
                }
            }
            .mmNavigationChrome(lightStatusBar: colorScheme == .dark,
                                enableInteractivePop: true)
    }
}

private extension View {
    func mmCloudBackButton() -> some View {
        modifier(CloudBackButtonModifier())
    }
}

// MARK: - 网盘与媒体库首页（D4：黑白灰 + 玻璃，20pt 边距）

struct CloudHomeView: View {
    @EnvironmentObject private var store: AppStore
    @State private var showAdd = false
    /// 配置中心面板行点按直达该网盘添加页（预选类型）。
    @State private var addKind: CloudProviderKind?
    @State private var syncNotice: String?
    @State private var syncing = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                configCenterCard
                if store.cloudAccounts.isEmpty {
                    emptyState
                } else {
                    ForEach(store.cloudAccounts) { account in
                        Group {
                            if account.kind.supportsBrowse {
                                NavigationLink {
                                    CloudBrowseView(account: account, parentId: nil, title: account.name)
                                } label: {
                                    accountRow(account)
                                }
                            } else {
                                accountRow(account)
                            }
                        }
                        .buttonStyle(MMPressStyle())
                        .contextMenu {
                            Button(role: .destructive) {
                                store.deleteCloudAccount(id: account.id)
                            } label: {
                                Label("删除账号", systemImage: "trash")
                            }
                        }
                        .accessibilityLabel(accountAccessibilityLabel(account))
                        .accessibilityHint(account.kind.supportsBrowse
                                           ? "打开这个账号的文件" : "仅供源站复用 Cookie")
                        .accessibilityAction(named: "删除账号") {
                            store.deleteCloudAccount(id: account.id)
                        }
                    }
                }
                Button {
                    showAdd = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "plus")
                        Text("添加网盘 / 媒体库")
                    }
                    .font(.system(.subheadline, weight: .semibold))
                    .foregroundColor(MMDesign.onInk)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 54)
                    .background(MMDesign.ink)
                    .clipShape(Capsule())
                }
                .buttonStyle(MMPressStyle())
                .accessibilityLabel("添加网盘或媒体库")
                .accessibilityHint("打开添加账号页面")
            }
            .padding(.horizontal, MMDesign.Space.page)
            .padding(.vertical, 20)
        }
        .navigationTitle("网盘与媒体库")
        .mmNavigationBar()
        .mmCloudBackButton()
        .mmHideTabBar()
        .mmPageBackground()
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .sheet(isPresented: $showAdd) {
            CloudAddAccountView()
                .environmentObject(store)
        }
        .sheet(item: $addKind) { kind in
            CloudAddAccountView(initialKind: kind)
                .environmentObject(store)
        }
    }

    /// 订阅配置中心原生面板（对齐安卓）：识别「配置｜中心/我的｜网盘」
    /// 类 CSP 源，五家网盘状态以现有扫码/手动账号为准，同步走凭据桥，
    /// 不另存明文；留空不覆盖（无账号的家同步时置空桥接文件）。
    private var configCenterCard: some View {
        let detected = ConfigCenterPolicy.detected(in: store.sources)
        let status = ConfigCenterPolicy.providerStatus(accounts: store.cloudAccounts)
        return VStack(alignment: .leading, spacing: 12) {
            Text("订阅配置中心")
                .font(.system(.title3, weight: .bold))
                .foregroundColor(MMDesign.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Text(detected.isEmpty
                 ? "当前订阅未检测到配置中心站点。导入带「配置中心 / 我的网盘」的订阅后，这里会显示并可同步。"
                 : "已识别 \(detected.count) 个配置中心源：\(detected.map(\.name).joined(separator: "、"))。点下方网盘行添加账号，保存后自动同步给这些源。")
                .font(.system(.subheadline))
                .foregroundColor(MMDesign.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(status, id: \.kind) { item in
                // 面板行可点：直达该网盘账号添加/扫码页
                // （预选类型），不再是无反应状态行。
                Button {
                    addKind = item.kind
                } label: {
                    HStack {
                        Text(item.kind.displayName)
                            .font(.system(.callout))
                            .foregroundColor(MMDesign.textPrimary)
                        Spacer()
                        Text(item.configured ? "已配置" : "未配置")
                            .font(.system(.caption, weight: .semibold))
                            .foregroundColor(item.configured
                                             ? MMDesign.textPrimary
                                             : MMDesign.textSecondary)
                        Image(systemName: "chevron.right")
                            .font(.system(.caption2, weight: .semibold))
                            .foregroundColor(MMDesign.textSecondary)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(MMPressStyle())
                .accessibilityLabel("\(item.kind.displayName)，\(item.configured ? "已配置" : "未配置")")
                .accessibilityHint(item.configured
                                   ? "打开添加账号页，可再添加或重新扫码"
                                   : "打开添加账号页扫码配置")
            }
            Button {
                syncing = true
                Task {
                    let configured = await store.syncConfigCenter()
                    syncing = false
                    syncNotice = configured.isEmpty
                        ? "已同步：暂无已配置网盘，请先在下方添加账号。"
                        : "已同步到配置中心：\(configured.joined(separator: "、"))。"
                }
            } label: {
                Text(syncing ? "同步中…" : "保存并同步配置中心")
                    .font(.system(.subheadline, weight: .semibold))
                    .foregroundColor(MMDesign.onInk)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 48)
                    .background(MMDesign.ink)
                    .clipShape(Capsule())
            }
            .buttonStyle(MMPressStyle())
            .disabled(syncing)
            .accessibilityLabel("保存并同步配置中心")
            if let syncNotice {
                Text(syncNotice)
                    .font(.system(.caption))
                    .foregroundColor(MMDesign.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .mmCard()
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("把你的片库接进来")
                .font(.system(.title3, weight: .bold))
                .foregroundColor(MMDesign.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Text("支持 Emby / Jellyfin / AList 媒体库，以及阿里云盘、百度网盘、夸克、UC、115 扫码登录（UC 仅存 Cookie 供源站复用）。凭据只加密保存在本机。")
                .font(.system(.subheadline))
                .foregroundColor(MMDesign.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .mmCard()
    }

    private func accountRow(_ account: CloudAccount) -> some View {
        HStack(spacing: 14) {
            Image(systemName: cloudKindIcon(account.kind))
                .font(.system(.title3, weight: .medium))
                .foregroundColor(MMDesign.textPrimary)
                .frame(width: 52, height: 52)
                .mmGlass(radius: 16)
            VStack(alignment: .leading, spacing: 3) {
                Text(account.name)
                    .font(.system(.callout, weight: .semibold))
                    .foregroundColor(MMDesign.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(account.kind.isMediaServer
                     ? "\(account.kind.displayName) · \(account.serverURL)"
                     : (account.kind.supportsBrowse
                        ? account.kind.displayName
                        : "\(account.kind.displayName) · 仅供源站复用 Cookie"))
                    .font(.system(.caption))
                    .foregroundColor(MMDesign.textSecondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            Spacer(minLength: 8)
            if account.kind.supportsBrowse {
                Image(systemName: "chevron.right")
                    .font(.system(.footnote, weight: .semibold))
                    .foregroundColor(MMDesign.textSecondary)
            }
        }
        .padding(16)
        .mmCard()
    }
}

private func cloudKindIcon(_ kind: CloudProviderKind) -> String {
    switch kind {
    case .emby: return "play.rectangle"
    case .jellyfin: return "tv"
    case .alist: return "list.bullet.rectangle"
    case .aliyun: return "a.circle"
    case .baidu: return "b.circle"
    case .quark: return "q.circle"
    case .uc: return "u.circle"
    case .pan115: return "number.circle"
    }
}

private func accountAccessibilityLabel(_ account: CloudAccount) -> String {
    if account.kind.isMediaServer {
        return "\(account.name)，\(account.kind.displayName)，\(account.serverURL)"
    }
    return account.kind.supportsBrowse
        ? "\(account.name)，\(account.kind.displayName)，可浏览"
        : "\(account.name)，\(account.kind.displayName)，仅供源站复用 Cookie"
}

// MARK: - 添加账号

struct CloudAddAccountView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var kind: CloudProviderKind

    init(initialKind: CloudProviderKind = .emby) {
        _kind = State(initialValue: initialKind)
    }
    @State private var name = ""
    @State private var serverURL = ""
    @State private var username = ""
    @State private var password = ""
    @State private var manualCredential = ""
    @State private var showQR = false
    @State private var dismissAfterQR = false
    @State private var busy = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    kindPicker
                    if kind.isMediaServer {
                        mediaServerForm
                    } else {
                        panForm
                    }
                    if let errorText {
                        Text(errorText)
                            .font(.system(.caption))
                            .foregroundColor(MMDesign.danger)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel("添加失败，\(errorText)")
                    }
                }
                .padding(.horizontal, MMDesign.Space.page)
                .padding(.vertical, 20)
            }
            .dynamicTypeSize(...DynamicTypeSize.accessibility3)
            .navigationTitle("添加账号")
            .mmNavigationBar()
            .mmPageBackground()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .sheet(isPresented: $showQR, onDismiss: {
                if dismissAfterQR {
                    dismissAfterQR = false
                    dismiss()
                }
            }) {
                CloudQRLoginView(kind: kind) { secrets in
                    // 先新增账号并等落盘+同步，扫码视图随后自动退出弹窗，
                    // sheet onDismiss 再关添加页。
                    let account = CloudAccount(
                        kind: kind,
                        name: name.isEmpty ? kind.displayName : name,
                        secrets: secrets)
                    await store.addCloudAccountAndSync(account)
                    dismissAfterQR = true
                }
            }
        }
    }

    private var kindPicker: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("类型")
                .font(.system(.subheadline, weight: .semibold))
                .foregroundColor(MMDesign.textPrimary)
                .accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4),
                      spacing: 10) {
                ForEach(CloudProviderKind.allCases) { candidate in
                    Button {
                        kind = candidate
                        errorText = nil
                    } label: {
                        VStack(spacing: 8) {
                            Image(systemName: cloudKindIcon(candidate))
                                .font(.system(.title3, weight: .medium))
                            Text(candidate.displayName)
                                .font(.system(.footnote, weight: .semibold))
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                        }
                        .foregroundColor(kind == candidate ? MMDesign.onInk : MMDesign.textPrimary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, minHeight: 84)
                        .background(kind == candidate ? MMDesign.ink : MMDesign.bgCard)
                        .clipShape(RoundedRectangle(cornerRadius: 20))
                    }
                    .buttonStyle(MMPressStyle())
                    .accessibilityLabel(candidate.displayName)
                    .accessibilityHint(kind == candidate ? "当前类型" : "选择这个类型")
                    .accessibilityAddTraits(kind == candidate
                                            ? [.isButton, .isSelected] : [.isButton])
                }
            }
        }
    }

    private func fieldGroup<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .mmCard(radius: 22)
    }

    private func field(_ title: String, text: Binding<String>,
                       placeholder: String, secure: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(.caption, weight: .semibold))
                .foregroundColor(MMDesign.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Group {
                if secure {
                    SecureField(placeholder, text: text)
                } else {
                    TextField(placeholder, text: text)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            }
            .font(.system(.subheadline))
            .foregroundColor(MMDesign.textPrimary)
            .frame(minHeight: 44)
            .accessibilityLabel(title)
            .accessibilityHint(placeholder)
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var mediaServerForm: some View {
        VStack(alignment: .leading, spacing: 16) {
            fieldGroup {
                field("名称（可选）", text: $name, placeholder: kind.displayName)
                Divider()
                field("服务器地址", text: $serverURL, placeholder: "http://192.168.1.10:8096")
                Divider()
                field(kind == .alist ? "用户名（游客留空）" : "用户名",
                      text: $username, placeholder: "用户名")
                Divider()
                field("密码", text: $password, placeholder: "密码", secure: true)
            }
            primaryButton(title: busy ? "连接中…" : "连接并添加", disabled: busy || serverURL.isEmpty) {
                Task { await loginMediaServer() }
            }
            Text("密码只用于换取登录令牌，不会保存；令牌加密保存在本机。")
                .font(.system(.caption))
                .foregroundColor(MMDesign.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var panForm: some View {
        VStack(alignment: .leading, spacing: 16) {
            fieldGroup {
                field("名称（可选）", text: $name, placeholder: kind.displayName)
            }
            primaryButton(title: "扫码登录", disabled: false) {
                showQR = true
            }
            Text("用\(kind.displayName) App 扫码确认。登录凭据加密保存在本机，不经过任何服务器中转。")
                .font(.system(.caption))
                .foregroundColor(MMDesign.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            fieldGroup {
                field("手动凭据（扫码不可用时）", text: $manualCredential,
                      placeholder: kind.manualCredentialHint)
            }
            let manualDisabled = manualCredential.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            Button {
                addManualPan()
            } label: {
                Text("用手动凭据添加")
                    .font(.system(.subheadline, weight: .semibold))
                    .foregroundColor(MMDesign.textPrimary)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 54)
                    .mmGlass(radius: 26)
                    .opacity(manualDisabled ? 0.52 : 1)
            }
            .buttonStyle(MMPressStyle())
            .disabled(manualDisabled)
            .accessibilityLabel("用手动凭据添加")
            .accessibilityHint(manualDisabled ? "先粘贴手动凭据" : "保存这个账号")
        }
    }

    private func primaryButton(title: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(.subheadline, weight: .semibold))
                .foregroundColor(MMDesign.onInk)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 54)
                .background(MMDesign.ink)
                .clipShape(Capsule())
                .opacity(disabled ? 0.52 : 1)
        }
        .buttonStyle(MMPressStyle())
        .disabled(disabled)
        .accessibilityLabel(title)
        .accessibilityHint(disabled ? "当前不可用" : "继续")
    }

    private func loginMediaServer() async {
        busy = true
        errorText = nil
        defer { busy = false }
        do {
            let secrets = try await MediaServerClient.login(
                kind: kind, serverURL: serverURL, username: username, password: password)
            let account = CloudAccount(
                kind: kind,
                name: name.isEmpty ? kind.displayName : name,
                serverURL: MediaServerClient.normalizeBase(serverURL),
                username: username,
                secrets: secrets)
            store.addCloudAccount(account)
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func addManualPan() {
        // 安卓门槛校验通过才保存；失败明确文案、不保存、不关页，
        // 用户可改完再粘（旧实现零校验，毒值存成账号后才爆错）。
        switch ManualCredentialValidator.validate(kind: kind, raw: manualCredential) {
        case .valid(let secrets):
            errorText = nil
            store.addCloudAccount(CloudAccount(
                kind: kind, name: name.isEmpty ? kind.displayName : name, secrets: secrets))
            dismiss()
        case .invalid(let message):
            errorText = message
        }
    }
}

// MARK: - 扫码登录

struct CloudQRLoginView: View {
    let kind: CloudProviderKind
    /// 扫码确认后回调：调用方在此保存凭据并持久化（await 完成），
    /// 返回后本视图才自动退出弹窗（安卓时序：先保存，成功才 dismiss）。
    let onSuccess: ([String: String]) async -> Void
    /// 用户取消/下滑关闭（未扫码成功）时回调，播放弹窗据此记冷却。
    /// 保存完成且弹窗已退出后回调，播放场景据此自动重试同集同线路。
    var onFinished: (() -> Void)? = nil
    var onCancel: (() -> Void)? = nil
    /// 非 sheet 直达入口的退出动作（成功/取消均走此回调，
    /// 如截图模式根视图切回首页）。nil 时用系统 dismiss 关闭 sheet；
    /// 直达页不在 sheet 里，dismiss 是空操作，必须传此回调
    /// 才能真正退出二维码页。
    var onExit: (() -> Void)? = nil
    /// 截图验证用：直接呈现过期态（遮罩 + 点击刷新），不发网络请求。
    var initialExpiredForScreenshot = false

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var session: QRLoginSession?
    @State private var state: QRLoginState = .waiting
    @State private var errorText: String?
    @State private var pollTask: Task<Void, Never>?
    @State private var qrImageFailed = false
    @State private var finished = false
    @State private var saving = false
    /// 保存完成、成功态短暂展示中，随后自动退出。
    @State private var succeeded = false
    /// 代次号（安卓 attemptSeq）：刷新/关闭后旧会话结果一律丢弃。
    @State private var generation = 0
    @State private var actionFeedback: String?
    @State private var manualCredential = ""
    /// 非终局提示（轮询/交换重试中、本地软过期提示）：只提示不遮罩，
    /// 与 errorText（终局失败、触发刷新遮罩）严格分开。
    @State private var retryNotice: String?
    /// 已确认、正在换凭据且失败重试中（文案区别于等待扫码）。
    @State private var exchangingRetry = false

    private var isRefreshable: Bool {
        !succeeded && (state == .expired || state == .cancelled
                       || errorText != nil || qrImageFailed)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Spacer()
                // 二维码区整体可点击：过期/失败时点击自动生成新码并重启轮询，
                // 未过期点击也可手动刷新；保存中禁用。
                Button {
                    restartLogin()
                } label: {
                    ZStack {
                        qrImage
                            .frame(width: 240, height: 240)
                            .clipShape(RoundedRectangle(cornerRadius: 16))
                        if isRefreshable && !saving {
                            RoundedRectangle(cornerRadius: 16)
                                .fill(Color.black.opacity(0.55))
                                .frame(width: 240, height: 240)
                            VStack(spacing: 10) {
                                Image(systemName: "arrow.clockwise.circle.fill")
                                    .font(.system(.largeTitle, weight: .medium))
                                    .foregroundColor(.white)
                                Text(state == .cancelled ? "已取消，点击刷新"
                                     : "二维码已过期，点击刷新")
                                    .font(.system(.subheadline, weight: .semibold))
                                    .foregroundColor(.white)
                            }
                        }
                        if saving {
                            RoundedRectangle(cornerRadius: 16)
                                .fill(Color.black.opacity(0.45))
                                .frame(width: 240, height: 240)
                            VStack(spacing: 10) {
                                ProgressView().tint(.white)
                                Text("登录成功，正在保存…")
                                    .font(.system(.subheadline, weight: .semibold))
                                    .foregroundColor(.white)
                            }
                        }
                        if succeeded {
                            RoundedRectangle(cornerRadius: 16)
                                .fill(Color.black.opacity(0.45))
                                .frame(width: 240, height: 240)
                            VStack(spacing: 10) {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(.largeTitle, weight: .medium))
                                    .foregroundColor(.white)
                                Text("登录成功")
                                    .font(.system(.subheadline, weight: .semibold))
                                    .foregroundColor(.white)
                            }
                        }
                    }
                    .padding(20)
                    .mmCard(radius: 30)
                    .contentShape(RoundedRectangle(cornerRadius: 30))
                }
                .buttonStyle(.plain)
                .disabled(saving || succeeded)
                .accessibilityLabel(qrAccessibilityLabel)
                .accessibilityHint(saving || succeeded ? "请等待自动完成" : "点按重新生成二维码")
                Text(statusText)
                    .font(.system(.callout, weight: .semibold))
                    .foregroundColor(MMDesign.textPrimary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("扫码状态，\(statusText)")
                if let errorText {
                    Text(errorText)
                        .font(.system(.caption))
                        .foregroundColor(MMDesign.danger)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, MMDesign.Space.page)
                        .accessibilityLabel("扫码失败，\(errorText)")
                }
                if let retryNotice, errorText == nil, !saving, !succeeded {
                    Text(retryNotice)
                        .font(.system(.caption))
                        .foregroundColor(MMDesign.textSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, MMDesign.Space.page)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(retryNotice)
                }
                if session != nil && !succeeded {
                    // 同机扫码配套：二维码在本机屏幕上没法用本机网盘 App 扫，
                    // 存相册后去网盘 App 相册扫码，或复制登录链接。
                    HStack(spacing: 12) {
                        Button {
                            Task { await saveQRToAlbum() }
                        } label: {
                            Label("保存到相册", systemImage: "square.and.arrow.down")
                                .font(.system(.subheadline, weight: .semibold))
                                .foregroundColor(MMDesign.textPrimary)
                                .padding(.horizontal, 18).frame(minHeight: 48)
                                .mmGlass(radius: 22)
                        }
                        .buttonStyle(MMPressStyle())
                        .disabled(isRefreshable || saving)
                        .opacity(isRefreshable || saving ? 0.52 : 1)
                        .accessibilityLabel("保存二维码到相册")
                        .accessibilityHint(isRefreshable ? "二维码已失效，先刷新" : "保存后在网盘 App 里用相册扫码")
                        if let content = session?.qrContent, content.hasPrefix("http") {
                            Button {
                                UIPasteboard.general.string = content
                                actionFeedback = "登录链接已复制"
                            } label: {
                                Label("复制登录链接", systemImage: "link")
                                    .font(.system(.subheadline, weight: .semibold))
                                    .foregroundColor(MMDesign.textPrimary)
                                    .padding(.horizontal, 18).frame(minHeight: 48)
                                    .mmGlass(radius: 22)
                            }
                            .buttonStyle(MMPressStyle())
                            .disabled(isRefreshable || saving)
                            .opacity(isRefreshable || saving ? 0.52 : 1)
                            .accessibilityLabel("复制登录链接")
                            .accessibilityHint(isRefreshable ? "二维码已失效，先刷新" : "复制后到浏览器打开确认")
                        }
                    }
                    if let actionFeedback {
                        Text(actionFeedback)
                            .font(.system(.caption))
                            .foregroundColor(MMDesign.textSecondary)
                            .accessibilityLabel(actionFeedback)
                    }
                    Text("本机扫码：保存到相册后，打开\(kind.displayName) App 用相册扫码确认。")
                        .font(.system(.caption))
                        .foregroundColor(MMDesign.textSecondary)
                        .multilineTextAlignment(.center)
                }
                if isRefreshable {
                    Button("刷新二维码") {
                        restartLogin()
                    }
                    .font(.system(.subheadline, weight: .semibold))
                    .foregroundColor(MMDesign.onInk)
                    .padding(.horizontal, 28)
                    .frame(minHeight: 48)
                    .background(MMDesign.ink)
                    .clipShape(Capsule())
                    .accessibilityLabel("刷新二维码")
                    .accessibilityHint("重新生成二维码并继续等待扫码")
                    // 二维码生成失败时手动粘贴入口必须可见，
                    // 播放弹窗场景没有添加账号页可退回去填。
                    VStack(alignment: .leading, spacing: 10) {
                        Text("或手动粘贴凭据")
                            .font(.system(.caption, weight: .semibold))
                            .foregroundColor(MMDesign.textSecondary)
                        TextField(kind.manualCredentialHint, text: $manualCredential)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.subheadline))
                            .foregroundColor(MMDesign.textPrimary)
                            .padding(.horizontal, 16)
                            .frame(minHeight: 52)
                            .background(MMDesign.bgSubtle)
                            .clipShape(RoundedRectangle(cornerRadius: 18))
                            .accessibilityLabel("手动凭据")
                            .accessibilityHint(kind.manualCredentialHint)
                        let manualDisabled = manualCredential
                            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        Button {
                            submitManualCredential()
                        } label: {
                            Text("用手动凭据登录")
                                .font(.system(.subheadline, weight: .semibold))
                                .foregroundColor(MMDesign.textPrimary)
                                .frame(maxWidth: .infinity)
                                .frame(minHeight: 48)
                                .mmGlass(radius: 24)
                                .opacity(manualDisabled ? 0.52 : 1)
                        }
                        .buttonStyle(MMPressStyle())
                        .disabled(manualDisabled || saving)
                        .accessibilityLabel("用手动凭据登录")
                        .accessibilityHint(manualDisabled ? "先粘贴手动凭据" : "保存凭据并完成登录")
                    }
                }
                Spacer()
            }
            .padding(.horizontal, MMDesign.Space.page)
            .dynamicTypeSize(...DynamicTypeSize.accessibility3)
            .navigationTitle("\(kind.displayName)扫码登录")
            .mmNavigationBar()
            .mmPageBackground()
            .toolbar {
                // 保存中/已成功后不再显示取消：成功后只等自动退出。
                if QRLoginSuccessExit.showsCancel(saving: saving,
                                                  succeeded: succeeded) {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") {
                            generation += 1
                            pollTask?.cancel()
                            pollTask = nil
                            if !finished {
                                finished = true
                                onCancel?()
                            }
                            if let onExit {
                                onExit()
                            } else {
                                dismiss()
                            }
                        }
                    }
                }
            }
            .onAppear {
                if initialExpiredForScreenshot {
                    session = QRLoginSession(qrContent: "expired-demo-qr",
                                             qrImageURL: nil, context: [:])
                    state = .expired
                } else {
                    restartLogin()
                }
            }
            .onDisappear {
                generation += 1
                pollTask?.cancel()
                pollTask = nil
                if !finished {
                    finished = true
                    onCancel?()
                }
            }
            .onChange(of: scenePhase) { phase in
                // 回前台立即轮询一次（安卓 80ms），用户在网盘 App 确认后
                // 切回来不用等下一个 3s 周期。
                guard phase == .active, let session, !saving, !succeeded, !finished,
                      state == .waiting || state == .scanned else { return }
                let gen = generation
                pollTask?.cancel()
                pollTask = Task {
                    await poll(session, generation: gen,
                               initialDelay: QRLoginPolling.foregroundDelay)
                }
            }
            .interactiveDismissDisabled(saving || succeeded)
        }
    }

    private var qrAccessibilityLabel: String {
        if succeeded { return "登录成功，即将自动退出" }
        if saving { return "登录成功，正在保存" }
        if session == nil && errorText == nil { return "正在获取二维码" }
        if qrImageFailed { return "二维码加载失败，点按刷新" }
        if errorText != nil { return "二维码获取失败，点按刷新" }
        switch state {
        case .waiting: return "\(kind.displayName)二维码，等待扫码"
        case .scanned: return "已扫码，请在手机上确认"
        case .confirmed: return "登录成功"
        case .expired: return "二维码已过期，点按刷新"
        case .cancelled: return "已取消登录，点按重新扫码"
        }
    }

    private var statusText: String {
        if succeeded { return "登录成功" }
        if saving { return "登录成功，正在保存…" }
        if exchangingRetry { return "已扫码确认，正在换取登录凭据…" }
        if session == nil && errorText == nil { return "正在获取最新二维码…" }
        switch state {
        case .waiting: return "用\(kind.displayName) App 扫码"
        case .scanned: return "已扫码，请在手机上确认"
        case .confirmed: return "登录成功"
        case .expired: return "二维码已过期，点击二维码刷新"
        case .cancelled: return "已取消登录，点击二维码重新扫码"
        }
    }

    @ViewBuilder
    private var qrImage: some View {
        if let session {
            if let imageURL = session.qrImageURL, let url = URL(string: imageURL) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFit()
                            .onAppear { qrImageFailed = false }
                    case .failure:
                        VStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.system(.title, weight: .light))
                                .foregroundColor(MMDesign.danger)
                            Text("二维码加载失败")
                                .font(.system(.caption))
                                .foregroundColor(MMDesign.textSecondary)
                        }
                        .onAppear { qrImageFailed = true }
                    case .empty:
                        ProgressView()
                    @unknown default:
                        ProgressView()
                    }
                }
            } else if let image = Self.makeQRCode(session.qrContent) {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
            } else {
                ProgressView()
            }
        } else {
            ProgressView()
        }
    }

    private static let qrCIContext = CIContext()

    static func makeQRCode(_ content: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(content.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        guard let cg = qrCIContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    /// 保存二维码图片到相册（百度为图片 URL 先下载，其余本地生成）。
    private func saveQRToAlbum() async {
        guard let session else { return }
        let image: UIImage?
        if let imageURL = session.qrImageURL, let url = URL(string: imageURL),
           let (data, _) = try? await URLSession.shared.data(from: url) {
            image = UIImage(data: data)
        } else {
            image = Self.makeQRCode(session.qrContent)
        }
        guard let image else {
            actionFeedback = "二维码图片生成失败"
            return
        }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            actionFeedback = "没有相册权限，可改用复制登录链接"
            return
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            }
            actionFeedback = "已保存到相册，去\(kind.displayName) App 相册扫码"
        } catch {
            actionFeedback = "保存失败：\(error.localizedDescription)"
        }
    }

    /// 点击二维码/刷新按钮：作废旧会话，立即生成新码并重启轮询。
    private func restartLogin() {
        guard !saving, !succeeded, !finished else { return }
        generation += 1
        let gen = generation
        pollTask?.cancel()
        errorText = nil
        retryNotice = nil
        exchangingRetry = false
        actionFeedback = nil
        qrImageFailed = false
        state = .waiting
        session = nil
        pollTask = Task { await start(generation: gen) }
    }

    private func start(generation gen: Int) async {
        do {
            let newSession = try await CloudService.startQRLogin(kind: kind)
            guard gen == generation, !Task.isCancelled, !finished else { return }
            session = newSession
            await poll(newSession, generation: gen,
                       initialDelay: QRLoginPolling.firstDelay)
        } catch {
            guard gen == generation, !Task.isCancelled, !finished else { return }
            state = .expired
            errorText = CloudHTTP.chineseMessage(for: error, context: .generate)
        }
    }

    private func submitManualCredential() {
        guard !finished, !saving, !succeeded else { return }
        // 先校验后停轮询：校验失败只报错、不保存、不作废当前会话，
        // 用户改完可再粘；通过才走统一成功时序。
        switch ManualCredentialValidator.validate(kind: kind, raw: manualCredential) {
        case .invalid(let message):
            errorText = message
        case .valid(let secrets):
            generation += 1
            let gen = generation
            pollTask?.cancel()
            pollTask = nil
            Task {
                await completeSuccess(secrets: secrets, generation: gen)
            }
        }
    }

    /// 成功统一时序（所有入口一致）：先保存 Cookie 并持久化+同步
    /// （await onSuccess），成功态短暂展示约 0.8s，再自动退出——
    /// sheet 入口 dismiss 关弹窗，直达页走调用方自定义退出切回首页；
    /// 退出后 onFinished 供播放场景重试同集同线路。
    private func completeSuccess(secrets: [String: String],
                                 generation gen: Int) async {
        state = .confirmed
        saving = true
        errorText = nil
        retryNotice = nil
        exchangingRetry = false
        await onSuccess(secrets)
        guard gen == generation else { return }
        saving = false
        succeeded = true
        finished = true
        try? await Task.sleep(nanoseconds: UInt64(
            QRLoginSuccessExit.successDisplayDelay * 1_000_000_000))
        guard gen == generation else { return }
        switch QRLoginSuccessExit.decide(hasCustomExit: onExit != nil) {
        case .customExit:
            onExit?()
        case .dismissSheet:
            dismiss()
        }
        onFinished?()
    }

    /// 轮询状态机（安卓节奏：首轮 1.5s、后续 3s）：
    /// confirmed 且凭据非空 → 保存持久化（await onSuccess）→ 自动退出弹窗；
    /// 服务端 expired/cancelled → 过期遮罩，点击二维码刷新（服务端为准）；
    /// 本地 TTL 只兜底（QRLocalExpiryPolicy：300s 软提示不遮罩、
    /// 900s 才遮罩，交换阶段豁免）；
    /// 交换凭据失败单独计数封顶 20 次（QRPollErrorPolicy，对齐安卓
    /// cachedTicket 无限重试的有界版），不计入普通轮询 5 次封顶，
    /// 重试中文案明确区分「交换重试中」，不装作等待扫码/已过期。
    private func poll(_ session: QRLoginSession, generation gen: Int,
                      initialDelay: TimeInterval) async {
        var delay = initialDelay
        var pollErrors = 0
        var exchangeErrors = 0

        // 本地过期兜底判定：返回 false 表示已进过期遮罩、停止轮询。
        func localExpiryAllowsPolling() -> Bool {
            let hasTicket = !(session.cookieJar.cachedTicket ?? "").isEmpty
            switch QRLocalExpiryPolicy.decide(
                age: Date().timeIntervalSince(session.createdAt),
                hasCachedTicket: hasTicket) {
            case .active:
                return true
            case .softNotice:
                // 只提示不遮罩、继续轮询；已扫码/已有重试提示时不覆盖。
                if state == .waiting, retryNotice == nil {
                    retryNotice = "二维码已生成一会儿了，可能已过期；若扫码无反应，点二维码刷新。"
                }
                return true
            case .expiredFallback:
                state = .expired
                errorText = nil
                retryNotice = nil
                exchangingRetry = false
                return false
            }
        }

        while gen == generation, !finished, !saving {
            guard localExpiryAllowsPolling() else { return }
            do {
                try await Task.sleep(
                    nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                return
            }
            delay = QRLoginPolling.interval
            guard gen == generation, !finished, !saving else { return }
            guard localExpiryAllowsPolling() else { return }
            do {
                let (newState, secrets) = try await CloudService.pollQRLogin(
                    kind: kind, session: session)
                guard gen == generation, !finished else { return }
                pollErrors = 0
                exchangeErrors = 0
                switch QRLoginDecision.decide(state: newState, secrets: secrets) {
                case .keepPolling:
                    state = newState
                    errorText = nil
                    retryNotice = nil
                    exchangingRetry = false
                case .expiredRefreshable:
                    state = newState
                    errorText = nil
                    retryNotice = nil
                    exchangingRetry = false
                    return
                case .failRefreshable:
                    state = .expired
                    errorText = "登录确认后未拿到凭据，点击二维码重新扫码"
                    retryNotice = nil
                    exchangingRetry = false
                    return
                case .saveAndDismiss:
                    guard let secrets else { return }
                    // 先保存 Cookie 并持久化 + 同步 CSP 桥，成功态短暂
                    // 展示后自动退出，调用方随后自动重试播放。
                    await completeSuccess(secrets: secrets, generation: gen)
                    return
                }
            } catch {
                guard gen == generation, !finished, !Task.isCancelled else { return }
                let hasTicket = !(session.cookieJar.cachedTicket ?? "").isEmpty
                if hasTicket {
                    exchangeErrors += 1
                } else {
                    pollErrors += 1
                }
                let decision = QRPollErrorPolicy.decide(
                    hasCachedTicket: hasTicket,
                    pollErrors: pollErrors,
                    exchangeErrors: exchangeErrors)
                switch decision {
                case .retryExchange(let attempt):
                    // 已扫码确认、正在换凭据：明确提示重试中，
                    // 不进过期遮罩、不让用户重复扫码。
                    state = .scanned
                    exchangingRetry = true
                    errorText = nil
                    retryNotice = "换取登录凭据暂时失败，正在自动重试（第\(attempt)/\(QRPollErrorPolicy.maxExchangeErrors) 次），请勿重复扫码。"
                case .retryPoll(let attempt):
                    exchangingRetry = false
                    if attempt >= 2 {
                        retryNotice = "网络不稳，扫码状态查询暂时失败，正在自动重试（第\(attempt) 次）…"
                    }
                case .giveUpPoll, .giveUpExchange:
                    state = .expired
                    exchangingRetry = false
                    retryNotice = nil
                    let message = CloudHTTP.chineseMessage(
                        for: error, context: decision.errorContext)
                    errorText = (message.contains("点击") || message.contains("点「"))
                        ? message
                        : message + " 点击二维码刷新重试。"
                    return
                }
            }
        }
    }
}

// MARK: - 文件浏览

struct CloudBrowseView: View {
    @EnvironmentObject private var store: AppStore
    let account: CloudAccount
    let parentId: String?
    let title: String

    @State private var items: [CloudItem] = []
    @State private var loading = true
    @State private var errorText: String?
    @State private var playErrorText: String?
    @State private var playing: PlayContext?
    @State private var resolvingId: String?

    private struct PlayContext: Identifiable {
        let id = UUID()
        let title: String
        let result: PlayResult
        /// 同目录字幕上下文（候选为空也带，播放器明示无字幕）。
        let cloudSubtitle: CloudSubtitleContext
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                if loading {
                    LoadingView(message: "正在加载文件…")
                        .padding(.top, 60)
                        .accessibilityLabel("正在加载文件")
                } else if let errorText {
                    EmptyStateView(
                        title: "加载失败",
                        message: errorText,
                        systemImage: "exclamationmark.triangle",
                        actionTitle: "重试"
                    ) {
                        Task { await load(forceRefresh: true) }
                    }
                    .padding(.top, 60)
                    .padding(.horizontal, MMDesign.Space.page)
                    .accessibilityLabel("加载失败，\(errorText)")
                } else if items.isEmpty {
                    EmptyStateView(
                        title: "这里是空的",
                        message: "这个文件夹里暂时没有可显示的文件。",
                        systemImage: "folder"
                    )
                    .padding(.top, 60)
                    .padding(.horizontal, MMDesign.Space.page)
                } else {
                    ForEach(items) { item in
                        row(item)
                    }
                }
            }
            .padding(.horizontal, MMDesign.Space.page)
            .padding(.vertical, 16)
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .navigationTitle(title)
        .mmNavigationBar()
        .mmCloudBackButton()
        .mmHideTabBar()
        .mmPageBackground()
        .task { await load(forceRefresh: false) }
        .refreshable { await load(forceRefresh: true) }
        .alert("无法播放", isPresented: Binding(
            get: { playErrorText != nil },
            set: { if !$0 { playErrorText = nil } })) {
            Button("好", role: .cancel) { playErrorText = nil }
        } message: {
            Text(playErrorText ?? "")
        }
        .fullScreenCover(item: $playing) { context in
            PlayerView(title: context.title, result: context.result,
                       cloudSubtitle: context.cloudSubtitle)
        }
    }

    @ViewBuilder
    private func row(_ item: CloudItem) -> some View {
        if item.isFolder {
            NavigationLink {
                CloudBrowseView(account: currentAccount, parentId: item.id, title: item.name)
            } label: {
                rowContent(item)
            }
            .buttonStyle(MMPressStyle())
            .accessibilityLabel(rowAccessibilityLabel(item))
            .accessibilityHint("打开这个文件夹")
        } else {
            Button {
                Task { await play(item) }
            } label: {
                rowContent(item)
            }
            .buttonStyle(MMPressStyle())
            .disabled(resolvingId != nil)
            .accessibilityLabel(rowAccessibilityLabel(item))
            .accessibilityHint(item.isVideo
                               ? (resolvingId == item.id ? "正在解析播放地址" : "播放这个视频")
                               : "这个文件不能直接播放")
        }
    }

    /// 账号凭据可能在浏览中被刷新，始终读 store 最新值。
    private var currentAccount: CloudAccount {
        store.cloudAccounts.first { $0.id == account.id } ?? account
    }

    private func rowContent(_ item: CloudItem) -> some View {
        HStack(spacing: 14) {
            thumb(item)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name)
                    .font(.system(.callout, weight: .semibold))
                    .foregroundColor(MMDesign.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if let subtitle = subtitle(item) {
                    Text(subtitle)
                        .font(.system(.caption))
                        .foregroundColor(MMDesign.textSecondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            Spacer(minLength: 8)
            if resolvingId == item.id {
                ProgressView()
                    .accessibilityLabel("正在解析")
            } else {
                Image(systemName: item.isFolder ? "chevron.right" : (item.isVideo ? "play.circle.fill" : "doc.text"))
                    .font(.system(item.isFolder ? .footnote : (item.isVideo ? .title2 : .headline), weight: .semibold))
                    .foregroundColor(item.isFolder || !item.isVideo ? MMDesign.textSecondary : MMDesign.textPrimary)
            }
        }
        .padding(16)
        .mmCard()
    }

    @ViewBuilder
    private func thumb(_ item: CloudItem) -> some View {
        if let thumb = item.thumbnailURL, URL(string: thumb) != nil {
            PosterView(urlString: thumb, fillFrame: true, cornerRadius: 16, maxPixel: 240)
                .frame(width: 52, height: 52)
        } else {
            Image(systemName: item.isFolder ? "folder.fill" : (item.isVideo ? "film" : "doc"))
                .font(.system(.title3, weight: .medium))
                .foregroundColor(MMDesign.textPrimary)
                .frame(width: 52, height: 52)
                .mmGlass(radius: 16)
        }
    }

    private func rowAccessibilityLabel(_ item: CloudItem) -> String {
        var parts = [item.name]
        if item.isFolder {
            parts.append("文件夹")
        } else if item.isVideo {
            parts.append(resolvingId == item.id ? "视频，正在解析" : "视频")
        } else {
            parts.append("文件")
        }
        if let subtitle = subtitle(item) { parts.append(subtitle) }
        return parts.joined(separator: "，")
    }

    private func subtitle(_ item: CloudItem) -> String? {
        var parts: [String] = []
        if let mediaType = item.mediaType, !mediaType.isEmpty {
            parts.append(mediaType)
        }
        if let sizeText = item.sizeText {
            parts.append(sizeText)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func load(forceRefresh: Bool = false) async {
        let cacheKey = "\(account.id.uuidString)::\(parentId ?? "root")"
        if !forceRefresh {
            switch LocalCache.shared.lookup(namespace: "cloud-browse", key: cacheKey, as: [CloudItem].self) {
            case .fresh(let cached):
                items = cached
                loading = false
                errorText = nil
                return
            case .stale(let cached):
                items = cached
                loading = false
                errorText = nil
            case .miss:
                loading = items.isEmpty
            }
        } else {
            loading = items.isEmpty
        }
        errorText = nil
        do {
            let (loaded, updated) = try await CloudService.browse(
                account: currentAccount, parentId: parentId)
            if let updated {
                store.updateCloudSecrets(id: account.id, secrets: updated)
            }
            // 文件夹在前，其余按名称。
            let sorted = loaded.sorted {
                if $0.isFolder != $1.isFolder { return $0.isFolder }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            items = sorted
            LocalCache.shared.store(sorted, namespace: "cloud-browse", key: cacheKey,
                                    ttl: 90, staleTTL: 1800)
        } catch {
            if items.isEmpty {
                errorText = error.localizedDescription
            }
        }
        loading = false
    }

    private func play(_ item: CloudItem) async {
        guard item.isVideo else {
            playErrorText = "「\(item.name)」不是受支持的视频文件，无法直接播放。"
            return
        }
        resolvingId = item.id
        defer { resolvingId = nil }
        do {
            let (result, updated) = try await CloudService.playURL(
                account: currentAccount, item: item)
            if let updated {
                store.updateCloudSecrets(id: account.id, secrets: updated)
            }
            playing = PlayContext(
                title: item.name, result: result,
                cloudSubtitle: makeCloudSubtitleContext(for: item))
        } catch {
            playErrorText = error.localizedDescription
        }
    }

    /// 同目录字幕：以当前目录文件列表为据挑候选（同名/语言
    /// 后缀/集号，见 CloudSubtitleMatcher），播放器内依次
    /// 下载解析；无候选也给上下文，播放器明示无字幕。
    /// 此前同目录列表从未筛字幕，网盘里放的字幕永远加载不了。
    private func makeCloudSubtitleContext(
        for item: CloudItem) -> CloudSubtitleContext {
        let candidates = CloudSubtitleMatcher.candidates(
            videoName: item.name, siblings: items)
        let account = currentAccount
        let appStore = store
        return CloudSubtitleContext(
            candidateNames: candidates.map(\.name)
        ) {
            guard !candidates.isEmpty else { return .none }
            for candidate in candidates.prefix(3) {
                do {
                    let (subResult, updated) = try await CloudService
                        .playURL(account: account, item: candidate)
                    if let updated {
                        await MainActor.run {
                            appStore.updateCloudSecrets(
                                id: account.id, secrets: updated)
                        }
                    }
                    guard let url = URL(string: subResult.url) else {
                        continue
                    }
                    let cues = await ExternalSubtitleLoader.fetch(
                        url: url, headers: subResult.headers,
                        fileName: candidate.name)
                    if !cues.isEmpty {
                        return .loaded(fileName: candidate.name,
                                       cues: cues)
                    }
                } catch {
                    continue
                }
            }
            return .failed(fileName: candidates[0].name)
        }
    }
}

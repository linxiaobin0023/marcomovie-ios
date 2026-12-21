import CoreImage.CIFilterBuiltins
import SwiftUI

// MARK: - 网盘与媒体库首页（D4：黑白灰 + 玻璃，20pt 边距）

struct CloudHomeView: View {
    @EnvironmentObject private var store: AppStore
    @State private var showAdd = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if store.cloudAccounts.isEmpty {
                    emptyState
                } else {
                    ForEach(store.cloudAccounts) { account in
                        NavigationLink {
                            CloudBrowseView(account: account, parentId: nil, title: account.name)
                        } label: {
                            accountRow(account)
                        }
                        .buttonStyle(MMPressStyle())
                        .contextMenu {
                            Button(role: .destructive) {
                                store.deleteCloudAccount(id: account.id)
                            } label: {
                                Label("删除账号", systemImage: "trash")
                            }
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
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(MMDesign.onInk)
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background(MMDesign.ink)
                    .clipShape(Capsule())
                }
                .buttonStyle(MMPressStyle())
            }
            .padding(.horizontal, MMDesign.Space.page)
            .padding(.vertical, 20)
        }
        .navigationTitle("网盘与媒体库")
        .mmNavigationBar()
        .mmHideTabBar()
        .mmPageBackground()
        .sheet(isPresented: $showAdd) {
            CloudAddAccountView()
                .environmentObject(store)
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("把你的片库接进来")
                .font(MMDesign.Typography.title)
                .foregroundColor(MMDesign.textPrimary)
            Text("支持 Emby / Jellyfin / AList 媒体库，以及阿里云盘、百度网盘、夸克、115 扫码登录。凭据只加密保存在本机。")
                .font(MMDesign.Typography.body)
                .foregroundColor(MMDesign.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .mmCard()
    }

    private func accountRow(_ account: CloudAccount) -> some View {
        HStack(spacing: 14) {
            Image(systemName: account.kind.systemImage)
                .font(.system(size: 20, weight: .medium))
                .foregroundColor(MMDesign.textPrimary)
                .frame(width: 48, height: 48)
                .mmGlass(radius: 16)
            VStack(alignment: .leading, spacing: 3) {
                Text(account.name)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(MMDesign.textPrimary)
                    .lineLimit(1)
                Text(account.kind.isMediaServer
                     ? "\(account.kind.displayName) · \(account.serverURL)"
                     : account.kind.displayName)
                    .font(MMDesign.Typography.caption)
                    .foregroundColor(MMDesign.textSecondary)
                    .lineLimit(1)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(MMDesign.textTertiary)
        }
        .padding(16)
        .mmCard()
    }
}

// MARK: - 添加账号

struct CloudAddAccountView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var kind: CloudProviderKind = .emby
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
                            .font(MMDesign.Typography.caption)
                            .foregroundColor(MMDesign.danger)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, MMDesign.Space.page)
                .padding(.vertical, 20)
            }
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
                    let account = CloudAccount(
                        kind: kind,
                        name: name.isEmpty ? kind.displayName : name,
                        secrets: secrets)
                    store.addCloudAccount(account)
                    dismissAfterQR = true
                    showQR = false
                }
            }
        }
    }

    private var kindPicker: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("类型")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(MMDesign.textPrimary)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 3),
                      spacing: 12) {
                ForEach(CloudProviderKind.allCases) { candidate in
                    Button {
                        kind = candidate
                        errorText = nil
                    } label: {
                        VStack(spacing: 8) {
                            Image(systemName: candidate.systemImage)
                                .font(.system(size: 20, weight: .medium))
                            Text(candidate.displayName)
                                .font(.system(size: 13, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundColor(kind == candidate ? MMDesign.onInk : MMDesign.textPrimary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 76)
                        .background(kind == candidate ? MMDesign.ink : MMDesign.bgCard)
                        .clipShape(RoundedRectangle(cornerRadius: 20))
                    }
                    .buttonStyle(MMPressStyle())
                }
            }
        }
    }

    private func field(_ title: String, text: Binding<String>,
                       placeholder: String, secure: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(MMDesign.Typography.caption)
                .foregroundColor(MMDesign.textSecondary)
            Group {
                if secure {
                    SecureField(placeholder, text: text)
                } else {
                    TextField(placeholder, text: text)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            }
            .font(.system(size: 15))
            .foregroundColor(MMDesign.textPrimary)
            .padding(.horizontal, 16)
            .frame(height: 52)
            .mmCard(radius: 18)
        }
    }

    private var mediaServerForm: some View {
        VStack(alignment: .leading, spacing: 16) {
            field("名称（可选）", text: $name, placeholder: kind.displayName)
            field("服务器地址", text: $serverURL, placeholder: "http://192.168.1.10:8096")
            field(kind == .alist ? "用户名（游客留空）" : "用户名",
                  text: $username, placeholder: "用户名")
            field("密码", text: $password, placeholder: "密码", secure: true)
            primaryButton(title: busy ? "连接中…" : "连接并添加", disabled: busy || serverURL.isEmpty) {
                Task { await loginMediaServer() }
            }
            Text("密码只用于换取登录令牌，不会保存；令牌加密保存在本机。")
                .font(MMDesign.Typography.caption)
                .foregroundColor(MMDesign.textTertiary)
        }
    }

    private var panForm: some View {
        VStack(alignment: .leading, spacing: 16) {
            field("名称（可选）", text: $name, placeholder: kind.displayName)
            primaryButton(title: "扫码登录", disabled: false) {
                showQR = true
            }
            Text("用\(kind.displayName) App 扫码确认。登录凭据加密保存在本机，不经过任何服务器中转。")
                .font(MMDesign.Typography.caption)
                .foregroundColor(MMDesign.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            field("手动凭据（扫码不可用时）", text: $manualCredential,
                  placeholder: kind.manualCredentialHint)
            let manualDisabled = manualCredential.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            Button {
                addManualPan()
            } label: {
                Text("用手动凭据添加")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(MMDesign.textPrimary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .mmGlass(radius: 26)
                    .opacity(manualDisabled ? 0.4 : 1)
            }
            .buttonStyle(MMPressStyle())
            .disabled(manualDisabled)
        }
    }

    private func primaryButton(title: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(MMDesign.onInk)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(MMDesign.ink)
                .clipShape(Capsule())
                .opacity(disabled ? 0.4 : 1)
        }
        .buttonStyle(MMPressStyle())
        .disabled(disabled)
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
        let value = manualCredential.trimmingCharacters(in: .whitespacesAndNewlines)
        let secrets: [String: String]
        switch kind {
        case .aliyun: secrets = ["refreshToken": value]
        default: secrets = ["cookie": value]
        }
        store.addCloudAccount(CloudAccount(
            kind: kind, name: name.isEmpty ? kind.displayName : name, secrets: secrets))
        dismiss()
    }
}

// MARK: - 扫码登录

struct CloudQRLoginView: View {
    let kind: CloudProviderKind
    let onSuccess: ([String: String]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var session: QRLoginSession?
    @State private var state: QRLoginState = .waiting
    @State private var errorText: String?
    @State private var polling = false
    @State private var pollTask: Task<Void, Never>?
    @State private var qrImageFailed = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Spacer()
                qrImage
                    .frame(width: 240, height: 240)
                    .padding(20)
                    .mmCard(radius: 30)
                Text(statusText)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(MMDesign.textPrimary)
                if let errorText {
                    Text(errorText)
                        .font(MMDesign.Typography.caption)
                        .foregroundColor(MMDesign.danger)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, MMDesign.Space.page)
                }
                if state == .expired || state == .cancelled || errorText != nil || qrImageFailed {
                    Button("刷新二维码") {
                        restartLogin()
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(MMDesign.onInk)
                    .padding(.horizontal, 28)
                    .frame(height: 48)
                    .background(MMDesign.ink)
                    .clipShape(Capsule())
                }
                Spacer()
            }
            .padding(.horizontal, MMDesign.Space.page)
            .navigationTitle("\(kind.displayName)扫码登录")
            .mmNavigationBar()
            .mmPageBackground()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        polling = false
                        pollTask?.cancel()
                        pollTask = nil
                        dismiss()
                    }
                }
            }
            .onAppear { restartLogin() }
            .onDisappear {
                polling = false
                pollTask?.cancel()
                pollTask = nil
            }
        }
    }

    private var statusText: String {
        switch state {
        case .waiting: return "用\(kind.displayName) App 扫码"
        case .scanned: return "已扫码，请在手机上确认"
        case .confirmed: return "登录成功"
        case .expired: return "二维码已过期"
        case .cancelled: return "已取消登录"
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
                                .font(.system(size: 28, weight: .light))
                                .foregroundColor(MMDesign.danger)
                            Text("二维码加载失败")
                                .font(MMDesign.Typography.caption)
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

    private func restartLogin() {
        polling = false
        pollTask?.cancel()
        pollTask = Task { await start() }
    }

    private func start() async {
        errorText = nil
        qrImageFailed = false
        state = .waiting
        session = nil
        do {
            let newSession = try await CloudService.startQRLogin(kind: kind)
            guard !Task.isCancelled else { return }
            session = newSession
            await poll(newSession)
        } catch {
            guard !Task.isCancelled else { return }
            errorText = error.localizedDescription
        }
    }

    private func poll(_ session: QRLoginSession) async {
        polling = true
        // 最长轮询约 5 分钟。
        for _ in 0..<150 {
            guard polling, !Task.isCancelled else { return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard polling, !Task.isCancelled else { return }
            do {
                let (newState, secrets) = try await CloudService.pollQRLogin(kind: kind, session: session)
                guard polling, !Task.isCancelled else { return }
                state = newState
                switch newState {
                case .confirmed:
                    polling = false
                    if let secrets { onSuccess(secrets) }
                    return
                case .expired, .cancelled:
                    polling = false
                    return
                case .waiting, .scanned:
                    continue
                }
            } catch {
                // 单次轮询失败不中断（百度 unicast 是长轮询，超时常见）。
                continue
            }
        }
        guard polling, !Task.isCancelled else { return }
        polling = false
        state = .expired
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
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                if loading {
                    ProgressView()
                        .padding(.top, 60)
                } else if let errorText {
                    VStack(spacing: 14) {
                        Text(errorText)
                            .font(MMDesign.Typography.body)
                            .foregroundColor(MMDesign.textSecondary)
                            .multilineTextAlignment(.center)
                        Button("重试") { Task { await load(forceRefresh: true) } }
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(MMDesign.onInk)
                            .padding(.horizontal, 28)
                            .frame(height: 48)
                            .background(MMDesign.ink)
                            .clipShape(Capsule())
                    }
                    .padding(.top, 60)
                    .padding(.horizontal, MMDesign.Space.page)
                } else if items.isEmpty {
                    Text("这里是空的")
                        .font(MMDesign.Typography.body)
                        .foregroundColor(MMDesign.textSecondary)
                        .padding(.top, 60)
                } else {
                    ForEach(items) { item in
                        row(item)
                    }
                }
            }
            .padding(.horizontal, MMDesign.Space.page)
            .padding(.vertical, 16)
        }
        .navigationTitle(title)
        .mmNavigationBar()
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
            PlayerView(title: context.title, result: context.result)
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
        } else {
            Button {
                Task { await play(item) }
            } label: {
                rowContent(item)
            }
            .buttonStyle(MMPressStyle())
            .disabled(resolvingId != nil)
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
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(MMDesign.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if let subtitle = subtitle(item) {
                    Text(subtitle)
                        .font(MMDesign.Typography.caption)
                        .foregroundColor(MMDesign.textSecondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if resolvingId == item.id {
                ProgressView()
            } else {
                Image(systemName: item.isFolder ? "chevron.right" : (item.isVideo ? "play.circle.fill" : "doc.text"))
                    .font(.system(size: item.isFolder ? 13 : (item.isVideo ? 26 : 18), weight: .semibold))
                    .foregroundColor(item.isFolder || !item.isVideo ? MMDesign.textTertiary : MMDesign.textPrimary)
            }
        }
        .padding(14)
        .mmCard(radius: 22)
    }

    @ViewBuilder
    private func thumb(_ item: CloudItem) -> some View {
        if let thumb = item.thumbnailURL, URL(string: thumb) != nil {
            PosterView(urlString: thumb, fillFrame: true, cornerRadius: 14)
                .frame(width: 52, height: 52)
        } else {
            Image(systemName: item.isFolder ? "folder.fill" : (item.isVideo ? "film" : "doc"))
                .font(.system(size: 20, weight: .medium))
                .foregroundColor(MMDesign.textPrimary)
                .frame(width: 52, height: 52)
                .mmGlass(radius: 14)
        }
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
            playing = PlayContext(title: item.name, result: result)
        } catch {
            playErrorText = error.localizedDescription
        }
    }
}

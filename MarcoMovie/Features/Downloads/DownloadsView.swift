import SwiftUI

/// 下载页：HTTP 后台下载 + BT/磁力（libtorrent，边下边播）统一管理。
struct DownloadsView: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject private var manager = DownloadManager.shared
    @ObservedObject private var torrents = TorrentManager.shared
    @State private var addKind = 0 // 0 直链 1 磁力

    @State private var showAddSheet = false
    @State private var newTitle = ""
    @State private var newURL = ""
    @State private var addError: String? = nil
    @State private var noticeMessage: String? = nil
    @State private var presentation: LocalPresentation? = nil

    private struct LocalPresentation: Identifiable {
        let id = UUID()
        let title: String
        let result: PlayResult
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                MMRootHeader(title: "下载") {
                    Button { showAddSheet = true } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundColor(MMDesign.textPrimary)
                            .frame(width: 42, height: 42)
                            .mmGlass(radius: 21)
                    }
                    .buttonStyle(MMPressStyle(scale: 0.92))
                    .accessibilityLabel("添加下载")
                }
            Group {
                if store.downloads.isEmpty {
                    ScrollView {
                        VStack(spacing: Theme.spacingL) {
                            EmptyStateView(title: "暂无下载",
                                           message: "点右上角 + 粘贴直链下载，或在详情页长按剧集下载。",
                                           systemImage: "arrow.down.circle")
                                .frame(minHeight: 260)
                            phaseNotes
                                .padding(.horizontal, MMDesign.Space.page)
                        }
                        .padding(.top, Theme.spacingL)
                        .padding(.bottom, 120)
                    }
                } else {
                    ScrollView {
                        VStack(spacing: 16) {
                            LazyVStack(spacing: 0) {
                                ForEach(Array(store.downloads.enumerated()), id: \.element.id) { index, record in
                                    if index > 0 { MMFormDivider() }
                                    downloadRow(record)
                                }
                            }
                            .background(MMDesign.bgCard)
                            .clipShape(RoundedRectangle(cornerRadius: MMDesign.Radius.card))
                            phaseNotes
                        }
                        .padding(.horizontal, MMDesign.Space.page)
                        .padding(.top, 12)
                        .padding(.bottom, 120)
                    }
                }
            }
            }
            .mmAnimation(MMDesign.Motion.spring, value: store.downloads.isEmpty)
            .navigationBarHidden(true)
            .mmPageBackground()
            .onAppear {
                if store.downloads.contains(where: { !$0.isTorrent && ($0.state == "downloading" || $0.state == "pending") }) {
                    manager.reconnectBackgroundSessionIfNeeded()
                }
            }
            .sheet(isPresented: $showAddSheet) {
                addSheet
            }
            .alert("提示", isPresented: Binding(
                get: { noticeMessage != nil },
                set: { if !$0 { noticeMessage = nil } })) {
                Button("好", role: .cancel) { noticeMessage = nil }
            } message: {
                Text(noticeMessage ?? "")
            }
            .fullScreenCover(item: $presentation) { presentation in
                PlayerView(title: presentation.title, result: presentation.result)
            }
        }
    }

    private var trimmedNewURL: String {
        newURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func isValidDirectURL(_ text: String) -> Bool {
        guard let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return false }
        return true
    }

    private var canSubmitNewDownload: Bool {
        let trimmed = trimmedNewURL
        if addKind == 1 || TorrentMagnet.isMagnet(trimmed) {
            return TorrentManager.isEngineAvailable && TorrentMagnet.parse(trimmed) != nil
        }
        return isValidDirectURL(trimmed)
    }

    private var addSheet: some View {
        NavigationStack {
            MMFormPage(bottomInset: 32) {
                MMSegmented(options: [(0, "直链"), (1, "磁力")], selection: $addKind)
                MMFormSection {
                    MMTextFieldRow(placeholder: "标题（可空）", text: $newTitle)
                    MMFormDivider()
                    MMTextFieldRow(placeholder: addKind == 1 ? "magnet:?xt=urn:btih:…" : "直链 URL（mp4/mkv 等）",
                                   text: $newURL, keyboard: .URL)
                }
                if addKind == 1, !TorrentManager.isEngineAvailable {
                    Text("BT 引擎未编入此构建，磁力下载不可用。")
                        .font(.system(size: 13))
                        .foregroundColor(MMDesign.danger)
                }
                if let addError {
                    Text(addError)
                        .font(.system(size: 13))
                        .foregroundColor(MMDesign.danger)
                }
            }
            .onChange(of: newURL) { _ in addError = nil }
            .onChange(of: addKind) { _ in addError = nil }
            .navigationTitle("添加下载")
            .mmNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        addError = nil
                        showAddSheet = false
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("开始下载") {
                        let cleanedURL = trimmedNewURL
                        let cleanedTitle = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                        let created: DownloadRecord?
                        if addKind == 1 || TorrentMagnet.isMagnet(cleanedURL) {
                            guard TorrentManager.isEngineAvailable else {
                                addError = "BT 引擎未编入此构建，磁力下载不可用。"
                                return
                            }
                            created = torrents.enqueueMagnet(
                                cleanedURL, title: cleanedTitle.isEmpty ? nil : cleanedTitle)
                            if created == nil {
                                addError = "磁力链接无效，请确认包含有效的 btih 哈希。"
                                return
                            }
                        } else {
                            // m3u8 链接由 DownloadManager 路由到分片下载。
                            let urlName = URL(string: cleanedURL)?.lastPathComponent ?? ""
                            let fallbackTitle = (urlName.isEmpty || urlName == "/") ? "未命名" : urlName
                            let title = cleanedTitle.isEmpty ? fallbackTitle : cleanedTitle
                            created = manager.enqueue(title: title, url: cleanedURL)
                            if created == nil {
                                addError = "无法创建下载任务，请检查直链地址是否有效。"
                                return
                            }
                        }
                        newTitle = ""
                        newURL = ""
                        addError = nil
                        showAddSheet = false
                    }
                    .disabled(!canSubmitNewDownload)
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func downloadRow(_ record: DownloadRecord) -> some View {
        VStack(alignment: .leading, spacing: Theme.spacingS) {
            HStack {
                Text(record.title)
                    .font(Theme.cardTitleFont)
                    .foregroundColor(Theme.primaryText)
                    .lineLimit(1)
                Spacer()
                actionButtons(record)
                Menu {
                    Button(role: .destructive) { manager.delete(record) } label: {
                        Label("删除", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(MMDesign.textSecondary)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("更多操作")
            }
            if record.state == "downloading" || record.state == "paused" || record.state == "pending" {
                ProgressView(value: min(max(record.progress, 0), 1))
                    .tint(Theme.accent)
            }
            HStack(spacing: Theme.spacingS) {
                Text(stateText(record))
                if let downloaded = record.downloadedBytes {
                    Text(sizeText(downloaded, total: record.totalBytes))
                }
                if record.state == "downloading", let speed = manager.speeds[record.id], speed > 0 {
                    Text("\(byteString(Int64(speed)))/s")
                }
                if record.isTorrent, let live = torrents.liveInfo[record.id] {
                    if live.downloadRate > 0 {
                        Text("\(byteString(live.downloadRate))/s")
                    }
                    Text("Peers \(live.peers) · Seeds \(live.seeds)")
                }
                Spacer()
                if record.state != "completed" {
                    Text("\(Int(min(max(record.progress, 0), 1) * 100))%")
                }
            }
            .font(Theme.captionFont)
            .foregroundColor(Theme.secondaryText)
            if let notice = record.notice, !notice.isEmpty {
                Text(notice)
                    .font(Theme.captionFont)
                    .foregroundColor(Theme.secondaryText)
                    .lineLimit(2)
            }
            if record.state == "failed", let message = record.errorMessage {
                Text(message)
                    .font(Theme.captionFont)
                    .foregroundColor(MMDesign.danger)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contextMenu {
            Button(role: .destructive) { manager.delete(record) } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func actionButtons(_ record: DownloadRecord) -> some View {
        switch record.state {
        case "downloading", "pending":
            if record.isTorrent {
                let canStream = torrents.canStream(record)
                Button {
                    if let url = torrents.streamingURL(for: record) {
                        presentation = LocalPresentation(
                            title: record.title,
                            result: PlayResult(url: url.absoluteString))
                    } else {
                        noticeMessage = "正在获取 BT 元数据，获取到视频文件后即可边下边播。"
                    }
                } label: {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 20))
                        .foregroundColor(canStream ? Theme.accent : MMDesign.textTertiary)
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(canStream ? "边下边播" : "等待元数据")
            }
            Button {
                manager.pause(record)
            } label: {
                Image(systemName: "pause.circle")
                    .font(.system(size: 20))
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("暂停")
        case "paused", "failed":
            Button {
                manager.resume(record)
            } label: {
                Image(systemName: "play.circle")
                    .font(.system(size: 20))
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("继续")
        case "completed":
            if record.fileName != nil {
                Button {
                    if let fileURL = manager.localFileURL(for: record) {
                        presentation = LocalPresentation(
                            title: record.title,
                            result: PlayResult(url: fileURL.absoluteString))
                    } else {
                        noticeMessage = "本地下载文件不存在或已被移除。"
                    }
                } label: {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 20))
                        .foregroundColor(Theme.accent)
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("播放")
            }
        default:
            EmptyView()
        }
    }

    private func stateText(_ record: DownloadRecord) -> String {
        switch record.state {
        case "pending": return "等待中"
        case "downloading": return "下载中"
        case "paused": return "已暂停"
        case "completed": return "已完成"
        case "failed": return "失败"
        default: return record.state
        }
    }

    private func sizeText(_ downloaded: Int64, total: Int64?) -> String {
        if let total = total, total > 0 {
            return "\(byteString(downloaded)) / \(byteString(total))"
        }
        return byteString(downloaded)
    }

    private func byteString(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private var phaseNotes: some View {
        VStack(alignment: .leading, spacing: Theme.spacingS) {
            Text("下载说明")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(Theme.primaryText)
            Text("• HTTP 直链后台下载，支持暂停/断点续传；开启设置里的后台保活后，下载中自动静音保活。")
            Text("• m3u8 分片下载：分片落盘合并为本地播放列表，支持暂停/续传；直播流与不支持的加密会明确报错。")
            Text("• 完成文件保存在 Documents/Downloads，可在本页直接播放。")
            Text("• 磁力/BT 经 libtorrent 本地下载，支持边下边播（顺序下载+首尾片优先）；点播放按钮即播，缓冲不足时自动等待。")
            Text("• BT 下载中同样自动静音保活（需设置开启）；做种在下载完成后继续，删除任务即停止。")
        }
        .font(Theme.captionFont)
        .foregroundColor(Theme.secondaryText)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(MMDesign.bgCard)
        .clipShape(RoundedRectangle(cornerRadius: MMDesign.Radius.card))
    }
}

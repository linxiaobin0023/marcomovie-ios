import SwiftUI

/// 下载页：HTTP 直链后台下载 + m3u8 分片下载统一管理（磁力/BT 已砍，粘贴磁力明确提示不支持）。
/// 入口在「我的-下载」（2026-12-23 由独立 Tab 迁入，腾位给短剧 Tab）；
/// 列表/状态/操作与原 Tab 页完全一致，仅导航形态改为二级 push。
struct DownloadsView: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject private var manager = DownloadManager.shared

    @State private var showAddSheet = false
    @State private var newTitle = ""
    @State private var newURL = ""
    @State private var addError: String? = nil
    @State private var noticeMessage: String? = nil
    @State private var presentation: LocalPresentation? = nil
    @State private var showDownloadNotes = false
    @State private var pendingDeletion: DownloadRecord? = nil

    private struct LocalPresentation: Identifiable {
        let id = UUID()
        let title: String
        let result: PlayResult
    }

    var body: some View {
        // 二级 push 页（入口在「我的-下载」，旧下载深链亦 push 至此）：
        // 不自带 NavigationStack，系统导航栏 + 返回，与设置/源管理同口径；
        // mmHideTabBar 在 iOS 26 隐官方 TabBar、16–25 隐自绘 dock。
        Group {
            if store.downloads.isEmpty {
                ScrollView {
                    VStack(spacing: Theme.spacingL) {
                        EmptyStateView(title: "暂无下载",
                                       message: "添加 HTTP/m3u8 直链，或在详情页长按剧集下载。",
                                       systemImage: "arrow.down.circle",
                                       actionTitle: "添加下载") {
                            showAddSheet = true
                        }
                        .frame(minHeight: 320)
                        downloadNotesDisclosure
                            .padding(.horizontal, MMDesign.Space.page)
                    }
                    .padding(.top, Theme.spacingL)
                    .padding(.bottom, MMDesign.Layout.pageBottomInset)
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
                    .padding(.bottom, MMDesign.Layout.pageBottomInset)
                }
            }
        }
        .mmReadableContentWidth(regularMaxWidth: MMDesign.Layout.formContentMaxWidth)
        .background(MMDesign.bgCanvas.ignoresSafeArea())
        .mmAnimation(MMDesign.Motion.spring, value: store.downloads.isEmpty)
        .mmPageBackground()
        .navigationTitle("下载")
        .mmNavigationBar()
        .mmHideTabBar()
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { showAddSheet = true } label: {
                    Image(systemName: "plus")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("添加下载")
                .accessibilityHint("添加 HTTP 或 m3u8 直链下载")
            }
        }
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
        .confirmationDialog("删除下载？",
                            isPresented: deletionBinding,
                            titleVisibility: .visible,
                            presenting: pendingDeletion) { record in
            Button("删除下载", role: .destructive) {
                manager.delete(currentRecord(for: record))
                pendingDeletion = nil
            }
            Button("取消", role: .cancel) { pendingDeletion = nil }
        } message: { record in
            Text(DownloadDeletionPrompt.message(for: currentRecord(for: record)))
        }
        .fullScreenCover(item: $presentation) { presentation in
            PlayerView(title: presentation.title, result: presentation.result)
        }
    }

    private var deletionBinding: Binding<Bool> {
        Binding(get: { pendingDeletion != nil },
                set: { if !$0 { pendingDeletion = nil } })
    }

    /// 弹窗期间进度可能变化：文案与删除都以 store 最新记录为准。
    private func currentRecord(for record: DownloadRecord) -> DownloadRecord {
        store.downloads.first(where: { $0.id == record.id }) ?? record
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
        // 磁力明确不支持：按钮禁用 + 下方红字明示，不静默。
        if MagnetLinkPolicy.isMagnet(trimmedNewURL) { return false }
        return isValidDirectURL(trimmedNewURL)
    }

    private var addSheet: some View {
        NavigationStack {
            MMFormPage(bottomInset: MMDesign.Layout.sheetBottomInset) {
                MMFormSection {
                    MMLabeledFieldRow(label: "标题（可空）",
                                            placeholder: "不填则使用文件名",
                                            text: $newTitle)
                    MMFormDivider()
                    MMLabeledFieldRow(label: "直链地址",
                                            placeholder: "https://…/video.mp4 或 .m3u8",
                                            text: $newURL, keyboard: .URL)
                }
                if MagnetLinkPolicy.isMagnet(trimmedNewURL) {
                    Text(MagnetLinkPolicy.unsupportedMessage)
                        .font(.footnote)
                        .foregroundColor(MMDesign.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let addError {
                    Text(addError)
                        .font(.footnote)
                        .foregroundColor(MMDesign.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .onChange(of: newURL) { _ in addError = nil }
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
                        if MagnetLinkPolicy.isMagnet(cleanedURL) {
                            addError = MagnetLinkPolicy.unsupportedMessage
                            return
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
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func downloadRow(_ record: DownloadRecord) -> some View {
        VStack(alignment: .leading, spacing: Theme.spacingS) {
            HStack {
                Text(record.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(MMDesign.textPrimary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                actionButtons(record)
                Menu {
                    Button(role: .destructive) { pendingDeletion = record } label: {
                        Label("删除", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.callout.weight(.semibold))
                        .foregroundColor(MMDesign.textSecondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("\(record.title)的更多操作")
                .accessibilityHint("包含删除下载")
            }
            if record.state == "downloading" || record.state == "paused" || record.state == "pending" {
                ProgressView(value: min(max(record.progress, 0), 1))
                    .tint(MMDesign.ink)
                    .accessibilityLabel("\(record.title)下载进度")
                    .accessibilityValue("\(Int(min(max(record.progress, 0), 1) * 100))%")
            }
            HStack(alignment: .top, spacing: Theme.spacingS) {
                Text(metadataText(record))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if record.state != "completed" {
                    Text("\(Int(min(max(record.progress, 0), 1) * 100))%")
                        .monospacedDigit()
                }
            }
            .font(.caption)
            .foregroundColor(MMDesign.textSecondary)
            if let notice = record.notice, !notice.isEmpty {
                Text(notice)
                    .font(.caption)
                    .foregroundColor(MMDesign.textSecondary)
                    .lineLimit(3)
            }
            if record.state == "failed", let message = record.errorMessage {
                Text(message)
                    .font(.caption)
                    .foregroundColor(MMDesign.danger)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contextMenu {
            Button(role: .destructive) { pendingDeletion = record } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func actionButtons(_ record: DownloadRecord) -> some View {
        switch record.state {
        case "downloading", "pending":
            Button {
                manager.pause(record)
            } label: {
                Image(systemName: "pause.circle")
                    .font(.title3)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("暂停下载 \(record.title)")
        case "paused", "failed":
            // 旧 BT 记录不再提供继续（已明示不支持，可删除）。
            if !record.isTorrent {
            Button {
                manager.resume(record)
            } label: {
                Image(systemName: "play.circle")
                    .font(.title3)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("继续下载 \(record.title)")
            }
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
                        .font(.title3)
                        .foregroundColor(MMDesign.textPrimary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("播放 \(record.title)")
            }
        default:
            EmptyView()
        }
    }

    private func metadataText(_ record: DownloadRecord) -> String {
        var parts = [stateText(record)]
        if let downloaded = record.downloadedBytes {
            parts.append(sizeText(downloaded, total: record.totalBytes))
        }
        if record.state == "downloading", let speed = manager.speeds[record.id], speed > 0 {
            parts.append("\(byteString(Int64(speed)))/s")
        }
        return parts.joined(separator: " · ")
    }

    private func stateText(_ record: DownloadRecord) -> String {
        if record.isTorrent, record.state != "completed" {
            return "磁力/BT 不支持"
        }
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

    private var downloadNotesDisclosure: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withMMAnimation(MMDesign.Motion.spring) { showDownloadNotes.toggle() }
            } label: {
                HStack(spacing: 10) {
                    Text("下载说明")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(MMDesign.textPrimary)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(MMDesign.textSecondary)
                        .rotationEffect(.degrees(showDownloadNotes ? 180 : 0))
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 54)
                .contentShape(Rectangle())
            }
            .buttonStyle(MMRowPressStyle())
            .accessibilityLabel("下载说明")
            .accessibilityValue(showDownloadNotes ? "已展开" : "已折叠")
            .accessibilityHint(showDownloadNotes ? "收起说明" : "展开说明")
            if showDownloadNotes {
                MMFormDivider()
                phaseNotesBody
                    .padding(16)
            }
        }
        .background(MMDesign.bgCard)
        .clipShape(RoundedRectangle(cornerRadius: MMDesign.Radius.card, style: .continuous))
    }

    private var phaseNotes: some View {
        VStack(alignment: .leading, spacing: Theme.spacingS) {
            Text("下载说明")
                .font(.subheadline.weight(.semibold))
                .foregroundColor(MMDesign.textPrimary)
                .accessibilityAddTraits(.isHeader)
            phaseNotesBody
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(MMDesign.bgCard)
        .clipShape(RoundedRectangle(cornerRadius: MMDesign.Radius.card, style: .continuous))
    }

    private var phaseNotesBody: some View {
        VStack(alignment: .leading, spacing: Theme.spacingS) {
            Text("• HTTP 直链后台下载，支持暂停/断点续传；开启设置里的后台保活后，下载中自动静音保活。")
            Text("• m3u8 分片下载：分片落盘合并为本地播放列表，支持暂停/续传；直播流与不支持的加密会明确报错。")
            Text("• 完成文件保存在 Documents/Downloads，可在本页直接播放。")
            Text("• 磁力/BT 链接暂不支持，请换一条线路或使用 HTTP/m3u8 直链。")
        }
        .font(.caption)
        .foregroundColor(MMDesign.textSecondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 「我的-下载」入口右侧值（角标）：活跃数优先，其次任务总数。
/// 活跃口径与下载页/AppDelegate 一致：downloading + pending
/// （含 HTTP/HLS；paused/completed/failed 不算活跃）。
/// 纯函数供单测；VoiceOver 经 MMNavRow 的 accessibilityValue 读出。
enum DownloadsEntrySummary {
    static func activeCount(records: [DownloadRecord]) -> Int {
        records.filter {
            !$0.isTorrent && ($0.state == "downloading" || $0.state == "pending")
        }.count
    }

    static func valueText(records: [DownloadRecord]) -> String {
        let active = activeCount(records: records)
        if active > 0 { return "\(active) 个下载中" }
        if records.isEmpty { return "暂无下载" }
        return "\(records.count) 个任务"
    }
}

/// 删除下载确认文案（纯逻辑供单测）：已完成明示删本地文件与大小，
/// 进行中明示停任务删已下载部分，取消时不执行任何删除。
enum DownloadDeletionPrompt {
    static func message(for record: DownloadRecord) -> String {
        message(title: record.title, state: record.state,
                downloadedBytes: record.downloadedBytes, totalBytes: record.totalBytes,
                hasLocalFile: record.fileName != nil)
    }

    static func message(title: String, state: String,
                        downloadedBytes: Int64?, totalBytes: Int64?,
                        hasLocalFile: Bool) -> String {
        let size = sizeText(downloadedBytes: downloadedBytes, totalBytes: totalBytes)
        switch state {
        case "completed":
            guard hasLocalFile else {
                return "「\(title)」的本地文件已不存在，只删除这条下载记录。"
            }
            var text = "将删除「\(title)」和本地文件"
            if let size { text += "（\(size)）" }
            text += "。删除后无法恢复，需要重新下载。"
            return text
        case "downloading", "pending", "paused":
            var text = "「\(title)」还没下载完。将停止任务并删除已下载的部分"
            if let downloaded = downloadedBytes, downloaded > 0 {
                text += "（已下载 \(byteString(downloaded))）"
            }
            text += "。删除后无法恢复。"
            return text
        case "failed":
            return "将删除失败的下载任务「\(title)」和已下载的部分。删除后无法恢复。"
        default:
            return "将删除下载任务「\(title)」和本地文件。删除后无法恢复。"
        }
    }

    private static func sizeText(downloadedBytes: Int64?, totalBytes: Int64?) -> String? {
        if let totalBytes, totalBytes > 0 { return byteString(totalBytes) }
        if let downloadedBytes, downloadedBytes > 0 { return byteString(downloadedBytes) }
        return nil
    }

    private static func byteString(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

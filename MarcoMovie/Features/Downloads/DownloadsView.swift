import SwiftUI

/// 下载页：展示下载记录（状态/进度，可删除）。
/// BT / HTTP 下载引擎为后续 Phase，本页先占位说明，不假装已实现。
struct DownloadsView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        NavigationStack {
            Group {
                if store.downloads.isEmpty {
                    ScrollView {
                        VStack(spacing: Theme.spacingL) {
                            EmptyStateView(title: "暂无下载记录",
                                           message: "下载功能开发中，敬请期待。",
                                           systemImage: "arrow.down.circle")
                                .frame(minHeight: 260)
                            phaseNotes
                        }
                        .padding(.vertical, Theme.spacingL)
                    }
                } else {
                    List {
                        Section {
                            ForEach(store.downloads) { record in
                                downloadRow(record)
                            }
                            .onDelete { offsets in
                                for index in offsets {
                                    store.deleteDownload(id: store.downloads[index].id)
                                }
                            }
                        }
                        Section("说明") {
                            phaseNotes
                                .listRowInsets(EdgeInsets())
                                .listRowBackground(Color.clear)
                        }
                    }
                }
            }
            .navigationTitle("下载")
        }
    }

    private func downloadRow(_ record: DownloadRecord) -> some View {
        VStack(alignment: .leading, spacing: Theme.spacingS) {
            Text(record.title)
                .font(Theme.cardTitleFont)
                .foregroundColor(Theme.primaryText)
                .lineLimit(1)
            ProgressView(value: min(max(record.progress, 0), 1))
                .tint(Theme.accent)
            HStack {
                Text(stateText(record.state))
                Spacer()
                Text("\(Int(min(max(record.progress, 0), 1) * 100))%")
            }
            .font(Theme.captionFont)
            .foregroundColor(Theme.secondaryText)
        }
        .padding(.vertical, Theme.spacingXS)
    }

    private func stateText(_ state: String) -> String {
        switch state {
        case "pending": return "等待中"
        case "downloading": return "下载中"
        case "paused": return "已暂停"
        case "completed": return "已完成"
        case "failed": return "失败"
        default: return state
        }
    }

    private var phaseNotes: some View {
        VStack(alignment: .leading, spacing: Theme.spacingS) {
            Text("下载能力规划")
                .font(Theme.headlineFont)
                .foregroundColor(Theme.primaryText)
            Text("• HTTP 下载：后台 URLSession 下载直链/m3u8 切片，后续 Phase 接入。")
            Text("• BT 下载：磁力链接解析与种子下载，后续 Phase 接入。")
            Text("当前版本仅展示下载记录，不提供实际下载。")
        }
        .font(Theme.captionFont)
        .foregroundColor(Theme.secondaryText)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.spacingL)
        .background(Theme.secondaryBackground)
        .cornerRadius(Theme.cornerRadius)
        .padding(.horizontal, Theme.spacingL)
    }
}

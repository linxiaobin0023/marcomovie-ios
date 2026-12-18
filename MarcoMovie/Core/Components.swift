import SwiftUI

// MARK: - 海报图

/// 海报图：AsyncImage 加载，带占位与失败占位，固定 2:3 比例裁切填充。
struct PosterView: View {
    let urlString: String?

    private var url: URL? {
        guard let urlString = urlString, !urlString.isEmpty else { return nil }
        return URL(string: urlString)
    }

    var body: some View {
        AsyncImage(url: url) { phase in
            switch phase {
            case .success(let image):
                image
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            case .failure:
                placeholder(systemImage: "photo")
            case .empty:
                ZStack {
                    Theme.placeholderBackground
                    ProgressView()
                }
            @unknown default:
                placeholder(systemImage: "photo")
            }
        }
        .aspectRatio(Theme.posterAspectRatio, contentMode: .fit)
        .clipped()
        .cornerRadius(Theme.cornerRadius)
    }

    private func placeholder(systemImage: String) -> some View {
        ZStack {
            Theme.placeholderBackground
            Image(systemName: systemImage)
                .font(.title2)
                .foregroundColor(Theme.secondaryText)
        }
    }
}

// MARK: - 媒体卡片

/// 网格中的单个条目卡片：海报 + 标题 + 备注/年份。
struct MediaCard: View {
    let item: MediaItem

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacingXS) {
            PosterView(urlString: item.posterURL)
                .overlay(alignment: .bottomLeading) {
                    if let remarks = item.remarks, !remarks.isEmpty {
                        Text(remarks)
                            .font(.caption2)
                            .foregroundColor(.white)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.6))
                            .cornerRadius(4)
                            .padding(6)
                    }
                }
            Text(item.title)
                .font(Theme.cardTitleFont)
                .foregroundColor(Theme.primaryText)
                .lineLimit(1)
            Text(subtitle)
                .font(Theme.cardSubtitleFont)
                .foregroundColor(Theme.secondaryText)
                .lineLimit(1)
        }
    }

    private var subtitle: String {
        let parts = [item.year, item.area, item.typeName]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? " " : parts.joined(separator: " · ")
    }
}

// MARK: - 媒体网格

/// 海报网格。destination 决定点条目跳到哪（通常 DetailView）。
struct MediaGrid<Destination: View>: View {
    let items: [MediaItem]
    let destination: (MediaItem) -> Destination

    init(items: [MediaItem], destination: @escaping (MediaItem) -> Destination) {
        self.items = items
        self.destination = destination
    }

    private let columns = [GridItem(.adaptive(minimum: 110, maximum: 170), spacing: Theme.spacingM)]

    var body: some View {
        LazyVGrid(columns: columns, spacing: Theme.spacingL) {
            ForEach(items) { item in
                NavigationLink {
                    destination(item)
                } label: {
                    MediaCard(item: item)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, Theme.spacingL)
        .padding(.vertical, Theme.spacingM)
    }
}

// MARK: - 空状态 / 加载 / 分区标题

struct EmptyStateView: View {
    let title: String
    var message: String? = nil
    var systemImage: String = "tray"
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: Theme.spacingM) {
            Image(systemName: systemImage)
                .font(.system(size: 44))
                .foregroundColor(Theme.secondaryText)
            Text(title)
                .font(Theme.headlineFont)
                .foregroundColor(Theme.primaryText)
            if let message = message, !message.isEmpty {
                Text(message)
                    .font(Theme.captionFont)
                    .foregroundColor(Theme.secondaryText)
                    .multilineTextAlignment(.center)
            }
            if let actionTitle = actionTitle, let action = action {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
            }
        }
        .padding(Theme.spacingXL)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct LoadingView: View {
    var message: String = "加载中…"

    var body: some View {
        VStack(spacing: Theme.spacingM) {
            ProgressView()
            Text(message)
                .font(Theme.captionFont)
                .foregroundColor(Theme.secondaryText)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct SectionHeader: View {
    let title: String
    var subtitle: String? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(Theme.headlineFont)
                .foregroundColor(Theme.primaryText)
            if let subtitle = subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(Theme.captionFont)
                    .foregroundColor(Theme.secondaryText)
            }
            Spacer()
        }
        .padding(.horizontal, Theme.spacingL)
    }
}

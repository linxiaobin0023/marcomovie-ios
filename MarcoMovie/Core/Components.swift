import SwiftUI

// MARK: - 海报图

/// 海报图：AsyncImage 加载，固定 2:3 裁切；占位为深色渐变 + 图标，
/// 贴近安卓版海报墙观感（无系统灰底）。
struct PosterView: View {
    let urlString: String?
    var fillFrame: Bool = false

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
                placeholder
            case .empty:
                ZStack {
                    placeholderGradient
                    ProgressView()
                        .tint(MMDesign.textTertiary)
                }
            @unknown default:
                placeholder
            }
        }
        .aspectRatio(fillFrame ? nil : Theme.posterAspectRatio, contentMode: .fit)
        .frame(maxWidth: fillFrame ? .infinity : nil, maxHeight: fillFrame ? .infinity : nil)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: MMDesign.Radius.poster))
        .overlay(
            RoundedRectangle(cornerRadius: MMDesign.Radius.poster)
                .stroke(MMDesign.hairline, lineWidth: 0.5)
        )
    }

    private var placeholderGradient: some View {
        MMDesign.bgSubtle
    }

    private var placeholder: some View {
        ZStack {
            placeholderGradient
            Image(systemName: "film")
                .font(.system(size: 26, weight: .light))
                .foregroundColor(MMDesign.textTertiary)
        }
    }
}

// MARK: - 媒体卡片

/// 海报墙卡片：海报（备注角标压左下渐变）+ 标题 + 年份/地区。
struct MediaCard: View {
    let item: MediaItem

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            PosterView(urlString: item.posterURL)
                .overlay(alignment: .bottom) {
                    if let remarks = item.remarks, !remarks.isEmpty {
                        HStack {
                            Text(remarks)
                                .font(MMDesign.Typography.badge)
                                .foregroundColor(.white)
                                .lineLimit(1)
                            Spacer()
                        }
                        .padding(.horizontal, 8)
                        .padding(.top, 14)
                        .padding(.bottom, 6)
                        .background(
                            LinearGradient(
                                colors: [.clear, .black.opacity(0.72)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .clipShape(
                            RoundedRectangle(cornerRadius: MMDesign.Radius.poster)
                        )
                    }
                }
            Text(item.title)
                .font(Theme.cardTitleFont)
                .foregroundColor(Theme.primaryText)
                .lineLimit(1)
            Text(subtitle)
                .font(Theme.cardSubtitleFont)
                .foregroundColor(Theme.tertiaryText)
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

    private let columns = Array(repeating: GridItem(.flexible(), spacing: MMDesign.Space.grid),
                                count: 3)

    var body: some View {
        LazyVGrid(columns: columns, spacing: 20) {
            ForEach(items) { item in
                NavigationLink {
                    destination(item)
                } label: {
                    MediaCard(item: item)
                }
                .buttonStyle(MMPressStyle(scale: 0.97))
            }
        }
        .padding(.horizontal, MMDesign.Space.page)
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
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(MMDesign.bgSubtle)
                    .frame(width: 84, height: 84)
                Image(systemName: systemImage)
                    .font(.system(size: 34, weight: .light))
                    .foregroundColor(MMDesign.textTertiary)
            }
            Text(title)
                .font(MMDesign.Typography.sectionTitle)
                .foregroundColor(Theme.primaryText)
            if let message = message, !message.isEmpty {
                Text(message)
                    .font(Theme.captionFont)
                    .foregroundColor(Theme.secondaryText)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
            }
            if let actionTitle = actionTitle, let action = action {
                Button(actionTitle, action: action)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(MMDesign.onInk)
                    .frame(height: 46)
                    .padding(.horizontal, 28)
                    .background(MMDesign.ink)
                    .clipShape(Capsule())
                    .buttonStyle(MMPressStyle())
                    .padding(.top, 4)
            }
        }
        .padding(Theme.spacingXL)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct LoadingView: View {
    var message: String = "加载中…"

    var body: some View {
        VStack(spacing: 14) {
            ProgressView()
                .tint(MMDesign.textTertiary)
                .scaleEffect(1.15)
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
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(MMDesign.Typography.sectionTitle)
                .tracking(-0.5)
                .foregroundColor(Theme.primaryText)
            Spacer()
            if let subtitle = subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(Theme.tertiaryText)
            }
        }
        .padding(.horizontal, MMDesign.Space.page)
    }
}

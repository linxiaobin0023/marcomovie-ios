import SwiftUI

/// AI 入口视图（D4 极简毛玻璃）：首页推荐 / 详情剧情问答。
/// 未配置 Key 时入口不出现（调用方以 AIService.isEnabled 门控），零请求。

// MARK: - AI 推荐（首页 sheet）

struct AIRecommendView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var mood = ""
    @State private var recommendations: [AIRecommendation] = []
    @State private var isLoading = false
    @State private var errorMessage: String? = nil
    @State private var hasAsked = false

    private let moods = ["放松下饭", "烧脑悬疑", "哭一场", "热血燃", "经典必看", "短一点的"]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("今晚想看点什么？")
                        .font(.system(.title3, weight: .bold))
                        .tracking(-0.6)
                        .foregroundColor(MMDesign.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    Text("结合你看过和收藏的，给你挑几部。点片名直接去源里搜。")
                        .font(.system(.footnote))
                        .foregroundColor(MMDesign.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 8)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(moods, id: \.self) { item in
                                Button {
                                    mood = mood == item ? "" : item
                                } label: {
                                    Text(item)
                                        .font(.system(.footnote,
                                                      weight: mood == item ? .semibold : .medium))
                                        .foregroundColor(mood == item
                                                         ? MMDesign.onInk : MMDesign.textSecondary)
                                        .padding(.horizontal, 15)
                                        .frame(minHeight: 44)
                                        .background(mood == item ? MMDesign.ink : MMDesign.bgCard)
                                        .clipShape(Capsule())
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(MMPressStyle())
                                .accessibilityLabel(item)
                                .accessibilityHint(mood == item ? "取消这个心情" : "选择这个心情")
                                .accessibilityAddTraits(mood == item
                                                        ? [.isButton, .isSelected] : [.isButton])
                            }
                        }
                        .padding(.horizontal, MMDesign.Space.page)
                    }
                    .padding(.horizontal, -MMDesign.Space.page)
                    .padding(.top, 22)

                    HStack(spacing: 10) {
                        TextField("或者自己说：想看点……", text: $mood)
                            .font(.system(.subheadline))
                            .foregroundColor(MMDesign.textPrimary)
                            .submitLabel(.go)
                            .onSubmit { Task { await ask() } }
                            .accessibilityLabel("想看什么")
                            .accessibilityHint("输入心情或类型，再点挑片")
                        Button {
                            Task { await ask() }
                        } label: {
                            ZStack {
                                if isLoading {
                                    ProgressView().tint(MMDesign.onInk)
                                } else {
                                    Text("挑片")
                                        .font(.system(.subheadline, weight: .semibold))
                                        .foregroundColor(MMDesign.onInk)
                                }
                            }
                            .frame(width: 64, height: 44)
                            .background(MMDesign.ink)
                            .clipShape(Capsule())
                            .contentShape(Capsule())
                        }
                        .buttonStyle(MMPressStyle())
                        .disabled(isLoading)
                        .accessibilityLabel(isLoading ? "正在挑片" : "挑片")
                        .accessibilityHint(isLoading ? "请稍等" : "根据心情推荐影片")
                    }
                    .padding(.leading, 18)
                    .padding(.trailing, 6)
                    .padding(.vertical, 4)
                    .frame(minHeight: 52)
                    .mmGlass(radius: 26)
                    .padding(.top, 14)

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.system(.footnote))
                            .foregroundColor(MMDesign.danger)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 16)
                            .accessibilityLabel("推荐失败，\(errorMessage)")
                    }

                    if isLoading && recommendations.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("正在给你挑…")
                                .font(.system(.subheadline))
                                .foregroundColor(MMDesign.textSecondary)
                        }
                        .padding(.top, 28)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("正在给你挑片")
                    } else if !recommendations.isEmpty {
                        VStack(spacing: 12) {
                            ForEach(recommendations) { rec in
                                NavigationLink {
                                    SearchView(initialKeyword: rec.title, embedded: true)
                                } label: {
                                    HStack(alignment: .center, spacing: 14) {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(rec.title)
                                                .font(.system(.callout, weight: .semibold))
                                                .tracking(-0.25)
                                                .foregroundColor(MMDesign.textPrimary)
                                                .multilineTextAlignment(.leading)
                                            if !rec.reason.isEmpty {
                                                Text(rec.reason)
                                                    .font(.system(.footnote))
                                                    .foregroundColor(MMDesign.textSecondary)
                                                    .multilineTextAlignment(.leading)
                                                    .fixedSize(horizontal: false, vertical: true)
                                            }
                                        }
                                        Spacer(minLength: 0)
                                        Image(systemName: "magnifyingglass")
                                            .font(.system(.subheadline, weight: .medium))
                                            .foregroundColor(MMDesign.textSecondary)
                                    }
                                    .padding(16)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .mmCard()
                                }
                                .buttonStyle(MMPressStyle(scale: 0.98))
                                .accessibilityLabel(rec.reason.isEmpty
                                                    ? rec.title : "\(rec.title)，\(rec.reason)")
                                .accessibilityHint("在源里搜索这部片")
                            }
                        }
                        .padding(.top, 24)
                    } else if hasAsked && !isLoading && errorMessage == nil {
                        Text("没挑出来，换个说法再试。")
                            .font(.system(.subheadline))
                            .foregroundColor(MMDesign.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 28)
                    }
                }
                .padding(.horizontal, MMDesign.Space.page)
                .padding(.top, 26)
                .padding(.bottom, 40)
            }
            .dynamicTypeSize(...DynamicTypeSize.accessibility3)
            .mmPageBackground()
            .navigationTitle("")
            .mmNavigationBar()
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                        .foregroundColor(MMDesign.textPrimary)
                }
            }
        }
    }

    private func ask() async {
        isLoading = true
        hasAsked = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            recommendations = try await AIService.recommend(
                mood: mood,
                historyTitles: store.history.map { $0.item.title },
                favoriteTitles: store.favorites.map { $0.item.title })
            AppLogger.shared.log("AI", "推荐 \(recommendations.count) 部")
        } catch {
            errorMessage = error.localizedDescription
            AppLogger.shared.log("AI", "推荐失败: \(error.localizedDescription)")
        }
    }
}

// MARK: - 剧情问答（详情 sheet）

struct AIQAView: View {
    let title: String
    let overview: String?
    let meta: String?

    @Environment(\.dismiss) private var dismiss
    @State private var messages: [AIMessage] = []
    @State private var input = ""
    @State private var isLoading = false
    @State private var errorMessage: String? = nil

    private let presets = ["这部讲什么？", "值得看吗？", "和同类比怎么样？", "有没有剧透提醒？"]

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            if messages.isEmpty {
                                Text("关于《\(title)》，想问什么？")
                                    .font(.system(.title3, weight: .bold))
                                    .tracking(-0.4)
                                    .foregroundColor(MMDesign.textPrimary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityAddTraits(.isHeader)
                                    .padding(.top, 10)
                                FlowChips(items: presets) { preset in
                                    Task { await send(preset) }
                                }
                            }
                            ForEach(Array(messages.enumerated()), id: \.offset) { _, message in
                                bubble(message)
                            }
                            if isLoading {
                                HStack(spacing: 10) {
                                    ProgressView()
                                    Text("想一想…")
                                        .font(.system(.subheadline))
                                        .foregroundColor(MMDesign.textSecondary)
                                }
                                .accessibilityElement(children: .combine)
                                .accessibilityLabel("AI 正在思考")
                            }
                            if let errorMessage {
                                Text(errorMessage)
                                    .font(.system(.footnote))
                                    .foregroundColor(MMDesign.danger)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityLabel("问答失败，\(errorMessage)")
                            }
                            Color.clear.frame(height: 1).id("ai-bottom")
                        }
                        .padding(.horizontal, MMDesign.Space.page)
                        .padding(.vertical, 20)
                    }
                    .onChange(of: messages.count) { _ in
                        withMMAnimation(MMDesign.Motion.snappy) {
                            proxy.scrollTo("ai-bottom", anchor: .bottom)
                        }
                    }
                }
                inputBar
            }
            .dynamicTypeSize(...DynamicTypeSize.accessibility3)
            .mmPageBackground()
            .navigationTitle("问 AI")
            .mmNavigationBar()
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                        .foregroundColor(MMDesign.textPrimary)
                }
            }
        }
    }

    private func bubble(_ message: AIMessage) -> some View {
        HStack {
            if message.role == "user" { Spacer(minLength: 48) }
            Text(message.content)
                .font(.system(.subheadline))
                .lineSpacing(4)
                .foregroundColor(message.role == "user"
                                 ? MMDesign.onInk : MMDesign.textPrimary)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(message.role == "user" ? MMDesign.ink : MMDesign.bgCard)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .shadow(color: .black.opacity(message.role == "user" ? 0.12 : 0.05),
                        radius: 10, x: 0, y: 4)
            if message.role != "user" { Spacer(minLength: 48) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(message.role == "user"
                            ? "你：\(message.content)" : "AI：\(message.content)")
    }

    private var inputBar: some View {
        HStack(spacing: 10) {
            TextField("问点什么…", text: $input, axis: .vertical)
                .font(.system(.subheadline))
                .foregroundColor(MMDesign.textPrimary)
                .lineLimit(1...4)
                .submitLabel(.send)
                .onSubmit { Task { await send(input) } }
                .accessibilityLabel("向 AI 提问")
                .accessibilityHint("输入问题后点发送")
            Button {
                Task { await send(input) }
            } label: {
                ZStack {
                    if isLoading {
                        ProgressView().tint(MMDesign.onInk).scaleEffect(0.8)
                    } else {
                        Image(systemName: "arrow.up")
                            .font(.system(.subheadline, weight: .semibold))
                            .foregroundColor(MMDesign.onInk)
                    }
                }
                .frame(width: 44, height: 44)
                .background(MMDesign.ink)
                .clipShape(Circle())
                .contentShape(Circle())
            }
            .buttonStyle(MMPressStyle(scale: 0.92))
            .disabled(isLoading || input.trimmingCharacters(in: .whitespaces).isEmpty)
            .opacity(input.trimmingCharacters(in: .whitespaces).isEmpty && !isLoading ? 0.52 : 1)
            .accessibilityLabel(isLoading ? "AI 正在回答" : "发送问题")
            .accessibilityHint(input.trimmingCharacters(in: .whitespaces).isEmpty
                               ? "先输入问题" : "发送给 AI")
        }
        .padding(.leading, 18)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .mmGlass(radius: 26)
        .padding(.horizontal, MMDesign.Space.page)
        .padding(.bottom, 14)
    }

    private func send(_ raw: String) async {
        let question = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !isLoading else { return }
        input = ""
        errorMessage = nil
        let history = messages
        messages.append(AIMessage(role: "user", content: question))
        isLoading = true
        defer { isLoading = false }
        do {
            let answer = try await AIService.ask(
                title: title, overview: overview, meta: meta,
                history: history, question: question)
            messages.append(AIMessage(role: "assistant", content: answer))
        } catch {
            errorMessage = error.localizedDescription
            AppLogger.shared.log("AI", "问答失败: \(error.localizedDescription)")
        }
    }
}

/// 预设问题 chips（简单两列流式）。
private struct FlowChips: View {
    let items: [String]
    let action: (String) -> Void

    var body: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                            GridItem(.flexible(), spacing: 10)],
                  alignment: .leading, spacing: 10) {
            ForEach(items, id: \.self) { item in
                Button { action(item) } label: {
                    Text(item)
                        .font(.system(.footnote, weight: .medium))
                        .foregroundColor(MMDesign.textSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .mmGlass(radius: 22)
                        .contentShape(Capsule())
                }
                .buttonStyle(MMPressStyle())
                .accessibilityLabel(item)
                .accessibilityHint("发送这个预设问题")
            }
        }
    }
}

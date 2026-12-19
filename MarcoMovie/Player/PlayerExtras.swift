import Foundation
import SwiftUI

/// 播放器扩展（还原安卓版细节）：比例模式、跳片头片尾、弹幕、轨道模型。
/// 视觉遵循 D4 定调：黑白灰 + Liquid Glass 毛玻璃，颜色只来自内容层。

// MARK: - 画面比例（安卓：原始/铺满/拉伸/16:9/4:3）

enum PlayerAspectMode: String, CaseIterable {
    case fit = "原始比例"
    case fill = "铺满裁切"
    case stretch = "拉伸填充"
    case ratio16x9 = "16:9"
    case ratio4x3 = "4:3"

    var next: PlayerAspectMode {
        let all = Self.allCases
        let idx = all.firstIndex(of: self) ?? 0
        return all[(idx + 1) % all.count]
    }
}

// MARK: - 跳片头片尾（安卓：全局秒数 + 每部影片单独记录，单击设为当前时间）

struct SkipMarks: Codable, Equatable {
    var introEnd: Double = 0      // 片头结束秒数（0 = 未设）
    var outroStart: Double = 0    // 片尾开始秒数（0 = 未设）
}

enum SkipMarkStore {
    private static let key = "mm.skipMarks.v1"
    private static let globalIntroKey = "mm.skipIntroGlobal"
    private static let globalOutroKey = "mm.skipOutroGlobal"
    private static let lock = NSLock()
    private static var cache: [String: SkipMarks]?

    static var globalIntro: Double {
        get { UserDefaults.standard.double(forKey: globalIntroKey) }
        set { UserDefaults.standard.set(newValue, forKey: globalIntroKey) }
    }
    static var globalOutro: Double {
        get { UserDefaults.standard.double(forKey: globalOutroKey) }
        set { UserDefaults.standard.set(newValue, forKey: globalOutroKey) }
    }

    static func marks(for title: String) -> SkipMarks {
        let all = loadAll()
        if let m = all[title] { return m }
        return SkipMarks(introEnd: globalIntro, outroStart: globalOutro)
    }

    static func save(_ marks: SkipMarks, for title: String) {
        let snapshot: [String: SkipMarks] = lock.withLock {
            var all = loadAllLocked()
            all[title] = marks
            cache = all
            return all
        }
        DispatchQueue.global(qos: .utility).async {
            if let data = try? JSONEncoder().encode(snapshot) {
                UserDefaults.standard.set(data, forKey: key)
            }
        }
    }

    private static func loadAll() -> [String: SkipMarks] {
        lock.withLock { loadAllLocked() }
    }

    private static func loadAllLocked() -> [String: SkipMarks] {
        if let cache { return cache }
        guard let data = UserDefaults.standard.data(forKey: key),
              let all = try? JSONDecoder().decode([String: SkipMarks].self, from: data)
        else {
            cache = [:]
            return [:]
        }
        cache = all
        return all
    }
}

// MARK: - 音轨 / 字幕轨

struct PlayerTrack: Identifiable, Equatable {
    let id: String          // 引擎内标识（AVPlayer: option 序号；mpv: track id）
    let kind: Kind
    let title: String
    var selected: Bool
    enum Kind { case audio, subtitle }
}

// MARK: - 弹幕（本地 XML/JSON 导入，安卓同款；在线弹幕源待接入）

struct DanmakuItem: Equatable {
    let time: Double
    let text: String
    let color: UInt32
    let mode: Int  // 1 滚动 4 底部 5 顶部
}

enum DanmakuParser {
    private static let xmlRegex = try! NSRegularExpression(pattern: #"<d p="([^"]+)">([^<]*)</d>"#)

    /// B 站 XML：<d p="时间,模式,字号,颜色,...">文本</d>
    static func parseXML(_ data: Data) -> [DanmakuItem] {
        guard let raw = String(data: data, encoding: .utf8) else { return [] }
        var items: [DanmakuItem] = []
        let ns = raw as NSString
        for match in xmlRegex.matches(in: raw, range: NSRange(location: 0, length: ns.length)) {
            let attrs = ns.substring(with: match.range(at: 1)).split(separator: ",")
            guard attrs.count >= 4, let time = Double(attrs[0]) else { continue }
            let mode = Int(attrs[1]) ?? 1
            let color = UInt32(attrs[3]) ?? 0xFFFFFF
            let text = ns.substring(with: match.range(at: 2))
                .replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
            if !text.isEmpty {
                items.append(DanmakuItem(time: time, text: text, color: color, mode: mode))
            }
        }
        return items.sorted { $0.time < $1.time }
    }

    /// JSON：[{time/text/color/mode}] 或弹弹Play {comments:[{p,m}]}
    static func parseJSON(_ data: Data) -> [DanmakuItem] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) else { return [] }
        var rows: [[String: Any]] = []
        if let arr = obj as? [[String: Any]] { rows = arr }
        if let dict = obj as? [String: Any],
           let comments = dict["comments"] as? [[String: Any]] { rows = comments }
        var items: [DanmakuItem] = []
        for row in rows {
            if let p = row["p"] as? String, let m = row["m"] as? String {
                let parts = p.split(separator: ",")
                if let first = parts.first, let time = Double(first) {
                    let mode = parts.count > 1 ? (Int(parts[1]) ?? 1) : 1
                    let color = parts.count > 2 ? (UInt32(parts[2]) ?? 0xFFFFFF) : 0xFFFFFF
                    items.append(DanmakuItem(time: time, text: m, color: color, mode: mode))
                }
            } else if let time = row["time"] as? Double, let text = row["text"] as? String {
                items.append(DanmakuItem(time: time, text: text,
                                         color: UInt32(row["color"] as? Int ?? 0xFFFFFF),
                                         mode: row["mode"] as? Int ?? 1))
            }
        }
        return items.sorted { $0.time < $1.time }
    }

    static func parse(data: Data, fileName: String) -> [DanmakuItem] {
        fileName.lowercased().hasSuffix(".json") ? parseJSON(data) : parseXML(data)
    }
}

/// 弹幕渲染层：滚动弹幕按轨道错峰，顶部/底部居中；纯 SwiftUI，无第三方库。
struct DanmakuOverlay: View {
    let items: [DanmakuItem]
    let currentTime: Double
    var opacity: Double = 0.9
    var fontSize: CGFloat = 16

    private let trackCount = 8
    private let scrollDuration: Double = 8

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                ForEach(visibleItems, id: \.offset) { entry in
                    let item = entry.element
                    if item.mode == 5 || item.mode == 4 {
                        Text(item.text)
                            .font(.system(size: fontSize, weight: .semibold))
                            .foregroundColor(color(item.color))
                            .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
                            .frame(width: geo.size.width)
                            .offset(y: item.mode == 5 ? 12 : geo.size.height - 90)
                    } else {
                        let progress = (currentTime - item.time) / scrollDuration
                        let track = entry.offset % trackCount
                        Text(item.text)
                            .font(.system(size: fontSize, weight: .semibold))
                            .foregroundColor(color(item.color))
                            .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
                            .fixedSize()
                            .offset(x: geo.size.width * (1 - progress) - 40,
                                    y: 12 + CGFloat(track) * (fontSize + 10))
                    }
                }
            }
            .opacity(opacity)
            .clipped()
        }
        .allowsHitTesting(false)
    }

    /// 二分定位时间窗口 [currentTime - scrollDuration, currentTime]，从 O(N) 降为 O(log N + K)。
    private var visibleItems: [(offset: Int, element: DanmakuItem)] {
        guard !items.isEmpty else { return [] }
        let windowStart = currentTime - scrollDuration
        // 二分找首个 time >= windowStart 的位置
        var lo = 0
        var hi = items.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if items[mid].time < windowStart {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        var result: [(offset: Int, element: DanmakuItem)] = []
        result.reserveCapacity(32)
        var i = lo
        while i < items.count {
            let item = items[i]
            if item.time > currentTime { break }
            let dt = currentTime - item.time
            let active = (item.mode == 4 || item.mode == 5) ? (dt >= 0 && dt < 4) : (dt >= 0 && dt < scrollDuration)
            if active {
                result.append((i, item))
                if result.count >= 64 { break } // 弹幕风暴上限保护，防止主线程掉帧
            }
            i += 1
        }
        return result
    }

    private func color(_ value: UInt32) -> Color {
        Color(red: Double((value >> 16) & 0xFF) / 255,
              green: Double((value >> 8) & 0xFF) / 255,
              blue: Double(value & 0xFF) / 255)
    }
}

// MARK: - 外挂字幕渲染（D4：半透明黑玻璃底衬）

struct SubtitleOverlay: View {
    let cues: [SubtitleCue]
    let currentTime: Double
    var offset: Double = 0
    var fontSize: CGFloat = 17

    var body: some View {
        VStack {
            Spacer()
            if let cue = SubtitleParser.cue(at: currentTime + offset, in: cues) {
                Text(cue.text)
                    .font(.system(size: fontSize, weight: .medium))
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
                    .padding(.horizontal, 32)
                    .padding(.bottom, 96)
            }
        }
        .allowsHitTesting(false)
    }
}

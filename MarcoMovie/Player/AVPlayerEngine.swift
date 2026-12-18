import AVFoundation
import Combine
import Foundation
import UIKit

/// AVPlayer 播放引擎（可运行实现）。
///
/// 能力：
/// - HLS（m3u8）/ MP4 等系统支持的直链；`PlayResult.headers` 通过
///   `AVURLAssetHTTPHeaderFieldsKey` 注入（Referer/Cookie 等；
///   注意 User-Agent 可能被系统覆盖，属 AVFoundation 已知限制）。
/// - 后台音频：`AVAudioSession` 设为 `.playback`（还需 Info.plist 声明
///   `UIBackgroundModes: audio`，由 App 层配置）。
/// - PiP / AirPlay / 系统播放控件：由 `PlayerView` 里的
///   `AVPlayerViewController` 提供，本类只暴露底层 `player`。
///
/// 线程约定：所有公开方法在主线程调用；KVO 回调统一切回主线程更新
/// `@Published` 状态。
final class AVPlayerEngine: ObservableObject, PlayerEngine {
    /// 底层播放器，供 `AVPlayerViewController` 挂载。
    let player = AVPlayer()

    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var isBuffering = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var state: PlayerState = .idle
    /// 倍速（0.5~2.0），play 时生效；系统控件暂停/恢复后由 play() 重新应用。
    @Published private(set) var rate: Float = 1.0
    @Published private(set) var bufferedTime: Double = 0
    @Published private(set) var tracks: [PlayerTrack] = []

    private var timeObserver: Any?
    private var playerObservation: NSKeyValueObservation?
    private var itemObservations: [NSKeyValueObservation] = []
    private var endObserver: NSObjectProtocol?
    private var wantsToPlay = false
    /// 续播点：item ready 后 seek 一次（load 时直接 seek 会被重置）。
    private var pendingStartAt: Double = 0

    init() {
        playerObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let status = player.timeControlStatus
            DispatchQueue.main.async {
                self?.apply(timeControlStatus: status)
            }
        }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            guard let self else { return }
            self.currentTime = time.seconds.isFinite ? max(time.seconds, 0) : 0
            if let itemDuration = self.player.currentItem?.duration.seconds, itemDuration.isFinite {
                self.duration = itemDuration
            }
            if let ranges = self.player.currentItem?.loadedTimeRanges,
               let last = ranges.last?.timeRangeValue {
                self.bufferedTime = (last.start + last.duration).seconds
            }
        }
    }

    deinit {
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        playerObservation?.invalidate()
        itemObservations.forEach { $0.invalidate() }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        player.pause()
    }

    // MARK: - PlayerEngine

    func load(result: PlayResult) {
        load(result: result, startAt: 0)
    }

    /// 加载并从续播点开始（startAt<=0 等同普通 load）。
    func load(result: PlayResult, startAt: Double) {
        configureAudioSession()
        errorMessage = nil
        currentTime = 0
        duration = 0
        pendingStartAt = max(startAt, 0)
        guard let url = URL(string: result.url),
              url.scheme == "http" || url.scheme == "https" else {
            let message = "播放地址不合法：\(result.url)"
            errorMessage = message
            isBuffering = false
            state = .failed(message)
            AppLogger.shared.log("PLAYER", message)
            return
        }
        isBuffering = true
        state = .loading

        let options: [String: Any]? = result.headers.isEmpty
            ? nil
            : ["AVURLAssetHTTPHeaderFieldsKey": result.headers]
        let asset = AVURLAsset(url: url, options: options)
        let item = AVPlayerItem(asset: asset)
        observe(item: item)
        player.replaceCurrentItem(with: item)
        AppLogger.shared.log("PLAYER", "load host=\(url.host ?? "-") format=\(result.format ?? "未知") headers=\(result.headers.count)个")
    }

    func play() {
        wantsToPlay = true
        if rate == 1.0 {
            player.play()
        } else {
            player.playImmediately(atRate: rate)
        }
    }

    /// 设置倍速并立即生效（暂停中只记录，下次 play 应用）。
    func setRate(_ newRate: Float) {
        rate = min(max(newRate, 0.25), 3.0)
        if wantsToPlay {
            player.rate = rate
        }
    }

    func pause() {
        wantsToPlay = false
        player.pause()
    }

    func seek(to seconds: Double) {
        let target = CMTime(seconds: max(seconds, 0), preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            guard finished else { return }
            DispatchQueue.main.async {
                self?.currentTime = max(seconds, 0)
            }
        }
    }

    // MARK: - 轨道 / 截图（安卓：音轨/字幕轨选择、截图）

    func refreshTracks() {
        guard let item = player.currentItem else { tracks = []; return }
        var result: [PlayerTrack] = []
        for (kind, characteristic) in [(PlayerTrack.Kind.audio, AVMediaCharacteristic.audible),
                                       (.subtitle, .legible)] {
            guard let group = item.asset.mediaSelectionGroup(forMediaCharacteristic: characteristic)
            else { continue }
            let selected = item.currentMediaSelection.selectedMediaOption(in: group)
            for (idx, option) in group.options.enumerated() {
                result.append(PlayerTrack(id: "\(kind)-\(idx)", kind: kind,
                                          title: option.displayName,
                                          selected: option == selected))
            }
        }
        tracks = result
    }

    func selectTrack(_ track: PlayerTrack) {
        guard let item = player.currentItem else { return }
        let characteristic: AVMediaCharacteristic = track.kind == .audio ? .audible : .legible
        guard let group = item.asset.mediaSelectionGroup(forMediaCharacteristic: characteristic),
              let idx = Int(track.id.split(separator: "-").last ?? ""),
              group.options.indices.contains(idx) else { return }
        item.select(group.options[idx], in: group)
        refreshTracks()
    }

    /// 当前帧截图（AVAssetImageGenerator）。
    func captureFrame(completion: @escaping (Data?) -> Void) {
        guard let asset = player.currentItem?.asset else { completion(nil); return }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        let time = player.currentTime()
        generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: time)]) { _, image, _, _, _ in
            let data = image.flatMap { UIImage(cgImage: $0).jpegData(compressionQuality: 0.9) }
            DispatchQueue.main.async { completion(data) }
        }
    }

    // MARK: - 内部

    private func configureAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback)
            try session.setActive(true)
        } catch {
            AppLogger.shared.log("PLAYER", "AVAudioSession 配置失败：\(error.localizedDescription)")
        }
    }

    private func observe(item: AVPlayerItem) {
        itemObservations.forEach { $0.invalidate() }
        itemObservations = [
            item.observe(\.status, options: [.new]) { [weak self] item, _ in
                let status = item.status
                let errorText = item.error?.localizedDescription
                DispatchQueue.main.async {
                    guard let self else { return }
                    switch status {
                    case .readyToPlay:
                        self.refreshTracks()
                        if self.state == .loading {
                            self.state = .ready
                        }
                        if item.duration.seconds.isFinite {
                            self.duration = item.duration.seconds
                        }
                        if self.pendingStartAt > 0 {
                            let target = self.pendingStartAt
                            self.pendingStartAt = 0
                            // 直播/未知时长不 seek；点位接近结尾也不 seek。
                            if !item.duration.seconds.isFinite || target < item.duration.seconds - 5 {
                                self.seek(to: target)
                            }
                        }
                    case .failed:
                        let message = errorText ?? "播放失败"
                        self.errorMessage = message
                        self.state = .failed(message)
                        self.isBuffering = false
                        self.isPlaying = false
                        AppLogger.shared.log("PLAYER", "播放失败：\(message)")
                    case .unknown:
                        break
                    @unknown default:
                        break
                    }
                }
            },
            item.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] item, _ in
                let empty = item.isPlaybackBufferEmpty
                DispatchQueue.main.async {
                    guard let self, empty, self.wantsToPlay else { return }
                    self.isBuffering = true
                    if self.state == .playing {
                        self.state = .buffering
                    }
                }
            },
            item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] item, _ in
                let keepUp = item.isPlaybackLikelyToKeepUp
                DispatchQueue.main.async {
                    guard let self, keepUp else { return }
                    self.isBuffering = false
                }
            },
        ]

        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.isPlaying = false
            self.isBuffering = false
            self.state = .ended
            AppLogger.shared.log("PLAYER", "播放结束")
        }
    }

    private func apply(timeControlStatus status: AVPlayer.TimeControlStatus) {
        switch status {
        case .playing:
            isPlaying = true
            isBuffering = false
            state = .playing
        case .waitingToPlayAtSpecifiedRate:
            isPlaying = false
            isBuffering = wantsToPlay
            if wantsToPlay, state != .loading {
                state = .buffering
            }
        case .paused:
            isPlaying = false
            isBuffering = false
            if state == .playing || state == .buffering {
                state = .paused
            }
        @unknown default:
            break
        }
    }
}

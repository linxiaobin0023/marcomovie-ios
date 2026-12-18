import AVKit
import Combine
import SwiftUI

/// 播放页。
///
/// 选型：用 `AVPlayerViewController`（UIViewControllerRepresentable 包装）
/// 而不是 SwiftUI `VideoPlayer`。理由：`AVPlayerViewController` 提供
/// 画中画（PiP）、AirPlay 路由选择、系统播放控件与手势快进等完整能力，
/// 且 PiP 可自动从内嵌播放切换；`VideoPlayer` 无 PiP 控制、控件定制也受限。
struct PlayerView: View {
    let title: String
    let result: PlayResult
    /// 续播点（秒），0 = 从头。
    let resumePosition: Double
    /// 进度回写（position, duration），播放中每 5 秒及离开页面时调用。
    let onProgress: ((Double, Double) -> Void)?

    @StateObject private var engine = AVPlayerEngine()
    @Environment(\.dismiss) private var dismiss
    @State private var didLoad = false
    @State private var isPictureInPictureActive = false
    @State private var isViewVisible = false
    @State private var showResumeToast = false

    private static let rateOptions: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
    private static let rateDefaultsKey = "mm.playbackRate"
    private let progressTimer = Timer.publish(every: 5, on: .main, in: .common).autoconnect()

    init(title: String,
         result: PlayResult,
         resumePosition: Double = 0,
         onProgress: ((Double, Double) -> Void)? = nil) {
        self.title = title
        self.result = result
        self.resumePosition = resumePosition
        self.onProgress = onProgress
    }

    static func formatTime(_ seconds: Double) -> String {
        let total = max(Int(seconds), 0)
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s)
                     : String(format: "%d:%02d", m, s)
    }

    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            PlayerControllerRepresentable(player: engine.player) { active in
                isPictureInPictureActive = active
                // PiP 结束且播放页已离开时才暂停，避免 PiP 播放被 onDisappear 打断。
                if !active && !isViewVisible {
                    engine.pause()
                }
            }
            .ignoresSafeArea()

            VStack {
                HStack(spacing: 12) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.headline)
                            .foregroundStyle(.white)
                            .padding(8)
                            .background(.black.opacity(0.4), in: Circle())
                    }
                    .accessibilityLabel("关闭")

                    Text(title)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    Spacer()

                    Menu {
                        ForEach(Self.rateOptions, id: \.self) { option in
                            Button {
                                engine.setRate(option)
                                UserDefaults.standard.set(option, forKey: Self.rateDefaultsKey)
                            } label: {
                                if engine.rate == option {
                                    Label(Self.rateLabel(option), systemImage: "checkmark")
                                } else {
                                    Text(Self.rateLabel(option))
                                }
                            }
                        }
                    } label: {
                        Text(Self.rateLabel(engine.rate))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.black.opacity(0.4), in: Capsule())
                    }
                    .accessibilityLabel("倍速")
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)

                Spacer()

                if showResumeToast {
                    HStack(spacing: 12) {
                        Text("已续播至 \(Self.formatTime(resumePosition))")
                            .font(.subheadline)
                            .foregroundStyle(.white)
                        Button("从头播放") {
                            engine.seek(to: 0)
                            showResumeToast = false
                        }
                        .font(.subheadline.weight(.semibold))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.6), in: Capsule())
                    .padding(.bottom, 48)
                }
            }

            if engine.isBuffering && engine.errorMessage == nil {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(1.4)
            }

            if let errorMessage = engine.errorMessage {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.largeTitle)
                        .foregroundStyle(.yellow)
                    Text("播放失败")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text(errorMessage)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                    Button("重试") {
                        engine.load(result: result, startAt: engine.currentTime)
                        engine.play()
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(24)
                .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 16))
                .padding(.horizontal, 32)
            }
        }
        .onAppear {
            isViewVisible = true
            // onAppear 在 PiP/全屏返回时也会触发，只首次 load，避免进度被重置。
            guard !didLoad else { return }
            didLoad = true
            let savedRate = UserDefaults.standard.float(forKey: Self.rateDefaultsKey)
            if savedRate > 0 {
                engine.setRate(savedRate)
            }
            engine.load(result: result, startAt: resumePosition)
            engine.play()
            if resumePosition > 0 {
                showResumeToast = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                    showResumeToast = false
                }
            }
        }
        .onDisappear {
            isViewVisible = false
            reportProgress()
            // PiP 播放中离开页面不暂停；PiP 结束回调会负责暂停。
            if !isPictureInPictureActive {
                engine.pause()
            }
        }
        .onReceive(progressTimer) { _ in
            if engine.isPlaying {
                reportProgress()
            }
        }
    }

    private func reportProgress() {
        guard engine.currentTime > 0 else { return }
        onProgress?(engine.currentTime, engine.duration)
    }

    private static func rateLabel(_ rate: Float) -> String {
        rate == 1.0 ? "1.0x" : String(format: "%gx", rate)
    }
}

/// `AVPlayerViewController` 的 SwiftUI 包装：系统控件 + PiP + AirPlay。
private struct PlayerControllerRepresentable: UIViewControllerRepresentable {
    let player: AVPlayer
    var onPictureInPictureChange: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPictureInPictureChange: onPictureInPictureChange)
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.delegate = context.coordinator
        controller.showsPlaybackControls = true
        controller.allowsPictureInPicturePlayback = true
        // 离开页面/切后台时自动进入画中画（iOS 14.2+）。
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.view.backgroundColor = .black
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        context.coordinator.onPictureInPictureChange = onPictureInPictureChange
        if controller.player !== player {
            controller.player = player
        }
    }

    final class Coordinator: NSObject, AVPlayerViewControllerDelegate {
        var onPictureInPictureChange: (Bool) -> Void

        init(onPictureInPictureChange: @escaping (Bool) -> Void) {
            self.onPictureInPictureChange = onPictureInPictureChange
        }

        func playerViewControllerWillStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
            onPictureInPictureChange(true)
        }

        func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
            onPictureInPictureChange(false)
        }
    }
}

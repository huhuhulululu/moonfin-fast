import AVFoundation
import AVKit
import SwiftUI
import VeleCore
import VelePlayer

struct PlayerView: View {
    @EnvironmentObject var state: AppState
    let request: PlaybackRequest
    @Environment(\.dismiss) private var dismiss

    @State private var player = AVPlayer()
    @State private var timer: Timer?
    @State private var started = false
    @State private var remux: LocalRemux?
    @State private var preparing = false
    @State private var errorText: String?
    @State private var reportOffset: Double = 0
    @State private var lastPosition: Double = 0
    @State private var timeObserver: Any?

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                VideoPlayer(player: player)
                    .onAppear { self.start() }
                    .onDisappear { self.stop() }
                if preparing {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text("本地转封装中（-c copy，无重编码）…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .padding(16)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.6)))
                }
                if let errorText {
                    Text(errorText)
                        .font(.system(size: 13))
                        .foregroundStyle(.red)
                        .padding(16)
                }
            }
            HStack(spacing: 12) {
                Text(request.item.name)
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button("关闭") {
                    self.stop()
                    self.dismiss()
                }
            }
            .padding(12)
        }
        .frame(minWidth: 960, minHeight: 620)
        .background(Color.black)
        .preferredColorScheme(.dark)
    }

    private func start() {
        guard !started else { return }
        started = true
        let startSeconds = Double(request.item.positionTicks ?? 0) / 10_000_000.0
        if request.localRemux {
            preparing = true
            let r = LocalRemux(startSeconds: startSeconds)
            remux = r
            Task {
                do {
                    let playlist = try await r.start(sourceURL: request.url)
                    let ok = await r.waitReady(timeout: 30)
                    if !ok {
                        await MainActor.run {
                            self.preparing = false
                            self.errorText = "ffmpeg 转封装失败（检查 /opt/homebrew/bin/ffmpeg 与直连流）"
                        }
                        return
                    }
                    await MainActor.run {
                        self.preparing = false
                        self.beginPlayback(url: playlist, seekSeconds: 0, offset: startSeconds, liveEvent: true)
                    }
                } catch {
                    await MainActor.run {
                        self.preparing = false
                        self.errorText = "本地转封装启动失败: \(error.localizedDescription)"
                    }
                }
            }
        } else {
            beginPlayback(url: request.url, seekSeconds: startSeconds, offset: 0, liveEvent: false)
        }
    }

    private func beginPlayback(url: URL, seekSeconds: Double, offset: Double, liveEvent: Bool) {
        reportOffset = offset
        lastPosition = 0
        let item = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: item)
        player.play()
        // sheet 被上层一起关掉时 currentTime 可能已归零，持续记录最后已知位置，stop() 取 max
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 600), queue: .main) { t in
            let s = t.seconds
            if s.isFinite && s > self.lastPosition { self.lastPosition = s }
        }
        if seekSeconds > 5 {
            player.seek(to: CMTime(seconds: seekSeconds, preferredTimescale: 600))
        }
        if liveEvent {
            // EVENT 型 HLS（未 ENDLIST）AVPlayer 会贴到已生成的最新边缘，ready 后拉回开头（= 续播点）
            Task {
                for _ in 0..<160 {
                    let st = await MainActor.run { item.status }
                    if st != .unknown { break }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                await MainActor.run {
                    if item.status == .readyToPlay {
                        self.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
                        self.player.play()
                    } else if item.status == .failed {
                        self.errorText = "播放失败: \(item.error?.localizedDescription ?? "unknown")"
                    }
                }
            }
        }
        Task { await state.reportStart(request, positionSeconds: offset + seekSeconds) }
        let req = request
        timer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { _ in
            let pos = self.player.currentTime().seconds
            if pos.isFinite && pos > self.lastPosition { self.lastPosition = pos }
            let paused = self.player.timeControlStatus == .paused
            Task { await self.state.reportProgress(req, positionSeconds: self.reportOffset + pos, isPaused: paused) }
        }
    }

    private func stop() {
        guard started else { return }
        started = false
        timer?.invalidate()
        timer = nil
        if let o = timeObserver {
            player.removeTimeObserver(o)
            timeObserver = nil
        }
        let ct = player.currentTime().seconds
        let pos = max(ct.isFinite ? ct : 0, lastPosition)
        player.pause()
        remux?.stop()
        remux = nil
        var absolute = reportOffset + pos
        // 起播失败（pos=0）时不要把续播点清成 0，保留原进度
        if absolute < 1, let pt = request.item.positionTicks, pt > 0 {
            absolute = Double(pt) / 10_000_000.0
        }
        Task { await state.reportStopped(request, positionSeconds: absolute) }
    }
}

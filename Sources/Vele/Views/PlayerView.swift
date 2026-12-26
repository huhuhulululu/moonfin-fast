import AppKit
import AVFoundation
import AVKit
import SwiftUI
import VeleCore
import VelePlayer

@MainActor
final class PlaybackHostWindowTrackingView: NSView {
    var onWindowChange: ((NSWindow?) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        reportCurrentWindow()
    }

    func reportCurrentWindow() {
        onWindowChange?(window)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

private struct PlaybackHostWindowObserver: NSViewRepresentable {
    let onWindowChange: (NSWindow?) -> Void

    func makeNSView(context: Context) -> PlaybackHostWindowTrackingView {
        let view = PlaybackHostWindowTrackingView()
        view.onWindowChange = onWindowChange
        return view
    }

    func updateNSView(_ nsView: PlaybackHostWindowTrackingView, context: Context) {
        nsView.onWindowChange = onWindowChange
        nsView.reportCurrentWindow()
    }

    static func dismantleNSView(_ nsView: PlaybackHostWindowTrackingView, coordinator: ()) {
        nsView.onWindowChange?(nil)
        nsView.onWindowChange = nil
    }
}

@MainActor
final class PlaybackWindowController: ObservableObject {
    @Published private(set) var snapshot: PlaybackWindowTransportSnapshot
    @Published private(set) var preparing = false
    @Published private(set) var errorText: String?

    let player: AVPlayer
    let keyEventHandler: PlaybackWindowKeyEventHandler

    private(set) var transport: PlaybackWindowTransport?
    private(set) var port: PlaybackWindowPlayerPort?
    private(set) var isClosed = false
    private(set) var isKeyMonitorInstalled = false
    private(set) var hasActivePlayerObservers = false
    /// The stop position that the stop report carries, set when a started playback is closed.
    private(set) var lastStopReportPositionSeconds: Double?

    private var started = false
    private var remux: LocalRemux?
    private var remuxTask: Task<Void, Never>?
    private var liveEventReadyTask: Task<Void, Never>?
    private var progressTimer: Timer?
    private var rateSyncTimer: Timer?
    private var timeObserver: Any?
    private var timeControlStatusObserver: NSKeyValueObservation?
    private var rateObserver: NSKeyValueObservation?
    private var durationObserver: NSKeyValueObservation?
    private var seekableTimeRangesObserver: NSKeyValueObservation?
    private nonisolated(unsafe) var keyMonitor: Any?

    private let monotonicClock: () -> TimeInterval
    private let rateSyncPollInterval: TimeInterval

    private var reportOffset: Double = 0
    private var hasItemRuntime = false
    /// A skip was sent to the player and the player has not reported a position since.
    private var skipAwaitsPlayerReport = false
    /// Film position of the latest report of the player, and the highest one it ever reported.
    private var lastPlayerPosition: Double?
    private var highestPlayerPosition: Double?
    private var preferredRate: Double = 1.0
    private var preferredClockMode: PlaybackClockMode = .elapsed
    private var activeRequest: PlaybackRequest?
    private weak var appState: AppState?

    init(
        player: AVPlayer = AVPlayer(),
        isKeyWindow: @escaping @MainActor (NSWindow) -> Bool = { $0.isKeyWindow },
        monotonicClock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        rateSyncPollInterval: TimeInterval = 0.1
    ) {
        self.player = player
        self.monotonicClock = monotonicClock
        self.rateSyncPollInterval = rateSyncPollInterval
        self.snapshot = PlaybackWindowTransportSnapshot(
            position: .nan,
            duration: .nan,
            rate: 1.0,
            paused: false,
            clockMode: .elapsed,
            readoutText: PlaybackClock.displayText(position: .nan, duration: .nan, mode: .elapsed)
        )
        self.keyEventHandler = PlaybackWindowKeyEventHandler(isKeyWindow: isKeyWindow)
        self.keyEventHandler.isActive = { [weak self] in
            guard let self else { return false }
            return !self.isClosed && self.transport != nil
        }
        self.keyEventHandler.onSkipKey = { [weak self] key, belongsToPlayerWindow in
            self?.handleSkipKey(key, belongsToPlayerWindow: belongsToPlayerWindow)
        }
    }

    deinit {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
    }

    static func itemDurationSeconds(from item: VeleItem) -> Double? {
        guard let ticks = item.runtimeTicks, ticks > 0 else { return nil }
        let seconds = Double(ticks) / 10_000_000.0
        return seconds.isFinite && seconds > 0 ? seconds : nil
    }

    static func resumeSeconds(from item: VeleItem) -> Double {
        let seconds = Double(item.positionTicks ?? 0) / 10_000_000.0
        return seconds.isFinite && seconds > 0 ? seconds : 0
    }

    static func seekableEndSeconds(for item: AVPlayerItem?) -> Double? {
        guard let item else { return nil }
        var maxEnd: Double?
        for value in item.seekableTimeRanges {
            let range = value.timeRangeValue
            let start = range.start.seconds
            let duration = range.duration.seconds
            guard start.isFinite, duration.isFinite, start >= 0, duration > 0 else { continue }
            let end = start + duration
            guard end.isFinite, end > 0 else { continue }
            if let current = maxEnd {
                maxEnd = max(current, end)
            } else {
                maxEnd = end
            }
        }
        return maxEnd
    }

    func setHostWindow(_ window: NSWindow?) {
        keyEventHandler.setHostWindow(window)
    }

    @discardableResult
    func handleKeyEvent(_ event: NSEvent) -> NSEvent? {
        keyEventHandler.handle(event)
    }

    func selectRate(_ requestedRate: Double) {
        guard !isClosed else { return }
        if let transport {
            transport.selectRate(requestedRate)
            preferredRate = transport.snapshot.rate
            updateRateSyncTimer()
            return
        }
        guard PlaybackRate.positionAfterRateChange(position: 0, requestedRate: requestedRate) != nil else {
            return
        }
        preferredRate = requestedRate
        snapshot = PlaybackWindowTransportSnapshot(
            position: snapshot.position,
            duration: snapshot.duration,
            rate: requestedRate,
            paused: snapshot.paused,
            clockMode: snapshot.clockMode,
            readoutText: snapshot.readoutText
        )
    }

    func toggleReadout() {
        guard !isClosed else { return }
        if let transport {
            transport.toggleReadout()
            preferredClockMode = transport.snapshot.clockMode
            return
        }
        let mode = PlaybackClock.toggled(preferredClockMode)
        preferredClockMode = mode
        snapshot = PlaybackWindowTransportSnapshot(
            position: snapshot.position,
            duration: snapshot.duration,
            rate: snapshot.rate,
            paused: snapshot.paused,
            clockMode: mode,
            readoutText: PlaybackClock.displayText(
                position: snapshot.position,
                duration: snapshot.duration,
                mode: mode
            )
        )
    }

    func handlePlayerTimeReport(_ playerSeconds: Double) {
        guard !isClosed, let transport, playerSeconds.isFinite, playerSeconds >= 0 else { return }
        let position = reportOffset + playerSeconds
        skipAwaitsPlayerReport = false
        lastPlayerPosition = position
        highestPlayerPosition = max(highestPlayerPosition ?? position, position)
        transport.reportPosition(position)
        reconcilePlayerRate(trigger: .periodicCheck)
    }

    func handlePlayerTimeControlStatusChanged(isPaused: Bool, observedPlayerRate: Double? = nil) {
        guard !isClosed, let transport else { return }
        let wasPaused = transport.snapshot.paused
        let syncedDeferredRate = transport.observePlaybackPaused(isPaused)
        if isPaused {
            stopRateSyncTimer()
            return
        }
        if port?.playerState != nil {
            if !wasPaused {
                transport.syncPlayerRateIfNeeded(trigger: .playerStateChanged)
            }
        } else if wasPaused, !syncedDeferredRate,
                  let observedPlayerRate,
                  observedPlayerRate > 0,
                  abs(observedPlayerRate - transport.snapshot.rate) > 1e-4 {
            port?.setRate(transport.snapshot.rate)
        }
        updateRateSyncTimer()
    }

    func handlePlayerRateChanged() {
        reconcilePlayerRate(trigger: .playerStateChanged)
    }

    func handlePlayerSeekableRangeChanged() {
        reconcilePlayerRate(trigger: .seekableRangeChanged)
    }

    private func reconcilePlayerRate(trigger: PlaybackWindowRateSyncTrigger) {
        guard !isClosed, let transport else {
            stopRateSyncTimer()
            return
        }
        transport.syncPlayerRateIfNeeded(trigger: trigger)
        updateRateSyncTimer()
    }

    private func updateRateSyncTimer() {
        guard !isClosed, let transport, transport.needsRateSync else {
            stopRateSyncTimer()
            return
        }
        guard rateSyncTimer == nil else { return }
        let interval = max(0.01, rateSyncPollInterval)
        rateSyncTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] timer in
            Task { @MainActor [weak self] in
                guard let self else {
                    timer.invalidate()
                    return
                }
                self.reconcilePlayerRate(trigger: .periodicCheck)
            }
        }
    }

    private func stopRateSyncTimer() {
        rateSyncTimer?.invalidate()
        rateSyncTimer = nil
    }

    func handlePlayerItemDurationChanged(_ durationSeconds: Double) {
        guard !isClosed, !hasItemRuntime, let transport else { return }
        guard durationSeconds.isFinite, durationSeconds > 0 else { return }
        // LocalRemux 的流从续播点开始，播放器里的长度要加回续播点才是影片长度
        transport.updateDuration(reportOffset + durationSeconds)
    }

    func configureSession(
        duration: Double?,
        startPosition: Double,
        offset: Double = 0,
        isLocalRemux: Bool = false,
        port: PlaybackWindowPlayerPort,
        initialPaused: Bool = false,
        initialRate: Double? = nil,
        initialClockMode: PlaybackClockMode? = nil,
        seekableRangeEnd: (() -> Double?)? = nil
    ) {
        stopRateSyncTimer()
        let sanitizedOffset = (offset.isFinite && offset > 0) ? offset : 0
        self.reportOffset = sanitizedOffset
        self.hasItemRuntime = (duration?.isFinite == true && (duration ?? 0) > 0)
        self.skipAwaitsPlayerReport = false
        self.lastPlayerPosition = nil
        self.highestPlayerPosition = nil
        self.isClosed = false
        self.port = port

        let resolvedDuration = self.hasItemRuntime ? duration! : .nan
        let hasSeekableRange: (() -> Bool)?
        if let seekableRangeEnd {
            hasSeekableRange = {
                guard let end = seekableRangeEnd(), end.isFinite, end > 0 else {
                    return false
                }
                return true
            }
        } else {
            hasSeekableRange = nil
        }

        let seekBounds: (() -> ClosedRange<Double>?)?
        if isLocalRemux {
            seekBounds = {
                guard let end = seekableRangeEnd?(), end.isFinite, end > 0 else {
                    return nil
                }
                return sanitizedOffset...(sanitizedOffset + end)
            }
        } else {
            seekBounds = nil
        }

        let transport = PlaybackWindowTransport(
            duration: resolvedDuration,
            startPosition: startPosition,
            player: port,
            initialPaused: initialPaused,
            initialRate: initialRate ?? preferredRate,
            initialClockMode: initialClockMode ?? preferredClockMode,
            seekBounds: seekBounds,
            hasSeekableRange: hasSeekableRange,
            monotonicClock: monotonicClock
        )
        transport.onSnapshotChange = { [weak self] newSnapshot in
            self?.snapshot = newSnapshot
            self?.updateRateSyncTimer()
        }
        self.transport = transport
        self.snapshot = transport.snapshot
        updateRateSyncTimer()
    }

    func start(request: PlaybackRequest, appState: AppState?, loadMediaItem: Bool = true) {
        guard !started else { return }
        started = true
        isClosed = false
        activeRequest = request
        self.appState = appState

        let startSeconds = Self.resumeSeconds(from: request.item)
        let itemDuration = Self.itemDurationSeconds(from: request.item)
        snapshot = PlaybackWindowTransportSnapshot(
            position: startSeconds,
            duration: itemDuration ?? .nan,
            rate: preferredRate,
            paused: false,
            clockMode: preferredClockMode,
            readoutText: PlaybackClock.displayText(
                position: startSeconds,
                duration: itemDuration ?? .nan,
                mode: preferredClockMode
            )
        )

        if request.localRemux && loadMediaItem {
            preparing = true
            let r = LocalRemux(startSeconds: startSeconds)
            remux = r
            remuxTask = Task { [weak self] in
                do {
                    let playlist = try await r.start(sourceURL: request.url)
                    let ok = await r.waitReady(timeout: 30)
                    guard !Task.isCancelled, let self, self.started, !self.isClosed else { return }
                    if !ok {
                        self.preparing = false
                        self.errorText = "ffmpeg 转封装失败（检查 /opt/homebrew/bin/ffmpeg 与直连流）"
                        return
                    }
                    self.preparing = false
                    self.beginPlayback(
                        url: playlist,
                        seekSeconds: 0,
                        offset: startSeconds,
                        liveEvent: true,
                        loadMediaItem: true
                    )
                } catch {
                    guard !Task.isCancelled, let self, self.started, !self.isClosed else { return }
                    self.preparing = false
                    self.errorText = "本地转封装启动失败: \(error.localizedDescription)"
                }
            }
        } else {
            beginPlayback(
                url: request.url,
                seekSeconds: request.localRemux ? 0 : startSeconds,
                offset: request.localRemux ? startSeconds : 0,
                liveEvent: request.localRemux,
                loadMediaItem: loadMediaItem
            )
        }
    }

    private func beginPlayback(
        url: URL,
        seekSeconds: Double,
        offset: Double,
        liveEvent: Bool,
        loadMediaItem: Bool
    ) {
        guard started, !isClosed, let request = activeRequest else { return }

        let item: AVPlayerItem?
        if loadMediaItem {
            let loadedItem = AVPlayerItem(url: url)
            player.replaceCurrentItem(with: loadedItem)
            item = loadedItem
        } else {
            item = nil
        }

        let productionPort = AVPlayerPlaybackWindowPort(player: player, timeOffset: offset)
        let itemDuration = Self.itemDurationSeconds(from: request.item)
        let initialPosition = offset + seekSeconds

        configureSession(
            duration: itemDuration,
            startPosition: initialPosition,
            offset: offset,
            isLocalRemux: liveEvent,
            port: productionPort,
            seekableRangeEnd: { [weak self] in
                Self.seekableEndSeconds(for: self?.player.currentItem)
            }
        )

        installKeyMonitor()
        attachPlayerObservers(for: item)

        if loadMediaItem, seekSeconds > 5 {
            productionPort.seek(toAbsoluteSeconds: initialPosition)
        }

        if liveEvent, let item {
            // EVENT 型 HLS（未 ENDLIST）AVPlayer 会贴到已生成的最新边缘，ready 后拉回开头（= 续播点）
            liveEventReadyTask?.cancel()
            liveEventReadyTask = Task { [weak self] in
                for _ in 0..<160 {
                    if Task.isCancelled { return }
                    if item.status != .unknown { break }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                guard !Task.isCancelled, let self, self.started, !self.isClosed else { return }
                if item.status == .readyToPlay {
                    self.handlePlayerItemDurationChanged(item.duration.seconds)
                    productionPort.seek(toAbsoluteSeconds: offset)
                    if self.transport?.snapshot.paused == false {
                        productionPort.play()
                        self.reconcilePlayerRate(trigger: .playbackStarted)
                    }
                } else if item.status == .failed {
                    self.errorText = "播放失败: \(item.error?.localizedDescription ?? "unknown")"
                }
            }
        }

        if let state = appState {
            Task { await state.reportStart(request, positionSeconds: offset + seekSeconds) }
        }

        progressTimer?.invalidate()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.started, !self.isClosed, let req = self.activeRequest else { return }
                let ct = self.player.currentTime().seconds
                let pos = self.progressReportPositionSeconds(currentPlayerTime: ct)
                let paused = self.transport?.snapshot.paused ?? (self.player.timeControlStatus == .paused)
                if let state = self.appState {
                    await state.reportProgress(req, positionSeconds: pos, isPaused: paused)
                }
            }
        }
    }

    /// Where the user is now, as a position in the film.
    func progressReportPositionSeconds(currentPlayerTime: Double) -> Double {
        // 刚跳转、播放器还没报告新位置：以跳转目标为准
        if skipAwaitsPlayerReport, let position = transport?.snapshot.position, position.isFinite {
            return max(0, position)
        }
        if currentPlayerTime.isFinite, currentPlayerTime > 0 {
            return reportOffset + currentPlayerTime
        }
        // sheet 被上层一起关掉时 currentTime 可能已归零，取播放器最后报告的位置
        return lastPlayerPosition ?? reportOffset
    }

    func stopPositionSeconds(
        currentPlayerTime: Double,
        originalPositionTicks: Int64?
    ) -> Double {
        let playerTime = (currentPlayerTime.isFinite && currentPlayerTime > 0) ? currentPlayerTime : 0
        let highestSeen = max(reportOffset + playerTime, highestPlayerPosition ?? 0)
        // 起播失败（播放器从没走到第 1 秒）时不要把续播点清成 0，保留原进度
        guard highestSeen >= 1 else {
            if let pt = originalPositionTicks, pt > 0 {
                return Double(pt) / 10_000_000.0
            }
            return highestSeen
        }
        // 起播成功后报告用户停下的位置，向后跳回开头也照报，不取见过的最高位置
        return progressReportPositionSeconds(currentPlayerTime: currentPlayerTime)
    }

    func stop() {
        let wasStarted = started
        let req = activeRequest
        let state = appState
        let absolute = stopPositionSeconds(
            currentPlayerTime: player.currentTime().seconds,
            originalPositionTicks: req?.item.positionTicks
        )

        closeSession()

        guard wasStarted else { return }
        player.pause()
        remux?.stop()
        remux = nil
        lastStopReportPositionSeconds = absolute
        if let req, let state {
            Task { await state.reportStopped(req, positionSeconds: absolute) }
        }
    }

    func closeSession() {
        started = false
        isClosed = true
        remuxTask?.cancel()
        remuxTask = nil
        liveEventReadyTask?.cancel()
        liveEventReadyTask = nil
        progressTimer?.invalidate()
        progressTimer = nil
        stopRateSyncTimer()
        removeKeyMonitor()
        removePlayerObservers()
        transport?.close()
    }

    private func handleSkipKey(_ key: PlaybackSkipKey, belongsToPlayerWindow: Bool) {
        guard !isClosed, let transport else { return }
        if transport.skipKey(key, belongsToPlayerWindow: belongsToPlayerWindow) {
            skipAwaitsPlayerReport = true
        }
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleKeyEvent(event)
        }
        isKeyMonitorInstalled = true
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        isKeyMonitorInstalled = false
    }

    private func attachPlayerObservers(for item: AVPlayerItem?) {
        removePlayerObservers()

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 1, preferredTimescale: 600),
            queue: .main
        ) { [weak self] t in
            MainActor.assumeIsolated {
                self?.handlePlayerTimeReport(t.seconds)
            }
        }

        timeControlStatusObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] observedPlayer, _ in
            let isPaused = observedPlayer.timeControlStatus == .paused
            let observedRate = Double(observedPlayer.rate)
            Task { @MainActor [weak self] in
                self?.handlePlayerTimeControlStatusChanged(isPaused: isPaused, observedPlayerRate: observedRate)
            }
        }

        rateObserver = player.observe(\.rate, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.handlePlayerRateChanged()
            }
        }

        if let item {
            seekableTimeRangesObserver = item.observe(\.seekableTimeRanges, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.handlePlayerSeekableRangeChanged()
                }
            }
        }

        if !hasItemRuntime, let item {
            handlePlayerItemDurationChanged(item.duration.seconds)
            durationObserver = item.observe(\.duration, options: [.new]) { [weak self] observedItem, _ in
                let seconds = observedItem.duration.seconds
                Task { @MainActor [weak self] in
                    self?.handlePlayerItemDurationChanged(seconds)
                }
            }
        }

        hasActivePlayerObservers = true
    }

    private func removePlayerObservers() {
        if let o = timeObserver {
            player.removeTimeObserver(o)
            timeObserver = nil
        }
        timeControlStatusObserver?.invalidate()
        timeControlStatusObserver = nil
        rateObserver?.invalidate()
        rateObserver = nil
        durationObserver?.invalidate()
        durationObserver = nil
        seekableTimeRangesObserver?.invalidate()
        seekableTimeRangesObserver = nil
        hasActivePlayerObservers = false
    }
}

struct PlayerView: View {
    @EnvironmentObject var state: AppState
    let request: PlaybackRequest
    @Environment(\.dismiss) private var dismiss

    @StateObject private var controller: PlaybackWindowController
    private let loadMediaItem: Bool

    init(request: PlaybackRequest) {
        self.request = request
        _controller = StateObject(wrappedValue: PlaybackWindowController())
        self.loadMediaItem = true
    }

    init(
        request: PlaybackRequest,
        controller: PlaybackWindowController,
        loadMediaItem: Bool = true
    ) {
        self.request = request
        _controller = StateObject(wrappedValue: controller)
        self.loadMediaItem = loadMediaItem
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                VideoPlayer(player: controller.player)
                    .onAppear {
                        controller.start(
                            request: request,
                            appState: state,
                            loadMediaItem: loadMediaItem
                        )
                    }
                    .onDisappear {
                        controller.stop()
                    }
                if controller.preparing {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text("本地转封装中（-c copy，无重编码）…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .padding(16)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.6)))
                }
                if let errorText = controller.errorText {
                    Text(errorText)
                        .font(.system(size: 13))
                        .foregroundStyle(.red)
                        .padding(16)
                }
            }
            HStack(spacing: 12) {
                Text(request.item.name)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                Button {
                    controller.toggleReadout()
                } label: {
                    Text(controller.snapshot.readoutText)
                        .font(.system(size: 13, weight: .medium).monospacedDigit())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
                .help(controller.snapshot.clockMode == .elapsed ? "点击切换为剩余时间" : "点击切换为已播时间")
                .accessibilityLabel(controller.snapshot.clockMode == .elapsed ? "已播时间" : "剩余时间")
                HStack(spacing: 4) {
                    ForEach(PlaybackWindowRateOption.allCases) { option in
                        let isSelected = abs(controller.snapshot.rate - option.rate) <= 1e-9
                        Button(option.label) {
                            controller.selectRate(option.rate)
                        }
                        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isSelected ? Color.accentColor.opacity(0.35) : Color.white.opacity(0.08))
                        )
                        .buttonStyle(.plain)
                    }
                }
                Button("关闭") {
                    controller.stop()
                    self.dismiss()
                }
            }
            .padding(12)
        }
        .background {
            PlaybackHostWindowObserver { window in
                controller.setHostWindow(window)
            }
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .frame(minWidth: 960, minHeight: 620)
        .background(Color.black)
        .preferredColorScheme(.dark)
    }
}

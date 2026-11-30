import Combine
import CoreGraphics
import Foundation
import IDPCore
import IDPProtocol

/// The sender state machine (PROTOCOL §7.2) and everything the menu shows.
///
/// IDLE → connecting → waiting for HELLO → [link test] → starting stream →
/// streaming; any disconnect releases the display and, unless the user asked
/// for it, reconnects with 1, 2, 4 … 10 s backoff.
@MainActor
final class SenderSession: ObservableObject {
    enum Phase: Equatable {
        case idle
        case connecting(attempt: Int)
        case awaitingHello
        case testingLink
        case startingStream
        case streaming
        case reconnecting(inSeconds: Int)
    }

    static let connectSpeedTestMs: UInt32 = 500
    static let userSpeedTestMs: UInt32 = 1_000

    @Published private(set) var phase = Phase.idle
    @Published private(set) var target: ReceiverAddress?
    @Published private(set) var hello: Hello?
    @Published private(set) var link: LinkInfo?
    @Published private(set) var rttMicroseconds: UInt64?
    @Published private(set) var effectiveBitsPerSecond: Double = 0
    @Published private(set) var framesPerSecond: Double = 0
    @Published private(set) var framesSkipped = 0
    @Published private(set) var receiverStats: Stats?
    @Published private(set) var targetKbps = BitratePolicy.defaultKbps
    @Published private(set) var streamSize: PixelSize?
    @Published private(set) var lastSpeedTest: SpeedTestReport?
    @Published private(set) var speedTestRunning = false
    /// Kept apart from `lastError`: a failed test does not stop the stream.
    @Published private(set) var lastSpeedTestError: String?
    @Published private(set) var lastError: String?

    let preferences: Preferences

    private var connection: Connection?
    private var display: VirtualDisplay?
    private var pipeline: StreamPipeline?
    private var streamId: UInt32 = 0
    private var attempt = 0
    private var backoff = ReconnectBackoff()
    private var reconnectTask: Task<Void, Never>?
    private var streamTask: Task<Void, Never>?
    private var statsTimer: Timer?
    private var menuVisible = false
    private var lastKeyframeRequestAt: TimeInterval = 0
    /// Name typed in the connect form, saved with the receiver once it answers.
    private var pendingLabel: String?
    /// From a speed test on the current connection; drives Auto bitrate.
    private var measuredKbps: UInt64?
    private var subscriptions = Set<AnyCancellable>()

    init(preferences: Preferences) {
        self.preferences = preferences
        preferences.$bitrateMode
            .dropFirst()
            .sink { [weak self] mode in
                MainActor.assumeIsolated { self?.applyBitrate(mode: mode) }
            }
            .store(in: &subscriptions)
    }

    // MARK: Derived state for the UI

    var isConnected: Bool {
        switch phase {
        case .awaitingHello, .testingLink, .startingStream, .streaming: return true
        default: return false
        }
    }

    var isActive: Bool { phase != .idle }

    /// Connected or connecting to `address`, not waiting out a reconnect
    /// backoff. `target` outlives a final failure, so it alone is not enough.
    func isLive(to address: ReceiverAddress) -> Bool {
        guard target == address else { return false }
        switch phase {
        case .idle, .reconnecting: return false
        default: return true
        }
    }

    var canRunSpeedTest: Bool {
        guard let hello, hello.caps.contains(.speedTest), !speedTestRunning else { return false }
        return phase == .streaming || phase == .startingStream
    }

    var statusText: String {
        let address = target?.description ?? ""
        let name = hello.map { "\"\($0.name)\"" } ?? address
        switch phase {
        case .idle: return "Disconnected"
        case .connecting(let attempt):
            return attempt > 1 ? "Connecting to \(address) (attempt \(attempt))" : "Connecting to \(address)"
        case .awaitingHello: return "Connected to \(address), waiting for receiver"
        case .testingLink: return "Testing link to \(name)…"
        case .startingStream: return "Starting stream to \(name)…"
        case .streaming:
            if speedTestRunning { return "Paused for speed test" }
            // The mode is on the Stream row; the headline stays one line.
            return hello == nil ? "Streaming" : "Streaming to \(name)"
        case .reconnecting(let seconds): return "Reconnecting to \(address) in \(seconds) s"
        }
    }

    var menuBarSymbol: String {
        switch phase {
        case .idle: return lastError == nil ? "display" : "exclamationmark.triangle"
        case .streaming: return "display.2"
        default: return "arrow.triangle.2.circlepath"
        }
    }

    // MARK: User actions

    /// `label` names the receiver in the saved list once it answers; nil keeps
    /// any name it already has.
    func connect(to address: ReceiverAddress, label: String? = nil) {
        Log.info(.session, "user connect to \(address)")
        if connection != nil || reconnectTask != nil { disconnect() }
        target = address
        pendingLabel = label
        attempt = 0
        backoff.reset()
        lastError = nil
        lastSpeedTest = nil
        lastSpeedTestError = nil
        open()
    }

    /// User intent: GOODBYE NORMAL, release the display, no reconnect.
    func disconnect() {
        Log.info(.session, "user disconnect")
        cancelReconnect()
        if let connection {
            self.connection = nil
            connection.close(goodbye: .normal)
        }
        tearDown()
        target = nil
        pendingLabel = nil
        phase = .idle
        lastError = nil
    }

    func runSpeedTest() {
        guard canRunSpeedTest, let connection else { return }
        speedTestRunning = true
        connection.runSpeedTest(durationMs: Self.userSpeedTestMs) { [weak self] result in
            Self.onMain { self?.speedTestFinished(result, on: connection) }
        }
    }

    func setMenuVisible(_ visible: Bool) {
        menuVisible = visible
        if visible {
            refreshStats()
            if phase == .streaming { startStatsTimer() }
        } else {
            statsTimer?.invalidate()
            statsTimer = nil
        }
    }

    /// Quit / SIGTERM: say goodbye and give the socket a moment to flush it.
    func shutdown(completion: @escaping @MainActor () -> Void) {
        let wasConnected = connection != nil
        disconnect()
        DispatchQueue.main.asyncAfter(deadline: .now() + (wasConnected ? 0.3 : 0)) {
            MainActor.assumeIsolated { completion() }
        }
    }

    // MARK: Connection lifecycle

    private func open() {
        guard let target else { return }
        attempt += 1
        phase = .connecting(attempt: attempt)
        streamId = 0
        measuredKbps = nil
        let connection = Connection(host: target.host, port: target.port)
        connection.onEvent = { [weak self] event in
            Self.onMain { self?.handle(event, from: connection) }
        }
        self.connection = connection
        connection.start()
    }

    private func handle(_ event: ConnectionEvent, from source: Connection) {
        guard source === connection else { return }  // stale connection
        switch event {
        case .connected(let link):
            self.link = link
            phase = .awaitingHello
        case .linkChanged(let link):
            self.link = link
        case .hello(let hello):
            receivedHello(hello, on: source)
        case .rttUpdated(let microseconds):
            rttMicroseconds = microseconds
        case .message(.keyframeRequest):
            let now = Monotonic.seconds()
            guard now - lastKeyframeRequestAt >= 0.5 else {
                Log.debug(.session, "ignoring rate-limited KEYFRAME_REQUEST")
                return
            }
            lastKeyframeRequestAt = now
            Log.debug(.session, "KEYFRAME_REQUEST")
            pipeline?.requestKeyframe()
        case .message(.stats(let stats)):
            receiverStats = stats
            Log.debug(.session, "STATS stream \(stats.streamId): received \(stats.framesReceived), "
                + "decoded \(stats.framesDecoded), dropped \(stats.framesDropped), "
                + "decode \(stats.avgDecodeUs) us, queue \(stats.queueDepth)")
        case .message:
            break
        case .closed(let reason):
            connectionClosed(reason)
        }
    }

    private func receivedHello(_ rawHello: Hello, on connection: Connection) {
        var hello = rawHello
        hello.name = VirtualDisplaySpec.sanitizeDisplayText(rawHello.name)
        self.hello = hello
        backoff.reset()
        attempt = 0
        // The receiver answered: whatever made earlier attempts fail is over.
        lastError = nil
        if let target {
            preferences.remember(target, name: hello.name, label: pendingLabel)
            pendingLabel = nil
        }

        if preferences.bitrateMode == .auto, hello.caps.contains(.speedTest) {
            phase = .testingLink
            speedTestRunning = true
            connection.runSpeedTest(durationMs: Self.connectSpeedTestMs) { [weak self] result in
                Self.onMain {
                    guard let self else { return }
                    self.speedTestFinished(result, on: connection)
                    if connection === self.connection { self.startStream(hello: hello, on: connection) }
                }
            }
        } else {
            startStream(hello: hello, on: connection)
        }
    }

    /// HELLO → virtual display → encoder → capture → STREAM_START → keyframe.
    private func startStream(hello: Hello, on connection: Connection) {
        phase = .startingStream
        let display: VirtualDisplay
        let pipeline = StreamPipeline(connection: connection)
        let size: PixelSize
        let refreshHz: Double
        do {
            display = try VirtualDisplay(hello: hello)
            self.display = display
            size = Self.clamp(display.currentPixelSize, to: hello)
            refreshHz = display.spec.modes.first?.refreshHz ?? 60
            applyBitrate(mode: preferences.bitrateMode)
            try pipeline.prepare(size: size, bitrateKbps: targetKbps, expectedFps: Int(refreshHz.rounded()))
        } catch {
            fail(error.localizedDescription, retry: false)
            return
        }
        self.pipeline = pipeline
        display.onModeChange = { [weak self] newSize in self?.displayModeChanged(to: newSize) }
        display.onTerminated = { [weak self] in self?.fail("The virtual display was removed by macOS", retry: true) }
        pipeline.onCaptureStopped = { [weak self, weak pipeline] error in
            Self.onMain {
                guard let self, let pipeline, pipeline === self.pipeline else { return }
                self.fail("Screen capture stopped: \(error.localizedDescription)", retry: true)
            }
        }

        streamTask?.cancel()
        streamTask = Task {
            do {
                try await pipeline.startCapture(displayID: display.displayID, size: size, refreshHz: refreshHz)
            } catch is CancellationError {
                return
            } catch {
                guard pipeline === self.pipeline else { return }
                // Retrying cannot fix a missing Screen Recording grant.
                fail(error.localizedDescription, retry: !Self.isPermissionError(error))
                return
            }
            guard pipeline === self.pipeline else { return }
            beginStream(size: size)
        }
    }

    private func beginStream(size: PixelSize) {
        guard let connection, let pipeline, let display else { return }
        if let hello {
            let current = Self.clamp(display.currentPixelSize, to: hello)
            if current != size {
                reconfigureBeforeStart(to: current)
                return
            }
        }
        streamId += 1
        let refreshHz = display.spec.modes.first?.refreshHz ?? 60
        let fpsMhz = UInt32((refreshHz * 1_000).rounded())
        let start = StreamStart(
            hiDPI: Self.isHiDPI(display.displayID), widthPx: UInt32(size.width), heightPx: UInt32(size.height),
            fpsMhz: fpsMhz, streamId: streamId)
        connection.send(.streamStart(start))
        pipeline.resume()  // forces a keyframe first (§6.3)
        streamSize = size
        phase = .streaming
        if menuVisible { startStatsTimer() }
        Log.info(.session, "stream \(streamId) started at \(size), \(targetKbps / 1000) Mbit/s target")
    }

    private func reconfigureBeforeStart(to size: PixelSize) {
        guard let pipeline, let display else { return }
        let refreshHz = display.spec.modes.first?.refreshHz ?? 60
        streamTask?.cancel()
        streamTask = Task {
            do {
                try pipeline.prepare(size: size, bitrateKbps: targetKbps, expectedFps: Int(refreshHz.rounded()))
                try await pipeline.updateCapture(size: size, refreshHz: refreshHz)
            } catch is CancellationError {
                return
            } catch {
                guard pipeline === self.pipeline else { return }
                fail("Could not switch to \(size): \(error.localizedDescription)", retry: true)
                return
            }
            guard pipeline === self.pipeline else { return }
            beginStream(size: size)
        }
    }

    /// STREAM_STOP, reconfigure encoder and capture, STREAM_START, keyframe (§6.3).
    private func displayModeChanged(to newSize: PixelSize) {
        guard phase == .streaming else {
            // `beginStream` compares the display's current mode with what it
            // started and reconfigures if they differ.
            if phase == .startingStream { Log.info(.session, "mode change to \(newSize) deferred until the stream is up") }
            return
        }
        guard let connection, let pipeline, let hello, let display else { return }
        let size = Self.clamp(newSize, to: hello)
        let refreshHz = display.spec.modes.first?.refreshHz ?? 60
        phase = .startingStream
        streamTask?.cancel()
        streamTask = Task {
            await pipeline.pauseAndDrain()
            guard pipeline === self.pipeline, !Task.isCancelled else { return }
            connection.send(.streamStop(streamId: streamId))
            Log.info(.session, "stream \(streamId) stopped for mode change")
            do {
                try pipeline.prepare(size: size, bitrateKbps: targetKbps, expectedFps: Int(refreshHz.rounded()))
                try await pipeline.updateCapture(size: size, refreshHz: refreshHz)
            } catch is CancellationError {
                return
            } catch {
                guard pipeline === self.pipeline else { return }
                fail("Could not switch to \(size): \(error.localizedDescription)", retry: true)
                return
            }
            guard pipeline === self.pipeline else { return }
            beginStream(size: size)
        }
    }

    private func connectionClosed(_ reason: DisconnectReason) {
        connection = nil
        tearDown()
        lastError = Self.sanitizeErrorText(reason.description)
        if reason.isRetryable, preferences.autoReconnect, target != nil {
            scheduleReconnect()
        } else {
            phase = .idle
        }
    }

    /// Local failure while connected: GOODBYE INTERNAL_ERROR, then maybe retry.
    private func fail(_ message: String, retry: Bool) {
        Log.error(.session, message)
        if let connection {
            self.connection = nil
            connection.close(goodbye: .internalError, message: message)
        }
        tearDown()
        lastError = Self.sanitizeErrorText(message)
        if retry, preferences.autoReconnect, target != nil {
            scheduleReconnect()
        } else {
            phase = .idle
        }
    }

    /// Releases the display first (windows come back within 2 s, §7.2), then
    /// stops capture and the encoder in the background.
    private func tearDown() {
        streamTask?.cancel()
        streamTask = nil
        pipeline?.prepareToStop()
        display?.release()
        display = nil
        if let pipeline {
            self.pipeline = nil
            Task { await pipeline.stop() }
        }
        statsTimer?.invalidate()
        statsTimer = nil
        hello = nil
        link = nil
        rttMicroseconds = nil
        streamSize = nil
        receiverStats = nil
        lastKeyframeRequestAt = 0
        speedTestRunning = false
        effectiveBitsPerSecond = 0
        framesPerSecond = 0
        framesSkipped = 0
    }

    private func scheduleReconnect() {
        cancelReconnect()
        let delay = Int(backoff.nextDelay())
        Log.info(.session, "reconnecting in \(delay) s")
        reconnectTask = Task { [weak self] in
            for remaining in stride(from: delay, to: 0, by: -1) {
                self?.phase = .reconnecting(inSeconds: remaining)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
            }
            guard let self else { return }
            self.reconnectTask = nil
            self.open()
        }
    }

    private func cancelReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
    }

    // MARK: Speed test and bitrate

    private func speedTestFinished(_ result: Result<SpeedTestReport, SpeedTestError>, on source: Connection) {
        guard source === connection else { return }
        speedTestRunning = false
        pipeline?.notifySpeedTestEnded()
        switch result {
        case .success(let report):
            lastSpeedTest = report
            lastSpeedTestError = nil
            measuredKbps = report.kbps
            applyBitrate(mode: preferences.bitrateMode)
        case .failure(let error):
            Log.warn(.speed, "speed test failed: \(error)")
            lastSpeedTestError = "Speed test failed: \(error)"
        }
    }

    private func applyBitrate(mode: BitrateMode) {
        let kbps = BitratePolicy.targetKbps(
            mode: mode, measuredKbps: measuredKbps, receiverMaxKbps: hello?.maxBitrateKbps ?? 0)
        let changed = kbps != targetKbps
        targetKbps = kbps
        pipeline?.setBitrate(kbps: kbps)
        if changed {
            Log.info(.session, "target bitrate \(kbps / 1000) Mbit/s (\(mode == .auto ? "auto" : "fixed"))")
        }
    }

    private func startStatsTimer() {
        statsTimer?.invalidate()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshStats() }
        }
    }

    private func refreshStats() {
        guard let connection else { return }
        effectiveBitsPerSecond = connection.bitrateMeter.bitsPerSecond
        framesPerSecond = connection.bitrateMeter.framesPerSecond
        framesSkipped = pipeline?.framesSkipped ?? 0
    }

    // MARK: Helpers

    private static func onMain(_ body: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated(body) }
    }

    /// STREAM_START geometry must not exceed the panel (§6.3).
    private static func clamp(_ size: PixelSize, to hello: Hello) -> PixelSize {
        PixelSize(width: min(size.width, Int(hello.panelWidthPx)), height: min(size.height, Int(hello.panelHeightPx)))
    }

    private static func isHiDPI(_ displayID: CGDirectDisplayID) -> Bool {
        guard let mode = CGDisplayCopyDisplayMode(displayID) else { return false }
        return mode.pixelWidth > mode.width
    }

    private static func isPermissionError(_ error: Error) -> Bool {
        if case CaptureError.permissionDenied = error { return true }
        return false
    }

    private static func sanitizeErrorText(_ text: String) -> String {
        let cleaned = VirtualDisplaySpec.sanitizeDisplayText(text, maxLength: 256)
        return cleaned.isEmpty ? "Connection closed" : cleaned
    }
}

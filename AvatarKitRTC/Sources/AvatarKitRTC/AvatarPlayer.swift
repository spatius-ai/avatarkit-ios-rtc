import Foundation
@_spi(RTC) import AvatarKit
import AgoraRtcKit

/// Configuration for AvatarPlayer.
public struct AvatarPlayerOptions: Sendable {
    public var logLevel: RTCLogLevel
    public var enableJitterBuffer: Bool
    public var maxBufferDelayMs: Int

    public init(
        logLevel: RTCLogLevel = .warning,
        enableJitterBuffer: Bool = true,
        maxBufferDelayMs: Int = 80
    ) {
        self.logLevel = logLevel
        self.enableJitterBuffer = enableJitterBuffer
        self.maxBufferDelayMs = maxBufferDelayMs
    }
}

/// Player-level events fired to consumers.
public enum AvatarPlayerEvent: Sendable {
    case connected
    case disconnected
    case error(String)
    case stalled
    case connectionStateChanged(RTCConnectionState)
    /// The avatar started or stopped speaking on screen. Fired only on an
    /// actual change; the current value is also readable as
    /// `AvatarPlayer.conversationState`.
    case conversationStateChanged(RTCConversationState)
}

/// Unified avatar player for RTC-driven streaming.
///
/// 1:1 port of `@spatius/avatarkit-rtc`'s `AvatarPlayer.ts`. Drives the
/// AvatarView via single-frame APIs while delegating transport to an
/// `RTCProvider` implementation. iOS ships AgoraProvider and the optional AvatarKitTRTC product.
///
/// Lifecycle:
/// ```
/// let player = AvatarPlayer(provider: AgoraProvider(), avatarView: view)
/// try await player.connect(config)
/// try await player.publishAudio()    // optional, for mic talk-back
/// // ... animation/audio stream in over RTC ...
/// try await player.unpublishAudio()
/// await player.disconnect()
/// ```
@MainActor public final class AvatarPlayer {
    private static let DISCONNECT_TRANSITION_FRAMES = 12
    private static let DISCONNECT_TRANSITION_FRAME_INTERVAL_NS: UInt64 = 40_000_000

    private let logger = RTCLogger("AvatarPlayer")
    private let provider: RTCProvider
    private let avatarView: AvatarView
    private let providerName: String
    private var animationHandler: AnimationHandler!

    private var isTearingDown = false
    private var attached = false
    private var connecting = false
    private var _isConnected = false
    public var isConnected: Bool { _isConnected }

    /// Whether the avatar is currently speaking on screen, at render level:
    /// `.speaking` from the first rendered frame of a round (its opening
    /// transition, or the first stream frame if that packet was lost) until
    /// the closing transition starts or playback is cut back
    /// to idle (stall, bare idle packet, disconnect). `.idle` before any
    /// round. Every change is also delivered as
    /// `AvatarPlayerEvent.conversationStateChanged`.
    public private(set) var conversationState: RTCConversationState = .idle

    /// Cumulative jitter-buffer / playback statistics for the current
    /// connection. Read this from tests (or app code that wants a live view)
    /// to verify the state machine processed frames as expected: ordering,
    /// drops, skips, stalls.
    public var sessionSummary: AnimationSessionSummary {
        animationHandler.getSessionSummary()
    }

    private var hasPublishedAudio = false
    private var lastConnectionConfig: RTCConnectionConfig?
    private var isReconnecting = false

    // Session tracking
    private var hasActiveAnimationSession = false
    private var isTrackingPrimed = false
    private var connectStartTime: TimeInterval = 0
    private var sessionStartTime: TimeInterval = 0
    private var stallCount = 0
    private var reconnectCount = 0
    private var conversationCount = 0

    // Provider stream stats aggregation
    private struct StreamStatsAccumulator {
        var samples = 0
        var fpsSum: Double = 0
        var fpsMax: Double = 0
        var framesLost = 0
        var framesRecovered = 0
        var framesDropped = 0
        var framesOutOfOrder = 0
        var framesDuplicate = 0
    }
    private var streamStats = StreamStatsAccumulator()
    private var previousCounters: (lost: Int, recovered: Int, dropped: Int, oo: Int, dup: Int)?

    // Event subscribers
    private var subscribers: [(AvatarPlayerEvent) -> Void] = []

    // Transport statistics sampling
    /// Last (packetsLost, packetsReceived) reading, for delta computation.
    private var previousTransportCounters: (lost: Int?, received: Int?)?

    private let drivingModeGeneration: UInt64
    private let driverOwner = UUID()
    private var canUseView: Bool {
        avatarView.controller.drivingServiceMode == .rtc &&
        avatarView.controller.drivingModeGeneration == drivingModeGeneration &&
        !avatarView.controller.isSwitchingDrivingServiceMode
    }

    private var isCurrentDriver: Bool {
        canUseView && avatarView.controller.drivingModeOwner == driverOwner
    }

    private func claimDriver() throws {
        guard canUseView, avatarView.controller.drivingModeOwner == nil ||
                avatarView.controller.drivingModeOwner == driverOwner else {
            throw NSError(domain: "AvatarKitRTC.DrivingMode", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "The view is unavailable or already has an active RTC player."])
        }
        avatarView.controller.drivingModeOwner = driverOwner
        avatarView.controller.drivingModeCleanup = { [weak self] in await self?.retireForModeChange() }
    }

    private func releaseDriver() {
        guard avatarView.controller.drivingModeOwner == driverOwner else { return }
        avatarView.controller.drivingModeOwner = nil
        avatarView.controller.drivingModeCleanup = nil
    }

    private func retireForModeChange() async {
        stopTransportStatsSampling()
        animationHandler.dispose()
        attached = false
        await provider.disconnect() // External engines detach without leaving the host's channel.
        // The native mode switch generates the tail and resumes idle.
        _isConnected = false
        hasPublishedAudio = false
        hasActiveAnimationSession = false
        isTrackingPrimed = false
    }

    public init(
        provider: RTCProvider,
        avatarView: AvatarView,
        options: AvatarPlayerOptions = AvatarPlayerOptions()
    ) {
        // Validate the bound view; other views may use different drivers.
        precondition(avatarView.controller.drivingServiceMode == .rtc,
                     "AvatarPlayer requires a view configured with drivingServiceMode: .rtc")
        self.drivingModeGeneration = avatarView.controller.drivingModeGeneration
        TelemetryIdentity.claim()

        self.provider = provider
        self.avatarView = avatarView
        self.providerName = provider.name
        RTCLogger.currentLevel = options.logLevel

        // RTC takes over the speaking state only. AvatarKit's display-link
        // loop keeps running and drives the idle animation. The handover is
        // governed by AvatarView.renderFrame(_:startIdle:), which flips the
        // pure-rendering flag inside AnimationPlayer: while RTC has the
        // renderer the internal loop yields, and `renderFrame(nil, startIdle:
        // true)` releases ownership back to idle.

        let adapter = ViewRendererAdapter(view: avatarView, owner: driverOwner)
        var handlerConfig = AnimationHandlerConfig()
        handlerConfig.enableJitterBuffer = options.enableJitterBuffer
        handlerConfig.maxBufferDelayMs = options.maxBufferDelayMs
        handlerConfig.providerName = providerName
        handlerConfig.onStreamStalled = { [weak self] in self?.handleStreamStalled() }
        handlerConfig.onConversationStateChanged = { [weak self] state in
            self?.handleConversationStateChanged(state)
        }
        self.animationHandler = AnimationHandler(renderer: adapter, config: handlerConfig)

        setupProviderEvents()
    }

    deinit {
        // AvatarView lifecycle is owned by the caller; no loop to resume since
        // we never paused it.
    }

    // MARK: - Public API

    public func connect(_ config: RTCConnectionConfig) async throws {
        guard canUseView else { throw CancellationError() }
        guard !_isConnected, !isTearingDown, !connecting else {
            throw AvatarPlayerError.alreadyConnected
        }

        try claimDriver()
        connecting = true
        defer { connecting = false }
        attached = false
        lastConnectionConfig = config
        connectStartTime = nowMs()
        Telemetry.event("rtc_connect_start", level: .info, ["provider": providerName])

        do {
            await setupAnimationCallbacks()
            try await provider.connect(config)
            guard isCurrentDriver else { await provider.disconnect(); throw CancellationError() }
            _isConnected = true
            sessionStartTime = nowMs()
            stallCount = 0
            reconnectCount = 0
            conversationCount = 0
            resetStreamStats()
            startTransportStatsSampling()
            Telemetry.event("rtc_connect_success", level: .info, [
                "provider": providerName,
                "duration": Int(nowMs() - connectStartTime),
            ])
        } catch {
            releaseDriver()
            Telemetry.event("rtc_connect_failed", level: .error, [
                "provider": providerName,
                "reason": String(describing: error),
                "duration": Int(nowMs() - connectStartTime),
            ])
            throw error
        }
    }

    /// Attach to a host-owned Agora engine (route B / external engine).
    ///
    /// Unlike `connect(_:)`, the SDK does not create, join, or destroy the RTC
    /// engine — the host owns the full RTC lifecycle (engine init, client role,
    /// encoded-video subscription, joinChannel). The SDK only extracts avatar
    /// SEI payloads from the encoded video stream and renders them.
    ///
    /// Call ordering (host side):
    /// ```
    /// let engine = AgoraRtcEngineKit.sharedEngine(...)
    /// try player.attach(to: engine)   // MUST be before joinChannel
    /// engine.setClientRole(...); /* subscribe encoded video */; engine.joinChannel(...)
    /// // ... avatar streams in ...
    /// player.detach()                 // engine is handed back untouched
    /// ```
    ///
    /// - Note: The provider must be an `AgoraProvider`. Do not mix with
    ///   `connect(_:)` — the managed and external-engine paths are exclusive.
    public func attach(to engine: AgoraRtcEngineKit) throws {
        try attachHost { provider, callbacks in
            guard let agora = provider as? AgoraProvider else {
                throw AvatarPlayerError.externalEngineUnsupported
            }
            try agora.attachExternalEngine(engine)
            agora.installAnimationCallbacks(callbacks)
        }
    }

    // The optional TRTC module supplies the typed overload without linking Tencent into Core.
    @_spi(TRTC) public func attachHost(_ install: (RTCProvider, AnimationTrackCallbacks) throws -> Void) throws {
        guard canUseView else { throw CancellationError() }
        guard !_isConnected, !isTearingDown, !connecting else {
            throw AvatarPlayerError.alreadyConnected
        }
        try claimDriver()
        connecting = true
        defer { connecting = false }
        Telemetry.event("rtc_attach_start", level: .info, ["provider": providerName])
        do {
            try install(provider, AnimationCallbacksBridge(player: self))
            attached = true
            lastConnectionConfig = nil
            _isConnected = true
            sessionStartTime = nowMs()
            stallCount = 0
            reconnectCount = 0
            conversationCount = 0
            resetStreamStats()
            startTransportStatsSampling()
            Telemetry.event("rtc_attach_success", level: .info, ["provider": providerName])
        } catch {
            releaseDriver()
            Telemetry.event("rtc_attach_failed", level: .error, [
                "provider": providerName,
                "reason": String(describing: error),
            ])
            throw error
        }
    }

    /// Detach from a host-owned engine attached via `attach(to:)`. Removes the
    /// SDK's observer and returns the avatar to idle, but never touches the
    /// host's engine (no leaveChannel / destroy).
    public func detach() async {
        guard isCurrentDriver else { return }
        guard _isConnected, attached else { return }
        guard !isTearingDown else { return }
        isTearingDown = true
        defer { isTearingDown = false }
        stopTransportStatsSampling()
        attached = false
        if let agora = provider as? AgoraProvider { agora.detachExternalEngine() }
        else { await provider.disconnect() }
        hasActiveAnimationSession = false
        isTrackingPrimed = false
        animationHandler.dispose()
        await playTransitionToIdle()
        _isConnected = false
        releaseDriver()
        Telemetry.event("rtc_detached", level: .info, ["provider": providerName])
    }

    /// Play a soft transition from the current pose back to idle, then hand the
    /// renderer back to AvatarKit. Mirrors AnimationHandler's server-driven
    /// end-transition path so tearing a session down feels the same as a normal
    /// conversation end, instead of snapping straight to the idle start frame.
    private func playTransitionToIdle() async {
        let transitionFrames = avatarView.generateTransitionToIdle(
            frameCount: Self.DISCONNECT_TRANSITION_FRAMES
        )
        // Speech ends here. Keep rendering the visual tail before restarting the idle loop.
        handleConversationStateChanged(.idle)
        for frame in transitionFrames {
            guard isCurrentDriver else { return }
            avatarView.renderFrameSync(frame, startIdle: false)
            try? await Task.sleep(nanoseconds: Self.DISCONNECT_TRANSITION_FRAME_INTERVAL_NS)
        }
        guard isCurrentDriver else { return }
        avatarView.renderFrameSync(nil, startIdle: true)
    }

    public func disconnect() async {
        if attached { await detach(); return }
        guard isCurrentDriver else { return }
        guard _isConnected else { return }
        guard !isTearingDown else { return }
        isTearingDown = true
        defer { isTearingDown = false }

        if hasPublishedAudio {
            await unpublishAudio()
        }

        stopTransportStatsSampling()
        let summary = animationHandler.getSessionSummary()
        await provider.disconnect()
        guard isCurrentDriver else { return }
        hasActiveAnimationSession = false
        isTrackingPrimed = false
        animationHandler.dispose()
        await playTransitionToIdle()
        _isConnected = false
        releaseDriver()

        let sessionDuration = sessionStartTime > 0 ? Int(nowMs() - sessionStartTime) : 0

        Telemetry.event("rtc_session_summary", level: .info, [
            "provider": providerName,
            "total_duration_ms": sessionDuration,
            "total_frames": summary.totalFrames,
            "total_lost": summary.totalLost,
            "total_recovered": summary.totalRecovered,
            "total_dropped": summary.totalDropped,
            "avg_fps": summary.avgFps,
            "stall_count": stallCount,
            "reconnect_count": reconnectCount,
            "conversation_count": conversationCount,
            "stream_stats_samples": streamStats.samples,
            "stream_avg_fps": getStreamAverageFps(),
            "stream_max_fps": streamStats.fpsMax,
            "stream_frames_lost": streamStats.framesLost,
            "stream_frames_recovered": streamStats.framesRecovered,
            "stream_frames_dropped": streamStats.framesDropped,
            "stream_frames_out_of_order": streamStats.framesOutOfOrder,
            "stream_frames_duplicate": streamStats.framesDuplicate,
            "jitter_drop_stale": summary.jitterDropStale,
            "jitter_drop_late": summary.jitterDropLate,
            "jitter_drop_overflow": summary.jitterDropOverflow,
            "jitter_prune_stale": summary.jitterPruneStale,
            "jitter_skip_events": summary.jitterSkipEvents,
            "jitter_skip_frames": summary.jitterSkipFrames,
            "jitter_starved": summary.jitterStarved,
            "jitter_no_in_order": summary.jitterNoInOrder,
            "jitter_out_of_order_render_rejects": summary.jitterOutOfOrderRenderRejects,
        ])
        Telemetry.event("rtc_disconnected", level: .info, [
            "provider": providerName,
            "session_duration": sessionDuration,
        ])
    }

    public func publishAudio() async throws {
        guard _isConnected else { throw AvatarPlayerError.notConnected }
        do {
            try await provider.publishAudioTrack()
        } catch {
            Telemetry.event("rtc_audio_publish_failed", level: .error, [
                "provider": providerName,
                "description": String(describing: error)
            ])
            throw error
        }
        hasPublishedAudio = true
    }

    public func unpublishAudio() async {
        guard hasPublishedAudio else { return }
        await provider.unpublishAudioTrack()
        hasPublishedAudio = false
    }

    /// Publish a synthetic PCM stream instead of the microphone.
    ///
    /// Analogous to web's `publishAudio(mediaStreamTrack)` — but on iOS the
    /// underlying provider receives raw bytes via `pushPCM(_:)`. Use this for
    /// integration tests or for replaying recorded utterances without
    /// pickup from the device's microphone.
    public func publishExternalPCM(sampleRate: Int = 16000, channels: Int = 1) async throws {
        guard _isConnected else { throw AvatarPlayerError.notConnected }
        do {
            try await provider.publishExternalPCM(sampleRate: sampleRate, channels: channels)
        } catch {
            Telemetry.event("rtc_audio_publish_failed", level: .error, [
                "provider": providerName,
                "description": String(describing: error)
            ])
            throw error
        }
        hasPublishedAudio = true
    }

    /// Push a chunk of 16-bit signed PCM bytes into the previously started
    /// external audio source. Must be called after `publishExternalPCM`.
    public func pushPCM(_ data: Data) async {
        guard hasPublishedAudio else { return }
        await provider.pushExternalPCM(data)
    }

    public func reconnect() async throws {
        if isReconnecting {
            logger.warn("Already attempting reconnection, skipping")
            return
        }
        guard let config = lastConnectionConfig else {
            throw AvatarPlayerError.noPreviousConnection
        }
        isReconnecting = true
        reconnectCount += 1
        logger.info("Attempting reconnection...")

        let started = nowMs()
        Telemetry.event("rtc_reconnect_start", level: .info, ["provider": providerName])
        defer { isReconnecting = false }
        do {
            if _isConnected { await disconnect() }
            try await Task.sleep(nanoseconds: 500_000_000)
            try await connect(config)
            logger.info("Reconnection successful")
            Telemetry.event("rtc_reconnect_success", level: .info, [
                "provider": providerName,
                "duration": Int(nowMs() - started),
            ])
        } catch {
            logger.error("Reconnection failed: \(String(describing: error))")
            Telemetry.event("rtc_reconnect_failed", level: .error, [
                "provider": providerName,
                "reason": String(describing: error),
            ])
            throw error
        }
    }

    /// Subscribe to player events. Handlers stay registered for the lifetime of the player.
    @discardableResult
    public func subscribe(_ handler: @escaping (AvatarPlayerEvent) -> Void) -> Int {
        subscribers.append(handler)
        return subscribers.count - 1
    }

    /// The underlying native RTC client for advanced use cases not covered by
    /// the unified API — Agora returns its `AgoraRtcEngineKit`. Returns nil if
    /// not connected. Cast to the concrete type to use provider-specific
    /// features. Aligned with Android / web `getNativeClient()`.
    public func getNativeClient() -> Any? { provider.getNativeClient() }

    // MARK: - Private wiring

    private func setupAnimationCallbacks() async {
        let bridge = AnimationCallbacksBridge(player: self)
        await provider.subscribeAnimationTrack(bridge)
    }

    private func setupProviderEvents() {
        provider.setEventHandler { [weak self] event in
            guard let self, self.isCurrentDriver else { return }
            switch event {
            case .connected:
                self._isConnected = true
                self.emit(.connected)
            case .disconnected:
                self._isConnected = false
                self.hasActiveAnimationSession = false
                self.isTrackingPrimed = false
                // Local teardown owns the last frame and the idle notification.
                if !self.isTearingDown {
                    self.avatarView.controller.applyRtcConversation(owner: self.driverOwner, event: 0, label: "", strength: 0)
                    self.animationHandler.stopTransition()
                    self.animationHandler.startIdle()
                }
                self.emit(.disconnected)
            case .error(let msg):
                Telemetry.event("rtc_error", level: .error, [
                    "provider": self.providerName,
                    "description": msg,
                ])
                self.emit(.error(msg))
            case .connectionStateChanged(let state):
                self.emit(.connectionStateChanged(state))
            }
        }
    }

    fileprivate func handleAnimationData(_ data: Data, metadata: AnimationFrameMetadata) {
        guard isCurrentDriver, !isTearingDown else { return }
        if !hasActiveAnimationSession {
            if !isTrackingPrimed {
                animationHandler.resetTracking()
            }
            hasActiveAnimationSession = true
            isTrackingPrimed = false
            if !metadata.isStart {
                logger.info("Session start inferred from frame seq=\(metadata.frameSeq.map(String.init) ?? "n/a")")
            }
        } else if metadata.isStart {
            logger.info("Ignoring duplicate session start frame seq=\(metadata.frameSeq.map(String.init) ?? "n/a")")
        }
        animationHandler.handleAnimationData(data, frameSeq: metadata.frameSeq, isRecovered: metadata.isRecovered)
    }

    fileprivate func handleTransition(_ data: Data, count: Int) {
        guard isCurrentDriver, !isTearingDown else { return }
        conversationCount += 1
        sampleTransportStats()
        animationHandler.handleTransitionData(data, frameCount: count)
    }

    fileprivate func handleTransitionEnd(_ data: Data, count: Int) {
        guard isCurrentDriver, !isTearingDown else { return }
        sampleTransportStats()
        animationHandler.handleTransitionToIdle(data, frameCount: count)
    }

    fileprivate func handleConversation(_ update: Conversation) {
        guard isCurrentDriver, !isTearingDown else { return }
        animationHandler.controlRequest(update.request)
        guard isCurrentDriver, !isTearingDown else { return }
        avatarView.controller.applyRtcConversation(owner: driverOwner, event: Int32(update.event),
                                                   label: update.label, strength: update.strength)
    }

    fileprivate func handleIdleStart() {
        guard isCurrentDriver, !isTearingDown else { return }
        // Idle packets can race with start-transition packets.
        if animationHandler.deferIdlePacket() {
            logger.info("Deferring idleStart while transition is active")
            return
        }
        hasActiveAnimationSession = false
        animationHandler.resetTracking()
        isTrackingPrimed = true
        animationHandler.startIdle()
    }

    fileprivate func handleStreamStats(_ stats: RTCStreamStats) {
        guard isCurrentDriver else { return }
        recordStreamStats(stats)
    }

    private func handleStreamStalled() {
        hasActiveAnimationSession = false
        isTrackingPrimed = false
        stallCount += 1
        Telemetry.event("rtc_stream_stalled", level: .warning, [
            "provider": providerName,
            "session_elapsed": sessionStartTime > 0 ? Int(nowMs() - sessionStartTime) : 0,
        ])
        emit(.stalled)
    }

    /// Player-level truth for `conversationState`, fed by the handler's
    /// render-path callback and by the host-initiated teardown. Emits iff the
    /// state actually changed.
    private func handleConversationStateChanged(_ state: RTCConversationState) {
        guard state != conversationState else { return }
        conversationState = state
        emit(.conversationStateChanged(state))
    }

    private func emit(_ event: AvatarPlayerEvent) {
        for sub in subscribers { sub(event) }
    }

    // MARK: - Stream stats aggregation

    // MARK: - Transport statistics

    /// Take the transport's opening reading, so the first round has something
    /// to measure against.
    ///
    /// Sampling happens at the two ends of a round (see the transition
    /// handlers), not on a timer: the link only matters while frames are
    /// playing, and polling it every couple of seconds meant an idle connection
    /// reported for as long as it stayed open — a session left untouched still
    /// posted a batch every ten seconds, all of it describing nothing being
    /// played.
    ///
    /// The cumulative counters need a predecessor to be differenced against, so
    /// the baseline is taken once here when the transport comes up. It carries
    /// across rounds: the counters run for the life of the connection, so an
    /// idle stretch between rounds leaves no gap in them.
    ///
    /// Distinct from the stream stats, which are counted from frame sequence
    /// numbers: ALR sends every frame twice, so most losses are repaired before
    /// the application layer notices them. The gap between the two is the point
    /// — it says how much work the redundancy is doing.
    private func startTransportStatsSampling() {
        previousTransportCounters = nil
        sampleTransportStats()
    }

    private func stopTransportStatsSampling() {
        previousTransportCounters = nil
    }

    private func sampleTransportStats() {
        guard let read = provider.getTransportStats() else { return }
        let labels: [String: Telemetry.Label] = ["provider": .string(providerName)]

        let previous = previousTransportCounters
        previousTransportCounters = (read.packetsLost, read.packetsReceived)

        // The first sample of a connection is a baseline, not a delta: its
        // counters are totals from before we started watching, and reporting
        // them as one window's worth would post a burst of loss that never
        // happened.
        if let previous {
            var lostDelta: Int?
            var recvDelta: Int?
            if let p = previous.lost, let c = read.packetsLost {
                lostDelta = Self.nonNegativeDelta(current: c, previous: p)
            }
            if let p = previous.received, let c = read.packetsReceived {
                recvDelta = Self.nonNegativeDelta(current: c, previous: p)
            }

            if let lostDelta {
                Telemetry.recordMetric("rtc_transport_rtp_packets_lost", Double(lostDelta), labels: labels)
            }
            // Loss over this window specifically. Providers reporting their own
            // rate are preferred (below); this is the fallback for those exposing
            // only counters, and unlike a lifetime ratio it still shows a burst.
            if let lostDelta, let recvDelta, read.lossRatePct == nil {
                let total = lostDelta + recvDelta
                if total > 0 {
                    Telemetry.recordMetric(
                        "rtc_transport_rtp_loss_rate_pct",
                        (Double(lostDelta) / Double(total) * 100).rounded(),
                        labels: labels
                    )
                }
            }
        }

        if let v = read.lossRatePct {
            Telemetry.recordMetric("rtc_transport_rtp_loss_rate_pct", Double(v), labels: labels)
        }
        if let v = read.rttMs {
            Telemetry.recordMetric("rtc_transport_rtt_ms", Double(v), labels: labels)
        }
        if let v = read.jitterMs {
            Telemetry.recordMetric("rtc_transport_jitter_ms", Double(v), labels: labels)
        }
    }

    /// Delta between two readings of a cumulative counter. A renegotiated
    /// transport restarts from zero; treating that as a large negative delta
    /// would be worse than treating the new value as the delta itself.
    private static func nonNegativeDelta(current: Int, previous: Int) -> Int {
        current >= previous ? current - previous : current
    }

    private func resetStreamStats() {
        streamStats = StreamStatsAccumulator()
        previousCounters = nil
    }

    private func recordStreamStats(_ stats: RTCStreamStats) {
        let deltas = nonNegativeDeltas(stats)
        streamStats.samples += 1
        streamStats.fpsSum += stats.framesPerSec
        streamStats.fpsMax = max(streamStats.fpsMax, stats.framesPerSec)
        streamStats.framesLost += deltas.lost
        streamStats.framesRecovered += deltas.recovered
        streamStats.framesDropped += deltas.dropped
        streamStats.framesOutOfOrder += deltas.oo
        streamStats.framesDuplicate += deltas.dup

        // The four rtc_transport_packets_* series that used to be recorded here
        // are gone. This provider builds RTCStreamStats from SEI frame numbering
        // and leaves every loss counter at zero — the fields are not implemented
        // on this path — so each one posted a data point of constant zero every
        // second for the life of the connection, carrying no information at all.
        // The anomaly event below is guarded on a non-zero delta and so stays
        // silent until one of them is actually populated.
        if deltas.lost > 0 || deltas.recovered > 0 || deltas.dropped > 0 ||
            deltas.oo > 0 || deltas.dup > 0 {
            Telemetry.metric("rtc_stream_stats_anomaly", [
                "provider": providerName,
                "frames_per_sec": stats.framesPerSec,
                "total_frames": stats.totalFrames,
                "frames_sent": stats.framesSent,
                "frames_lost": deltas.lost,
                "frames_recovered": deltas.recovered,
                "frames_dropped": deltas.dropped,
                "frames_out_of_order": deltas.oo,
                "frames_duplicate": deltas.dup,
                "last_rendered_seq": stats.lastRenderedSeq,
            ])
        }
    }

    private func nonNegativeDeltas(_ stats: RTCStreamStats) -> (lost: Int, recovered: Int, dropped: Int, oo: Int, dup: Int) {
        let current = (
            lost: stats.framesLost,
            recovered: stats.framesRecovered,
            dropped: stats.framesDropped,
            oo: stats.framesOutOfOrder,
            dup: stats.framesDuplicate
        )
        guard let prev = previousCounters else {
            previousCounters = current
            return current
        }
        previousCounters = current
        func d(_ c: Int, _ p: Int) -> Int { c >= p ? c - p : c }
        return (
            d(current.lost, prev.lost),
            d(current.recovered, prev.recovered),
            d(current.dropped, prev.dropped),
            d(current.oo, prev.oo),
            d(current.dup, prev.dup)
        )
    }

    private func getStreamAverageFps() -> Double {
        guard streamStats.samples > 0 else { return 0 }
        return (streamStats.fpsSum / Double(streamStats.samples) * 10).rounded() / 10
    }

    private func nowMs() -> TimeInterval {
        Date().timeIntervalSince1970 * 1000
    }
}

public enum AvatarPlayerError: LocalizedError {
    case alreadyConnected
    case notConnected
    case noPreviousConnection
    case externalEngineUnsupported

    public var errorDescription: String? {
        switch self {
        case .alreadyConnected: return "Already connected. Please disconnect first."
        case .notConnected: return "Not connected. Please call connect() first."
        case .noPreviousConnection: return "Cannot reconnect: no previous connection."
        case .externalEngineUnsupported: return "Use the RTC provider matching the supplied engine."
        }
    }
}

// MARK: - Adapters

/// Bridges AnimationHandler.AvatarRendererAdapter to AvatarKit.AvatarView.
@MainActor private final class ViewRendererAdapter: AvatarRendererAdapter {
    private weak var view: AvatarView?
    var needsRoundHistory: Bool { view?.controller.needsRtcRoundHistory == true }
    private let generation: UInt64
    private let owner: UUID
    private var active: Bool { view?.controller.drivingModeGeneration == generation && view?.controller.drivingServiceMode == .rtc && view?.controller.drivingModeOwner == owner }

    init(view: AvatarView, owner: UUID) {
        self.owner = owner
        self.view = view
        self.generation = view.controller.drivingModeGeneration
    }

    func addSpeakingRound(_ frames: [Data]) {
        guard active else { return }
        // Optional selector matches Web's optional API and preserves older host SDK compatibility.
        let selector = NSSelectorFromString("addSpeakingRound:")
        guard let view, view.responds(to: selector) else { return }
        view.perform(selector, with: frames as NSArray)
    }

    func renderFromProtobuf(_ data: Data) {
        guard active else { return }
        do {
            try view?.renderFromProtobufSync(data)
        } catch {
            // Renderer logs internally; swallow to keep the playback loop alive.
        }
    }

    func renderFrame(_ frame: Frame?, startIdle: Bool) {
        guard active else { return }
        view?.renderFrameSync(frame, startIdle: startIdle)
    }

    func generateTransitionToFrame(_ data: Data, frameCount: Int) -> [Frame] {
        guard let view else { return [] }
        do {
            return try view.generateTransitionToFrameSync(data, frameCount: frameCount)
        } catch {
            return []
        }
    }

    func generateTransitionToIdle(frameCount: Int) -> [Frame] {
        guard let view else { return [] }
        return view.generateTransitionToIdle(frameCount: frameCount)
    }

    func isReady() -> Bool {
        active && view != nil
    }
}

/// Bridges AnimationTrackCallbacks (provider-facing protocol) back to the
/// AvatarPlayer's fileprivate handlers.
@MainActor private final class AnimationCallbacksBridge: AnimationTrackCallbacks, ConversationReceiver {
    func onConversation(_ update: Conversation) {
        player?.handleConversation(update)
    }

    private weak var player: AvatarPlayer?

    init(player: AvatarPlayer) {
        self.player = player
    }

    func onAnimationData(_ protobufData: Data, metadata: AnimationFrameMetadata) {
        player?.handleAnimationData(protobufData, metadata: metadata)
    }
    func onTransition(_ protobufData: Data, transitionFrameCount: Int) {
        player?.handleTransition(protobufData, count: transitionFrameCount)
    }
    func onTransitionEnd(_ protobufData: Data, transitionFrameCount: Int) {
        player?.handleTransitionEnd(protobufData, count: transitionFrameCount)
    }
    func onIdleStart() {
        player?.handleIdleStart()
    }
    func onStreamStats(_ stats: RTCStreamStats) {
        player?.handleStreamStats(stats)
    }
}

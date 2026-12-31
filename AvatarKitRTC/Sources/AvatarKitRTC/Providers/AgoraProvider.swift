import Foundation
import AgoraRtcKit
import AvatarKitAgoraBridge

/// Agora RTC provider for iOS.
///
/// 1:1 port of `@spatius/avatarkit-rtc`'s `AgoraProvider.ts`, with the key
/// difference that Agora's iOS SDK doesn't surface a `sei-received` event.
/// We register a C++ `IVideoEncodedFrameObserver` (via the ObjC++ bridge in
/// `AvatarKitAgoraBridge`), then slice NAL units + extract SEI ourselves
/// (`H264SEIExtractor`) and parse our wire format (`SEIPacketParser`).
///
/// Audio is handled entirely by Agora — the SDK auto-subscribes and plays
/// remote audio through its built-in audio session. We never touch PCM here.
@MainActor public final class AgoraProvider: BaseRTCProvider, AgoraRtcEngineDelegate {
    public override var name: String { "agora" }

    private let logger = RTCLogger("AgoraProvider")
    // Strong by design. Managed path: we create it via `sharedEngine` and own it
    // until `disconnect()` destroys it. External-engine path: `attachExternalEngine`
    // holds a strong ref only for the session lifetime and drops it (engine = nil)
    // in `detachExternalEngine` without destroying — the host owns the real lifecycle.
    private var engine: AgoraRtcEngineKit?
    private var isDisconnecting = false
    // Agora's process-wide engine must finish destruction before another managed connect.
    private static var engineDestruction: Task<Void, Never>?

    private static func destroyManagedEngine() async {
        if let pending = engineDestruction { await pending.value; return }
        let task = Task.detached(priority: .userInitiated) {
            // Agora documents destroy() as synchronous and requiring a background thread.
            AgoraRtcEngineKit.destroy()
        }
        engineDestruction = task
        await task.value
        engineDestruction = nil
    }


    /// The native Agora `AgoraRtcEngineKit`, or nil if not connected.
    public override func getNativeClient() -> Any? { engine }
    private var observer: AKAgoraEncodedFrameObserver?
    private let parser = SEIPacketParser()
    private var animationCallbacks: AnimationTrackCallbacks?

    // Diagnostics: count NAL frames + SEI payloads from the observer.
    private var nalFrameCount = 0
    private var seiPayloadCount = 0
    private var lastNalLogAt: TimeInterval = 0

    private var localUid: UInt = 0
    private var hasJoined = false
    private var hasPublishedAudio = false

    /// True when the engine was injected by the host app (route B / external
    /// engine). In this mode we only borrow the engine: we never call
    /// `sharedEngine`, `joinChannel`, `leaveChannel`, or `destroy` — the host
    /// owns the full RTC lifecycle. We only attach our encoded-frame observer.
    private var isExternalEngine = false

    // External PCM source state (used for integration tests / programmatic
    // audio injection that doesn't go through the device microphone).
    private var customAudioTrackId: Int = 0
    private var externalSampleRate: Int = 16000
    private var externalChannels: Int = 1

    public override init() {
        super.init()
    }

    // MARK: - RTCProvider

    public override func connect(_ config: RTCConnectionConfig) async throws {
        guard let cfg = config as? AgoraConnectionConfig else {
            throw AgoraProviderError.invalidConfig("Expected AgoraConnectionConfig")
        }
        if let pending = Self.engineDestruction { await pending.value }
        guard !isDisconnecting else { throw AgoraProviderError.invalidConfig("Engine is disconnecting") }
        if engine != nil {
            logger.warn("Engine already created; disconnect first")
            return
        }

        let engineConfig = AgoraRtcEngineConfig()
        engineConfig.appId = cfg.appId
        engineConfig.channelProfile = .liveBroadcasting
        let kit = AgoraRtcEngineKit.sharedEngine(with: engineConfig, delegate: self)

        // Required for SEI delivery on subscribers.
        kit.setParameters("{\"rtc.video.enable_sei\":true}")
        applyAudioScenario(kit)
        // Default to broadcaster so we can publish mic when requested.
        kit.setClientRole(.broadcaster)
        // Subscribers should ask for encoded video so the observer fires.
        let opts = AgoraRtcChannelMediaOptions()
        opts.autoSubscribeAudio = true
        opts.autoSubscribeVideo = true
        opts.publishCameraTrack = false
        opts.publishMicrophoneTrack = false
        opts.clientRoleType = .broadcaster

        self.engine = kit
        setConnectionState(.connecting)

        // Install the encoded frame observer **before** joining so we don't
        // miss the first frames.
        self.installEncodedFrameObserver(on: kit)

        let joinRc = kit.joinChannel(
            byToken: cfg.token,
            channelId: cfg.channel,
            uid: cfg.uid ?? 0,
            mediaOptions: opts
        ) { [weak self] _, uid, _ in
            self?.localUid = UInt(uid)
            self?.hasJoined = true
        }
        if joinRc != 0 {
            setConnectionState(.failed)
            throw AgoraProviderError.joinFailed(Int(joinRc))
        }

        // Wait for either Connected event or 15s timeout.
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            joinContinuation = cont
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self else { return }
                if self.connectionState != .connected, let pending = self.joinContinuation {
                    self.joinContinuation = nil
                    pending.resume(throwing: AgoraProviderError.joinTimeout)
                }
            }
        }
    }

    public override func disconnect() async {
        if isDisconnecting {
            if let pending = Self.engineDestruction { await pending.value }
            return
        }
        isDisconnecting = true
        defer { isDisconnecting = false }
        // In external-engine mode the host owns the RTC lifecycle: never leave
        // the channel or destroy the engine. Route to detach instead.
        if isExternalEngine {
            detachExternalEngine()
            return
        }
        if let obs = observer {
            obs.detach()
            observer = nil
        }
        parser.detach()
        animationCallbacks = nil
        if let kit = engine, hasJoined {
            kit.leaveChannel(nil)
        }
        if engine != nil {
            let began = ProcessInfo.processInfo.systemUptime
            await Self.destroyManagedEngine()
            logger.info("Managed engine teardown finished off main thread in \((ProcessInfo.processInfo.systemUptime - began) * 1000)ms")
        }
        engine = nil
        hasJoined = false
        hasPublishedAudio = false
        setConnectionState(.disconnected)
    }

    // MARK: - External engine (route B)

    /// Attach to a host-owned `AgoraRtcEngineKit` instead of creating one.
    ///
    /// In this mode the SDK does **not** own the RTC lifecycle: the host app is
    /// responsible for creating the engine, setting the client role, subscribing
    /// to encoded video, and joining the channel. The SDK only installs its
    /// encoded-frame observer to extract avatar SEI payloads and render them.
    ///
    /// Must be called **before** the host joins the channel: `enable_sei` is an
    /// engine parameter that only takes effect for subsequent joins, and the
    /// observer must be registered before the first frames arrive.
    ///
    /// The host must NOT call `connect(_:)` on this provider in external-engine
    /// mode — the two paths are mutually exclusive.
    /// Pick an audio scenario that keeps the picture with the sound, before the
    /// channel is joined.
    ///
    /// The avatar is driven by animation riding the video stream while its voice
    /// arrives on the audio stream, so the two staying aligned is not a nicety
    /// here — it is the whole effect. Agora only aligns them under a scenario
    /// that supports video, and the `ai*` scenarios do not (confirmed by Agora).
    /// Under those the picture ran ahead of the sound by anywhere from 160 to
    /// 640ms with no pattern to it, because nothing was aligning them at all.
    ///
    /// That trap is worth closing inside the SDK: `aiClient` is exactly what an
    /// app built around listening to an AI would reach for, and the setting has
    /// to be made before joining — Agora takes it once and does not re-read it
    /// across joins — which is a moment the SDK owns and the host cannot easily
    /// aim at.
    ///
    /// Hosts with different needs can still call `setAudioScenario` on the
    /// engine afterwards; this only sets the default, and does so where it takes
    /// effect.
    private func applyAudioScenario(_ kit: AgoraRtcEngineKit) {
        let rc = kit.setAudioScenario(.chorus)
        if rc != 0 {
            logger.warn("setAudioScenario(chorus) returned \(rc); AV sync may drift")
        }
    }

    public func attachExternalEngine(_ externalEngine: AgoraRtcEngineKit) throws {
        guard !isDisconnecting, Self.engineDestruction == nil else {
            throw AgoraProviderError.invalidConfig("Engine teardown is in progress; await disconnect() first")
        }
        if engine != nil {
            throw AgoraProviderError.invalidConfig(
                "Engine already set; call disconnect()/detachExternalEngine() first")
        }

        // Avatar SEI delivery requires this engine parameter. The host owns the
        // engine, but this is a hard requirement for the avatar to render, so we
        // set it here (before the host's joinChannel) rather than silently
        // failing when the host forgets. Unlike the managed path — where a
        // missing SEI stream eventually surfaces as a join timeout — route B has
        // no such backstop (the host owns connectivity), so a failure here would
        // otherwise be an unexplained black screen. Surface it as a throw.
        let seiRc = externalEngine.setParameters("{\"rtc.video.enable_sei\":true}")
        if seiRc != 0 {
            throw AgoraProviderError.seiEnableFailed(Int(seiRc))
        }

        // Same reason as the managed path, and the same window: attach is
        // documented as happening before the host's joinChannel. A host that
        // deliberately wants another scenario can set it after attaching.
        applyAudioScenario(externalEngine)

        // Install the encoded-frame observer. This borrows the engine's media
        // engine via the native handle; it does not depend on how the engine was
        // created or whether it has joined yet. If registration fails, no frames
        // will ever reach the parser — fail loudly instead of black-screening.
        if !installEncodedFrameObserver(on: externalEngine) {
            // Roll back the half-installed observer so a retry starts clean.
            observer?.detach()
            observer = nil
            throw AgoraProviderError.observerAttachFailed
        }

        self.engine = externalEngine
        self.isExternalEngine = true
        // The host drives connectivity; from the SDK's point of view the data
        // path is ready as soon as the observer is installed.
        setConnectionState(.connected)
    }

    /// Detach from a host-owned engine: remove our observer and release our
    /// references, but never leave the channel or destroy the engine — the host
    /// owns those.
    public func detachExternalEngine() {
        guard isExternalEngine else { return }
        if let obs = observer {
            obs.detach()
            observer = nil
        }
        parser.detach()
        animationCallbacks = nil
        engine = nil
        isExternalEngine = false
        setConnectionState(.disconnected)
    }

    public override func subscribeAnimationTrack(_ callbacks: AnimationTrackCallbacks) async {
        installAnimationCallbacks(callbacks)
    }

    func installAnimationCallbacks(_ callbacks: AnimationTrackCallbacks) {
        animationCallbacks = callbacks
        var stream: Int?
        parser.attach(callbacks, send: { [weak self] data in
            guard let engine = self?.engine else { return false }
            if stream == nil {
                var id = 0
                guard engine.createDataStream(&id, reliable: true, ordered: true) == 0 else { return false }
                stream = id
            }
            guard let stream else { return false }
            return engine.sendStreamMessage(stream, data: data) == 0
        }, error: { [weak self] in self?.emit(.error($0)) })
    }

    public override func unsubscribeAnimationTrack() async {
        parser.detach()
        animationCallbacks = nil
    }

    public override func publishAudioTrack() async throws {
        guard let kit = engine else { throw AgoraProviderError.notConnected }
        try startMicrophone(capture: kit.enableLocalAudio) { enabled in
            let opts = AgoraRtcChannelMediaOptions()
            opts.publishMicrophoneTrack = enabled
            return kit.updateChannel(with: opts)
        }
        hasPublishedAudio = true
    }

    public override func unpublishAudioTrack() async {
        guard let kit = engine else { return }
        let opts = AgoraRtcChannelMediaOptions()
        opts.publishMicrophoneTrack = false
        if customAudioTrackId != 0 {
            opts.publishCustomAudioTrack = false
            opts.publishCustomAudioTrackId = Int(customAudioTrackId)
        }
        kit.updateChannel(with: opts)
        kit.enableLocalAudio(false)
        if customAudioTrackId != 0 {
            kit.destroyCustomAudioTrack(Int(customAudioTrackId))
            customAudioTrackId = 0
        }
        hasPublishedAudio = false
    }

    // MARK: - External PCM audio source

    public override func publishExternalPCM(sampleRate: Int, channels: Int) async throws {
        guard let kit = engine else { throw AgoraProviderError.notConnected }
        // Don't fight the mic — only one of mic / custom track can publish at a time.
        if hasPublishedAudio {
            await unpublishAudioTrack()
        }

        externalSampleRate = sampleRate
        externalChannels = channels

        let config = AgoraAudioTrackConfig()
        config.enableLocalPlayback = false
        let trackId = kit.createCustomAudioTrack(.mixable, config: config)
        guard trackId > 0 else {
            throw AgoraProviderError.externalAudioStartFailed("createCustomAudioTrack returned \(trackId)")
        }
        customAudioTrackId = Int(trackId)

        let opts = AgoraRtcChannelMediaOptions()
        opts.publishMicrophoneTrack = false
        opts.publishCustomAudioTrack = true
        opts.publishCustomAudioTrackId = customAudioTrackId
        kit.updateChannel(with: opts)

        hasPublishedAudio = true
    }

    public override func pushExternalPCM(_ data: Data) async {
        guard let kit = engine, customAudioTrackId != 0, !data.isEmpty else { return }
        let bytesPerSample = 2 * externalChannels
        let samples = data.count / bytesPerSample
        guard samples > 0 else { return }
        // Agora expects a contiguous buffer that lives for the duration of the
        // call. Make a fresh Data copy and push it inline; the SDK copies into
        // its own queue before returning.
        let buffer = NSData(data: data)
        let timestamp = Date().timeIntervalSince1970
        _ = buffer.bytes.withMemoryRebound(to: Int8.self, capacity: buffer.length) { _ -> Int in
            kit.pushExternalAudioFrameRawData(
                UnsafeMutableRawPointer(mutating: buffer.bytes),
                samples: samples,
                sampleRate: externalSampleRate,
                channels: externalChannels,
                trackId: customAudioTrackId,
                timestamp: timestamp
            )
            return 0
        }
    }

    // MARK: - Encoded frame observer

    /// Build the encoded-frame observer and register it on `kit`. Shared by the
    /// managed `connect(_:)` path and the external-engine `attachExternalEngine`
    /// path — the observer's behavior is identical; only the engine's origin and
    /// lifecycle differ.
    ///
    /// Threading model:
    ///   1. Agora calls back on its internal `aosl_main` thread, which is
    ///      guarded by `dispatch_assert_queue` — non-trivial work there trips
    ///      EXC_BREAKPOINT. Hop off immediately.
    ///   2. NAL slicing + SEI payload extraction run on a dedicated serial
    ///      queue (CPU-bound, no UI work).
    ///   3. The MainActor is only touched when there are SEI payloads to
    ///      dispatch, or rarely for diagnostics — empty frames never wake the
    ///      UI thread.
    /// - Returns: `true` if the native observer registered successfully. The
    ///   caller decides whether a failure is fatal (route B throws; the managed
    ///   path lets the join timeout surface it).
    @discardableResult
    private func installEncodedFrameObserver(on kit: AgoraRtcEngineKit) -> Bool {
        let workQueue = DispatchQueue(label: "ai.spatius.rtc.agora-nal", qos: .userInitiated)
        nonisolated(unsafe) var localFrameCount = 0
        let obs = AKAgoraEncodedFrameObserver()
        obs.handler = { [weak self] nalData, uid, captureTimeMs in
            // `nalData` is bridged from NSData to Swift `Data`, which is a
            // value type backed by COW storage. Passing the bridged Data into
            // a dispatch block is safe (and zero-copy in the common case where
            // we never mutate it).
            workQueue.async { [weak self, nalData] in
                guard let self else { return }
                localFrameCount += 1
                let frames = localFrameCount
                let payloads = H264SEIExtractor.extractUserDataPayloads(from: nalData)
                let shouldDiag = frames <= 3
                let headHex: String
                let diag: String
                if shouldDiag {
                    headHex = nalData.prefix(32).map { String(format: "%02x", $0) }.joined(separator: " ")
                    diag = H264SEIExtractor.diagnose(nalData)
                } else {
                    headHex = ""
                    diag = ""
                }
                let bytes = nalData.count
                // Only touch the MainActor when we actually have something for
                // it (avoids scheduling ~25 empty Tasks/sec onto the UI thread).
                let wantDiag = shouldDiag || (frames % 100) == 0
                guard !payloads.isEmpty || wantDiag else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.parser.subscribed()
                    if wantDiag {
                        self.recordNalDiagnostics(uid: uid, frames: frames, nalBytes: bytes, seiCount: payloads.count, headHex: headHex, diag: diag)
                    }
                    for payload: Data in payloads {
                        self.parser.handleSEIPayload(payload, captureTimeMs: captureTimeMs)
                    }
                }
            }
        }
        let ok = obs.attach(toEngine: kit)
        if !ok {
            logger.error("Failed to register encoded frame observer")
        }
        self.observer = obs
        return ok
    }

    // MARK: - Diagnostics

    private func recordNalDiagnostics(uid: UInt, frames: Int, nalBytes: Int, seiCount: Int, headHex: String, diag: String) {
        nalFrameCount = frames
        seiPayloadCount += seiCount
        if frames <= 3 {
            logger.info("NAL #\(frames) uid=\(uid) bytes=\(nalBytes) sei=\(seiCount) head=\(headHex) \(diag)")
        }
        let now = Date().timeIntervalSince1970
        if now - lastNalLogAt >= 2.0 {
            lastNalLogAt = now
            logger.info("NAL stats frames=\(frames) sei=\(seiPayloadCount)")
        }
    }

    // MARK: - Transport statistics

    // Refreshed by the stats delegates (every ~2s). -1 means "not reported yet"
    // and is left out of TransportStats rather than surfaced as a zero, which
    // would read as a flawless link.
    private var lastVideoLossRatePct = -1
    private var lastVideoFrozenTimeMs = -1
    private var lastAudioJitterBufMs = -1
    private var lastRttMs = -1

    /// Transport-level view of the inbound stream.
    ///
    /// Agora reports rates over its own recent window rather than cumulative
    /// packet counters, so the rate fields are filled and the counters are not —
    /// which is the better half of the trade: a lifetime ratio flattens a burst
    /// of loss into nothing.
    ///
    /// Jitter comes from the audio pipeline's jitter buffer depth. There is no
    /// separate video jitter figure, and the two share a link, so it stands in
    /// for both.
    public override func getTransportStats() -> TransportStats? {
        if lastVideoLossRatePct < 0 && lastRttMs < 0 && lastAudioJitterBufMs < 0 { return nil }
        return TransportStats(
            lossRatePct: lastVideoLossRatePct >= 0 ? lastVideoLossRatePct : nil,
            rttMs: lastRttMs >= 0 ? lastRttMs : nil,
            jitterMs: lastAudioJitterBufMs >= 0 ? lastAudioJitterBufMs : nil,
            freezeTimeSec: lastVideoFrozenTimeMs >= 0 ? lastVideoFrozenTimeMs / 1000 : nil
        )
    }

    nonisolated public func rtcEngine(_ engine: AgoraRtcEngineKit, remoteVideoStats stats: AgoraRtcRemoteVideoStats) {
        let loss = Int(stats.packetLossRate)
        let frozen = Int(stats.totalFrozenTime)
        Task { @MainActor [weak self] in
            self?.lastVideoLossRatePct = loss
            self?.lastVideoFrozenTimeMs = frozen
        }
    }

    nonisolated public func rtcEngine(_ engine: AgoraRtcEngineKit, remoteAudioStats stats: AgoraRtcRemoteAudioStats) {
        let jitter = Int(stats.jitterBufferDelay)
        Task { @MainActor [weak self] in
            self?.lastAudioJitterBufMs = jitter
        }
    }

    nonisolated public func rtcEngine(_ engine: AgoraRtcEngineKit, reportRtcStats stats: AgoraChannelStats) {
        // Channel-wide stats. lastmileDelay is the one-way client-to-server
        // delay, doubled here so the figure means the same thing as web's:
        // Agora's native SDK has no round-trip number to the server, and
        // gatewayRtt — despite the name — measures the hop to the *local router*
        // and is disabled outright on iOS 14+ (a constant 0 on Android too, so
        // nothing was ever reported from it).
        //
        // Doubling assumes a symmetric path, which is not exactly true but is
        // far closer than leaving the two platforms half an order apart:
        // measured ~22ms one-way here, against 14ms of round trip from web.
        let rtt = Int(stats.lastmileDelay) * 2
        guard rtt > 0 else { return }
        Task { @MainActor [weak self] in
            self?.lastRttMs = rtt
        }
    }

    // MARK: - AgoraRtcEngineDelegate

    private var joinContinuation: CheckedContinuation<Void, Error>?

    nonisolated public func rtcEngine(_ engine: AgoraRtcEngineKit, didJoinChannel channel: String, withUid uid: UInt, elapsed: Int) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.logger.info("Joined channel=\(channel) uid=\(uid) elapsed=\(elapsed)ms")
            self.setConnectionState(.connected)
            self.emit(.connected)
            if let cont = self.joinContinuation {
                self.joinContinuation = nil
                cont.resume()
            }
        }
    }

    nonisolated public func rtcEngine(_ engine: AgoraRtcEngineKit, didLeaveChannelWith stats: AgoraChannelStats) {
        Task { @MainActor [weak self] in
            self?.setConnectionState(.disconnected)
            self?.emit(.disconnected)
        }
    }

    nonisolated public func rtcEngine(_ engine: AgoraRtcEngineKit, didOccurError errorCode: AgoraErrorCode) {
        let msg = "Agora error \(errorCode.rawValue)"
        Task { @MainActor [weak self] in
            self?.logger.error(msg)
            self?.emit(.error(msg))
        }
    }

    nonisolated public func rtcEngine(_ engine: AgoraRtcEngineKit, connectionChangedTo state: AgoraConnectionState, reason: AgoraConnectionChangedReason) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let mapped: RTCConnectionState
            switch state {
            case .disconnected:  mapped = .disconnected
            case .connecting:    mapped = .connecting
            case .connected:     mapped = .connected
            case .reconnecting:  mapped = .reconnecting
            case .failed:        mapped = .failed
            @unknown default:    mapped = .failed
            }
            self.setConnectionState(mapped)
            // `connectionChangedTo(.connected)` can fire before
            // `didJoinChannel` (or instead of it on reconnect). Resume the
            // pending continuation here too — otherwise the awaiting
            // AvatarPlayer.connect() hangs until the 15s timeout, which then
            // refuses to throw because connectionState is already .connected,
            // leaving the continuation dangling forever.
            if mapped == .connected, let cont = self.joinContinuation {
                self.joinContinuation = nil
                cont.resume()
            } else if mapped == .failed, let cont = self.joinContinuation {
                self.joinContinuation = nil
                cont.resume(throwing: AgoraProviderError.joinFailed(-1))
            }
        }
    }
}

public enum AgoraProviderError: LocalizedError {
    case invalidConfig(String)
    case notConnected
    case joinFailed(Int)
    case joinTimeout
    case externalAudioStartFailed(String)
    case seiEnableFailed(Int)
    case observerAttachFailed

    public var errorDescription: String? {
        switch self {
        case .invalidConfig(let m): return "Invalid config: \(m)"
        case .notConnected: return "Not connected to Agora channel"
        case .joinFailed(let rc): return "Agora joinChannel failed: rc=\(rc)"
        case .joinTimeout: return "Agora joinChannel timed out"
        case .externalAudioStartFailed(let m): return "Failed to start external audio: \(m)"
        case .seiEnableFailed(let rc): return "Failed to enable SEI on the host engine (rc=\(rc)); avatar frames won't be delivered. Call attach(to:) before joinChannel."
        case .observerAttachFailed: return "Failed to register the encoded-frame observer on the host engine; avatar frames can't be received."
        }
    }
}

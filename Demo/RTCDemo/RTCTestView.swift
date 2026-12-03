import SwiftUI
import Darwin
import Combine
import AVFoundation
import AvatarKit
import AvatarKitRTC
import AgoraRtcKit

/// End-to-end Agora RTC playback test.
///
/// Connects directly to an Agora channel using credentials supplied through
/// the Config sheet (App ID / channel / token / uid). Useful when the Agora
/// integrator wants to point the demo at their own channel without going
/// through the AvatarKit backend's token issuer.
struct RTCTestView: View {
    @StateObject private var vm = RTCTestViewModel()
    @State private var showConfig = false
    @State private var isProbing = false
    @State private var probeFile: URL?
    @State private var telemetryFile: URL?
    @State private var showProbeShare = false

    var body: some View {
        VStack(spacing: 0) {
            avatarSection
                .frame(maxWidth: .infinity, minHeight: 320)
                .background(Color.black)

            Divider()

            statusSection
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

            Divider()

            controlsSection
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

            Divider()

            statsSection
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

            Spacer(minLength: 0)
        }
        .navigationTitle("RTC Test (Agora)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showConfig = true
                } label: {
                    Image(systemName: "gearshape")
                }
            }
        }
        .sheet(isPresented: $showConfig) {
            ConfigSheet(vm: vm)
        }
        .onAppear { vm.initializeSDK(); if ProcessInfo.processInfo.arguments.contains("--probe-mode-memory") { vm.probeModeMemory() }; if ProcessInfo.processInfo.arguments.contains("--probe-mode-teardown") { vm.probeModeTeardown() } }
        .onDisappear {
            // Detached so the cleanup doesn't get cancelled when the view
            // (and its @StateObject) is torn down by NavigationStack.
            let captured = vm
            Task.detached { await captured.disconnectAny() }
        }
    }

    @ViewBuilder
    private var avatarSection: some View {
        ZStack {
            if let avatar = vm.avatar {
                RTCAvatarViewWrapper(avatar: avatar) { view in
                    vm.attach(avatarView: view)
                }
            } else if vm.isLoadingAvatar {
                VStack(spacing: 12) {
                    ProgressView().tint(.white)
                    Text(vm.loadingMessage).foregroundStyle(.gray).font(.caption)
                }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "person.crop.circle.badge.questionmark")
                        .font(.system(size: 50)).foregroundStyle(.gray)
                    Text(vm.appID.trimmingCharacters(in: .whitespaces).isEmpty
                         || vm.avatarID.trimmingCharacters(in: .whitespaces).isEmpty
                         ? "Tap the gear icon to fill App ID + Avatar ID"
                         : "Tap Load Avatar")
                        .foregroundStyle(.gray).font(.caption)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
            }
        }
    }

    private var statusSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 16) {
                Label {
                    Text(vm.connectionStateText).font(.caption)
                } icon: {
                    Circle().fill(vm.connectionStateColor).frame(width: 8, height: 8)
                }
                Label {
                    Text(vm.isMicPublished ? "Mic ON" : "Mic OFF").font(.caption)
                } icon: {
                    Image(systemName: vm.isMicPublished ? "mic.fill" : "mic.slash.fill")
                        .foregroundStyle(vm.isMicPublished ? .green : .gray)
                }
                Spacer()
            }
            if !vm.lastError.isEmpty {
                Text(vm.lastError)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
        }
    }

    private var controlsSection: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    vm.loadAvatar()
                } label: {
                    Label("Load Avatar", systemImage: "arrow.down.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(vm.isLoadingAvatar
                          || vm.appID.trimmingCharacters(in: .whitespaces).isEmpty
                          || vm.avatarID.trimmingCharacters(in: .whitespaces).isEmpty)

                if vm.isConnected {
                    Button {
                        Task { await vm.disconnectAny() }
                    } label: {
                        Label("Disconnect", systemImage: "stop.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                } else {
                    Button {
                        Task { await vm.connect() }
                    } label: {
                        Label("Connect", systemImage: "play.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(vm.avatar == nil || vm.isConnecting)
                }
            }
            if !vm.isConnected {
                Button {
                    Task { await vm.connectExternalEngine() }
                } label: {
                    Label("Connect (External Engine)", systemImage: "arrow.triangle.branch")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(vm.avatar == nil || vm.isConnecting)
            }
            if vm.isConnected {
                Button {
                    Task { await vm.toggleMic() }
                } label: {
                    Label(vm.isMicPublished ? "Mute Mic" : "Unmute Mic",
                          systemImage: vm.isMicPublished ? "mic.slash" : "mic")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }

            Button("Switch to Direct & Play Sample") {
                Task { await vm.switchToDirectAndPlay() }
            }
            .buttonStyle(.bordered)
            .disabled(vm.avatar == nil || vm.isConnecting || vm.usingExternalEngine)

            // Capture when each frame actually reached the screen, then hand the
            // series off as a CSV. The playback clock aims for one frame every
            // 40ms; whether it lands is only answerable on a device against a
            // real stream, and scrolling the device log for the few rows either
            // side of a hand-over is not a workable way to read it back.
            Button {
                if isProbing {
                    probeFile = PlaybackProbe.stopAndWrite()
                    // Exported on the same press so the frame series and the
                    // telemetry always describe the same run — two buttons
                    // would eventually be pressed at two different moments.
                    TelemetryRecorder.stop()
                    telemetryFile = TelemetryRecorder.write()
                    isProbing = false
                    showProbeShare = probeFile != nil || telemetryFile != nil
                } else {
                    PlaybackProbe.start()
                    // Cleared rather than left to accumulate: a run is only
                    // readable if it starts empty.
                    TelemetryRecorder.start()
                    isProbing = true
                }
            } label: {
                Label(isProbing ? "Stop Probe & Export" : "Start Playback Probe",
                      systemImage: isProbing ? "stop.circle.fill" : "waveform.path.ecg")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .tint(isProbing ? .orange : .accentColor)
        }
        .sheet(isPresented: $showProbeShare) {
            ShareSheet(items: [probeFile, telemetryFile].compactMap { $0 })
        }
    }

    private var statsSection: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
            GridRow {
                Text("FPS").font(.caption2).foregroundStyle(.secondary)
                Text(vm.statsFPS).font(.caption).monospacedDigit()
                Text("Frames").font(.caption2).foregroundStyle(.secondary)
                Text("\(vm.statsTotalFrames)").font(.caption).monospacedDigit()
            }
            GridRow {
                Text("Lost").font(.caption2).foregroundStyle(.secondary)
                Text("\(vm.statsLost)").font(.caption).monospacedDigit()
                Text("Dropped").font(.caption2).foregroundStyle(.secondary)
                Text("\(vm.statsDropped)").font(.caption).monospacedDigit()
            }
        }
    }
}

// MARK: - ViewModel

@MainActor
final class RTCTestViewModel: ObservableObject {
    // AvatarKit credentials
    @AppStorage("rtc_app_id")    var appID: String = ""
    @AppStorage("rtc_avatar_id") var avatarID: String = ""

    // Agora credentials — the SDK has no token-fetch logic, the integrator
    // (or their backend) is responsible for supplying all four values.
    @AppStorage("rtc_agora_app_id")  var agoraAppID: String = ""
    @AppStorage("rtc_agora_channel") var agoraChannel: String = ""
    @AppStorage("rtc_agora_token")   var agoraToken: String = ""
    @AppStorage("rtc_agora_uid")     var agoraUID: String = ""

    /// Ask the internal agent-server for the four Agora values on Connect
    /// instead of typing them in. Defaults on, but does nothing unless
    /// DemoSecrets.plist supplies the endpoint (see DemoCredentials).
    /// Mirrors the web demo's per-provider `autoFetch` flag.
    @AppStorage("rtc_agora_auto_fetch") var agoraAutoFetch: Bool = true

    /// Whether auto-fetch is actually available on this build.
    var canAutoFetch: Bool { DemoCredentials.isConfigured }

    @Published var avatar: Avatar?
    @Published var isLoadingAvatar = false
    @Published var loadingMessage = ""
    @Published var lastError = ""

    @Published var isConnecting = false
    @Published var isConnected = false
    @Published var connectionStateText = "Disconnected"
    @Published var connectionStateColor: Color = .gray
    @Published var isMicPublished = false
    private var micRequestGeneration = 0
    private var micPermissionPending = false
    private var connectionRequestGeneration = 0

    @Published var statsFPS: String = "-"
    @Published var statsTotalFrames: Int = 0
    @Published var statsLost: Int = 0
    @Published var statsDropped: Int = 0

    private var avatarView: AvatarView?
    private var provider: AgoraProvider?
    private var player: AvatarPlayer?
    /// Host-owned engine for route B (external engine) verification.
    private var externalEngine: AgoraRtcEngineKit?
    /// True while the current session was established via `attach(to:)` (route B),
    /// so `disconnect()` routes to the host-owned teardown.
    @Published private(set) var usingExternalEngine = false

    private static func memoryMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1048576 : -1
    }

    private static func saveMemoryProbe(_ report: [String: Any]) {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("mode-memory-probe.json")
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) { try? data.write(to: url) }
    }

    func probeModeMemory() {
        loadAvatar()
        Task {
            for _ in 0..<200 {
                if avatarView != nil { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            var rounds: [[String: Any]] = []
            for index in 1...10 {
                await connect()
                let rtcConnected = isConnected
                weak var oldPlayer = player
                weak var oldProvider = provider
                weak var oldEngine = provider?.getNativeClient() as AnyObject?
                await switchToDirectAndPlay()
                let directConnected = avatarView?.controller.getConnectionId() != nil
                // Exercise active Direct playback on the next round as well as full playback.
                try? await Task.sleep(nanoseconds: index.isMultiple(of: 3) ? 12_000_000_000 : 2_000_000_000)
                let row: [String: Any] = ["round": index, "rtc_connected": rtcConnected,
                    "direct_connected": directConnected, "error": lastError,
                    "player_released": oldPlayer == nil, "provider_released": oldProvider == nil,
                    "engine_released": oldEngine == nil, "footprint_mb": Self.memoryMB()]
                rounds.append(row)
                Self.saveMemoryProbe(["complete": false, "rounds": rounds])
                if !rtcConnected || !directConnected || !lastError.isEmpty { break }
            }
            await disconnectAny()
            weak var retiredView = avatarView
            weak var retiredController = avatarView?.controller
            avatarView = nil
            avatar = nil
            NotificationCenter.default.post(name: Notification.Name("ModeMemoryProbeFinished"), object: nil)
            Task { @MainActor [weak self, weak retiredView, weak retiredController, rounds] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                Self.saveMemoryProbe(["complete": true, "rounds": rounds,
                    "view_released": retiredView == nil, "controller_released": retiredController == nil,
                    "view_model_released": self == nil, "after_close_footprint_mb": Self.memoryMB()])
            }
        }
    }

    func probeModeTeardown() {
        loadAvatar()
        Task {
            for _ in 0..<200 {
                if avatarView != nil { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            await connect()
            let wasConnected = isConnected
            var gaps: [Double] = []
            let heartbeat = Task { @MainActor in
                var previous = ProcessInfo.processInfo.systemUptime
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                    let now = ProcessInfo.processInfo.systemUptime
                    gaps.append((now - previous) * 1000)
                    previous = now
                }
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
            let began = ProcessInfo.processInfo.systemUptime
            await switchToDirectAndPlay()
            let elapsed = (ProcessInfo.processInfo.systemUptime - began) * 1000
            try? await Task.sleep(nanoseconds: 100_000_000)
            heartbeat.cancel()
            let result: [String: Any] = ["connected_before_switch": wasConnected,
                "max_main_gap_ms": gaps.max() ?? 0, "switch_and_direct_start_ms": elapsed,
                "samples": gaps.count, "error": lastError, "direct_connected": avatarView?.controller.getConnectionId() != nil]
            if let data = try? JSONSerialization.data(withJSONObject: result, options: .prettyPrinted) {
                let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("mode-teardown-probe.json")
                try? data.write(to: url)
            }
        }
    }

    func initializeSDK() {
        let trimmedApp = appID.trimmingCharacters(in: .whitespaces)
        guard !trimmedApp.isEmpty else { return }
        AvatarSDK.initialize(
            appID: trimmedApp,
            configuration: Configuration(
                drivingServiceMode: .rtc,
                logLevel: .warning
            )
        )
    }

    func attach(avatarView: AvatarView) {
        self.avatarView = avatarView
    }

    func loadAvatar() {
        let id = avatarID.trimmingCharacters(in: .whitespaces)
        guard !id.isEmpty else { return }
        isLoadingAvatar = true
        loadingMessage = "Loading avatar..."
        lastError = ""

        initializeSDK()

        Task {
            do {
                let loaded: Avatar
                if let cached = AvatarManager.shared.retrieve(id: id) {
                    loaded = cached
                } else {
                    loaded = try await AvatarManager.shared.load(id: id) { [weak self] p in
                        guard let self else { return }
                        let total = Double(p.totalUnitCount)
                        if total > 0 {
                            let pct = Int(Double(p.completedUnitCount) / total * 100)
                            self.loadingMessage = "Downloading... \(pct)%"
                        }
                    }
                }
                avatar = loaded
                isLoadingAvatar = false
            } catch {
                isLoadingAvatar = false
                lastError = "Load failed: \(error.localizedDescription)"
            }
        }
    }

    /// Mint a fresh channel/token from the agent server, replacing whatever is
    /// in the fields. Fresh rather than reused because Agora tokens expire, and
    /// a stale one fails at join with an error that looks nothing like "your
    /// token is old".
    /// - Returns: false when the fetch was attempted and failed, meaning the
    ///   caller should abort rather than join with half-filled credentials.
    private func autoFetchAgoraIfEnabled(avatarID id: String) async -> Bool {
        guard agoraAutoFetch, canAutoFetch else { return true }
        do {
            loadingMessage = "Fetching Agora credentials…"
            let creds = try await DemoCredentials.fetchAgora(avatarID: id)
            agoraAppID = creds.appID
            agoraChannel = creds.channel
            agoraToken = creds.token
            agoraUID = creds.uid
            loadingMessage = ""
            return true
        } catch {
            loadingMessage = ""
            lastError = "Auto-fetch failed: \(error.localizedDescription)"
            updateConnectionState(.failed)
            return false
        }
    }

    func switchToDirectAndPlay() async {
        guard let avatarView, !isConnecting, !usingExternalEngine else { return }
        guard let url = Bundle.main.url(forResource: "test-audio", withExtension: "pcm"),
              let pcm = try? Data(contentsOf: url), !pcm.isEmpty else {
            lastError = "Bundled sample audio is missing"
            return
        }
        isConnecting = true
        defer { isConnecting = false }
        lastError = ""
        connectionRequestGeneration += 1
        let request = connectionRequestGeneration
        do {
            let token = try await DemoCredentials.fetchSessionToken()
            guard request == connectionRequestGeneration else { return }
            AvatarSDK.sessionToken = token
            try await avatarView.controller.setDrivingServiceMode(.direct)
            guard request == connectionRequestGeneration else { return }
            player = nil
            provider = nil
            isConnected = false
            isMicPublished = false
            updateConnectionState(.disconnected)
            let previousCallback = avatarView.controller.onConnectionState
            var connectionFailure: Error?
            avatarView.controller.onConnectionState = { state in
                previousCallback?(state)
                if case .failed(let error) = state { connectionFailure = error }
            }
            defer { avatarView.controller.onConnectionState = previousCallback }
            avatarView.controller.start()
            for _ in 0..<100 {
                guard request == connectionRequestGeneration else { return }
                if let connectionFailure { throw connectionFailure }
                if avatarView.controller.getConnectionId() != nil { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            guard avatarView.controller.getConnectionId() != nil else {
                lastError = "Direct connection timed out"
                return
            }
            avatarView.controller.send(pcm, end: true)
        } catch {
            lastError = "Mode switch failed: \(error.localizedDescription)"
        }
    }

    func connect() async {
        guard let avatarView, !isConnecting else { return }
        guard !isConnected else { return }

        let id = avatarID.trimmingCharacters(in: .whitespaces)
        guard !id.isEmpty else {
            lastError = "Avatar ID required"
            return
        }

        connectionRequestGeneration += 1
        let connectionRequest = connectionRequestGeneration
        isConnecting = true
        defer { isConnecting = false }
        lastError = ""
        usingExternalEngine = false
        updateConnectionState(.connecting)

        // Pre-request mic permission so Agora doesn't fail silently. Agora's
        // mic publish path needs the OS prompt to be answered before join.
        let micGranted = await requestMicPermission()
        guard connectionRequest == connectionRequestGeneration else { return }
        if !micGranted {
            lastError = "Microphone permission denied — open Settings → Avatar → Microphone"
        }

        guard await autoFetchAgoraIfEnabled(avatarID: id),
              connectionRequest == connectionRequestGeneration else { return }

        let trimmedAgoraApp = agoraAppID.trimmingCharacters(in: .whitespaces)
        let trimmedChannel  = agoraChannel.trimmingCharacters(in: .whitespaces)
        let trimmedToken    = agoraToken.trimmingCharacters(in: .whitespaces)
        let parsedUID       = UInt(agoraUID.trimmingCharacters(in: .whitespaces)) ?? 0

        guard !trimmedAgoraApp.isEmpty, !trimmedChannel.isEmpty else {
            lastError = canAutoFetch
                ? "Agora App ID and Channel are required (open Config, or enable Auto-fetch)"
                : "Agora App ID and Channel are required (open Config)"
            updateConnectionState(.failed)
            return
        }

        do {
            print("[RTCTest] connecting channel=\(trimmedChannel) uid=\(parsedUID)")
            try await avatarView.controller.setDrivingServiceMode(.rtc)
            let provider = AgoraProvider()
            let player = AvatarPlayer(
                provider: provider,
                avatarView: avatarView,
                options: AvatarPlayerOptions(logLevel: .info)
            )
            player.subscribe { [weak self] event in
                Task { @MainActor in self?.handlePlayerEvent(event) }
            }
            self.provider = provider
            self.player = player

            try await player.connect(AgoraConnectionConfig(
                appId: trimmedAgoraApp,
                channel: trimmedChannel,
                token: trimmedToken.isEmpty ? nil : trimmedToken,
                uid: parsedUID
            ))
            isConnected = true
            updateConnectionState(.connected)

            if micGranted {
                do {
                    try await player.publishAudio()
                    isMicPublished = true
                    print("[RTCTest] mic published")
                } catch {
                    print("[RTCTest] publishAudio failed: \(error.localizedDescription)")
                    lastError = "Mic publish failed: \(error.localizedDescription)"
                }
            }
        } catch {
            lastError = "Connect failed: \(error.localizedDescription)"
            updateConnectionState(.failed)
            await disconnect()
        }
    }

    /// Route B verification: the host app owns the Agora engine.
    ///
    /// This mirrors what an integrator who already has their own Agora engine
    /// would write: create the engine, set role, subscribe to encoded video,
    /// then hand it to the player via `attach(to:)` BEFORE joining. The SDK
    /// never creates, joins, or destroys the engine here.
    func connectExternalEngine() async {
        guard let avatarView, !isConnecting, !isConnected else { return }

        isConnecting = true
        defer { isConnecting = false }
        lastError = ""
        updateConnectionState(.connecting)

        // Agora credentials come from the Config sheet — the integrator supplies
        // appId/channel/token/uid from their own backend.
        guard await autoFetchAgoraIfEnabled(
            avatarID: avatarID.trimmingCharacters(in: .whitespaces)
        ) else { return }

        let trimmedAgoraApp = agoraAppID.trimmingCharacters(in: .whitespaces)
        let trimmedChannel  = agoraChannel.trimmingCharacters(in: .whitespaces)
        let trimmedToken    = agoraToken.trimmingCharacters(in: .whitespaces)
        let parsedUID       = UInt(agoraUID.trimmingCharacters(in: .whitespaces)) ?? 0

        guard !trimmedAgoraApp.isEmpty, !trimmedChannel.isEmpty else {
            lastError = canAutoFetch
                ? "Agora App ID and Channel are required (open Config, or enable Auto-fetch)"
                : "Agora App ID and Channel are required (open Config)"
            updateConnectionState(.failed)
            return
        }

        usingExternalEngine = true
        do {
            print("[RTCTest-B] host-owned engine, channel=\(trimmedChannel) uid=\(parsedUID)")

            // 1. Host creates and owns the engine.
            let cfg = AgoraRtcEngineConfig()
            cfg.appId = trimmedAgoraApp
            cfg.channelProfile = .liveBroadcasting
            // Route B: the host owns the engine and its delegate. Here the demo
            // passes its own delegate (nil for brevity); an integrator would set
            // their own AgoraRtcEngineDelegate to receive join / connection
            // callbacks — attach(to:) never touches it.
            let engine = AgoraRtcEngineKit.sharedEngine(with: cfg, delegate: nil)
            self.externalEngine = engine

            try await avatarView.controller.setDrivingServiceMode(.rtc)
            let provider = AgoraProvider()
            let player = AvatarPlayer(
                provider: provider,
                avatarView: avatarView,
                options: AvatarPlayerOptions(logLevel: .info)
            )
            player.subscribe { [weak self] event in
                Task { @MainActor in self?.handlePlayerEvent(event) }
            }
            self.provider = provider
            self.player = player

            // 2. Attach BEFORE join — installs observer + sets enable_sei.
            try player.attach(to: engine)

            // 3. Host configures subscription + joins the channel itself.
            engine.setClientRole(.broadcaster)
            let opts = AgoraRtcChannelMediaOptions()
            opts.autoSubscribeAudio = true
            opts.autoSubscribeVideo = true
            opts.publishCameraTrack = false
            opts.publishMicrophoneTrack = false
            opts.clientRoleType = .broadcaster
            let rc = engine.joinChannel(
                byToken: trimmedToken.isEmpty ? nil : trimmedToken,
                channelId: trimmedChannel,
                uid: parsedUID,
                mediaOptions: opts
            )
            guard rc == 0 else {
                throw NSError(domain: "RTCTest-B", code: Int(rc),
                              userInfo: [NSLocalizedDescriptionKey: "host joinChannel failed rc=\(rc)"])
            }

            isConnected = true
            updateConnectionState(.connected)
            print("[RTCTest-B] attached + host joined")
        } catch {
            lastError = "Attach failed: \(error.localizedDescription)"
            updateConnectionState(.failed)
            await disconnectExternalEngine()
        }
    }

    /// Routes teardown to the flavour that matches the live session so the
    /// Disconnect button and view teardown work for both connect paths.
    func disconnectAny() async {
        if avatarView?.controller.drivingServiceMode == .direct { avatarView?.controller.close() }
        if usingExternalEngine {
            await disconnectExternalEngine()
        } else {
            await disconnect()
        }
    }

    /// Route B teardown: player detaches (observer off), then the host leaves
    /// and destroys its own engine.
    func disconnectExternalEngine() async {
        connectionRequestGeneration += 1
        micRequestGeneration += 1
        micPermissionPending = false
        if let player { await player.detach() }
        if let engine = externalEngine {
            engine.leaveChannel(nil)
            AgoraRtcEngineKit.destroy()
        }
        externalEngine = nil
        player = nil
        provider = nil
        usingExternalEngine = false
        isConnected = false
        updateConnectionState(.disconnected)
        statsFPS = "-"
        statsTotalFrames = 0
        statsLost = 0
        statsDropped = 0
    }

    func toggleMic() async {
        if micPermissionPending {
            micRequestGeneration += 1
            micPermissionPending = false
            return
        }
        guard let player else { return }
        do {
            if isMicPublished {
                await player.unpublishAudio()
                isMicPublished = false
                print("[RTCTest] mic unpublished")
            } else {
                micRequestGeneration += 1
                let request = micRequestGeneration
                micPermissionPending = true
                let granted = await requestMicPermission()
                guard request == micRequestGeneration, self.player === player, isConnected else { return }
                micPermissionPending = false
                if !granted {
                    lastError = "Microphone permission denied"
                    return
                }
                try await player.publishAudio()
                isMicPublished = true
                print("[RTCTest] mic re-published")
            }
        } catch {
            lastError = "Mic toggle failed: \(error.localizedDescription)"
            print("[RTCTest] toggleMic failed: \(error.localizedDescription)")
        }
    }

    private func requestMicPermission() async -> Bool {
        await withCheckedContinuation { cont in
            if #available(iOS 17.0, *) {
                AVAudioApplication.requestRecordPermission { granted in
                    cont.resume(returning: granted)
                }
            } else {
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    cont.resume(returning: granted)
                }
            }
        }
    }

    func disconnect() async {
        connectionRequestGeneration += 1
        micRequestGeneration += 1
        micPermissionPending = false
        if let player {
            await player.disconnect()
        }
        player = nil
        provider = nil
        isConnected = false
        isMicPublished = false
        updateConnectionState(.disconnected)
        statsFPS = "-"
        statsTotalFrames = 0
        statsLost = 0
        statsDropped = 0
    }

    // MARK: - Player events

    private func handlePlayerEvent(_ event: AvatarPlayerEvent) {
        switch event {
        case .connected:
            updateConnectionState(.connected)
        case .disconnected:
            isConnected = false
            updateConnectionState(.disconnected)
        case .error(let msg):
            lastError = msg
        case .stalled:
            lastError = "Stream stalled (no frames for 5s)"
        case .connectionStateChanged(let state):
            updateConnectionState(state)
        case .conversationStateChanged:
            // Render-level speaking/idle; not surfaced in this view.
            break
        }
    }

    private func updateConnectionState(_ state: RTCConnectionState) {
        switch state {
        case .disconnected:
            connectionStateText = "Disconnected"
            connectionStateColor = .gray
        case .connecting:
            connectionStateText = "Connecting..."
            connectionStateColor = .orange
        case .connected:
            connectionStateText = "Connected"
            connectionStateColor = .green
        case .reconnecting:
            connectionStateText = "Reconnecting..."
            connectionStateColor = .orange
        case .failed:
            connectionStateText = "Failed"
            connectionStateColor = .red
        }
    }
}

// MARK: - Config sheet

private struct ConfigSheet: View {
    @ObservedObject var vm: RTCTestViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("AvatarKit") {
                    LabeledField(title: "App ID", text: $vm.appID)
                    LabeledField(title: "Avatar ID", text: $vm.avatarID)
                }
                Section {
                    if vm.canAutoFetch {
                        Toggle("Auto-fetch on Connect", isOn: $vm.agoraAutoFetch)
                    }
                    LabeledField(title: "App ID", text: $vm.agoraAppID)
                    LabeledField(title: "Channel", text: $vm.agoraChannel)
                    LabeledField(title: "Token", text: $vm.agoraToken)
                    LabeledField(title: "UID", text: $vm.agoraUID, keyboardType: .numberPad)
                } header: {
                    Text("Agora")
                } footer: {
                    if vm.canAutoFetch {
                        Text(vm.agoraAutoFetch
                             ? "Connect requests a fresh channel and token; the four fields below are overwritten each time."
                             : "Leave Token empty for App-ID-only channels; UID defaults to 0.")
                            .font(.caption2)
                    } else {
                        Text("Leave Token empty for App-ID-only channels; UID defaults to 0.\nAdd Demo/RTCDemo/DemoSecrets.plist with an AGENT_SERVER key to enable auto-fetch.")
                            .font(.caption2)
                    }
                }
            }
            .navigationTitle("Config")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

private struct LabeledField: View {
    let title: String
    @Binding var text: String
    var keyboardType: UIKeyboardType = .default

    var body: some View {
        HStack {
            Text(title)
                .frame(width: 90, alignment: .leading)
                .foregroundStyle(.secondary)
                .font(.caption)
            TextField(title, text: $text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(keyboardType)
                .font(.callout)
        }
    }
}

// MARK: - AvatarView wrapper

private struct RTCAvatarViewWrapper: UIViewRepresentable {
    let avatar: Avatar
    let onCreated: (AvatarView) -> Void

    func makeUIView(context: Context) -> AvatarView {
        let view = AvatarView(avatar: avatar, drivingServiceMode: .rtc)
        view.isOpaque = false
        onCreated(view)
        return view
    }

    func updateUIView(_ uiView: AvatarView, context: Context) {}
}

// MARK: - Share sheet

/// Hands a captured probe file off to AirDrop / Files / anywhere else, so the
/// series can leave the device without a cable.
private struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

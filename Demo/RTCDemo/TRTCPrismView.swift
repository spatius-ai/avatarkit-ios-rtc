import SwiftUI
import Combine
import AVFoundation
import AvatarKit
import AvatarKitRTC
import AvatarKitTRTC
import TXLiteAVSDK_TRTC
import LiveKit

private struct TestRoom: Decodable {
    struct Viewer: Decodable {
        let sdkAppId: UInt32
        let userId, userSig, strRoomId, publisherId: String
    }
    let appId, avatarId, url, token: String
    let trtc: Viewer
}

struct TRTCPrismView: View {
    @StateObject private var session = PrismSession()

    var body: some View {
        VStack {
            if let view = session.view {
                AvatarSurface(view: view)
            }
            Text(session.status)
            Text("Animation frames \(session.frames) · Peak voice level \(session.peak)")
                .font(.caption.monospacedDigit())
            if session.connected {
                Button(session.mic ? "Mute microphone" : "Enable microphone") {
                    Task { await session.setMic(!session.mic) }
                }
                Button("Disconnect") { Task { await session.stop() } }
            }
        }
        .navigationTitle("Prism Test (TRTC)")
        .task { await session.run() }
        .onDisappear { Task { await session.stop() } }
    }
}

private struct AvatarSurface: UIViewRepresentable {
    let view: AvatarView
    func makeUIView(context: Context) -> AvatarView { view }
    func updateUIView(_ uiView: AvatarView, context: Context) {}
}

@MainActor private final class PrismSession: NSObject, ObservableObject, @preconcurrency TRTCCloudDelegate {
    @Published var view: AvatarView?
    @Published var status = "Loading test room…"
    @Published var connected = false
    @Published var mic = false
    @Published var frames = 0
    @Published var peak: UInt = 0
    private var publisher = ""
    private var input: LiveKit.Room?
    private var player: AvatarPlayer?
    private var cloud: TRTCCloud?
    private var stopped = false

    private func report(_ text: String) {
        status = text
        print("[PrismTest] \(text)")
    }

    func run() async {
        do {
            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let url = documents.appendingPathComponent("room.json")
            guard FileManager.default.fileExists(atPath: url.path) else {
                report("Copy a fresh room.json and Prism assets to the demo’s Documents folder.")
                return
            }
            let room = try JSONDecoder().decode(TestRoom.self, from: Data(contentsOf: url))
            guard UUID(uuidString: room.avatarId) != nil else { throw CocoaError(.fileReadCorruptFile) }
            try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetooth])
            AvatarSDK.initialize(appID: room.appId, configuration: Configuration(drivingServiceMode: .rtc))
            let avatar = try await AvatarManager.shared.derive(assetPath: documents.appendingPathComponent(room.avatarId).path)
            try Task.checkCancellation()
            guard !stopped else { return }
            let surface = AvatarView(avatar: avatar)
            view = surface
            let provider = TRTCProvider()
            let player = AvatarPlayer(provider: provider, avatarView: surface)
            self.player = player
            player.subscribe { event in
                if case .conversationStateChanged(let state) = event {
                    print("[PrismTest] rendered state \(state.rawValue)")
                }
            }
            publisher = room.trtc.publisherId
            try await player.connect(TRTCConnectionConfig(sdkAppId: room.trtc.sdkAppId, roomId: .string(room.trtc.strRoomId), userId: room.trtc.userId, userSig: room.trtc.userSig, publisherId: publisher))
            guard !stopped else { await player.disconnect(); return }
            cloud = player.getNativeClient() as? TRTCCloud
            cloud?.addDelegate(self)
            cloud?.enableAudioVolumeEvaluation(true, with: TRTCAudioVolumeEvaluateParams())
            report("TRTC playback connected")
            let input = LiveKit.Room()
            self.input = input
            try await input.connect(url: room.url, token: room.token, connectOptions: ConnectOptions(autoSubscribe: false))
            guard !stopped else { await input.disconnect(); return }
            connected = true
            report("Ready · enable microphone to speak")
            while !Task.isCancelled && connected {
                let count = player.sessionSummary.totalFrames
                if count != frames {
                    frames = count
                    print("[PrismTest] frames \(count), peak \(peak)")
                }
                try await Task.sleep(for: .seconds(1))
            }
        } catch {
            await stop()
            if !(error is CancellationError) { report("Connection failed: \(error.localizedDescription)") }
        }
    }

    func setMic(_ enabled: Bool) async {
        guard let input, connected else { return }
        if enabled {
            report("Checking microphone permission")
            let allowed: Bool
            if #available(iOS 17, *) {
                allowed = await AVAudioApplication.requestRecordPermission()
            } else {
                allowed = await withCheckedContinuation { continuation in
                    AVAudioSession.sharedInstance().requestRecordPermission { @Sendable in continuation.resume(returning: $0) }
                }
            }
            guard allowed else { report("Allow microphone access in Settings to speak"); return }
        }
        do {
            if enabled { report("Publishing microphone to the agent") }
            try await input.localParticipant.setMicrophone(enabled: enabled)
            mic = enabled
            report(enabled ? "Microphone live" : "Microphone muted")
        } catch {
            report("Microphone failed: \(error.localizedDescription)")
        }
    }

    func onUserVoiceVolume(_ userVolumes: [TRTCVolumeInfo], totalVolume: Int) {
        for info in userVolumes where info.userId == publisher && info.volume > peak {
            peak = info.volume
            print("[PrismTest] publisher voice level \(peak)")
        }
    }

    func stop() async {
        stopped = true
        connected = false
        mic = false
        cloud?.removeDelegate(self)
        cloud = nil
        await input?.disconnect()
        input = nil
        await player?.disconnect()
        player = nil
        view = nil
        report("Disconnected")
    }
}

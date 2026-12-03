import SwiftUI
import AVFoundation

@main
struct RTCDemoApp: App {
    @State private var memoryProbeFinished = false

    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback)
    }

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                if ProcessInfo.processInfo.arguments.contains("--probe-mode-memory") && !memoryProbeFinished {
                    RTCTestView()
                } else if ProcessInfo.processInfo.arguments.contains("--probe-mode-teardown") {
                    RTCTestView()
                } else if ProcessInfo.processInfo.arguments.contains("--run-mode-tests") {
                    IntegrationTestView(modesOnly: true)
                } else {
                    LauncherView()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("ModeMemoryProbeFinished"))) { _ in memoryProbeFinished = true }
        }
    }
}

struct LauncherView: View {
    var body: some View {
        List {
            NavigationLink("Mode Switching Test") {
                IntegrationTestView(modesOnly: true)
            }
            NavigationLink {
                RTCTestView()
            } label: {
                Label("RTC Demo (Agora)", systemImage: "antenna.radiowaves.left.and.right")
            }
            NavigationLink {
                IntegrationTestView()
            } label: {
                Label("Integration Test", systemImage: "checklist")
            }
        }
        .navigationTitle("AvatarKitRTC")
        .navigationBarTitleDisplayMode(.inline)
    }
}

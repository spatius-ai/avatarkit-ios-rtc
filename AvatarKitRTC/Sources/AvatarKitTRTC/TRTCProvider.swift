import Foundation
import TXLiteAVSDK_TRTC
#if SWIFT_PACKAGE
@_spi(TRTC) import AvatarKitRTC
#endif

public struct TRTCConnectionConfig: RTCConnectionConfig {
    /// String and numeric room IDs identify different rooms, even for the same digits.
    public enum RoomID: Sendable {
        case string(String)
        case numeric(UInt32)
    }

    public let sdkAppId: UInt32
    public let roomId: RoomID
    public let userId: String
    public let userSig: String
    public let publisherId: String
    public let privateMapKey: String?

    public init(sdkAppId: UInt32, roomId: RoomID, userId: String, userSig: String, publisherId: String, privateMapKey: String? = nil) {
        self.sdkAppId = sdkAppId
        self.roomId = roomId
        self.userId = userId
        self.userSig = userSig
        self.publisherId = publisherId
        self.privateMapKey = privateMapKey
    }

    func parameters() throws -> TRTCParams {
        guard sdkAppId != 0, !userId.isEmpty, !userSig.isEmpty,
              !publisherId.isEmpty, publisherId != userId else { throw TRTCError.invalidConfig }
        let params = TRTCParams()
        switch roomId {
        case .string(let id):
            guard !id.isEmpty else { throw TRTCError.invalidConfig }
            params.strRoomId = id
        case .numeric(let id):
            guard id != 0 else { throw TRTCError.invalidConfig }
            params.roomId = id
        }
        params.sdkAppId = sdkAppId
        params.userId = userId
        params.userSig = userSig
        params.privateMapKey = privateMapKey ?? ""
        return params
    }
}

private enum TRTCError: LocalizedError {
    case hostAudio, invalidConfig, alreadyConnected, disconnected, timeout, joinFailed(Int)
    var errorDescription: String? {
        switch self {
        case .hostAudio: "Publish audio through the host TRTC client."
        case .invalidConfig: "TRTC requires valid room credentials and a distinct avatar publisher ID."
        case .alreadyConnected: "The TRTC provider already has a room."
        case .disconnected: "The TRTC room is disconnected."
        case .timeout: "Timed out entering the TRTC room."
        case .joinFailed(let code): "TRTC room entry failed (\(code))."
        }
    }
}

@MainActor public final class TRTCProvider: BaseRTCProvider {
    public override var name: String { "trtc" }

    private var hostPublisher: String?
    private(set) var host: (cloud: TRTCCloud, listener: HostSEIListener)?

    public convenience init(publisherId: String) {
        self.init()
        hostPublisher = publisherId
    }

    func attachHost(_ cloud: TRTCCloud, callbacks: AnimationTrackCallbacks) throws {
        guard room == nil, host == nil else { throw TRTCError.alreadyConnected }
        guard let id = hostPublisher, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TRTCError.invalidConfig
        }
        let listener = HostSEIListener(publisher: id) { [weak self] source, packet in
            guard let self, self.host?.listener === source else { return }
            self.receive(packet)
        }
        installCallbacks(callbacks)
        host = (cloud, listener)
        cloud.addDelegate(listener)
        setConnectionState(.connected)
    }

    private var room: TRTCRoom?
    private var parser = SEIPacketParser()
    // AvatarPlayer creates its callback bridge when subscribing. The parser
    // references it weakly, so the provider owns it for this subscription.
    private var animationCallbacks: AnimationTrackCallbacks?
    private var joining: CheckedContinuation<Void, Error>?
    private var timeout: Task<Void, Never>?
    private let microphone = TRTCMicrophone()

    fileprivate func microphoneFailed(_ room: TRTCRoom) {
        guard self.room === room else { return }
        microphone.stop { room.cloud.stopLocalAudio() }
    }

    public override func connect(_ config: RTCConnectionConfig) async throws {
        guard room == nil, host == nil else { throw TRTCError.alreadyConnected }
        guard let config = config as? TRTCConnectionConfig else { throw TRTCError.invalidConfig }
        let params = try config.parameters()
        try Task.checkCancellation()
        let room = TRTCRoom(provider: self, publisherId: config.publisherId)
        self.room = room
        setConnectionState(.connecting)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard self.room === room else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                joining = continuation
                timeout = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(30)) } catch { return }
                    self?.end(room, error: TRTCError.timeout)
                }
                room.cloud.enterRoom(params, appScene: .videoCall)
            }
        } onCancel: {
            Task { @MainActor in self.end(room, error: CancellationError()) }
        }
    }

    fileprivate func entered(_ room: TRTCRoom, result: Int) {
        guard self.room === room, let joining else { return }
        guard result > 0 else {
            end(room, error: TRTCError.joinFailed(result))
            return
        }
        self.joining = nil
        timeout?.cancel()
        timeout = nil
        setConnectionState(.connected)
        if self.room === room { emit(.connected) }
        joining.resume()
    }

    fileprivate func end(_ room: TRTCRoom, error: Error? = nil, alreadyExited: Bool = false) {
        guard self.room === room else { return }
        self.room = nil
        room.provider = nil
        timeout?.cancel()
        timeout = nil
        let pending = joining
        joining = nil
        microphone.stop { room.cloud.stopLocalAudio() }
        room.cloud.removeDelegate(room)
        if !alreadyExited { room.cloud.exitRoom() }
        TRTCCloud.sharedInstance().destroySubCloud(room.cloud)
        clearSubscription()
        setConnectionState(error == nil ? .disconnected : .failed)
        if self.room == nil, let error { emit(.error(error.localizedDescription)) }
        if self.room == nil { emit(.disconnected) }
        pending?.resume(throwing: error ?? TRTCError.disconnected)
    }

    public override func disconnect() async {
        if let host {
            self.host = nil
            host.cloud.removeDelegate(host.listener)
            clearSubscription()
            setConnectionState(.disconnected)
            return
        }
        guard let room else {
            clearSubscription()
            setConnectionState(.disconnected)
            return
        }
        end(room)
    }

    public override func subscribeAnimationTrack(_ callbacks: AnimationTrackCallbacks) async {
        installCallbacks(callbacks)
    }

    func installCallbacks(_ callbacks: AnimationTrackCallbacks, announce: @escaping (Data) -> Bool) {
        clearSubscription()
        animationCallbacks = callbacks
        parser.attach(callbacks, send: announce, error: { [weak self] in self?.emit(.error($0)) })
        if room?.videoAvailable == true { parser.subscribed() }
    }

    private func installCallbacks(_ callbacks: AnimationTrackCallbacks) {
        installCallbacks(callbacks) { [weak self] data in
            guard let cloud = self?.host?.cloud ?? self?.room?.cloud else { return false }
            return cloud.sendCustomCmdMsg(7, data: data, reliable: true, ordered: true)
        }
    }

    public override func unsubscribeAnimationTrack() async { clearSubscription() }

    private func clearSubscription() {
        parser.detach()
        parser = SEIPacketParser()
        animationCallbacks = nil
    }

    public override func publishAudioTrack() async throws {
        guard host == nil else { throw TRTCError.hostAudio }
        guard connectionState == .connected, let room else { throw TRTCError.disconnected }
        microphone.start { room.cloud.startLocalAudio(.default) }
    }

    public override func unpublishAudioTrack() async {
        microphone.stop { room?.cloud.stopLocalAudio() }
    }

    public override func getNativeClient() -> Any? { host?.cloud ?? room?.cloud }

    // The SDK delivers the custom SEI body directly. Its delegate does not expose
    // the NAL header or a capture timestamp. Accept complete legacy and marked envelopes.
    fileprivate func videoSubscribed(_ source: TRTCRoom) {
        if room === source { parser.subscribed() }
    }

    fileprivate func receive(_ message: Data) {
        parser.subscribed()
        guard (5...1000).contains(message.count), let flags = message.first,
              flags & 0xc0 == 0 || flags == 0x88 else { return }
        let length = message.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 1, as: UInt32.self) }
        let size = Int(UInt32(littleEndian: length))
        guard size == message.count - 5 ||
              (size > 0 && size == message.count - 8 && flags & 9 == 8 &&
               message.suffix(3).elementsEqual([83, 80, 1])) else { return }
        parser.handleSEIPayload(message)
    }
}

/// One delegate and one subcloud per room. Removing the provider on exit also
/// invalidates already queued callbacks without touching the host's main room.
@MainActor final class TRTCRoom: NSObject, @preconcurrency TRTCCloudDelegate {
    weak var provider: TRTCProvider?
    let cloud: TRTCCloud
    let publisherId: String

    init(provider: TRTCProvider, publisherId: String) {
        self.provider = provider
        self.publisherId = publisherId
        self.cloud = TRTCCloud.sharedInstance().createSub()
        super.init()
        cloud.delegateQueue = .main
        cloud.addDelegate(self)
        cloud.setDefaultStreamRecvMode(false, video: false)
    }

    func onEnterRoom(_ result: Int) { provider?.entered(self, result: result) }

    func onExitRoom(_ reason: Int) { provider?.end(self, alreadyExited: true) }

    func onError(_ errCode: TXLiteAVError, errMsg: String?, extInfo: [AnyHashable: Any]?) {
        guard let provider else { return }
        if provider.connectionState == .connecting {
            provider.end(self, error: TRTCError.joinFailed(Int(errCode.rawValue)))
        } else {
            if [-1302, -1317, -1319].contains(Int(errCode.rawValue)) {
                provider.microphoneFailed(self)
            }
            provider.emit(.error(errMsg ?? "TRTC error (\(errCode.rawValue))."))
        }
    }

    func onConnectionLost() {
        if provider?.connectionState == .connected { provider?.setConnectionState(.reconnecting) }
    }

    func onConnectionRecovery() {
        if provider?.connectionState == .reconnecting { provider?.setConnectionState(.connected) }
    }

    private(set) var videoAvailable = false
    func onUserVideoAvailable(_ userId: String, available: Bool) {
        guard provider != nil, userId == publisherId else { return }
        videoAvailable = available
        if available {
            provider?.videoSubscribed(self)
            cloud.startRemoteView(userId, streamType: .big, view: nil)
        } else {
            cloud.stopRemoteView(userId, streamType: .big)
        }
    }

    func onUserAudioAvailable(_ userId: String, available: Bool) {
        guard provider != nil, userId == publisherId else { return }
        cloud.muteRemoteAudio(userId, mute: !available)
    }

    func onRecvSEIMsg(_ userId: String, message: Data) {
        guard userId == publisherId else { return }
        provider?.receive(message)
    }
}

// Commit state before invoking the SDK: startup errors may arrive synchronously.
@MainActor final class TRTCMicrophone {
    private var publishing = false
    func start(_ start: () -> Void) {
        guard !publishing else { return }
        publishing = true
        start()
    }
    func stop(_ stop: () -> Void) {
        guard publishing else { return }
        publishing = false
        stop()
    }
}

extension AvatarPlayer {
    /// Listen to the configured publisher on a host-owned cloud. The host manages media and room membership.
    public func attach(to cloud: TRTCCloud) throws {
        try attachHost { provider, callbacks in
            guard let trtc = provider as? TRTCProvider else { throw AvatarPlayerError.externalEngineUnsupported }
            try trtc.attachHost(cloud, callbacks: callbacks)
        }
    }
}

// A host may deliver delegate calls on its own queue. Never change its queue.
final class HostSEIListener: NSObject, TRTCCloudDelegate, Sendable {
    let publisher: String
    let deliver: @MainActor @Sendable (HostSEIListener, Data) -> Void

    init(publisher: String, deliver: @escaping @MainActor @Sendable (HostSEIListener, Data) -> Void) {
        self.publisher = publisher
        self.deliver = deliver
    }

    func onRecvSEIMsg(_ userId: String, message: Data) {
        guard userId == publisher, (5...1000).contains(message.count) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.deliver(self, message)
        }
    }
}

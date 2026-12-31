import XCTest
@testable import AvatarKitRTC
@testable import AvatarKitTRTC
import TXLiteAVSDK_TRTC

@MainActor final class TRTCProviderTests: XCTestCase {
    private func config(_ room: TRTCConnectionConfig.RoomID) -> TRTCConnectionConfig {
        TRTCConnectionConfig(sdkAppId: 1, roomId: room, userId: "viewer", userSig: "test", publisherId: "avatar")
    }

    func testBorrowedCloudFiltersAndIsolatesReattachment() async throws {
        let cloud = TRTCCloud.sharedInstance().createSub()
        defer { TRTCCloud.sharedInstance().destroySubCloud(cloud) }
        let provider = TRTCProvider(publisherId: "avatar")
        let frames = Frames()
        XCTAssertThrowsError(try TRTCProvider().attachHost(cloud, callbacks: frames))
        try provider.attachHost(cloud, callbacks: frames)
        XCTAssertThrowsError(try provider.attachHost(cloud, callbacks: frames))
        XCTAssertTrue(provider.getNativeClient() as? TRTCCloud === cloud)
        do { try await provider.publishAudioTrack(); XCTFail("Host owns audio") } catch {}
        let old = try XCTUnwrap(provider.host?.listener)
        let body: [UInt8] = [1, 0, 255, 0, 255, 0, 255, 0, 255, 0, 255, 3]
        let packet = Data([2, UInt8(body.count), 0, 0, 0] + body)
        old.onRecvSEIMsg("avatar", message: packet)
        await provider.disconnect()
        XCTAssertNil(provider.getNativeClient())
        try provider.attachHost(cloud, callbacks: frames)
        old.onRecvSEIMsg("avatar", message: packet)
        let current = try XCTUnwrap(provider.host?.listener)
        await Task.detached {
            current.onRecvSEIMsg("other", message: packet)
            current.onRecvSEIMsg("avatar", message: packet)
        }.value
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertEqual(frames.sequences, [1])
        await provider.disconnect()
        XCTAssertEqual(provider.connectionState, .disconnected)
    }

    func testMicrophoneFailureAndStopPermitRetry() {
        let microphone = TRTCMicrophone()
        var starts = 0
        var stops = 0
        microphone.start {
            starts += 1
            microphone.stop { stops += 1 }
        }
        microphone.start { starts += 1 }
        microphone.start { starts += 1 }
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(stops, 1)
        microphone.stop { stops += 1 }
        microphone.stop { stops += 1 }
        XCTAssertEqual(stops, 2)
        microphone.start { starts += 1 }
        XCTAssertEqual(starts, 3)
    }

    func testRoomIDsPreserveTheirNamespace() throws {
        let string = try config(.string("123")).parameters()
        XCTAssertEqual(string.strRoomId, "123")
        XCTAssertEqual(string.roomId, 0)
        let numeric = try config(.numeric(123)).parameters()
        XCTAssertEqual(numeric.roomId, 123)
        XCTAssertThrowsError(try config(.string("")).parameters())
        XCTAssertThrowsError(try config(.numeric(0)).parameters())
    }

    func testSubscriptionOwnsPlayerCallbackBridgeUntilUnsubscribe() async {
        let provider = TRTCProvider()
        weak var bridge: Frames?
        do {
            let callbacks = Frames()
            bridge = callbacks
            await provider.subscribeAnimationTrack(callbacks)
        }
        XCTAssertNotNil(bridge)
        await provider.unsubscribeAnimationTrack()
        XCTAssertNil(bridge)
    }

    func testSpectrumSEI() async throws {
        let provider = TRTCProvider()
        let callbacks = Frames()
        var announcements = [Data]()
        provider.installCallbacks(callbacks) { announcements.append($0); return true }
        let delegate = TRTCRoom(provider: provider, publisherId: "avatar")
        defer {
            delegate.cloud.removeDelegate(delegate)
            TRTCCloud.sharedInstance().destroySubCloud(delegate.cloud)
        }
        let packet = try XCTUnwrap(Data(base64Encoded: "CkAAAAB4nGNnYGDgYDV6wSrEnJiUrHSDlesqqxUHA0ODHQODg73TCVaGUTAKhgHQYkssSyxJLDr7WeI/EAD/AP8hlw9jU1AB"))
        delegate.onRecvSEIMsg("avatar", message: packet.dropLast())
        delegate.onRecvSEIMsg("avatar", message: packet.dropLast() + Data([2]))
        var bad = packet
        bad[7] ^= 1
        delegate.onRecvSEIMsg("avatar", message: bad)
        delegate.onRecvSEIMsg("avatar", message: packet)
        XCTAssertEqual(announcements, [Data("spatius.rx_protocols:1".utf8)])
        XCTAssertEqual(callbacks.sequences, [7])
        XCTAssertEqual(callbacks.payloads.first?.count, 756)
        XCTAssertEqual(callbacks.payloads.first?.first, 8)
        let next = try XCTUnwrap(Data(base64Encoded: "CkAAAAB4nGNgYGDgYDV6wSrEXFFZpXSDlesqqxUHA0ODHQODg73TCVaGUTAKhgHQYkssSyxJLDr7WeI/EAD/AP/Waw+hU1AB"))
        delegate.onRecvSEIMsg("avatar", message: next)
        delegate.onRecvSEIMsg("avatar", message: packet)
        XCTAssertEqual(callbacks.sequences, [7,0])
        for encoded in ["iBMAAAB4nBNglGKuqKxSYgD/AP8HVwG8U1AB", "iBMAAAB4nBNglGKuqKxSYgD/AP8HVwG8U1AB", "iCkAAAB4nBNglmKuqKyykuLi4mIuTkwRZWBosOPi4WLNSCwoqATyHOwBd/oG91NQAQ==", "iBMAAAB4nBNgkmKuqKwyYgD/AP8HfwHNU1AB", "iBMAAAB4nBNgkWJOTEpWYgD/AP8GWwF6U1AB"] {
            delegate.onRecvSEIMsg("avatar", message: try XCTUnwrap(Data(base64Encoded: encoded)))
        }
        XCTAssertEqual(callbacks.updates.map { $0.event }, [4, 7])
        XCTAssertEqual(callbacks.updates.last?.label, "happy")
        XCTAssertEqual(callbacks.updates.last?.strength, 0.75)
        XCTAssertEqual(callbacks.sequences, [7,0])
        await provider.unsubscribeAnimationTrack()
        let rejected = Frames()
        await provider.subscribeAnimationTrack(rejected)
        delegate.onRecvSEIMsg("avatar", message: packet)
        XCTAssertTrue(rejected.sequences.isEmpty)
        await provider.unsubscribeAnimationTrack()
    }

    func testOnlyCompletePublisherPacketsReachThePlayer() async {
        let provider = TRTCProvider()
        let callbacks = Frames()
        await provider.subscribeAnimationTrack(callbacks)
        let delegate = TRTCRoom(provider: provider, publisherId: "avatar")
        defer {
            delegate.cloud.removeDelegate(delegate)
            TRTCCloud.sharedInstance().destroySubCloud(delegate.cloud)
        }
        // Escaped sequence 1, then protobuf bytes 00 00 03. The native SDK
        // already stripped the NAL wrapper, so 03 must survive unchanged.
        let body: [UInt8] = [1, 0, 255, 0, 255, 0, 255, 0, 255, 0, 255, 3]
        let packet = Data([2, UInt8(body.count), 0, 0, 0] + body)
        delegate.onRecvSEIMsg("other", message: packet)
        delegate.onRecvSEIMsg("avatar", message: Data(packet.dropLast()))
        delegate.onRecvSEIMsg("avatar", message: Data([0x80]) + packet.dropFirst())
        XCTAssertTrue(callbacks.payloads.isEmpty)
        delegate.onRecvSEIMsg("avatar", message: packet)
        XCTAssertEqual(callbacks.payloads, [Data([0, 0, 3])])
        XCTAssertEqual(callbacks.sequences, [1])

        await provider.unsubscribeAnimationTrack()
        delegate.onRecvSEIMsg("avatar", message: packet)
        XCTAssertEqual(callbacks.payloads.count, 1)
    }
}

@MainActor private final class Frames: AnimationTrackCallbacks, ConversationReceiver {
    var updates: [Conversation] = []
    func onConversation(_ update: Conversation) { updates.append(update) }
    var payloads: [Data] = []
    var sequences: [Int?] = []
    func onAnimationData(_ protobufData: Data, metadata: AnimationFrameMetadata) {
        payloads.append(protobufData)
        sequences.append(metadata.frameSeq)
    }
    func onTransition(_ protobufData: Data, transitionFrameCount: Int) {}
    func onTransitionEnd(_ protobufData: Data, transitionFrameCount: Int) {}
    func onIdleStart() {}
    func onStreamStats(_ stats: RTCStreamStats) {}
}

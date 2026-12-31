@testable import AvatarKitRTC
import XCTest

final class SpectrumPacketTests: XCTestCase {
    func testDistinguishesContentFromTransition() throws {
        let content = try XCTUnwrap(Data(base64Encoded: "CksAAAAfiwgAAAAAAAL/+////38OVqMXrELMiUnJSjdYua6yWnEwMDTYMTA42DudYGUYBaNgGAAttsSyxJLEorOfJYBJ/j8AUcu75fgCAABTUAE="))
        let cue = try XCTUnwrap(Data(base64Encoded: "GDoAAAB4nONgNXrBKsScmJSsdIOV6yqrFQcDQ4MdA4ODvdMJVoZRMAqGAdBiSyxLLEksOvtZ4j8QAAAMyw9cU1AB"))
        let frame = try XCTUnwrap(SpectrumPacket(content, encoding: .gzip))
        let transition = try XCTUnwrap(SpectrumPacket(cue, encoding: .zlib))
        var header = Data([16,0,0,157,1,42,1,0,1,0])
        XCTAssertEqual(LiveKitMedia.decode(header + content) { _ in XCTFail() }?.message, frame.message)
        header[6] = 2
        XCTAssertNil(LiveKitMedia.decode(header + content) { _ in XCTFail() })
        XCTAssertEqual(frame.sequence, UInt32.max)
        XCTAssertNil(transition.sequence)
        XCTAssertEqual(frame.message, transition.message)
        XCTAssertNil(SpectrumPacket(content, encoding: .zlib))
        XCTAssertNil(SpectrumPacket(content + Data([0]), encoding: .gzip))
        XCTAssertNotNil(SpectrumPacket(content + Data([0]), encoding: .gzip, padded: true))
        XCTAssertNil(SpectrumPacket(content + Data([1]), encoding: .gzip, padded: true))
        XCTAssertNil(SpectrumPacket(content.dropLast() + Data([2]), encoding: .gzip))
        var bad = content
        bad[4] = 255
        XCTAssertNil(SpectrumPacket(bad, encoding: .gzip))
        for size in content.indices { XCTAssertNil(SpectrumPacket(content.prefix(size), encoding: .gzip)) }
    }

    func testMarkerAppliesOnlyOnDelivery() {
        let clock = LiveKitAudioOrigin()
        let packet = Data([3,65,7,0,240,85,1,255,255,255,240])
        clock.observe(opus: packet, source: 1, received: 100)
        XCTAssertNil(clock.read(source: 1, delivered: 99, target: 0))
        XCTAssertEqual(clock.read(source: 1, delivered: 100, target: 0), 0xfffffff0)
        XCTAssertEqual(clock.read(source: 1, delivered: 116, target: 0), 0)
        clock.observe(opus: packet.prefix(6), source: 1, received: 118)
        clock.observe(opus: packet.prefix(7) + Data([0,0,0,10]), source: 1, received: 200)
        clock.observe(opus: packet, source: 1, received: 195)
        XCTAssertNil(clock.read(source: 1, delivered: 199, target: 10))
        XCTAssertEqual(clock.read(source: 1, delivered: 199, target: 9), 83)
        XCTAssertEqual(clock.read(source: 1, delivered: 200, target: 10), 10)
        XCTAssertEqual(clock.read(source: 2, delivered: 201, target: 10), 201)
    }

    @MainActor func testHandshakeDeadlineSurvivesLateAndRepeatedInfo() async throws {
        var errors: [String] = []
        var sends = 0
        let gate = SpectrumHandshake(send: { _ in sends += 1; return true }, error: { errors.append($0) })
        gate.subscribed()
        try await Task.sleep(nanoseconds: 2_700_000_000)
        for _ in 0..<4 { XCTAssertFalse(gate.accept(SpectrumIdle(selected: false))) }
        XCTAssertTrue(errors.isEmpty)
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(errors.count, 1)
        XCTAssertEqual(sends, 1)
        XCTAssertFalse(gate.accept(SpectrumIdle(selected: true)))
    }

    @MainActor func testSelectedSubscriptionRejectsLegacyAndForeignIdentity() {
        var sends = 0
        let gate = SpectrumHandshake(send: { _ in sends += 1; return true }, error: { XCTFail($0) })
        XCTAssertTrue(gate.accept(SpectrumIdle(selected: true, connection: "a")))
        XCTAssertFalse(gate.allowLegacy())
        XCTAssertFalse(gate.accept(SpectrumIdle(selected: true, connection: "b")))
        XCTAssertTrue(gate.accept(SpectrumIdle(selected: true, connection: "a")))
        XCTAssertEqual(sends, 1)
        gate.close()
        XCTAssertFalse(gate.accept(SpectrumIdle(selected: true)))
    }
}

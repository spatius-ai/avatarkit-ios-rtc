import XCTest
@testable import AvatarKitRTC

final class AgoraSpectrumTests: XCTestCase {
    func testEscapedSizeAndSpectrumFraming() {
        for size in [3, 300] {
            let body = Data(repeating: 42, count: size) + Data([83, 80, 1])
            let packet = Data([10, UInt8(truncatingIfNeeded: size), UInt8(size >> 8), 0, 0]) + body
            let wire = Data([10, UInt8(truncatingIfNeeded: size), UInt8(size >> 8), 0, 3, 0]) + body
            let escaped = size < 256 ? wire : packet
            let length = Data(repeating: 255, count: escaped.count / 255) + Data([UInt8(escaped.count % 255)])
            let nal = Data([78, 1, 101]) + length + escaped + Data([128])
            let prefix = Data([0, 0, 0, 1])
            XCTAssertEqual(H264SEIExtractor.extractUserDataPayloads(from: prefix + nal + prefix + Data([1, 8])), [packet])
            XCTAssertEqual(H264SEIExtractor.parseSEINALU(Data([6, 101]) + length + escaped), [packet])
            XCTAssertTrue(H264SEIExtractor.parseSEINALU(nal.dropLast()).isEmpty)
            XCTAssertTrue(H264SEIExtractor.parseSEINALU(Data([78, 1, 5]) + nal.dropFirst(3)).isEmpty)
            XCTAssertTrue(H264SEIExtractor.parseSEINALU(nal.dropLast(2) + Data([2,128])).isEmpty)
        }
        XCTAssertEqual(H264SEIExtractor.parseSEINALU(Data([6, 5, 2, 3, 4, 128])), [Data([3,4])])
    }
}

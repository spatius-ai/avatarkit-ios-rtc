@testable import AvatarKitRTC
import Foundation

enum LiveKitMedia {
    static func decode(_ frame: Data, idle: (SpectrumIdle) -> Void) -> SpectrumPacket? {
        guard (15...65536).contains(frame.count), let tag = frame.first, tag & 1 == 0,
              frame.dropFirst(3).starts(with: [157, 1, 42, 1, 0, 1, 0]) else { return nil }
        let body = Data(frame.dropFirst(10))
        if body[0] == 1 {
            let size = body[1...4].reversed().reduce(0) { ($0 << 8) | Int($1) }
            if size > 0, size <= body.count - 5, let info = try? SpectrumIdle.read(body, size: size) {
                idle(info)
            }
            return nil
        }
        guard body[0] & 0xc0 == 0 else { return nil }
        return SpectrumPacket(body, encoding: .gzip, padded: true)
    }
}

/// One per subscription. Reading a marker never advances the audio delivery clock.
final class LiveKitAudioOrigin: @unchecked Sendable {
    private struct Marker {
        let source, received, original: UInt32
    }
    private let lock = NSLock()
    private var pending: Marker?
    private var applied: Marker?

    func observe(opus: Data, source: UInt32, received: UInt32) {
        guard opus.count >= 10, let first = opus.first, first & 3 == 3,
              opus.dropFirst().starts(with: [65, 7]), opus.suffix(7).starts(with: [240, 85, 1]) else { return }
        let original = opus.suffix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        lock.lock()
        defer { lock.unlock() }
        if let last = pending ?? applied, last.source == source, Int32(bitPattern: original &- last.original) <= 0 { return }
        pending = Marker(source: source, received: received, original: original)
    }

    func read(source: UInt32, delivered: UInt32, target: UInt32) -> UInt32? {
        lock.lock()
        defer { lock.unlock() }
        if applied?.source != source { applied = nil }
        if let next = pending, next.source == source {
            if Int32(bitPattern: delivered &- next.received) >= 0 {
                applied = next
                pending = nil
            } else if Int32(bitPattern: target &- next.original) >= 0 {
                return nil
            }
        }
        guard let applied else { return delivered }
        return delivered &- applied.received &+ applied.original
    }
}

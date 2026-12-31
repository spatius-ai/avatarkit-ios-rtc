import Foundation
import Compression

/// Parses our wire-format SEI payload (post-NAL, post-EBSP-strip) into typed
/// animation events and dispatches them through `AnimationTrackCallbacks`.
///
/// Wire format (must match egress server `animation_track.go` and the web
/// `SEIExtractor` constants):
/// ```
/// [1B flags][4B msgLen (LE)][payload of length msgLen]
/// ```
/// Packet flags:
/// - 0x01 Idle (no payload)
/// - 0x02 Start (first frame of a session)
/// - 0x04 End   (last frame)
/// - 0x08 Gzipped (payload is zlib `deflate`)
/// - 0x10 Transition     (idle -> animation)
/// - 0x20 TransitionEnd  (animation -> idle)
///
/// For normal animation frames the decompressed payload is
/// `[4B frameSeq][protobuf bytes]`. Transition frames have no frameSeq prefix.
@_spi(TRTC) @MainActor public final class SEIPacketParser {
    private struct Flag {
        static let idle: UInt8 = 0x01
        static let start: UInt8 = 0x02
        static let end: UInt8 = 0x04
        static let gzipped: UInt8 = 0x08
        static let transition: UInt8 = 0x10
        static let transitionEnd: UInt8 = 0x20
    }

    private static let headerSize = 5
    private static let frameSeqSize = 4
    private static let defaultTransitionStartFrames = 8
    private static let defaultTransitionEndFrames = 40

    private weak var callbacks: AnimationTrackCallbacks?

    // Session tracking
    private var lastRevision: UInt64?
    private var activeRequest: String?
    private var retiredRequests = Set<String>()
    private var lastWasIdle = true
    private var isInStartTransition = false
    private var isInEndTransition = false

    /// Capture time of the newest non-idle packet seen, for the staleness check.
    private var lastPacketCaptureTimeMs: Int64 = 0

    // Diagnostics
    private var didLogFirstPayload = false
    private var didLogFirstAnimationFrame = false
    private var didLogFirstTransition = false
    private var didLogFirstIdle = false

    // Stream stats
    private var totalFrameCount = 0
    private var intervalFrameCount = 0
    private var lastStatsTime: TimeInterval = 0
    private var statsTask: Task<Void, Never>?

    private let logger = RTCLogger("SEIPacketParser")

    public init() {}

    private var handshake: SpectrumHandshake?

    public func subscribed() { handshake?.subscribed() }

    public func attach(_ callbacks: AnimationTrackCallbacks) {
        attach(callbacks, send: { _ in false }, error: { [weak self] reason in self?.logger.warn(reason) })
    }

    public func attach(_ callbacks: AnimationTrackCallbacks, send: @escaping (Data) -> Bool,
                       error: @escaping (String) -> Void) {
        detach()
        handshake = SpectrumHandshake(send: send, error: error)
        self.callbacks = callbacks
        lastStatsTime = Date().timeIntervalSince1970
        startStatsTimer()
    }

    public func detach() {
        handshake?.close()
        handshake = nil
        lastRevision = nil
        activeRequest = nil
        retiredRequests.removeAll()
        statsTask?.cancel()
        statsTask = nil
        lastPacketCaptureTimeMs = 0
        callbacks = nil
        lastWasIdle = true
        isInStartTransition = false
        isInEndTransition = false
    }

    /// Feed a raw SEI user_data payload (already past NAL header + payloadType
    /// + payloadSize, EBSP-stripped). Multiple payloads from the same frame
    /// can be fed back-to-back.
    ///
    /// - Parameter captureTimeMs: when the server produced this frame, from the
    ///   encoded-frame info. Advances with the send order, so it is what tells a
    ///   genuinely-final idle packet from one that merely arrived late. Zero
    ///   when unavailable, which disables that check rather than misapplying it.
    public func handleSEIPayload(_ payload: Data, captureTimeMs: Int64 = 0) {
        guard let callbacks else { return }
        subscribed()
        totalFrameCount += 1
        intervalFrameCount += 1

        guard payload.count >= Self.headerSize else {
            logger.warn("SEI payload too short: \(payload.count)")
            return
        }

        let flags = payload[payload.startIndex]
        let msgLen = readUInt32LE(payload, offset: 1)

        if !didLogFirstPayload {
            didLogFirstPayload = true
            let preview = payload.prefix(16).map { String(format: "%02x", $0) }.joined(separator: " ")
            logger.info("First SEI payload bytes=\(payload.count) flags=0x\(String(format: "%02x", flags)) msgLen=\(msgLen) head=\(preview)")
        }

        let isIdle = (flags & Flag.idle) != 0
        if isIdle && msgLen > 0 {
            if captureTimeMs > 0 && captureTimeMs < lastPacketCaptureTimeMs { return }
            guard let info = try? SpectrumIdle.read(payload, size: Int(msgLen)),
                  handshake?.accept(info) == true else { return }
        }
        if msgLen == 0 && (!isIdle || handshake?.allowLegacy() != true) { return }
        if isIdle {
            if !didLogFirstIdle {
                didLogFirstIdle = true
                logger.info("First idle packet flags=0x\(String(format: "%02x", flags)) msgLen=\(msgLen)")
            }
            // An idle packet older than the newest packet already seen was sent
            // before that one and merely arrived after it. The server's send
            // order is fixed — idle, round, idle — so a genuine return to idle
            // can never carry an earlier capture time than the round it ends.
            // Acting on it would close a round that is still being delivered,
            // resetting tracking and restarting the jitter buffer mid-speech.
            //
            // Only idle is filtered this way: it is the one packet type whose
            // meaning is "everything before this is over", so a stale one is
            // actively harmful rather than merely redundant. It also carries no
            // animation data and takes no part in ALR, so dropping it leaves no
            // gap behind.
            if captureTimeMs > 0,
               lastPacketCaptureTimeMs > 0,
               captureTimeMs < lastPacketCaptureTimeMs {
                return
            }

            if !lastWasIdle {
                lastWasIdle = true
                isInStartTransition = false
                isInEndTransition = false
                callbacks.onIdleStart()
            }
            return
        }

        let isTransition = (flags & Flag.transition) != 0
        let isTransitionEnd = (flags & Flag.transitionEnd) != 0
        let isStart = (flags & Flag.start) != 0
        let isEnd = (flags & Flag.end) != 0

        guard Int(msgLen) <= payload.count - Self.headerSize, (flags & 0xc0 == 0 || flags == 0x88) else { return }
        let end = Self.headerSize + Int(msgLen)
        let frameSeq: Int?
        let protobufData: Data
        let marked = payload.dropFirst(end).contains(where: { $0 != 0 })
        if !marked && flags & 128 != 0 { return }
        if marked {
            guard let packet = SpectrumPacket(payload, encoding: .zlib, padded: true, escaped: true) else { return }
            guard handshake?.accept(SpectrumIdle(selected: true)) == true else { return }
            frameSeq = packet.sequence.map { Int($0) }
            protobufData = packet.message
            let update: Conversation?
            if flags == 0x88 {
                guard let parsed = try? SpectrumIdle.conversation(protobufData) else { return }
                update = parsed
            } else { update = nil }
            if let request = update?.request ?? SpectrumIdle.motionRequest(protobufData), request != activeRequest {
                guard !retiredRequests.contains(request) else { return }
                if let activeRequest { retiredRequests.insert(activeRequest) }
                activeRequest = request
                lastRevision = nil
                lastWasIdle = true
                isInStartTransition = false
                isInEndTransition = false
            }
            if let update {
                if let lastRevision, update.revision <= lastRevision { return }
                lastRevision = update.revision
                (callbacks as? ConversationReceiver)?.onConversation(update)
                return
            }
        } else {
            let raw = unescapeZeroBytes(Data(payload.dropFirst(Self.headerSize).prefix(Int(msgLen))))
            guard let body = (flags & Flag.gzipped) != 0 ? inflateZlib(raw) : raw else { return }
            if isTransition || isTransitionEnd {
                frameSeq = nil
                protobufData = body
            } else {
                guard body.count > Self.frameSeqSize else { return }
                frameSeq = Int(readUInt32LE(body, offset: 0))
                protobufData = Data(body.dropFirst(Self.frameSeqSize))
            }
        }
        guard !protobufData.isEmpty, marked || handshake?.allowLegacy() == true else { return }
        lastPacketCaptureTimeMs = max(lastPacketCaptureTimeMs, captureTimeMs)

        if isTransition {
            if !didLogFirstTransition {
                didLogFirstTransition = true
                logger.info("First transition frame protobuf=\(protobufData.count)")
            }
            if !isInStartTransition {
                isInStartTransition = true
                isInEndTransition = false
                callbacks.onTransition(protobufData, transitionFrameCount: Self.defaultTransitionStartFrames)
            }
            return
        }

        if isTransitionEnd {
            if !isInEndTransition {
                isInEndTransition = true
                isInStartTransition = false
                callbacks.onTransitionEnd(protobufData, transitionFrameCount: Self.defaultTransitionEndFrames)
            }
            return
        }

        // Normal animation frame
        //
        // The transition latches are deliberately left alone here. Clearing
        // them treated "a stream frame arrived" as "the transition is over",
        // which holds only while packets arrive in the order they were sent.
        // Reordered, a round comes through as T . T . T — and every transition
        // packet after the first would find the latch cleared and be emitted as
        // another round start, resetting tracking and restarting the jitter
        // buffer at a single frame each time. What ends a round is the
        // transition-end packet, or idle — both of which reset these.

        let isFirstFrame = lastWasIdle || isStart
        lastWasIdle = false
        if isFirstFrame {
            callbacks.onSessionStart()
        }

        let meta = AnimationFrameMetadata(
            frameSeq: frameSeq,
            isStart: isFirstFrame,
            isEnd: isEnd,
            isIdle: false,
            isRecovered: false  // Agora handles reliability internally
        )
        if !didLogFirstAnimationFrame {
            didLogFirstAnimationFrame = true
            logger.info("First animation frame seq=\(frameSeq.map(String.init) ?? "nil") protobuf=\(protobufData.count)")
        }
        callbacks.onAnimationData(protobufData, metadata: meta)

        if isEnd {
            callbacks.onSessionEnd()
        }
    }

    // MARK: - Stats

    private func startStatsTimer() {
        guard statsTask == nil else { return }
        statsTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                self?.reportStats()
            }
        }
    }

    private func reportStats() {
        guard let callbacks else { return }
        let now = Date().timeIntervalSince1970
        let elapsed = now - lastStatsTime
        guard elapsed > 0 else { return }
        let fps = Double(intervalFrameCount) / elapsed
        let stats = RTCStreamStats(
            framesPerSec: (fps * 10).rounded() / 10,
            totalFrames: totalFrameCount,
            framesSent: totalFrameCount,
            framesLost: 0,
            framesRecovered: 0,
            framesDropped: 0,
            framesOutOfOrder: 0,
            framesDuplicate: 0,
            lastRenderedSeq: -1
        )
        callbacks.onStreamStats(stats)
        intervalFrameCount = 0
        lastStatsTime = now
    }

    // MARK: - Helpers

    /// Reverse the server-side zero-byte escaping: 00 FF -> 00, FF FF -> FF.
    /// Mirrors web SEIExtractor.unescapeZeroBytes.
    private func unescapeZeroBytes(_ data: Data) -> Data {
        guard !data.isEmpty else { return data }
        var out = Data()
        out.reserveCapacity(data.count)
        let bytes = [UInt8](data)
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if i + 1 < bytes.count {
                let n = bytes[i + 1]
                if b == 0x00 && n == 0xFF {
                    out.append(0x00); i += 2; continue
                }
                if b == 0xFF && n == 0xFF {
                    out.append(0xFF); i += 2; continue
                }
            }
            out.append(b)
            i += 1
        }
        return out
    }

    private func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        let i0 = data.startIndex + offset
        return UInt32(data[i0])
            | (UInt32(data[i0 + 1]) << 8)
            | (UInt32(data[i0 + 2]) << 16)
            | (UInt32(data[i0 + 3]) << 24)
    }

    /// Inflate a zlib (deflate) stream — server uses deflate (not gzip) to
    /// avoid H.264 emulation-prevention issues with gzip's mtime field.
    private func inflateZlib(_ data: Data) -> Data? {
        // ZLIB_DECODE uses the raw deflate decoder; zlib header (2 bytes) is
        // stripped manually first.
        guard data.count >= 2 else { return nil }
        let raw = Data(data[(data.startIndex + 2)...])
        return inflateRawDeflate(raw)
    }

    private func inflateRawDeflate(_ data: Data) -> Data? {
        let capacityMultiplier = 16
        var dstSize = min(65537, max(64, data.count * capacityMultiplier))
        for _ in 0..<4 {
            var out = Data(count: dstSize)
            let written = out.withUnsafeMutableBytes { (outBuf: UnsafeMutableRawBufferPointer) -> Int in
                data.withUnsafeBytes { (inBuf: UnsafeRawBufferPointer) -> Int in
                    guard let outBase = outBuf.bindMemory(to: UInt8.self).baseAddress,
                          let inBase = inBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return compression_decode_buffer(outBase, dstSize, inBase, data.count, nil, COMPRESSION_ZLIB)
                }
            }
            if written > 0 && written < dstSize {
                out.removeSubrange(written..<out.count)
                return out
            }
            if written == dstSize {
                // Possibly truncated — grow and retry.
                if dstSize == 65537 { return nil }
                dstSize = min(65537, dstSize * 4)
                continue
            }
            return nil
        }
        return nil
    }
}

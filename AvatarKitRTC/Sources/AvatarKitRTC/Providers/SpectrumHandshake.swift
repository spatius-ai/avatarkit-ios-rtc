import Foundation

@MainActor final class SpectrumHandshake {
    private let send: (Data) -> Bool
    private let error: (String) -> Void
    private var owner: SpectrumIdle?
    private var pending: Task<Void, Never>?
    private var selected = false
    private var stopped = false

    init(send: @escaping (Data) -> Bool, error: @escaping (String) -> Void) {
        self.send = send
        self.error = error
    }

    private var timeout: Task<Void, Never>?
    private var started = false

    func subscribed() {
        guard !stopped, !selected, timeout == nil else { return }
        timeout = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 3_000_000_000) }
            catch { return }
            guard let self, !self.selected else { return }
            self.fail("Avatar protocol negotiation timed out")
        }
    }

    func allowLegacy() -> Bool {
        guard !started, !stopped else { return false }
        timeout?.cancel()
        return true
    }

    func close() {
        timeout?.cancel()
        timeout = nil
        stopped = true
        pending?.cancel()
        pending = nil
    }

    private func fail(_ reason: String) {
        guard !stopped else { return }
        close()
        error(reason)
    }

    func accept(_ info: SpectrumIdle) -> Bool {
        guard !stopped else { return false }
        if info.connection != nil || info.avatar != nil {
            if let id = owner?.connection, id != info.connection { return false }
            if let id = owner?.avatar, id != info.avatar { return false }
            owner = info
        }
        if info.unsupported { fail("Unsupported avatar protocol"); return false }
        if info.selected {
            selected = true
            timeout?.cancel()
            pending?.cancel()
        } else if !started {
            if timeout?.isCancelled == true { timeout = nil }
            subscribed()
        }
        if !started {
            started = true
            announce(1)
        }
        return info.selected && !stopped
    }

    private func announce(_ attempt: Int) {
        let sent = send(Data("spatius.rx_protocols:1".utf8))
        guard !stopped else { return }
        if !sent && (selected || attempt == 3) {
            fail("Avatar protocol announcement failed")
            return
        }
        guard !selected, attempt < 3 else { return }
        pending = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 500_000_000) }
            catch { return }
            guard let self, !self.stopped, !self.selected else { return }
            self.announce(attempt + 1)
        }
    }
}

struct SpectrumIdle {
    var selected: Bool
    var unsupported = false
    var connection: String?
    var avatar: String?

    private enum Invalid: Error { case packet }
    private struct Reader {
        var bytes: Data
        mutating func revision() throws -> UInt64 {
            var value: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard let b = bytes.popFirst(), shift < 63 || b <= 1 else { throw Invalid.packet }
                value |= UInt64(b & 127) << shift
                if b < 128 { return value }
            }
            throw Invalid.packet
        }

        mutating func fields(_ read: (inout Reader, UInt32) throws -> Bool) throws {
            while !bytes.isEmpty {
                let tag = try number()
                guard tag >= 8 else { throw Invalid.packet }
                if try read(&self, tag) { continue }
                switch tag & 7 {
                case 0: _ = try revision()
                case 1: _ = try take(8)
                case 2: _ = try slice()
                case 5: _ = try take(4)
                default: throw Invalid.packet
                }
            }
        }
        mutating func number() throws -> UInt32 {
            var result: UInt32 = 0
            for shift in stride(from: 0, through: 28, by: 7) {
                guard let b = bytes.popFirst(), shift < 28 || b <= 15 else { throw Invalid.packet }
                result |= UInt32(b & 127) << shift
                if b < 128 {
                    guard shift == 0 || b != 0 else { throw Invalid.packet }
                    return result
                }
            }
            throw Invalid.packet
        }
        mutating func version() throws -> UInt32 {
            let v = try number()
            guard v > 0 else { throw Invalid.packet }
            return v
        }
        mutating func take(_ count: Int) throws -> Data {
            guard count <= bytes.count else { throw Invalid.packet }
            defer { bytes = bytes.dropFirst(count) }
            return bytes.prefix(count)
        }
        mutating func slice() throws -> Data {
            let count = try number()
            return try take(Int(count))
        }
        mutating func text() throws -> String {
            guard let s = String(data: try slice(), encoding: .utf8) else { throw Invalid.packet }
            return s
        }
    }
    static func motionRequest(_ data: Data) -> String? {
        func field(_ data: Data, _ index: UInt32) throws -> Data? {
            var r = Reader(bytes: data)
            var result: Data?
            while !r.bytes.isEmpty {
                let tag = try r.number()
                guard tag >= 8 else { throw Invalid.packet }
                switch tag & 7 {
                case 0: _ = try r.number()
                case 1: _ = try r.take(8)
                case 2:
                    let value = try r.slice()
                    if tag >> 3 == index { result = value }
                case 5: _ = try r.take(4)
                default: throw Invalid.packet
                }
            }
            return result
        }
        guard let motion = try? field(data, 6), let bytes = try? field(motion, 2),
              !bytes.isEmpty else { return nil }
        return String(data: bytes, encoding: .utf8)
    }

    static func read(_ data: Data, size: Int) throws -> Self {
        guard data.first == 1, size > 0, size <= data.count - 5,
              data.dropFirst(5+size).allSatisfy({ $0 == 0 }) else { throw Invalid.packet }
        var r = Reader(bytes: data.dropFirst(5).prefix(size))
        var versions = Set<UInt32>()
        var selected: UInt32?
        var rejected = false
        var connection: String?
        var avatar: String?
        while !r.bytes.isEmpty {
            let tag = try r.number()
            switch tag {
            case 8: versions.insert(try r.version())
            case 10:
                var packed = Reader(bytes: try r.slice())
                while !packed.bytes.isEmpty { versions.insert(try packed.version()) }
            case 16 where selected == nil: selected = try r.version()
            case 24: rejected = try r.number() != 0 || rejected
            case 34: connection = try r.text()
            case 42: avatar = try r.text()
            default:
                guard tag >= 48 else { throw Invalid.packet }
                switch tag & 7 {
                case 0: _ = try r.number()
                case 1: _ = try r.take(8)
                case 2: _ = try r.slice()
                case 5: _ = try r.take(4)
                default: throw Invalid.packet
                }
            }
        }
        guard !versions.isEmpty else { throw Invalid.packet }
        return Self(selected: selected == 1,
                    unsupported: rejected || !versions.contains(1) || (selected != nil && selected != 1),
                    connection: connection, avatar: avatar)
    }
}

struct Conversation {
    var request = ""
    var revision: UInt64 = 0
    var event: UInt32 = 0
    var label = ""
    var strength: Float = -1
}

@MainActor protocol ConversationReceiver: AnyObject {
    func onConversation(_ update: Conversation)
}

extension SpectrumIdle {
    static func conversation(_ data: Data) throws -> Conversation {
        var value = Conversation()
        var reader = Reader(bytes: data)
        try reader.fields { r, tag in
            switch tag {
            case 16: value.revision = try r.revision()
            case 26: value.request = try r.text()
            case 34, 42, 50, 58:
                value.event = tag >> 3
                value.label = ""
                value.strength = -1
                var payload = Reader(bytes: try r.slice())
                guard value.event == 5 || value.event == 7 else { return true }
                try payload.fields { list, key in
                    guard key == 10 else { return false }
                    var item = Reader(bytes: try list.slice())
                    var label = ""
                    var strength: Float = 0
                    try item.fields { expression, field in
                        switch field {
                        case 10: label = try expression.text()
                        case 21:
                            let bits = try expression.take(4).reversed().reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                            strength = Float(bitPattern: bits)
                        default: return false
                        }
                        return true
                    }
                    if !label.isEmpty, (0...1).contains(strength), strength > value.strength {
                        value.strength = strength
                        value.label = label
                    }
                    return true
                }
            default: return false
            }
            return true
        }
        guard !value.request.isEmpty, value.event != 0 else { throw Invalid.packet }
        return value
    }
}

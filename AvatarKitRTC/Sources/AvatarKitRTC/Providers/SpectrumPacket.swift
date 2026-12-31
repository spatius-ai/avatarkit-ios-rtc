import Foundation
import zlib

/// P1 motion after VP8 or SEI extraction. Idle negotiation is not a motion packet.
struct SpectrumPacket {
    enum Encoding { case gzip, zlib }
    let flags: UInt8
    let sequence: UInt32?
    let message: Data

    init?(_ packet: Data, encoding: Encoding, padded: Bool = false, escaped: Bool = false) {
        guard packet.count >= 9, let flags = packet.first, flags & 9 == 8 else { return nil }
        let length = Int(Self.u32(packet.dropFirst()))
        guard length > 0, length <= packet.count - 8 else { return nil }
        let trailer = packet.dropFirst(5 + length)
        guard trailer.starts(with: [83, 80, 1]),
              trailer.count == 3 || (padded && trailer.dropFirst(3).allSatisfy({ $0 == 0 })),
              let body = Self.body(packet.dropFirst(5).prefix(length), escaped),
              let raw = Self.decompress(body, encoding),
              !raw.isEmpty else { return nil }
        self.flags = flags
        if flags & 0xb0 != 0 {
            sequence = nil
            message = raw
        } else {
            guard raw.count > 4 else { return nil }
            sequence = Self.u32(raw)
            message = Data(raw.dropFirst(4))
        }
    }

    private static func body(_ bytes: Data, _ escaped: Bool) -> Data? {
        guard escaped else { return bytes }
        var result = Data(capacity: bytes.count)
        var cursor = bytes.makeIterator()
        while let byte = cursor.next() {
            result.append(byte)
            if (byte == 0 || byte == 255) && cursor.next() != 255 { return nil }
        }
        return result
    }

    private static func u32(_ bytes: Data) -> UInt32 {
        bytes.prefix(4).reversed().reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    private static func decompress(_ data: Data, _ encoding: Encoding) -> Data? {
        var stream = z_stream()
        let bits: Int32 = encoding == .gzip ? 31 : 15
        guard inflateInit2_(&stream, bits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
        else { return nil }
        defer { inflateEnd(&stream) }
        return data.withUnsafeBytes { (input: UnsafeRawBufferPointer) -> Data? in
            stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
            stream.avail_in = UInt32(input.count)
            var result = Data()
            var chunk = [UInt8](repeating: 0, count: 2048)
            while true {
                let status = chunk.withUnsafeMutableBufferPointer { buffer -> Int32 in
                    stream.next_out = buffer.baseAddress
                    stream.avail_out = UInt32(buffer.count)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                guard status == Z_OK || status == Z_STREAM_END, stream.total_out <= 65536 else { return nil }
                result.append(contentsOf: chunk.prefix(chunk.count - Int(stream.avail_out)))
                if status == Z_STREAM_END { return stream.avail_in == 0 ? result : nil }
            }
        }
    }
}

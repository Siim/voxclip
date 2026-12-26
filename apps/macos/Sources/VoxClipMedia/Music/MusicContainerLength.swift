import Foundation

/// What a WAV or AIFF header promises against what the file holds. CoreAudio reads a cut-off WAV quietly as a shorter
/// one, so the header is read here. Chunk headers are skipped with seeks (any amount of metadata before the audio), and a
/// length is claimed only for uncompressed PCM, in whole frames; anything else is `unknown`.
enum ContainerLength {
    enum Status: Equatable {
        case complete
        case cutOff(promisedSeconds: Double, heldSeconds: Double)
        case unknown
    }

    /// At most this many chunks are looked at.
    static let chunkLimit = 512

    /// `size` bytes, read with `bytes(offset, count)` (the reader's own open file, so nothing here can wait on a pipe).
    static func check(size: UInt64, bytes: (UInt64, Int) -> [UInt8]?) -> Status {
        guard size >= 12 else { return .unknown }
        func read(_ offset: UInt64, _ count: Int) -> [UInt8]? {
            guard offset <= size, count >= 0, let data = bytes(offset, count), data.count == count else { return nil }
            return data
        }
        guard let head = read(0, 12) else { return .unknown }
        func tag(_ bytes: [UInt8], _ at: Int) -> String { String(decoding: bytes[at..<(at + 4)], as: UTF8.self) }
        func le32(_ bytes: [UInt8], _ at: Int) -> UInt64 { (0..<4).reduce(UInt64(0)) { $0 | UInt64(bytes[at + $1]) << (8 * UInt64($1)) } }
        func le16(_ bytes: [UInt8], _ at: Int) -> UInt64 { UInt64(bytes[at]) | UInt64(bytes[at + 1]) << 8 }
        func be32(_ bytes: [UInt8], _ at: Int) -> UInt64 { (0..<4).reduce(UInt64(0)) { $0 << 8 | UInt64(bytes[at + $1]) } }
        func be16(_ bytes: [UInt8], _ at: Int) -> UInt64 { UInt64(bytes[at]) << 8 | UInt64(bytes[at + 1]) }
        let riff = tag(head, 0) == "RIFF" && tag(head, 8) == "WAVE"
        let form = tag(head, 0) == "FORM" && (tag(head, 8) == "AIFF" || tag(head, 8) == "AIFC")
        guard riff || form else { return .unknown }

        var rate = 0.0, frameBytes: UInt64 = 0, promisedFrames: UInt64?, pcm = false, sawFormat = false
        var dataStart: UInt64?, dataLength: UInt64 = 0
        var offset: UInt64 = 12
        for _ in 0..<chunkLimit {
            guard offset + 8 <= size, let header = read(offset, 8) else { break }
            let id = tag(header, 0), length = riff ? le32(header, 4) : be32(header, 4)
            if riff, id == "fmt ", length >= 16, let body = read(offset + 8, Int(min(length, 40))) {
                var format = le16(body, 0)
                if format == 0xFFFE, body.count >= 26 { format = le16(body, 24) }
                pcm = format == 1 || format == 3
                rate = Double(le32(body, 4)); frameBytes = le16(body, 12); sawFormat = true
            } else if form, id == "COMM", length >= 18, let body = read(offset + 8, Int(min(length, 22))) {
                let channels = be16(body, 0), bits = be16(body, 6)
                promisedFrames = be32(body, 2)
                rate = extended(Array(body[8..<18]))
                frameBytes = channels * ((bits + 7) / 8)
                if tag(head, 8) == "AIFC" {
                    let compression = body.count >= 22 ? tag(body, 18) : ""
                    pcm = ["NONE", "sowt", "twos", "fl32", "FL32", "fl64", "FL64"].contains(compression)
                } else {
                    pcm = true
                }
                sawFormat = true
            } else if riff, id == "data" {
                dataStart = offset + 8; dataLength = length
            } else if form, id == "SSND", let body = read(offset + 8, 8) {
                let skip = be32(body, 0)
                dataStart = offset + 16 + skip; dataLength = length >= 8 + skip ? length - 8 - skip : 0
            }
            if sawFormat, dataStart != nil { break }
            offset += 8 + length + (length & 1)
        }
        guard sawFormat, pcm, rate > 0, frameBytes > 0, let start = dataStart, length32(dataLength, riff) else { return .unknown }
        let promised = promisedFrames ?? dataLength / frameBytes
        let held = (size > start ? min(size - start, riff ? dataLength : size - start) : 0) / frameBytes
        return held < promised ? .cutOff(promisedSeconds: Double(promised) / rate, heldSeconds: Double(held) / rate) : .complete
    }

    /// A streaming WAV writes 0xFFFFFFFF (or 0) as the data length: it promises nothing.
    static func length32(_ length: UInt64, _ riff: Bool) -> Bool { !riff || (length != 0xFFFF_FFFF && length != 0) }

    /// An 80-bit IEEE 754 extended number (AIFF's sample rate).
    static func extended(_ bytes: [UInt8]) -> Double {
        guard bytes.count == 10 else { return 0 }
        let exponent = Int(UInt16(bytes[0] & 0x7F) << 8 | UInt16(bytes[1]))
        var mantissa: UInt64 = 0
        for index in 2..<10 { mantissa = mantissa << 8 | UInt64(bytes[index]) }
        guard mantissa != 0 else { return 0 }
        let value = Double(mantissa) * pow(2, Double(exponent - 16_383 - 63))
        return bytes[0] & 0x80 != 0 ? -value : value
    }
}

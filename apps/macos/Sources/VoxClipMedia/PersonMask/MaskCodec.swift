import Compression
import CoreVideo
import Foundation

/// Packs one 8-bit mask losslessly: each row minus the row above (masks are flat with smooth edges, so most bytes
/// become zero), then LZFSE. Exact, so a stored mask is the mask that was made.
public enum MaskCodec {
    public enum Filter: UInt8, Sendable, CaseIterable { case none = 0, up = 1, left = 2 }

    public static let algorithm = COMPRESSION_LZFSE

    /// The most bytes one packed mask of `pixels` pixels can take; anything longer is not a mask.
    public static func maxSize(pixels: Int) -> Int { 1 + pixels + pixels / 16 + 1024 }

    /// Nil when the packer fails (it never returns a partial mask).
    public static func encode(_ buffer: CVPixelBuffer, filter: Filter = .up, algorithm: compression_algorithm = algorithm) -> Data? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        return encode(UnsafeBufferPointer(start: base, count: stride * height), width: width, height: height, stride: stride,
                      filter: filter, algorithm: algorithm)
    }

    public static func encode(_ pixels: UnsafeBufferPointer<UInt8>, width: Int, height: Int, stride: Int,
                              filter: Filter = .up, algorithm: compression_algorithm = algorithm) -> Data? {
        let count = width * height
        var filtered = [UInt8](repeating: 0, count: count)
        filtered.withUnsafeMutableBufferPointer { out in
            for y in 0..<height {
                let row = pixels.baseAddress! + y * stride
                let above = y > 0 ? pixels.baseAddress! + (y - 1) * stride : nil
                let o = out.baseAddress! + y * width
                switch filter {
                case .none: memcpy(o, row, width)
                case .up:
                    if let above { Self.combine(row, above, into: o, count: width, subtract: true) } else { memcpy(o, row, width) }
                case .left:
                    o[0] = row[0]
                    for x in 1..<max(1, width) { o[x] = row[x] &- row[x - 1] }
                }
            }
        }
        // LZFSE never grows incompressible data by much; leave room anyway.
        var packed = Data(count: maxSize(pixels: count) - 1)
        let size = packed.withUnsafeMutableBytes { out in
            filtered.withUnsafeBufferPointer { input in
                compression_encode_buffer(out.baseAddress!.assumingMemoryBound(to: UInt8.self), out.count,
                                          input.baseAddress!, count, nil, algorithm)
            }
        }
        guard size > 0 else { return nil }
        packed.count = size
        var result = Data([filter.rawValue])
        result.append(packed)
        return result
    }

    /// Unpacks into `buffer` (one-component 8-bit, the mask's size). False when the data does not unpack to exactly
    /// one mask of that size.
    public static func decode(_ data: Data, into buffer: CVPixelBuffer, algorithm: compression_algorithm = algorithm) -> Bool {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return false }
        return decode(data, into: UnsafeMutableBufferPointer(start: base, count: stride * height), width: width, height: height,
                      stride: stride, algorithm: algorithm)
    }

    public static func decode(_ data: Data, into pixels: UnsafeMutableBufferPointer<UInt8>, width: Int, height: Int, stride: Int,
                              algorithm: compression_algorithm = algorithm) -> Bool {
        let count = width * height
        guard data.count >= 2, data.count <= maxSize(pixels: count), let filter = Filter(rawValue: data[data.startIndex]) else { return false }
        // One spare byte: a stream that unpacks to more than one mask fills it and is refused.
        var plain = [UInt8](repeating: 0, count: count + 1)
        let size = plain.withUnsafeMutableBufferPointer { out in
            data.withUnsafeBytes { raw in
                compression_decode_buffer(out.baseAddress!, out.count, raw.baseAddress!.assumingMemoryBound(to: UInt8.self) + 1,
                                          raw.count - 1, nil, algorithm)
            }
        }
        guard size == count else { return false }
        plain.withUnsafeBufferPointer { input in
            for y in 0..<height {
                let row = pixels.baseAddress! + y * stride
                let i = input.baseAddress! + y * width
                switch filter {
                case .none: memcpy(row, i, width)
                case .up:
                    if y > 0 { Self.combine(i, UnsafePointer(row - stride), into: row, count: width, subtract: false) }
                    else { memcpy(row, i, width) }
                case .left:
                    row[0] = i[0]
                    for x in 1..<max(1, width) { row[x] = i[x] &+ row[x - 1] }
                }
            }
        }
        return true
    }
}

extension MaskCodec {
    /// Whether `data` unpacks to exactly the mask in `buffer` (checked before a mask goes into a file).
    static func unpacks(_ data: Data, to buffer: CVPixelBuffer) -> Bool {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return false }
        var plain = [UInt8](repeating: 0, count: width * height)
        let ok = plain.withUnsafeMutableBufferPointer { decode(data, into: $0, width: width, height: height, stride: width) }
        guard ok else { return false }
        return plain.withUnsafeBufferPointer { p in
            (0..<height).allSatisfy { y in memcmp(p.baseAddress! + y * width, base + y * stride, width) == 0 }
        }
    }

    /// out = a − b (or a + b), wrapping, 16 bytes at a time.
    @inline(__always)
    static func combine(_ a: UnsafePointer<UInt8>, _ b: UnsafePointer<UInt8>, into out: UnsafeMutablePointer<UInt8>, count: Int, subtract: Bool) {
        var i = 0
        while i + 16 <= count {
            let x = UnsafeRawPointer(a + i).loadUnaligned(as: SIMD16<UInt8>.self)
            let y = UnsafeRawPointer(b + i).loadUnaligned(as: SIMD16<UInt8>.self)
            UnsafeMutableRawPointer(out + i).storeBytes(of: subtract ? x &- y : x &+ y, as: SIMD16<UInt8>.self)
            i += 16
        }
        while i < count { out[i] = subtract ? a[i] &- b[i] : a[i] &+ b[i]; i += 1 }
    }
}

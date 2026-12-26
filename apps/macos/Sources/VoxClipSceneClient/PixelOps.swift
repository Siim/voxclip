import Foundation
import CoreVideo
import Dispatch

/// Pixel work shared by the helper (matte) and the client (copy into VoxClip's buffer). No WebKit here.
/// All buffers are BGRA, 8 bits per channel, premultiplied alpha: `kCVPixelFormatType_32BGRA`.
package enum PixelOps {
    /// Alpha from two opaque captures of one layer, over black and over white.
    /// Over black the capture is the premultiplied colour; white − black = (1 − a) · 255, averaged over the three channels.
    /// Same integer rounding as the proof (the renderer proof: recomposition within 2/255).
    package static func matte(black: UnsafeRawPointer, blackRowBytes: Int, white: UnsafeRawPointer, whiteRowBytes: Int,
                              width: Int, height: Int, into dst: UnsafeMutableRawPointer, dstRowBytes: Int, bands: Int = 8) {
        let k = UInt(bitPattern: black), w = UInt(bitPattern: white), o = UInt(bitPattern: dst)
        DispatchQueue.concurrentPerform(iterations: bands) { part in
            let y0 = height * part / bands, y1 = height * (part + 1) / bands
            for y in y0..<y1 {
                let kr = UnsafePointer<UInt8>(bitPattern: k + UInt(y * blackRowBytes))!
                let wr = UnsafePointer<UInt8>(bitPattern: w + UInt(y * whiteRowBytes))!
                let or = UnsafeMutablePointer<UInt8>(bitPattern: o + UInt(y * dstRowBytes))!
                for x in 0..<width {
                    let i = x &* 4
                    let b0 = Int(kr[i]), g0 = Int(kr[i &+ 1]), r0 = Int(kr[i &+ 2])
                    let d = Int(wr[i]) - b0 + Int(wr[i &+ 1]) - g0 + Int(wr[i &+ 2]) - r0
                    let a = max(0, min(255, 255 - (d >= 0 ? (d + 1) / 3 : (d - 1) / 3)))
                    or[i] = UInt8(min(b0, a)); or[i &+ 1] = UInt8(min(g0, a)); or[i &+ 2] = UInt8(min(r0, a)); or[i &+ 3] = UInt8(a)
                }
            }
        }
    }

    /// Row-by-row copy (row lengths may differ in padding).
    package static func copyRows(from src: UnsafeRawPointer, srcRowBytes: Int, to dst: UnsafeMutableRawPointer, dstRowBytes: Int,
                                 width: Int, height: Int) {
        let row = width * 4
        if srcRowBytes == row && dstRowBytes == row { dst.copyMemory(from: src, byteCount: row * height); return }
        for y in 0..<height { (dst + y * dstRowBytes).copyMemory(from: src + y * srcRowBytes, byteCount: row) }
    }

    /// Checks every destination before the first byte is written: 32BGRA at the scene's size, and no buffer twice.
    package static func preflight(_ buffers: [CVPixelBuffer], width: Int, height: Int) throws {
        for (i, buffer) in buffers.enumerated() {
            guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else {
                throw SceneError.invalidRequest("pixel buffer \(i + 1) must be kCVPixelFormatType_32BGRA")
            }
            guard CVPixelBufferGetWidth(buffer) == width, CVPixelBufferGetHeight(buffer) == height else {
                throw SceneError.invalidRequest("pixel buffer \(i + 1) is \(CVPixelBufferGetWidth(buffer))x\(CVPixelBufferGetHeight(buffer)), the scene is \(width)x\(height)")
            }
            if buffers[..<i].contains(where: { $0 === buffer }) {
                throw SceneError.invalidRequest("pixel buffer \(i + 1) is given twice; each layer needs its own buffer")
            }
        }
    }

    /// Copies a tightly packed frame slot into a pixel buffer VoxClip owns (checked by `preflight` first).
    package static func copy(slot: UnsafeRawPointer, width: Int, height: Int, into buffer: CVPixelBuffer) throws {
        try preflight([buffer], width: width, height: height)
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw SceneError.invalidRequest("can't lock the pixel buffer") }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let dst = CVPixelBufferGetBaseAddress(buffer) else { throw SceneError.invalidRequest("the pixel buffer has no memory") }
        copyRows(from: slot, srcRowBytes: width * 4, to: dst, dstRowBytes: CVPixelBufferGetBytesPerRow(buffer), width: width, height: height)
    }

    /// FNV-1a over the bytes, 64 bits: cheap equality checks for the checker (not a security hash).
    package static func fingerprint(_ p: UnsafeRawPointer, count: Int) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        let words = count / 8
        // Slots of odd-sized scenes start on any 4-byte boundary: unaligned loads, never a bound UInt64 pointer.
        for i in 0..<words { h = (h ^ p.loadUnaligned(fromByteOffset: i * 8, as: UInt64.self)) &* 0x100000001b3 }
        for i in (words * 8)..<count { h = (h ^ UInt64(p.load(fromByteOffset: i, as: UInt8.self))) &* 0x100000001b3 }
        return h
    }
}

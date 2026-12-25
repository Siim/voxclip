import CoreImage
import CoreVideo
import Foundation
import CryptoKit
import Testing
@testable import VoxClipMedia

/// Vision and real video: with the media tests that run one at a time.
extension HeavyMediaTests {
    @Suite struct PersonMaskCodecTests {
        func maskBuffer(width: Int, height: Int, _ value: (Int, Int) -> UInt8) -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_OneComponent8, nil, &buffer)
            CVPixelBufferLockBaseAddress(buffer!, [])
            let base = CVPixelBufferGetBaseAddress(buffer!)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer!)
            for y in 0..<height { for x in 0..<width { base[y * stride + x] = value(x, y) } }
            CVPixelBufferUnlockBaseAddress(buffer!, [])
            return buffer!
        }

        func bytes(_ buffer: CVPixelBuffer) -> [UInt8] {
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer), s = CVPixelBufferGetBytesPerRow(buffer)
            let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
            return (0..<h).flatMap { y in (0..<w).map { base[y * s + $0] } }
        }

        @Test(arguments: MaskCodec.Filter.allCases)
        func packsExactly(filter: MaskCodec.Filter) {
            // An odd width, a soft round edge and noise, so nothing lines up by luck.
            let source = maskBuffer(width: 333, height: 211) { x, y in
                let d = hypot(Double(x - 160), Double(y - 100)) - 70
                return UInt8(max(0, min(255, 128 - d * 20))) ^ UInt8((x * 7 + y * 13) % 3)
            }
            let packed = try! #require(MaskCodec.encode(source, filter: filter))
            let target = maskBuffer(width: 333, height: 211) { _, _ in 9 }
            #expect(MaskCodec.decode(packed, into: target))
            #expect(bytes(target) == bytes(source))
        }

        @Test func refusesDamagedOrWrongSizedData() {
            let source = maskBuffer(width: 64, height: 48) { x, _ in x < 32 ? 255 : 0 }
            let packed = try! #require(MaskCodec.encode(source))
            #expect(!MaskCodec.decode(packed, into: maskBuffer(width: 64, height: 47) { _, _ in 0 }))
            #expect(!MaskCodec.decode(packed + Data(count: MaskCodec.maxSize(pixels: 64 * 48)), into: maskBuffer(width: 64, height: 48) { _, _ in 0 }))
            #expect(!MaskCodec.decode(packed.prefix(packed.count / 2), into: maskBuffer(width: 64, height: 48) { _, _ in 0 }))
            #expect(!MaskCodec.decode(Data([7, 1, 2, 3]), into: maskBuffer(width: 64, height: 48) { _, _ in 0 }))
        }

        /// Blocker 4 without any video: a file's lengths are checked against what is left and against the most one mask
        /// can take, so a checksum-valid file with wrong lengths is refused, never sliced.
        @Test func aFileWithWrongLengthsIsRefused() {
            let expected = MaskFile.Expected(method: "pm2-test", keyDigest: MaskStore.keyDigest("k"), width: 64, height: 48, first: 30,
                                             count: 3, timesDigest: Array(repeating: 7, count: 32))
            let source = maskBuffer(width: 64, height: 48) { x, _ in x < 32 ? 255 : 0 }
            let payload = MaskCodec.encode(source)!
            let masks = (0..<3).map { _ in MaskFile.Made(hasPerson: true, coverage: 0.5, payload: payload) }
            let good = MaskFile.bytes(masks, expected: expected)
            #expect(MaskFile.check(good, expected: expected)?.count == 3)
            func sealed(_ body: Data) -> Data { var d = body; d.append(contentsOf: SHA256.hash(data: body)); return d }
            let lengthAt = expected.headerSize - 3 * 9 + 5
            for (index, value) in [(0, UInt32.max), (2, UInt32(MaskCodec.maxSize(pixels: 64 * 48))), (1, 0), (1, 1), (0, 3)] {
                var body = Data(good.prefix(good.count - 32))
                withUnsafeBytes(of: value.littleEndian) { for (i, b) in $0.enumerated() { body[lengthAt + index * 9 + i] = b } }
                #expect(MaskFile.check(sealed(body), expected: expected) == nil, "length \(value) at \(index)")
            }
            // Other pictures (times), another first picture, another count, a flipped byte, a cut: all refused.
            var other = expected
            other = MaskFile.Expected(method: other.method, keyDigest: other.keyDigest, width: 64, height: 48, first: 30, count: 3,
                                      timesDigest: Array(repeating: 8, count: 32))
            #expect(MaskFile.check(good, expected: other) == nil)
            #expect(MaskFile.check(good, expected: MaskFile.Expected(method: "pm2-test", keyDigest: expected.keyDigest, width: 64, height: 48,
                                                                     first: 0, count: 3, timesDigest: expected.timesDigest)) == nil)
            var flipped = good; flipped[flipped.count / 2] ^= 1
            #expect(MaskFile.check(flipped, expected: expected) == nil)
            #expect(MaskFile.check(good.prefix(good.count - 1), expected: expected) == nil)
            // Nobody with a coverage, or a coverage that is not a number.
            var body = Data(good.prefix(good.count - 32))
            body[expected.headerSize - 3 * 9] = 0
            #expect(MaskFile.check(sealed(body), expected: expected) == nil)
            body = Data(good.prefix(good.count - 32))
            withUnsafeBytes(of: Float.nan.bitPattern.littleEndian) { for (i, b) in $0.enumerated() { body[expected.headerSize - 3 * 9 + 1 + i] = b } }
            #expect(MaskFile.check(sealed(body), expected: expected) == nil)
        }

        /// More than 255 rounds of 16 bytes and an odd tail, so every part of the fast count is used.
        @Test func coverageCountsEveryPixelAboveHalf() {
            let width = 333, height = 41
            let bytes = (0..<(width * height)).map { i in UInt8(truncatingIfNeeded: i &* 37 &+ i / 7) }
            let expected = Double(bytes.filter { $0 > 127 }.count) / Double(bytes.count)
            #expect(SmallMask(width: width, height: height, bytes: bytes, people: 1).coverage == expected)
            #expect(SmallMask(width: width, height: height, bytes: [UInt8](repeating: 255, count: width * height), people: 1).coverage == 1)
            #expect(SmallMask.empty(width: width, height: height).coverage == 0)
            #expect(SmallMask(width: 3, height: 1, bytes: [127, 128, 0], people: 1).coverage == 1.0 / 3.0)
        }
    }

    @Suite struct PersonMaskCompositeTests {
        let context = CIContext(options: [.workingColorSpace: NSNull()])
        let size = CGRect(x: 0, y: 0, width: 64, height: 32)

        func render(_ image: CIImage) -> [UInt8] {
            var out = [UInt8](repeating: 0, count: 64 * 32 * 4)
            context.render(image, toBitmap: &out, rowBytes: 64 * 4, bounds: size, format: .RGBA8, colorSpace: nil)
            return out
        }

        /// A video with detail everywhere.
        var video: CIImage {
            CIFilter(name: "CIRandomGenerator")!.outputImage!.cropped(to: size).settingAlphaOne(in: size)
        }

        /// Grey ramp left to right: every mask value from 0 to 1.
        var ramp: CIImage {
            CIFilter(name: "CILinearGradient", parameters: ["inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: 64, y: 0),
                "inputColor0": CIColor.black, "inputColor1": CIColor.white])!.outputImage!.cropped(to: size)
        }

        @Test func anEmptyLayerLeavesTheVideoAlone() {
            let out = PersonMaskComposite.behind(video: video, layer: CIImage.empty(), mask: ramp)
            let a = render(out), b = render(video)
            #expect(zip(a, b).allSatisfy { abs(Int($0) - Int($1)) <= 1 })
        }

        @Test func anEmptyMaskPutsTheLayerOnTop() {
            let layer = CIImage(color: CIColor(red: 0.5, green: 0.2, blue: 0, alpha: 0.5)).cropped(to: size)
            let out = render(PersonMaskComposite.behind(video: video, layer: layer, mask: CIImage(color: .black).cropped(to: size)))
            let expected = render(layer.composited(over: video))
            #expect(zip(out, expected).allSatisfy { abs(Int($0) - Int($1)) <= 1 })
            // Outside the mask's extent nobody is there either.
            let none = render(PersonMaskComposite.behind(video: video, layer: layer, mask: CIImage.empty()))
            #expect(zip(none, expected).allSatisfy { abs(Int($0) - Int($1)) <= 1 })
        }

        @Test func aFullMaskShowsThePerson() {
            let layer = CIImage(color: .red).cropped(to: size)
            let out = render(PersonMaskComposite.behind(video: video, layer: layer, mask: CIImage(color: .white).cropped(to: size)))
            #expect(zip(out, render(video)).allSatisfy { abs(Int($0) - Int($1)) <= 1 })
        }

        /// No darker or greyer rim on a soft edge: with video and layer the same colour every mask value gives that
        /// colour, and in general each pixel is the straight mix.
        @Test func softEdgesMixWithoutARim() {
            let white = CIImage(color: .white).cropped(to: size)
            let same = render(PersonMaskComposite.behind(video: white, layer: white, mask: ramp))
            #expect(same.allSatisfy { $0 >= 254 })
            let layer = CIImage(color: CIColor(red: 1, green: 0.8, blue: 0, alpha: 1)).cropped(to: size)
            let dark = CIImage(color: CIColor(red: 0.1, green: 0.05, blue: 0.05, alpha: 1)).cropped(to: size)
            let out = render(PersonMaskComposite.behind(video: dark, layer: layer, mask: ramp))
            let m = render(ramp)
            for i in stride(from: 0, to: out.count, by: 4) {
                let t = Double(m[i]) / 255
                for (c, (v, l)) in [(0.1, 1.0), (0.05, 0.8), (0.05, 0.0)].enumerated() {
                    let expected = (t * v + (1 - t) * l) * 255
                    #expect(abs(Double(out[i + c]) - expected) <= 1.5)
                }
            }
        }
    }
}

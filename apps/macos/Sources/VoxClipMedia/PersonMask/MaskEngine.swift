import CoreImage
import CoreMedia
import CoreVideo
import Dispatch
import Vision
import Accelerate

/// Where the masker decodes, runs Vision and renders. Vision's `perform` is synchronous and must never hold a Swift
/// concurrency thread (VoxClipMedia `Frames/VisionQueue.swift`: it hung the 3-core CI runner), so all of it runs here.
enum MaskQueue {
    private static let key = DispatchSpecificKey<Bool>()
    /// Vision lanes, shared by every recording: several pictures in Vision at once.
    static let lanes = (0..<4).map { make("voxclip.person-mask.vision.\($0)") }
    /// Finishing lanes: the median with the neighbours, scaling up and packing. They wait on Vision lanes, never
    /// the other way round.
    static let finishLanes = (0..<4).map { make("voxclip.person-mask.finish.\($0)") }

    static func make(_ label: String) -> DispatchQueue {
        // Busy queues never go idle, so their autorelease pools must drain after every item (Vision and Core Image
        // hand back autoreleased buffers).
        let queue = DispatchQueue(label: label, qos: .userInitiated, autoreleaseFrequency: .workItem)
        queue.setSpecific(key: key, value: true)
        return queue
    }

    /// Stops a debug build (every test run) when Vision or a mask render runs anywhere but the masking queues.
    static func assertOnQueue() {
        #if DEBUG
        precondition(DispatchQueue.getSpecific(key: key) == true, "person masks run only on the masking queues")
        #endif
    }
}

/// The people in one frame at the engine's own size, as 8-bit coverage (255 = person).
struct SmallMask: Sendable, Equatable {
    let width: Int
    let height: Int
    var bytes: [UInt8]
    /// How many people Vision reported; segmentation reports 1 when anything is above half.
    var people: Int

    static func empty(width: Int = 2, height: Int = 2) -> SmallMask {
        SmallMask(width: width, height: height, bytes: [UInt8](repeating: 0, count: width * height), people: 0)
    }

    /// The share of the frame that is a person (above half).
    var coverage: Double {
        guard !bytes.isEmpty else { return 0 }
        return Double(bytes.withUnsafeBytes { Self.countAboveHalf($0) }) / Double(bytes.count)
    }

    /// The bytes above 127.
    static func countAboveHalf(_ raw: UnsafeRawBufferPointer) -> Int {
        // 16 bytes at a time, at most 255 rounds per 8-bit counter before it is added up.
        let half = SIMD16<UInt8>(repeating: 127), one = SIMD16<UInt8>(repeating: 1)
        var total = 0, i = 0
        while i + 16 <= raw.count {
            var ones = SIMD16<UInt8>()
            var rounds = 0
            while rounds < 255, i + 16 <= raw.count {
                let x = raw.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
                ones &+= one.replacing(with: 0, where: x .<= half)
                i += 16; rounds += 1
            }
            total += Int(SIMD16<UInt32>(truncatingIfNeeded: ones).wrappedSum())
        }
        while i < raw.count { if raw[i] > 127 { total += 1 }; i += 1 }
        return total
    }

    /// The bytes above 127 in both.
    static func countBothAboveHalf(_ a: UnsafeRawBufferPointer, _ b: UnsafeRawBufferPointer) -> Int {
        let half = SIMD16<UInt8>(repeating: 127), one = SIMD16<UInt8>(repeating: 1)
        let count = min(a.count, b.count)
        var total = 0, i = 0
        while i + 16 <= count {
            var ones = SIMD16<UInt8>()
            var rounds = 0
            while rounds < 255, i + 16 <= count {
                let x = pointwiseMin(a.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self), b.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self))
                ones &+= one.replacing(with: 0, where: x .<= half)
                i += 16; rounds += 1
            }
            total += Int(SIMD16<UInt32>(truncatingIfNeeded: ones).wrappedSum())
        }
        while i < count { if a[i] > 127 && b[i] > 127 { total += 1 }; i += 1 }
        return total
    }

    /// Whether two pictures in a row show the same people in the same place: they share at least half of what either
    /// covers. Less is a cut inside the recording (or someone faster than their own width), and nothing to smooth with.
    static func sameShot(_ a: SmallMask, _ b: SmallMask) -> Bool {
        a.bytes.withUnsafeBytes { a in b.bytes.withUnsafeBytes { b in
            let both = countBothAboveHalf(a, b)
            return both * 2 >= countAboveHalf(a) + countAboveHalf(b) - both
        } }
    }

    /// The per-pixel median of a frame's mask and its neighbours'. Only between three pictures of the same shot that all
    /// have someone: a missing neighbour (the end, a gap or a new edit is passed as nil), one without anybody or one from
    /// before or after a cut leaves the frame as it is. So a person never vanishes into empty neighbours nor appears out
    /// of them, and a shot of one picture never gets its neighbours' person.
    static func median(_ previous: SmallMask?, _ current: SmallMask, _ next: SmallMask?) -> SmallMask {
        guard current.people > 0, let previous, let next, previous.people > 0, next.people > 0,
              previous.width == current.width, previous.height == current.height,
              next.width == current.width, next.height == current.height,
              sameShot(previous, current), sameShot(current, next) else { return current }
        var out = current
        current.bytes.withUnsafeBufferPointer { b in
            previous.bytes.withUnsafeBufferPointer { a in
                next.bytes.withUnsafeBufferPointer { c in
                    out.bytes.withUnsafeMutableBufferPointer { o in
                        // 16 bytes at a time: median(x, y, z) = max(min(x, y), min(max(x, y), z)).
                        let count = o.count
                        var i = 0
                        let pa = UnsafeRawPointer(a.baseAddress!), pb = UnsafeRawPointer(b.baseAddress!)
                        let pc = UnsafeRawPointer(c.baseAddress!), po = UnsafeMutableRawPointer(o.baseAddress!)
                        while i + 16 <= count {
                            let x = pa.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
                            let y = pb.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
                            let z = pc.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
                            let m = pointwiseMax(pointwiseMin(x, y), pointwiseMin(pointwiseMax(x, y), z))
                            po.storeBytes(of: m, toByteOffset: i, as: SIMD16<UInt8>.self)
                            i += 16
                        }
                        while i < count {
                            let x = a[i], y = b[i], z = c[i]
                            o[i] = max(min(x, y), min(max(x, y), z))
                            i += 1
                        }
                    }
                }
            }
        }
        return out
    }
}

/// Time spent in each step, in seconds, summed over frames.
public struct PersonMaskTimings: Sendable, Equatable {
    public var frames = 0
    public var decode = 0.0
    public var prepare = 0.0
    public var vision = 0.0
    public var smoothing = 0.0
    public var upscale = 0.0
    public var store = 0.0
    public var total = 0.0
    public init() {}

    mutating func add(_ other: PersonMaskTimings) {
        frames += other.frames; decode += other.decode; prepare += other.prepare; vision += other.vision
        smoothing += other.smoothing; upscale += other.upscale; store += other.store; total += other.total
    }
}

/// Turns decoded frames into the upright picture at the mask's size. Used from one thread at a time (the decode
/// queue while masking); no Vision here.
final class FramePreparer: @unchecked Sendable {
    let facts: RecordingFacts
    private let context: CIContext
    private var framePool: CVPixelBufferPool?

    init(facts: RecordingFacts, method: PersonMaskMethod) {
        self.facts = facts
        context = MaskEngine.makeContext()
    }

    /// The upright picture at the mask's size: the decoded frame itself when it already is, else turned and scaled.
    func upright(_ decoded: CVPixelBuffer) throws -> CVPixelBuffer {
        let width = Int(facts.maskSize.width), height = Int(facts.maskSize.height)
        if facts.orientation == .up, CVPixelBufferGetWidth(decoded) == width, CVPixelBufferGetHeight(decoded) == height { return decoded }
        var image = CIImage(cvPixelBuffer: decoded).oriented(facts.orientation)
        image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        let sx = CGFloat(width) / image.extent.width, sy = CGFloat(height) / image.extent.height
        if abs(sx - 1) > 1e-6 || abs(sy - 1) > 1e-6 {
            image = image.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: sy, kCIInputAspectRatioKey: sx / sy])
        }
        let buffer = try MaskEngine.make(&framePool, width: width, height: height, format: kCVPixelFormatType_32BGRA)
        context.render(image, to: buffer, bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: nil)
        return buffer
    }
}

/// Turns upright pictures into masks with one method. Lives on `MaskQueue`; not thread-safe.
final class MaskEngine {
    let method: PersonMaskMethod
    let facts: RecordingFacts
    private let context: CIContext
    private var maskPool: CVPixelBufferPool?
    /// Segmentation "may hold on to previous masks", so every picture gets a new segmentation request and a mask never
    /// depends on which pictures a lane saw before. The body and face detectors hold nothing and only gate "anybody
    /// there"; they are kept per lane (new ones were measured slower: 36 ms a frame kept, 42–48 ms new).
    private lazy var reused = (bodies: VNDetectHumanRectanglesRequest(), faces: VNDetectFaceRectanglesRequest())

    private func makeSegmentation() -> VNGeneratePersonSegmentationRequest {
        let request = VNGeneratePersonSegmentationRequest()
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        switch method.engine {
        case .segmentationAccurate: request.qualityLevel = .accurate
        }
        return request
    }

    init(method: PersonMaskMethod, facts: RecordingFacts) {
        self.method = method
        self.facts = facts
        context = Self.makeContext()
    }

    /// Masks are numbers, not colours: no colour management anywhere (as the app's FrameCompositor).
    static func makeContext() -> CIContext {
        let options: [CIContextOption: Any] = [.workingColorSpace: NSNull(), .cacheIntermediates: false]
        if let device = MTLCreateSystemDefaultDevice() { return CIContext(mtlDevice: device, options: options) }
        return CIContext(options: options)
    }

    /// The people in `frame` (upright, mask size) at the engine's own size.
    func find(_ frame: CVPixelBuffer, time: CMTime) throws -> SmallMask {
        MaskQueue.assertOnQueue()
        do {
            switch method.engine {
            case .segmentationAccurate:
                // Segmentation always paints someone, even in an empty room; the gate asks the body and face
                // detectors in the same pass whether anybody is there at all.
                let segmentation = makeSegmentation(), bodies = reused.bodies, faces = reused.faces
                let requests: [VNRequest] = method.gate ? [segmentation, bodies, faces] : [segmentation]
                try VNImageRequestHandler(cvPixelBuffer: frame, orientation: .up).perform(requests)
                var mask = try segmented(segmentation)
                if method.gate {
                    let found = (bodies.results?.count ?? 0) + (faces.results?.count ?? 0)
                    if found == 0 { mask = .empty(width: mask.width, height: mask.height) }
                }
                return mask
            }
        } catch let error as PersonMaskError { throw error }
        catch { throw PersonMaskError.vision(String(describing: error)) }
    }

    private func segmented(_ segmentation: VNGeneratePersonSegmentationRequest) throws -> SmallMask {
        guard let buffer = segmentation.results?.first?.pixelBuffer else { throw PersonMaskError.vision("no segmentation result") }
        var mask = try Self.bytes(buffer)
        // Segmentation always answers; nobody is there when nothing is above half. Faint noise would otherwise keep a
        // trace of the video over an empty layer.
        mask.people = mask.bytes.contains { $0 > 127 } ? 1 : 0
        if mask.people == 0 { mask = .empty(width: mask.width, height: mask.height) }
        return mask
    }

    /// The finished mask at the mask size, one channel, 8 bits; all zero when nobody is there.
    func finish(_ small: SmallMask) throws -> CVPixelBuffer {
        MaskQueue.assertOnQueue()
        let width = Int(facts.maskSize.width), height = Int(facts.maskSize.height)
        let output = try Self.make(&maskPool, width: width, height: height, format: kCVPixelFormatType_OneComponent8)
        if small.people == 0 {
            CVPixelBufferLockBaseAddress(output, [])
            memset(CVPixelBufferGetBaseAddress(output), 0, CVPixelBufferGetBytesPerRow(output) * height)
            CVPixelBufferUnlockBaseAddress(output, [])
            return output
        }
        if small.width == width, small.height == height {
            Self.copy(small, into: output)
            return output
        }
        let mask = CIImage(bitmapData: Data(small.bytes), bytesPerRow: small.width,
                           size: CGSize(width: small.width, height: small.height), format: .L8, colorSpace: nil)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let scaled: CIImage
        switch method.upscale {
        case .bilinear:
            scaled = mask.clampedToExtent()
                .transformed(by: CGAffineTransform(scaleX: CGFloat(width) / CGFloat(small.width), y: CGFloat(height) / CGFloat(small.height)))
                .cropped(to: bounds)
        }
        context.render(scaled, to: output, bounds: bounds, colorSpace: nil)
        return output
    }

    /// How much of a finished mask is a person (above half): the count and the share. A mask with no pixel above
    /// half is cleared, so "has a person" and the pixels always agree and an empty mask puts the layer on top.
    static func settle(_ buffer: CVPixelBuffer) -> (people: Bool, coverage: Float) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer), width > 0, height > 0 else { return (false, 0) }
        var count = 0
        for y in 0..<height {
            count += SmallMask.countAboveHalf(UnsafeRawBufferPointer(start: base + y * stride, count: width))
        }
        if count == 0 { memset(base, 0, stride * height) }
        return (count > 0, Float(Double(count) / Double(width * height)))
    }

    // MARK: Buffers

    static func make(_ pool: inout CVPixelBufferPool?, width: Int, height: Int, format: OSType) throws -> CVPixelBuffer {
        if pool == nil {
            let attributes: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](), kCVPixelBufferMetalCompatibilityKey as String: true]
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        }
        var buffer: CVPixelBuffer?
        if let pool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) }
        guard let buffer else { throw PersonMaskError.vision("cannot allocate a \(width)x\(height) buffer") }
        return buffer
    }

    /// An 8-bit copy of a Vision mask (8-bit or 32-bit float, 0...1).
    static func bytes(_ buffer: CVPixelBuffer) throws -> SmallMask {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw PersonMaskError.vision("empty mask buffer") }
        var bytes = [UInt8](repeating: 0, count: width * height)
        switch CVPixelBufferGetPixelFormatType(buffer) {
        case kCVPixelFormatType_OneComponent8:
            bytes.withUnsafeMutableBytes { out in
                for y in 0..<height { memcpy(out.baseAddress! + y * width, base + y * stride, width) }
            }
        case kCVPixelFormatType_OneComponent32Float:
            // 0...1 to 0...255, clamped (vImage: fast in debug builds too).
            let error = bytes.withUnsafeMutableBytes { out -> vImage_Error in
                var source = vImage_Buffer(data: base, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: stride)
                var target = vImage_Buffer(data: out.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width)
                return vImageConvert_PlanarFtoPlanar8(&source, &target, 1, 0, vImage_Flags(kvImageNoFlags))
            }
            guard error == kvImageNoError else { throw PersonMaskError.vision("mask conversion failed (\(error))") }
        case let format: throw PersonMaskError.vision("unexpected mask format \(format)")
        }
        return SmallMask(width: width, height: height, bytes: bytes, people: 1)
    }

    static func copy(_ mask: SmallMask, into buffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        mask.bytes.withUnsafeBytes { source in
            for y in 0..<mask.height { memcpy(base + y * stride, source.baseAddress! + y * mask.width, mask.width) }
        }
    }
}

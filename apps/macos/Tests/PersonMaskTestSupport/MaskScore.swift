import CoreImage
import CoreVideo
import Foundation

/// A one-channel picture as bytes, rows top down.
public struct Plane: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public var bytes: [UInt8]

    public init(width: Int, height: Int, bytes: [UInt8]) { self.width = width; self.height = height; self.bytes = bytes }

    public init(_ buffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        var bytes = [UInt8](repeating: 0, count: w * h)
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            bytes.withUnsafeMutableBytes { out in for y in 0..<h { memcpy(out.baseAddress! + y * w, base + y * stride, w) } }
        }
        width = w; height = h
        self.bytes = bytes
    }

    /// The red channel of `image` over `(0, 0, width, height)`.
    public init(_ image: CIImage, width: Int, height: Int, context: CIContext = MaskScore.context) {
        self.width = width; self.height = height
        var bytes = [UInt8](repeating: 0, count: width * height)
        context.render(image, toBitmap: &bytes, rowBytes: width, bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .R8, colorSpace: nil)
        self.bytes = bytes
    }

    /// Distance in pixels from every pixel to the nearest edge of the half-way contour (chamfer 3-4, so within ~8%).
    public func edgeDistance() -> [Float] {
        let big: Int32 = 1 << 28
        var d = [Int32](repeating: big, count: width * height)
        for y in 0..<height { for x in 0..<width {
            let i = y * width + x, inside = bytes[i] > 127
            if (x + 1 < width && (bytes[i + 1] > 127) != inside) || (y + 1 < height && (bytes[i + width] > 127) != inside)
                || (x > 0 && (bytes[i - 1] > 127) != inside) || (y > 0 && (bytes[i - width] > 127) != inside) { d[i] = 0 }
        } }
        for y in 0..<height { for x in 0..<width {
            let i = y * width + x
            var v = d[i]
            if x > 0 { v = min(v, d[i - 1] + 3) }
            if y > 0 {
                v = min(v, d[i - width] + 3)
                if x > 0 { v = min(v, d[i - width - 1] + 4) }
                if x + 1 < width { v = min(v, d[i - width + 1] + 4) }
            }
            d[i] = v
        } }
        for y in stride(from: height - 1, through: 0, by: -1) { for x in stride(from: width - 1, through: 0, by: -1) {
            let i = y * width + x
            var v = d[i]
            if x + 1 < width { v = min(v, d[i + 1] + 3) }
            if y + 1 < height {
                v = min(v, d[i + width] + 3)
                if x + 1 < width { v = min(v, d[i + width + 1] + 4) }
                if x > 0 { v = min(v, d[i + width - 1] + 4) }
            }
            d[i] = v
        } }
        return d.map { $0 >= big ? Float.infinity : Float($0) / 3 }
    }

    public var hasEdge: Bool { bytes.contains { $0 > 127 } && bytes.contains { $0 <= 127 } }
}

/// How far a mask is from the known answer near the person's edge.
public struct EdgeScore: Sendable {
    /// Mean |mask − truth| within `band` pixels of the true edge, 0...1.
    public var bandError: Double
    /// Mean distance in pixels between the mask's half-way contour and the truth's, both ways.
    public var contourDistance: Double
    /// Person where there is none, in pixels of width along the edge (the old background showing round the head).
    public var spill: Double
    /// No person where there is one, in pixels of width along the edge (hair cut off).
    public var cut: Double
}

public enum MaskScore {
    public static let context = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])

    public static func edge(mask: Plane, truth: Plane, band: Float = 12, toTruth known: [Float]? = nil) -> EdgeScore? {
        precondition(mask.width == truth.width && mask.height == truth.height)
        guard truth.hasEdge else { return nil }
        let toTruth = known ?? truth.edgeDistance()
        var error = 0.0, spill = 0.0, cut = 0.0, count = 0, edgeLength = 0
        for i in 0..<truth.bytes.count where toTruth[i] <= band {
            let m = Double(mask.bytes[i]) / 255, t = Double(truth.bytes[i]) / 255
            error += abs(m - t); spill += max(0, m - t); cut += max(0, t - m); count += 1
            if toTruth[i] == 0 { edgeLength += 1 }
        }
        // Edge pixels are marked on both sides of the contour.
        let length = max(1, Double(edgeLength) / 2)
        var distance = 0.0, samples = 0
        if mask.hasEdge {
            let toMask = mask.edgeDistance()
            for i in 0..<truth.bytes.count {
                if toTruth[i] == 0 { distance += Double(min(toMask[i], 200)); samples += 1 }
                if toMask[i] == 0 { distance += Double(min(toTruth[i], 200)); samples += 1 }
            }
        } else { distance = 200; samples = 1 }
        return EdgeScore(bandError: error / Double(max(1, count)), contourDistance: distance / Double(max(1, samples)),
                         spill: spill / length, cut: cut / length)
    }

    /// Mean |change| between two masks of the same still picture within `band` pixels of the true edge, 0...1, and
    /// the share of those pixels that moved by more than a tenth.
    public static func flicker(_ a: Plane, _ b: Plane, truth: Plane, band: Float = 12, toTruth known: [Float]? = nil) -> (mean: Double, over10: Double)? {
        guard truth.hasEdge else { return nil }
        let toTruth = known ?? truth.edgeDistance()
        var sum = 0.0, over = 0, count = 0
        for i in 0..<truth.bytes.count where toTruth[i] <= band {
            let change = abs(Int(a.bytes[i]) - Int(b.bytes[i]))
            sum += Double(change) / 255; if change > 25 { over += 1 }; count += 1
        }
        return (sum / Double(max(1, count)), Double(over) / Double(max(1, count)))
    }
}

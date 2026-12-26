import CoreGraphics
import CoreImage
import Foundation
import VoxClipCore

/// What VoxClip sees in a page's pictures and the checker can't (lead, step 4): where the person is. One frame is drawn as
/// the finished picture draws it, and measured at a quarter of its size: how much of what `under` and `behind` draw the
/// person hides, how much of the eyes and mouth (by the text-over-face rule) and of the forehead `front` covers, where
/// the face is, and the largest free areas outside the person, the face and the captions' place, in the page's pixels.
enum ScenePersonNotes {
    /// The long edge the pictures are measured at.
    static let edge = 480
    /// The grid the free areas are found on, in cells along the long edge.
    static let cells = 48
    /// The forehead: a band above the eyes and mouth, this share of their height.
    static let foreheadShare = 0.55

    struct Measured: Equatable {
        var face: ClipEffect.Rect?
        var hidden: Double?
        var overFace: Double?
        var overForehead: Double?
        /// Beside the person: free of the mask, the face's features and the captions' place.
        var beside: [ClipEffect.Rect]
        /// What graphics in front may cover: free of the face from the chin to the hairline, the captions' rows and the
        /// platform's bands, over the person or not.
        var over: [ClipEffect.Rect] = []
        /// The same with the captions hidden: from the chin down to the platform's band, over the captions' place too.
        var overCaptionsHidden: [ClipEffect.Rect] = []
    }

    /// One picture's plane: the alpha of a layer, or the person's mask, 0 to 1, row 0 at the top.
    struct Plane: Sendable {
        let width: Int
        let height: Int
        var values: [Float]
        subscript(x: Int, y: Int) -> Float { values[y * width + x] }
    }

    static func measure(_ frame: SceneFrameMeasure) async throws -> Measured {
        // One scale for the layers, the mask and the camera's bitmap, never above 1 (review 5, cause 6).
        let scale = min(1, Double(edge) / Double(max(frame.size.width, frame.size.height)))
        let size = CGSize(width: (frame.size.width * scale).rounded(), height: (frame.size.height * scale).rounded())
        // The pictures are drawn into bitmaps on a media queue, never on a Swift worker.
        let planes = try await MediaIO.run { () -> (back: Plane?, front: Plane?, mask: Plane?) in
            func plane(_ image: CIImage?, alpha: Bool) throws -> Plane? {
                guard let image else { return nil }
                let bounds = CGRect(origin: .zero, size: size)
                let scaled = image.transformed(by: CGAffineTransform(scaleX: size.width / frame.size.width, y: size.height / frame.size.height))
                    .cropped(to: bounds)
                return values(try ClipStillFrame.image(scaled.composited(over: CIImage(color: .clear).cropped(to: bounds)), size: size), alpha: alpha)
            }
            let behind = [frame.under, frame.behind].compactMap { $0 }
            let back = behind.isEmpty ? nil : behind.dropFirst().reduce(behind[0]) { $1.composited(over: $0) }
            return (try plane(back, alpha: true), try plane(frame.front, alpha: true), try plane(frame.mask, alpha: false))
        }
        let back = planes.back, front = planes.front
        var face: ClipEffect.Rect?
        var features: ClipEffect.Rect?
        var mask = planes.mask
        // The drawn mask knows nobody is there: an empty mask, not one to find in the camera picture.
        if frame.nobody {
            mask = Plane(width: Int(size.width), height: Int(size.height), values: [Float](repeating: 0, count: Int(size.width) * Int(size.height)))
        }
        if let camera = frame.camera {
            let found = try await VisionQueue.run(camera) { camera -> (face: ClipEffect.Rect, features: ClipEffect.Rect)? in
                try AppleFrameVision.faceAndFeatures(try camera.bitmap(edge: edge))
            }
            face = found?.face; features = found?.features
            // Without a drawn mask (no graphics yet, or none behind) the person is found in the camera picture itself.
            if mask == nil {
                mask = try await VisionQueue.run(camera) { camera -> Plane? in
                    try AppleFrameVision.personMask(try camera.bitmap(edge: edge)).flatMap { values($0, alpha: false) }
                }
            }
        }
        var measured = Measured(face: face, hidden: nil, overFace: nil, overForehead: nil, beside: [])
        if let back, let mask, back.width == mask.width, back.height == mask.height {
            var drawn: Float = 0, covered: Float = 0
            for i in back.values.indices where back.values[i] > 0.05 { drawn += back.values[i]; covered += back.values[i] * mask.values[i] }
            if drawn > Float(back.values.count) * 0.0005 { measured.hidden = Double(covered / drawn) }
        }
        if let front, let features {
            measured.overFace = share(front, in: features)
            let forehead = ClipEffect.Rect(x: features.x, y: max(0, features.y - features.height * foreheadShare),
                                           width: features.width, height: min(features.y, features.height * foreheadShare))
            if forehead.height > 0 { measured.overForehead = share(front, in: forehead) }
        }
        measured.beside = freeAreas(mask: mask, blocked: [features, frame.captions].compactMap { $0 }, size: size)
        measured.over = overAreas(face: face, features: features, captions: frame.captions, size: size)
        measured.overCaptionsHidden = overAreas(face: face, features: features, captions: nil, size: size)
        return measured
    }

    /// The share of `rect` (normalized from the top left) where `plane` is mostly opaque.
    static func share(_ plane: Plane, in rect: ClipEffect.Rect) -> Double? {
        let x0 = max(0, Int(rect.x * Double(plane.width))), x1 = min(plane.width, Int(((rect.x + rect.width) * Double(plane.width)).rounded(.up)))
        let y0 = max(0, Int(rect.y * Double(plane.height))), y1 = min(plane.height, Int(((rect.y + rect.height) * Double(plane.height)).rounded(.up)))
        guard x1 > x0, y1 > y0 else { return nil }
        var opaque = 0
        for y in y0..<y1 { for x in x0..<x1 where plane[x, y] > 0.5 { opaque += 1 } }
        return Double(opaque) / Double((x1 - x0) * (y1 - y0))
    }

    /// The largest rectangle of cells free of the person (under a tenth of a cell covered) and of the `blocked` places,
    /// then the largest beside it when it is at least a twentieth of the frame; normalized from the top left.
    static func freeAreas(mask: Plane?, blocked: [ClipEffect.Rect], size: CGSize, squarest: Bool = false) -> [ClipEffect.Rect] {
        let columns = size.width >= size.height ? cells : max(1, Int((Double(cells) * size.width / size.height).rounded()))
        let rows = size.height >= size.width ? cells : max(1, Int((Double(cells) * size.height / size.width).rounded()))
        var free = [[Bool]](repeating: [Bool](repeating: true, count: columns), count: rows)
        for row in 0..<rows {
            for column in 0..<columns {
                let cell = ClipEffect.Rect(x: Double(column) / Double(columns), y: Double(row) / Double(rows),
                                           width: 1 / Double(columns), height: 1 / Double(rows))
                if blocked.contains(where: { overlaps($0, cell) }) { free[row][column] = false; continue }
                if let mask, let covered = mean(mask, in: cell), covered > 0.1 { free[row][column] = false }
            }
        }
        var areas: [ClipEffect.Rect] = []
        for _ in 0..<2 {
            guard let best = largest(free, squarest: squarest), best.width * best.height > 0 else { break }
            let rect = ClipEffect.Rect(x: Double(best.x) / Double(columns), y: Double(best.y) / Double(rows),
                                       width: Double(best.width) / Double(columns), height: Double(best.height) / Double(rows))
            if !areas.isEmpty, rect.width * rect.height < 0.05 { break }
            areas.append(rect)
            for row in best.y..<(best.y + best.height) { for column in best.x..<(best.x + best.width) { free[row][column] = false } }
        }
        return areas
    }

    /// Where graphics in front may go (lead, step 4 review): over the hair and the body too, never on the face from the chin
    /// to the hairline (the face, and the forehead band above the eyes), the captions' rows across the frame, or the bands
    /// the platform's own buttons cover in this shape, as the export check takes them for titles (`CaptionSafeZones`).
    /// The one or two areas that hold the largest square, so a strip beside the face doesn't come before the room under it.
    static func overAreas(face: ClipEffect.Rect?, features: ClipEffect.Rect?, captions: ClipEffect.Rect?, size: CGSize) -> [ClipEffect.Rect] {
        var blocked: [ClipEffect.Rect] = []
        let parts = [face, features].compactMap { $0 }
        if let left = parts.map(\.x).min(), let right = parts.map({ $0.x + $0.width }).max(),
           let chin = parts.map({ $0.y + $0.height }).max(), var hairline = parts.map(\.y).min() {
            if let features { hairline = min(hairline, max(0, features.y - features.height * foreheadShare)) }
            blocked.append(.init(x: left, y: hairline, width: right - left, height: chin - hairline))
        }
        // Captions change width from word to word but keep their rows.
        if let captions { blocked.append(.init(x: 0, y: captions.y, width: 1, height: captions.height)) }
        for band in CaptionSafeZones.bands(width: Int(size.width), height: Int(size.height)) {
            blocked.append(.init(x: 0, y: band.edge == .top ? 0 : 1 - band.fraction, width: 1, height: band.fraction))
        }
        return freeAreas(mask: nil, blocked: blocked, size: size, squarest: true)
    }

    static func overlaps(_ a: ClipEffect.Rect, _ b: ClipEffect.Rect) -> Bool {
        a.x < b.x + b.width && b.x < a.x + a.width && a.y < b.y + b.height && b.y < a.y + a.height
    }

    static func mean(_ plane: Plane, in rect: ClipEffect.Rect) -> Float? {
        let x0 = Int(rect.x * Double(plane.width)), x1 = min(plane.width, max(x0 + 1, Int((rect.x + rect.width) * Double(plane.width))))
        let y0 = Int(rect.y * Double(plane.height)), y1 = min(plane.height, max(y0 + 1, Int((rect.y + rect.height) * Double(plane.height))))
        guard x1 > x0, y1 > y0 else { return nil }
        var sum: Float = 0
        for y in y0..<y1 { for x in x0..<x1 { sum += plane[x, y] } }
        return sum / Float((x1 - x0) * (y1 - y0))
    }

    /// The largest all-true rectangle in `grid`, by the histogram method: its cell, width and height. `squarest` ranks by
    /// the largest square a rectangle holds first, then by its area.
    static func largest(_ grid: [[Bool]], squarest: Bool = false) -> (x: Int, y: Int, width: Int, height: Int)? {
        func score(_ width: Int, _ height: Int) -> Int { squarest ? min(width, height) * 1_000_000 + width * height : width * height }
        guard let columns = grid.first?.count, columns > 0 else { return nil }
        var heights = [Int](repeating: 0, count: columns)
        var best: (x: Int, y: Int, width: Int, height: Int)?
        for (row, line) in grid.enumerated() {
            for column in 0..<columns { heights[column] = line[column] ? heights[column] + 1 : 0 }
            var stack: [Int] = []
            for column in 0...columns {
                let height = column == columns ? 0 : heights[column]
                while let top = stack.last, heights[top] >= height {
                    stack.removeLast()
                    let h = heights[top]
                    let left = stack.last.map { $0 + 1 } ?? 0
                    let width = column - left
                    if h > 0, score(width, h) > (best.map { score($0.width, $0.height) } ?? 0) { best = (left, row - h + 1, width, h) }
                }
                stack.append(column)
            }
        }
        return best
    }

    /// A picture's alpha, or its brightness for a mask, as a plane with row 0 at the top.
    static func values(_ image: CGImage, alpha: Bool) -> Plane? {
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var values = [Float](repeating: 0, count: width * height)
        for i in values.indices {
            values[i] = alpha ? Float(bytes[i * 4 + 3]) / 255 : Float(bytes[i * 4]) / 255
        }
        return Plane(width: width, height: height, values: values)
    }
}

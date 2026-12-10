public struct FrameMark: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case box, arrow, scribble }

    public struct Point: Codable, Sendable, Equatable {
        public let x: Double
        public let y: Double

        public init(x: Double, y: Double) { self.x = x; self.y = y }
    }

    public static let minimumBoxEdge = 0.01
    public static let maximumPoints = 256

    public private(set) var kind: Kind
    private var x: Double?, y: Double?, w: Double?, h: Double?
    private var x1: Double?, y1: Double?, x2: Double?, y2: Double?
    private var points: [Point]?

    public static func box(_ rect: ClipEffect.Rect) -> Self {
        .init(kind: .box, x: rect.x, y: rect.y, w: rect.width, h: rect.height)
    }

    public static func arrow(_ start: Point, _ end: Point) -> Self {
        .init(kind: .arrow, x1: start.x, y1: start.y, x2: end.x, y2: end.y)
    }

    public static func scribble(_ points: [Point]) -> Self { .init(kind: .scribble, points: points) }

    public var vertices: [Point] {
        switch kind {
        case .box:
            guard let x, let y, let w, let h, w >= 0, h >= 0 else { return [] }
            return [.init(x: x, y: y), .init(x: x + w, y: y + h)]
        case .arrow:
            guard let x1, let y1, let x2, let y2 else { return [] }
            return [.init(x: x1, y: y1), .init(x: x2, y: y2)]
        case .scribble:
            guard let points, (2...Self.maximumPoints).contains(points.count) else { return [] }
            return points
        }
    }

    public var region: ClipEffect.Rect? {
        let points = vertices
        guard points.count >= 2, points.allSatisfy({ (0...1).contains($0.x) && (0...1).contains($0.y) }),
              let left = points.map(\.x).min(), let right = points.map(\.x).max(),
              let top = points.map(\.y).min(), let bottom = points.map(\.y).max() else { return nil }
        if kind == .box {
            guard let w, let h, w >= Self.minimumBoxEdge, h >= Self.minimumBoxEdge else { return nil }
            return .init(x: left, y: top, width: w, height: h)
        }
        guard left < right || top < bottom else { return nil }
        let width = max(Self.minimumBoxEdge, right - left), height = max(Self.minimumBoxEdge, bottom - top)
        return .init(x: min(left, 1 - width), y: min(top, 1 - height), width: width, height: height)
    }

    public var strokes: [[Point]] {
        let line = vertices
        guard let start = line.first, let end = line.last, line.count >= 2 else { return [] }
        switch kind {
        case .box: return [[start, .init(x: end.x, y: start.y), end, .init(x: start.x, y: end.y), start]]
        case .scribble: return [line]
        case .arrow:
            let dx = end.x - start.x, dy = end.y - start.y
            let length = (dx * dx + dy * dy).squareRoot()
            guard length > 0 else { return [] }
            let scale = min(0.06, length * 0.4) / length
            let wingX = dx * scale, wingY = dy * scale
            return [line, [.init(x: end.x - wingX - wingY / 2, y: end.y - wingY + wingX / 2), end,
                           .init(x: end.x - wingX + wingY / 2, y: end.y - wingY - wingX / 2)]]
        }
    }

    public func mapped(controls: ProjectClipControls?, crop: ClipEffect.Rect) -> Self {
        transformed(controls: controls, crop: crop, inverse: false)
    }

    public func unmapped(controls: ProjectClipControls?, crop: ClipEffect.Rect) -> Self {
        transformed(controls: controls, crop: crop, inverse: true)
    }

    private func transformed(controls: ProjectClipControls?, crop: ClipEffect.Rect, inverse: Bool) -> Self {
        guard crop.width > 0, crop.height > 0 else { return self }
        if kind == .box, let x, let y, let w, let h {
            if inverse {
                let rect = ClipEffect.Rect(x: crop.x + x * crop.width, y: crop.y + y * crop.height,
                                           width: w * crop.width, height: h * crop.height)
                return .box(controls?.unmapRect(rect) ?? rect)
            }
            let rect = ClipEffect.Rect(x: x, y: y, width: w, height: h)
            let shown = controls?.mapRect(rect) ?? rect
            return .box(.init(x: (shown.x - crop.x) / crop.width, y: (shown.y - crop.y) / crop.height,
                              width: shown.width / crop.width, height: shown.height / crop.height))
        }
        let mapped = vertices.map { point -> Point in
            if inverse {
                let framed = (x: crop.x + point.x * crop.width, y: crop.y + point.y * crop.height)
                let source = controls?.unmapAnchor(x: framed.x, y: framed.y) ?? framed
                return .init(x: source.x, y: source.y)
            }
            let shown = controls?.mapAnchor(x: point.x, y: point.y) ?? (x: point.x, y: point.y)
            return .init(x: (shown.x - crop.x) / crop.width, y: (shown.y - crop.y) / crop.height)
        }
        guard mapped.count >= 2 else { return self }
        return kind == .arrow ? .arrow(mapped[0], mapped[1]) : .scribble(mapped)
    }
}

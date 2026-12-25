import Foundation

/// `check`'s note for text over a face (scene plan, package 2, item 3): a title, lower third, sticker, graphic or the
/// captions that cover the eyes or the mouth for a noticeable part of their time. Pure: the Mac measures the finished
/// geometry (the text's box as drawn and the face in the output frame after crop, zoom and turns) and this decides, the
/// same on both platforms (`shared/fixtures/agent-chat/text-over-face-cases.json`).
public enum TextOverFace {
    /// A box covering less than this share of the eyes-and-mouth box only touches the face, as a title at the chin or in
    /// the hair does; at or above it, it covers the eyes or the mouth. On the approved example photos
    /// (`shared/fixtures/clip-frames/faces/README.md`) a one-line title half over the chin or the hairline covers 0, and
    /// one over the eyes or the mouth 0.40–0.42; at 0.15 a title may still clip the brows or the chin.
    public static let coverLimit = 0.15
    /// The text covers the face in at least this share of the frames sampled while it is on screen.
    public static let timeLimit = 0.4
    /// Where the eyes and the mouth sit in Vision's face box when its landmarks are missing (fractions of the box): from
    /// the top of the eyes to the bottom of the lower lip, between the outer eye corners. The mean of the same photos,
    /// whose landmarks put them at 0.22–0.29, 0.74–0.80, 0.22–0.26 and 0.77–0.81.
    public static let featureBand = (left: 0.25, right: 0.77, top: 0.24, bottom: 0.79)

    public enum Kind: String, Codable, Sendable, CaseIterable { case title, lowerThird, sticker, graphic, captions }

    /// A way the tools can place the text elsewhere, tried in this order.
    public enum Move: String, Codable, CodingKeyRepresentable, Sendable, CaseIterable { case down, up, otherSide, otherCorner }

    /// Which text a box is: an effect by its id, or the captions, which are their own case and never an id, so an effect
    /// may be called anything, `captions` too.
    public enum Key: Hashable, Sendable { case effect(String), captions }

    /// Text that can be on screen in the clip. In JSON an effect has its `id`; the captions have none.
    public struct Item: Codable, Sendable, Equatable {
        public var key: Key
        public var kind: Kind
        public var text: String?
        public init(key: Key, kind: Kind, text: String? = nil) { self.key = key; self.kind = kind; self.text = text }
        /// An effect's text.
        public init(id: String, kind: Kind, text: String? = nil) { self.init(key: .effect(id), kind: kind, text: text) }
        /// The captions.
        public static let captions = Item(key: .captions, kind: .captions)

        private enum CodingKeys: String, CodingKey { case id, kind, text }
        public init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            kind = try fields.decode(Kind.self, forKey: .kind)
            key = kind == .captions ? .captions : .effect(try fields.decode(String.self, forKey: .id))
            text = try fields.decodeIfPresent(String.self, forKey: .text)
        }
        public func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            if case .effect(let id) = key { try fields.encode(id, forKey: .id) }
            try fields.encode(kind, forKey: .kind)
            try fields.encodeIfPresent(text, forKey: .text)
        }
    }

    /// One text box as drawn in a sampled frame, and where each possible move would draw it. In JSON an effect's box names
    /// it in `item`; the captions' box has `"captions": true`.
    public struct Box: Codable, Sendable, Equatable {
        public var key: Key
        public var rect: ClipEffect.Rect
        public var moves: [Move: ClipEffect.Rect]?
        public init(key: Key, rect: ClipEffect.Rect, moves: [Move: ClipEffect.Rect]? = nil) {
            self.key = key; self.rect = rect; self.moves = moves
        }
        /// An effect's box.
        public init(item: String, rect: ClipEffect.Rect, moves: [Move: ClipEffect.Rect]? = nil) {
            self.init(key: .effect(item), rect: rect, moves: moves)
        }

        private enum CodingKeys: String, CodingKey { case item, captions, rect, moves }
        public init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            key = try fields.decodeIfPresent(Bool.self, forKey: .captions) == true ? .captions : .effect(try fields.decode(String.self, forKey: .item))
            rect = try fields.decode(ClipEffect.Rect.self, forKey: .rect)
            moves = try fields.decodeIfPresent([Move: ClipEffect.Rect].self, forKey: .moves)
        }
        public func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            switch key {
            case .effect(let id): try fields.encode(id, forKey: .item)
            case .captions: try fields.encode(true, forKey: .captions)
            }
            try fields.encode(rect, forKey: .rect)
            try fields.encodeIfPresent(moves, forKey: .moves)
        }
    }

    /// One sampled frame of the finished clip: its time in seconds into the clip, the eyes and the mouth when a face shows,
    /// and the text boxes on screen. Rects are normalized to the output frame, top-left origin.
    public struct Sample: Codable, Sendable, Equatable {
        public var time: Double
        public var face: ClipEffect.Rect?
        public var boxes: [Box]
        public init(time: Double, face: ClipEffect.Rect?, boxes: [Box]) { self.time = time; self.face = face; self.boxes = boxes }
    }

    /// The eyes-and-mouth box inside Vision's face box when the landmarks are missing.
    public static func features(inFace face: ClipEffect.Rect) -> ClipEffect.Rect {
        ClipEffect.Rect(x: face.x + face.width * featureBand.left, y: face.y + face.height * featureBand.top,
                        width: face.width * (featureBand.right - featureBand.left), height: face.height * (featureBand.bottom - featureBand.top))
    }

    /// The share of `face` that `box` covers, 0–1.
    public static func cover(_ box: ClipEffect.Rect, face: ClipEffect.Rect) -> Double {
        let width = min(box.x + box.width, face.x + face.width) - max(box.x, face.x)
        let height = min(box.y + box.height, face.y + face.height) - max(box.y, face.y)
        guard width > 0, height > 0, face.width > 0, face.height > 0 else { return 0 }
        return width * height / (face.width * face.height)
    }

    public static func covers(_ box: ClipEffect.Rect, face: ClipEffect.Rect) -> Bool { cover(box, face: face) >= coverLimit }

    /// One note per item that covers the face in at least `timeLimit` of its samples, at the first such time. The fix is
    /// the first move that clears the face in every sample where the text and a face show, not only where it covers now, so
    /// a move never trades one covered moment for another; and only a move a tool can make: none for a sticker, whose
    /// corner the timeline tool can't change. No face in a sample, or no samples, means no note.
    public static func lines(_ items: [Item], samples: [Sample]) -> [TimelineCheck.Line] {
        items.compactMap { item in
            let shown = samples.compactMap { sample in sample.boxes.first { $0.key == item.key }.map { (sample, $0) } }
            let covered = shown.filter { sample, box in sample.face.map { covers(box.rect, face: $0) } ?? false }
            guard let first = covered.first, Double(covered.count) >= timeLimit * Double(shown.count) else { return nil }
            let faced = shown.filter { $0.0.face != nil }
            let move = item.kind == .sticker ? nil : Move.allCases.first { move in
                faced.allSatisfy { sample, box in
                    guard let moved = box.moves?[move], let face = sample.face else { return false }
                    return !covers(moved, face: face)
                }
            }
            return TimelineCheck.Line(rule: "text_over_face", severity: .note, text: text(item, at: first.0.time),
                                      fix: move.map { fix($0, item.kind) })
        }
    }

    static func noun(_ kind: Kind) -> String {
        switch kind {
        case .title: "title"
        case .lowerThird: "lower third"
        case .sticker: "sticker"
        case .graphic: "graphic"
        case .captions: "captions"
        }
    }

    static func text(_ item: Item, at seconds: Double) -> String {
        let time = AgentAim.time(seconds)
        if item.kind == .captions { return "The captions cover the face at \(time)." }
        let named = item.text.map { " “\($0)”" } ?? ""
        return "The \(noun(item.kind))\(named) covers the face at \(time)."
    }

    static func fix(_ move: Move, _ kind: Kind) -> String {
        switch move {
        case .down: "Move the \(noun(kind)) down"
        case .up: "Move the \(noun(kind)) up"
        case .otherSide: "Move the \(noun(kind)) to the other side"
        case .otherCorner: "Move the \(noun(kind)) to another corner"
        }
    }
}

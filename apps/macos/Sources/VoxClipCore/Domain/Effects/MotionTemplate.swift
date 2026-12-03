import Foundation

public enum MotionTemplate: Codable, Equatable, Sendable {
    case titleCard(String)
    case kineticCaption(String, position: Position? = nil)
    case logoSting(String, position: Position? = nil)
    case counter(from: Int, to: Int, position: Position? = nil)

    public enum Position: String, Codable, Sendable { case top, center, bottom }

    public var position: Position? {
        switch self {
        case .titleCard: nil
        case .kineticCaption(_, let position), .logoSting(_, let position), .counter(_, _, let position): position
        }
    }

    public var usesFaceSafePlacement: Bool {
        if case .titleCard = self { return false }
        return position == nil
    }

    public struct Placement: Sendable {
        public let position: ClipEffect.Position
        var face: ClosedRange<Double>? = nil
        var caption: ClipEffect.Rect? = nil

        public func topEdge(_ top: Double, height: Double) -> Double {
            let gap = 0.02
            func slot(from start: Double, to end: Double, preferred: Double) -> Double? {
                func fit(_ start: Double, _ end: Double) -> Double? {
                    guard start + height <= end else { return nil }
                    return max(start, min(preferred, end - height))
                }
                guard let caption else { return fit(start, end) }
                return fit(start, min(end, caption.y - gap))
                    ?? fit(max(start, caption.y + caption.height + gap), end)
            }
            guard let face else { return caption == nil ? top : slot(from: 0, to: 1, preferred: top) ?? top }
            return slot(from: 0, to: face.lowerBound - gap, preferred: top)
                ?? slot(from: face.upperBound + gap, to: 1, preferred: face.upperBound + gap) ?? top
        }
    }

    public func placement(in crop: ClipEffect.Rect?, face: ClipEffect.Rect?, motionCrop: ClipEffect.Rect? = nil,
                          caption: ClipEffect.Rect? = nil) -> Placement {
        if case .titleCard = self { return .init(position: .center) }
        if let position, let framePosition = ClipEffect.Position(rawValue: position.rawValue) {
            return .init(position: framePosition)
        }
        var window = crop
        if let crop, let motionCrop {
            window = .init(x: crop.x + motionCrop.x * crop.width, y: crop.y + motionCrop.y * crop.height,
                           width: crop.width * motionCrop.width, height: crop.height * motionCrop.height)
        }
        guard let crop = window, let face, crop.width > 0, crop.height > 0, face.height > 0,
              face.x < crop.x + crop.width, face.x + face.width > crop.x,
              face.y < crop.y + crop.height, face.y + face.height > crop.y else { return .init(position: .top, caption: caption) }
        let faceTop = (face.y - crop.y) / crop.height
        let faceBottom = (face.y + face.height - crop.y) / crop.height
        return .init(position: .top, face: faceTop...faceBottom, caption: caption)
    }

    public var label: String {
        switch self {
        case .titleCard: "Title card"
        case .kineticCaption: "Kinetic caption"
        case .logoSting: "Logo sting"
        case .counter: "Counter"
        }
    }

    private enum Name: String, Codable { case titleCard, kineticCaption, logoSting, counter }
    private enum Keys: String, CodingKey { case name, text, from, to, position }

    var isValid: Bool {
        switch self {
        case .titleCard(let text), .kineticCaption(let text, _): Self.isLine(text, limit: 80)
        case .logoSting(let text, _): Self.isLine(text, limit: 24)
        case .counter(let from, let to, _): (-999_999...999_999).contains(from) && (-999_999...999_999).contains(to)
        }
    }

    private static func isLine(_ text: String, limit: Int) -> Bool {
        !text.isEmpty && text.unicodeScalars.count <= limit && text == text.trimmingCharacters(in: .whitespacesAndNewlines)
            && !text.unicodeScalars.contains { [.control, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) }
    }

    static func read(_ raw: JSONValue, stored: Bool = false) -> Self? {
        guard let fields = raw.aiObject, let name = raw[ai: "name"].aiString.flatMap(Name.init(rawValue:)) else { return nil }
        var position: Position?
        if let field = fields["position"] {
            guard name != .titleCard, let value = field.aiString else { return nil }
            position = Position(rawValue: value)
            guard value == "auto" || position != nil else { return nil }
        } else if stored, name != .titleCard {
            position = name == .kineticCaption ? .bottom : .center
        }
        let keys = Set(fields.keys).subtracting(["position"])
        let template: Self
        if name == .counter {
            guard keys == ["name", "from", "to"], let from = raw[ai: "from"].aiDouble,
                  let to = raw[ai: "to"].aiDouble, let start = Int(exactly: from), let end = Int(exactly: to) else { return nil }
            template = .counter(from: start, to: end, position: position)
        } else {
            guard keys == ["name", "text"], let text = raw[ai: "text"].aiString else { return nil }
            switch name {
            case .titleCard: template = .titleCard(text)
            case .kineticCaption: template = .kineticCaption(text, position: position)
            case .logoSting: template = .logoSting(text, position: position)
            case .counter: return nil
            }
        }
        return template.isValid ? template : nil
    }

    package func presentation(progress: Double) -> (text: String, scale: Double, down: Double) {
        let progress = min(1, max(0, progress))
        switch self {
        case .titleCard(let text):
            let remaining = 1 - min(1, progress / 0.55)
            return (text, 1, 0.06 * remaining * remaining)
        case .kineticCaption(let text, _):
            let words = text.split(whereSeparator: \.isWhitespace)
            let reveal = min(1, progress / 0.75)
            let count = max(1, 1 + Int(reveal * Double(words.count)))
            return (words.prefix(count).joined(separator: " "), 1, 0)
        case .logoSting(let text, _):
            let entrance = min(1, progress / 0.65)
            let scale = entrance < 0.6 ? 0.64 + 0.46 * entrance / 0.6 : 1.10 - 0.10 * (entrance - 0.6) / 0.4
            return (text, scale, 0)
        case .counter(let from, let to, _):
            let fraction = min(1, progress / 0.68)
            let start: Double = Double(from)
            let delta: Double = Double(to) - start
            let interpolated: Double = start + delta * fraction
            let value = Int(interpolated.rounded())
            return (String(value), 1, 0)
        }
    }

    public init(from decoder: any Decoder) throws {
        guard let template = Self.read(try JSONValue(from: decoder), stored: true) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid motion template"))
        }
        self = template
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: Keys.self)
        switch self {
        case .titleCard(let text):
            try values.encode(Name.titleCard, forKey: .name); try values.encode(text, forKey: .text)
        case .kineticCaption(let text, _):
            try values.encode(Name.kineticCaption, forKey: .name); try values.encode(text, forKey: .text)
        case .logoSting(let text, _):
            try values.encode(Name.logoSting, forKey: .name); try values.encode(text, forKey: .text)
        case .counter(let from, let to, _):
            try values.encode(Name.counter, forKey: .name); try values.encode(from, forKey: .from); try values.encode(to, forKey: .to)
        }
        if case .titleCard = self { return }
        try values.encode(position?.rawValue ?? "auto", forKey: .position)
    }
}

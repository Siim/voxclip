import Foundation

public struct CubeLUT: Sendable {
    public struct ParseError: LocalizedError, Equatable {
        public let line: Int
        public var errorDescription: String? { "Invalid LUT at line \(line)." }
    }

    public let title: String?
    private let size: Int
    private let volume: Bool
    private let minimum: SIMD3<Double>
    private let maximum: SIMD3<Double>
    private let entries: [SIMD3<Double>]

    public var dimension: Int { size }
    public var domainMinimum: SIMD3<Double> { minimum }
    public var domainMaximum: SIMD3<Double> { maximum }

    public static func parse(_ text: String) throws -> Self {
        var remaining = text.first == "\u{FEFF}" ? text.dropFirst() : text[...]
        var title: String?
        var size = 0
        var volume = false
        var expected = 0
        var minimum = SIMD3<Double>.zero
        var maximum = SIMD3<Double>(repeating: 1)
        var domainLine = 0
        var line = 0
        var seen = Set<Substring>()
        var entries = [SIMD3<Double>]()
        while !remaining.isEmpty {
            line += 1
            let end = remaining.utf8.firstIndex { $0 == 10 || $0 == 13 } ?? remaining.endIndex
            var fields = remaining[..<end]
            remaining = remaining[(end == remaining.endIndex ? end : remaining.index(after: end))...]
            let keyword = takeField(&fields)
            guard !keyword.isEmpty else { continue }
            switch keyword {
            case "TITLE", "LUT_1D_SIZE", "LUT_3D_SIZE", "DOMAIN_MIN", "DOMAIN_MAX":
                guard entries.isEmpty, seen.insert(keyword).inserted else { throw ParseError(line: line) }
                switch keyword {
                case "TITLE":
                    let value = withoutComment(fields).trimmingCharacters(in: .whitespaces)
                    let label = value.dropFirst().dropLast()
                    guard value.count >= 2, value.first == "\"", value.last == "\"", !label.contains("\"") else {
                        throw ParseError(line: line)
                    }
                    title = String(label)
                case "LUT_1D_SIZE", "LUT_3D_SIZE":
                    let field = takeField(&fields)
                    guard size == 0, !hasField(fields), field.utf8.allSatisfy({ (48...57).contains($0) }),
                          let count = Int(field), (2...65).contains(count) else { throw ParseError(line: line) }
                    size = count
                    volume = keyword == "LUT_3D_SIZE"
                    expected = volume ? count * count * count : count
                default:
                    let first = takeField(&fields)
                    let domain = try triple(first, rest: fields, line: line)
                    if keyword == "DOMAIN_MIN" { minimum = domain } else { maximum = domain }
                    domainLine = line
                }
            default:
                guard size != 0, entries.count < expected else { throw ParseError(line: line) }
                if entries.isEmpty, !validDomain(minimum, maximum) { throw ParseError(line: domainLine) }
                entries.append(try triple(keyword, rest: fields, line: line))
            }
        }
        guard validDomain(minimum, maximum) else { throw ParseError(line: domainLine) }
        guard size != 0, entries.count == expected else { throw ParseError(line: line + 1) }
        return Self(title: title, size: size, volume: volume, minimum: minimum, maximum: maximum, entries: entries)
    }

    public func apply(_ pixel: SIMD3<Double>, amount: Double = 1) -> SIMD3<Double> {
        guard amount > 0 else { return pixel }
        let position = (pixel - minimum) / (maximum - minimum)
        let (red, redMix) = axis(position.x)
        let (green, greenMix) = axis(position.y)
        let (blue, blueMix) = axis(position.z)

        func alongRed(_ row: Int, _ plane: Int) -> SIMD3<Double> {
            let index = (plane * size + row) * size + red
            return Self.mix(entries[index], entries[index + 1], redMix)
        }

        let sample: SIMD3<Double>
        if volume {
            let near = Self.mix(alongRed(green, blue), alongRed(green + 1, blue), greenMix)
            let far = Self.mix(alongRed(green, blue + 1), alongRed(green + 1, blue + 1), greenMix)
            sample = Self.mix(near, far, blueMix)
        } else {
            sample = SIMD3(Self.mix(entries[red], entries[red + 1], redMix).x,
                           Self.mix(entries[green], entries[green + 1], greenMix).y,
                           Self.mix(entries[blue], entries[blue + 1], blueMix).z)
        }
        return Self.mix(pixel, sample, min(amount, 1))
    }

    private func axis(_ value: Double) -> (Int, Double) {
        let position = min(1, max(0, value)) * Double(size - 1)
        let index = min(Int(position), size - 2)
        return (index, position - Double(index))
    }

    private static func mix(_ start: SIMD3<Double>, _ end: SIMD3<Double>, _ amount: Double) -> SIMD3<Double> {
        start * (1 - amount) + end * amount
    }

    private static func validDomain(_ minimum: SIMD3<Double>, _ maximum: SIMD3<Double>) -> Bool {
        let range = maximum - minimum
        return (0..<3).allSatisfy { range[$0] > 0 && Float(range[$0]).isFinite }
    }

    private static func takeField(_ text: inout Substring) -> Substring {
        text = text.drop(while: \.isWhitespace)
        let end = text.firstIndex { $0 == "#" || $0.isWhitespace } ?? text.endIndex
        let field = text[..<end]
        text = text[end...]
        return field
    }

    private static func hasField(_ text: Substring) -> Bool {
        guard let first = text.first(where: { !$0.isWhitespace }) else { return false }
        return first != "#"
    }

    private static func triple(_ first: Substring, rest: Substring, line: Int) throws -> SIMD3<Double> {
        var rest = rest
        let second = takeField(&rest)
        let third = takeField(&rest)
        guard !hasField(rest) else { throw ParseError(line: line) }
        func number(_ value: Substring) throws -> Double {
            guard value.utf8.allSatisfy({ (48...57).contains($0) || [43, 45, 46, 69, 101].contains($0) }),
                  let number = Double(value), Float(number).isFinite else { throw ParseError(line: line) }
            return number
        }
        return try SIMD3(number(first), number(second), number(third))
    }

    private static func withoutComment(_ line: Substring) -> Substring {
        var quoted = false
        for index in line.indices {
            if line[index] == "\"" { quoted.toggle() }
            else if line[index] == "#", !quoted { return line[..<index] }
        }
        return line
    }
}

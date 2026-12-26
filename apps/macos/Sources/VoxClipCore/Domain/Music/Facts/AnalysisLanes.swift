import Foundation

/// A lane of 10 ms mean powers with prefix sums, so any window's power mean is two lookups.
struct PowerLane: Sendable {
    let count: Int
    private let prefix: [Double]

    init(_ values: [Float]) {
        count = values.count
        var prefix = [Double](repeating: 0, count: values.count + 1)
        var sum = 0.0
        for index in values.indices {
            sum += Double(values[index])
            prefix[index + 1] = sum
        }
        self.prefix = prefix
    }

    init(sumOf lanes: [[Float]]) {
        let count = lanes.first?.count ?? 0
        var values = [Float](repeating: 0, count: count)
        for index in 0..<count {
            var sum = 0.0
            for lane in lanes { sum += Double(lane[index]) }
            values[index] = Float(sum)
        }
        self.init(values)
    }

    /// The mean power over frames [start, end), clamped to the lane; 0 for an empty window.
    func mean(_ start: Int, _ end: Int) -> Double {
        let lower = max(0, min(count, start)), upper = max(lower, min(count, end))
        guard upper > lower else { return 0 }
        return max(0, (prefix[upper] - prefix[lower]) / Double(upper - lower))
    }

    func db(_ start: Int, _ end: Int) -> Double { Levels.db(mean(start, end)) }

    func value(_ index: Int) -> Double { mean(index, index + 1) }
}

enum Levels {
    static let floorDb = -120.0
    static let silenceDb = -90.0

    static func db(_ power: Double) -> Double { power > 1e-12 ? max(floorDb, 10 * log10(power)) : floorDb }

    /// The value at `share` (0…1) of the sorted values, index round((count − 1) × share), halves up.
    static func percentile(_ values: [Double], _ share: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let index = Int(EditingPrimitives.jsRound(Double(sorted.count - 1) * share))
        return sorted[max(0, min(sorted.count - 1, index))]
    }

    /// Rounds halves up to `places` decimals: jsRound(x × 10^places) / 10^places.
    static func round(_ value: Double, _ places: Int) -> Double {
        let scale = pow(10, Double(places))
        return EditingPrimitives.jsRound(value * scale) / scale
    }

    static func ms(_ seconds: Double) -> Double { round(seconds, 3) }
    static func tenth(_ db: Double) -> Double { round(db, 1) }

    /// "m:ss.s", tenths rounded half up.
    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "?" }
        let tenths = Int(EditingPrimitives.jsRound(max(0, min(1e7, seconds)) * 10))
        let minutes = tenths / 600, rest = tenths % 600
        let whole = rest / 10, fraction = rest % 10
        return "\(minutes):\(whole < 10 ? "0" : "")\(whole).\(fraction)"
    }

    /// A whole dB number for text, "−" written as "-".
    static func whole(_ db: Double) -> String { db.isFinite ? String(Int(EditingPrimitives.jsRound(max(-1e6, min(1e6, db))))) : "?" }

    /// One decimal, as stored with `tenth`.
    static func oneDecimal(_ value: Double) -> String { value.isFinite ? String(format: "%.1f", round(value, 1)) : "?" }

    /// Three decimals, as stored with `ms`.
    static func threeDecimals(_ value: Double) -> String { value.isFinite ? String(format: "%.3f", round(value, 3)) : "?" }

    static func seconds(_ value: Double) -> String { oneDecimal(value) }
}

/// Frames for a duration at the analysis frame length, halves up.
@inline(__always)
func frames(_ seconds: Double, _ frameSeconds: Double) -> Int { Int(EditingPrimitives.jsRound(seconds / frameSeconds)) }

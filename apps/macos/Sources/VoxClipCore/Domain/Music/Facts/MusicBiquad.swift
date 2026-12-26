import Foundation

/// MusicBiquad coefficients normalised to a0 = 1: y = b0·x + b1·x₋₁ + b2·x₋₂ − a1·y₋₁ − a2·y₋₂, direct form I, Float64.
/// Designs are the RBJ cookbook's (the bilinear transform prewarped at the corner), so C# gets the same numbers from the
/// same three lines.
package struct MusicBiquad: Sendable, Equatable, Codable {
    package let b0, b1, b2, a1, a2: Double

    init(b0: Double, b1: Double, b2: Double, a1: Double, a2: Double) {
        self.b0 = b0; self.b1 = b1; self.b2 = b2; self.a1 = a1; self.a2 = a2
    }

    /// Butterworth sections: one section is Q = 1/√2; a fourth-order Butterworth is Q = 0.5412 then Q = 1.3066.
    package static let butterworthQ = 0.7071067811865476
    package static let fourthOrderQ = (0.5411961001461970, 1.3065629648763766)

    package static func lowPass(_ frequency: Double, q: Double, rate: Double) -> MusicBiquad {
        let w = 2 * Double.pi * frequency / rate, c = cos(w), alpha = sin(w) / (2 * q), a0 = 1 + alpha
        return MusicBiquad(b0: (1 - c) / 2 / a0, b1: (1 - c) / a0, b2: (1 - c) / 2 / a0, a1: -2 * c / a0, a2: (1 - alpha) / a0)
    }

    package static func highPass(_ frequency: Double, q: Double, rate: Double) -> MusicBiquad {
        let w = 2 * Double.pi * frequency / rate, c = cos(w), alpha = sin(w) / (2 * q), a0 = 1 + alpha
        return MusicBiquad(b0: (1 + c) / 2 / a0, b1: -(1 + c) / a0, b2: (1 + c) / 2 / a0, a1: -2 * c / a0, a2: (1 - alpha) / a0)
    }

    /// Band-pass with 0 dB at the centre.
    package static func bandPass(_ frequency: Double, q: Double, rate: Double) -> MusicBiquad {
        let w = 2 * Double.pi * frequency / rate, c = cos(w), alpha = sin(w) / (2 * q), a0 = 1 + alpha
        return MusicBiquad(b0: alpha / a0, b1: 0, b2: -alpha / a0, a1: -2 * c / a0, a2: (1 - alpha) / a0)
    }
}

/// One section's history.
package struct MusicBiquadState: Sendable {
    var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0

    package init() {}

    @inline(__always)
    package mutating func run(_ x: Double, _ c: MusicBiquad) -> Double {
        let y = c.b0 * x + c.b1 * x1 + c.b2 * x2 - c.a1 * y1 - c.a2 * y2
        x2 = x1; x1 = x; y2 = y1; y1 = y
        return y
    }
}

extension MusicBiquad {
    init(_ section: VoiceLabBiquad) {
        self.init(b0: section.b0, b1: section.b1, b2: section.b2, a1: section.a1, a2: section.a2)
    }

    /// The app's BS.1770 K-weighting (`VoiceLabLoudness.kWeighting`) as two sections.
    static func kWeighting(sampleRate: Int) -> (shelf: MusicBiquad, highPass: MusicBiquad) {
        let sections = VoiceLabLoudness.kWeighting(sampleRate: sampleRate)
        return (MusicBiquad(sections.shelf), MusicBiquad(sections.highPass))
    }
}

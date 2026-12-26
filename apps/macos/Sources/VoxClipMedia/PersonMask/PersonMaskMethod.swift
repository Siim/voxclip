import Foundation

/// How masks are made. The app uses `standard`. Every setting is part of `version`, so masks made one way are never
/// handed out for another. The prototype's other engines and scale-ups were measured and dropped (REPORT of package 3).
public struct PersonMaskMethod: Sendable, Hashable, Codable, CustomStringConvertible {
    /// The Vision request that finds the people.
    public enum Engine: String, Sendable, Hashable, Codable, CaseIterable {
        /// `VNGeneratePersonSegmentationRequest` at its accurate quality, a new request for every picture (no state).
        case segmentationAccurate
    }

    /// How the small mask is brought up to the frame's size.
    public enum Upscale: String, Sendable, Hashable, Codable, CaseIterable {
        /// Plain bilinear scaling.
        case bilinear
    }

    public var engine: Engine
    public var upscale: Upscale
    /// A per-pixel median of the frame's mask and its two neighbours' (before scaling up).
    public var smoothing: Bool
    /// The stored mask's longer side; a bigger recording is masked at this size, a smaller one at its own.
    public var longSide: Int
    /// Segmentation only: an empty mask unless Vision's body or face detector finds someone in the same frame.
    public var gate: Bool

    public init(engine: Engine, upscale: Upscale, smoothing: Bool, longSide: Int = 1920, gate: Bool = false) {
        self.engine = engine; self.upscale = upscale; self.smoothing = smoothing; self.longSide = longSide; self.gate = gate
    }

    /// The method picked by measuring.
    /// Accurate person segmentation (it includes Vision's own matting), scaled bilinearly: the tightest edge and the
    /// cleanest word behind the hair of everything measured. The median with the two neighbouring frames halves the
    /// shimmer of a still edge on real footage; the gate keeps an empty room empty.
    public static let standard = PersonMaskMethod(engine: .segmentationAccurate, upscale: .bilinear, smoothing: true, gate: true)

    /// Changes whenever the masks would come out different: the folder name and a check inside every file.
    public var version: String {
        "pm\(Self.formatGeneration)-\(engine.rawValue)-\(upscale.rawValue)\(smoothing ? "-median3" : "")\(gate ? "-gated" : "")-\(longSide)"
    }

    /// Raise when the mask code changes what it writes for the same settings. 2: files of 30 pictures by number, new
    /// Vision requests for every picture, no smoothing next to a picture without a person, presence from the final mask.
    /// 3: no smoothing across a cut inside the recording.
    static let formatGeneration: UInt16 = 3

    public var description: String { version }
}

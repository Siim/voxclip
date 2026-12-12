import AppKit
import VoxClipCore

/// Shapes drawn over the Parts (V1) and Voice (A1) lanes after their content (issue #136, doc/design.md §5.2): a 45°
/// hatch over removed take, a join's stepped voice edge, and a picture transition's ramps. Colour never carries them
/// alone: each is a hatch, a step or a ramp, in `cut.stroke` (removed material) or `accent.text` (ink) with a halo.
struct TimelineLaneMarks: Equatable {
    enum RampShape: Equatable { case cross, dip, slide }
    /// A join's edges in lane points: the picture's (from the top) and the voice's (to the bottom).
    struct Step: Equatable {
        var picture: CGFloat
        var voice: CGFloat
    }
    /// A transition's span in lane points and its silhouette.
    struct Ramp: Equatable {
        var lower: CGFloat
        var upper: CGFloat
        var shape: RampShape
    }
    var hatches: [ClosedRange<CGFloat>] = []
    var steps: [Step] = []
    var ramps: [Ramp] = []
    /// The closed cuts the lane draws on Edited, in lane points: the canvas's shared selection (G18, L2).
    var cuts: [CGFloat] = []

    /// Stripes 2 pt wide across, one every 6 pt, over a 16% fill (design §5.2, cut word range).
    static let hatchPeriod: CGFloat = 6
    static let hatchStripe: CGFloat = 1.4
    static let hatchFill: CGFloat = 0.16
    static let strokeWidth: CGFloat = 1.5

    static func shape(_ transition: JoinTransition) -> RampShape {
        switch transition {
        case .dipBlack, .dipWhite: .dip
        case .push, .whip: .slide
        case .cut, .dissolve: .cross
        }
    }

    @MainActor func draw(in context: CGContext, header: CGFloat, size: CGSize) {
        guard !hatches.isEmpty || !steps.isEmpty || !ramps.isEmpty else { return }
        context.saveGState()
        context.clip(to: CGRect(x: header, y: 0, width: max(0, size.width - header), height: size.height))
        drawHatches(in: context, height: size.height, width: size.width)
        drawRamps(in: context, height: size.height)
        drawSteps(in: context, height: size.height)
        context.restoreGState()
    }

    @MainActor private func drawHatches(in context: CGContext, height: CGFloat, width: CGFloat) {
        guard !hatches.isEmpty else { return }
        let coral = DesignValues.nsColor("cut.stroke")
        let rects = hatches.map { CGRect(x: $0.lowerBound, y: 0, width: $0.upperBound - $0.lowerBound, height: height) }
        context.saveGState()
        context.setFillColor(coral.withAlphaComponent(coral.alphaComponent * Self.hatchFill).cgColor)
        context.fill(rects)
        context.clip(to: rects)
        // One cached stripe path for the lane (G16), stroked once over every span: a halo in the window colour under each
        // coral stripe keeps it 3:1 over a ghosted waveform (G14).
        let stripes = Self.stripes(width: width, height: height)
        context.addPath(stripes)
        context.setStrokeColor(DesignValues.nsColor("bg.window").cgColor)
        context.setLineWidth(Self.hatchStripe + 1)
        context.strokePath()
        context.addPath(stripes)
        context.setStrokeColor(coral.cgColor)
        context.setLineWidth(Self.hatchStripe)
        context.strokePath()
        context.restoreGState()
    }

    /// The lane's 45° stripes, one every `hatchPeriod` from x 0, so a stripe keeps its place as a span grows. Built once
    /// for each lane size.
    private struct StripeSize: Hashable {
        let width: CGFloat
        let height: CGFloat
    }
    @MainActor private static var stripeCache: [StripeSize: CGPath] = [:]
    @MainActor static func stripes(width: CGFloat, height: CGFloat) -> CGPath {
        let size = StripeSize(width: width, height: height)
        if let cached = stripeCache[size] { return cached }
        if stripeCache.count >= 8 { stripeCache.removeAll() }
        let path = CGMutablePath()
        var x: CGFloat = -height
        while x < width {
            path.move(to: CGPoint(x: x, y: height))
            path.addLine(to: CGPoint(x: x + height, y: 0))
            x += hatchPeriod
        }
        stripeCache[size] = path
        return path
    }

    @MainActor private func drawSteps(in context: CGContext, height: CGFloat) {
        guard !steps.isEmpty else { return }
        let path = CGMutablePath()
        let middle: CGFloat = (height / 2).rounded()
        for step in steps {
            path.move(to: CGPoint(x: step.picture, y: 0))
            path.addLine(to: CGPoint(x: step.picture, y: middle))
            path.addLine(to: CGPoint(x: step.voice, y: middle))
            path.addLine(to: CGPoint(x: step.voice, y: height))
        }
        stroke(path, in: context)
    }

    @MainActor private func drawRamps(in context: CGContext, height: CGFloat) {
        guard !ramps.isEmpty else { return }
        let path = CGMutablePath()
        let top: CGFloat = 2
        let bottom: CGFloat = height - 2
        for ramp in ramps {
            let middle: CGFloat = (ramp.lower + ramp.upper) / 2
            switch ramp.shape {
            case .cross:
                path.move(to: CGPoint(x: ramp.lower, y: top))
                path.addLine(to: CGPoint(x: ramp.upper, y: bottom))
                path.move(to: CGPoint(x: ramp.lower, y: bottom))
                path.addLine(to: CGPoint(x: ramp.upper, y: top))
            case .dip:
                path.move(to: CGPoint(x: ramp.lower, y: top))
                path.addLine(to: CGPoint(x: middle, y: bottom))
                path.addLine(to: CGPoint(x: ramp.upper, y: top))
            case .slide:
                path.move(to: CGPoint(x: ramp.lower, y: bottom))
                path.addLine(to: CGPoint(x: middle, y: top))
                path.move(to: CGPoint(x: middle, y: bottom))
                path.addLine(to: CGPoint(x: ramp.upper, y: top))
            }
        }
        stroke(path, in: context)
    }

    /// Ink with a 1 pt halo in the window colour, so it reads over frames and the waveform.
    @MainActor private func stroke(_ path: CGPath, in context: CGContext) {
        context.setLineJoin(.miter)
        context.addPath(path)
        context.setStrokeColor(DesignValues.nsColor("bg.window").cgColor)
        context.setLineWidth(Self.strokeWidth + 2)
        context.strokePath()
        context.addPath(path)
        context.setStrokeColor(DesignValues.nsColor("accent.text").cgColor)
        context.setLineWidth(Self.strokeWidth)
        context.strokePath()
    }
}

/// A join's 18 × 12 template glyph for the join row (issue #136): crossing ramps for a dissolve, a V for a dip, a
/// slide for a push or whip, a step for a J or L cut (the voice edge left or right of the picture's), else a cut line.
enum TimelineJoinGlyph {
    static let size = NSSize(width: 18, height: 12)

    static func image(for join: TimelineJoinGraphic) -> NSImage {
        let image = NSImage(size: size, flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.setStrokeColor(NSColor.black.cgColor)
            context.setLineWidth(1.5)
            context.addPath(path(for: join))
            context.strokePath()
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func path(for join: TimelineJoinGraphic) -> CGPath {
        let path = CGMutablePath()
        let left: CGFloat = 1, right: CGFloat = 17, top: CGFloat = 1, bottom: CGFloat = 11, middle: CGFloat = 9
        if join.transition != .cut {
            switch TimelineLaneMarks.shape(join.transition) {
            case .cross:
                path.move(to: CGPoint(x: left, y: top)); path.addLine(to: CGPoint(x: right, y: bottom))
                path.move(to: CGPoint(x: left, y: bottom)); path.addLine(to: CGPoint(x: right, y: top))
            case .dip:
                path.move(to: CGPoint(x: left, y: top)); path.addLine(to: CGPoint(x: middle, y: bottom))
                path.addLine(to: CGPoint(x: right, y: top))
            case .slide:
                path.move(to: CGPoint(x: left, y: bottom)); path.addLine(to: CGPoint(x: middle, y: top))
                path.move(to: CGPoint(x: middle, y: bottom)); path.addLine(to: CGPoint(x: right, y: top))
            }
        } else if join.audioOffset != 0 {
            let voice: CGFloat = join.audioOffset < 0 ? 4 : 14
            path.move(to: CGPoint(x: middle, y: 0)); path.addLine(to: CGPoint(x: middle, y: 6))
            path.addLine(to: CGPoint(x: voice, y: 6)); path.addLine(to: CGPoint(x: voice, y: 12))
        } else {
            path.move(to: CGPoint(x: middle, y: 0)); path.addLine(to: CGPoint(x: middle, y: 12))
        }
        return path
    }
}

extension TimelineSpeech {
    /// The timeline's join and seam text in the user's language (G10): each whole template from the app's "Timeline"
    /// strings table, English where it has none, with seconds in the user's locale.
    static let localized = TimelineSpeech(
        templates: Dictionary(uniqueKeysWithValues: Key.allCases.map { key in
            (key, Bundle.main.localizedString(forKey: "timeline.\(key.rawValue)", value: englishTemplates[key], table: "Timeline"))
        }),
        seconds: { TimelineGraphics.seconds($0, locale: .current) })
}

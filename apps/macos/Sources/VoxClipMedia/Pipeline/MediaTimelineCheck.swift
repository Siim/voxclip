import Foundation
import VoxClipCore

public enum MediaTimelineCheck {
    /// The export's render request for a clip of a project, built by the host as its export builds it.
    public typealias Render = @Sendable (_ project: Project, _ clipID: String) async throws -> RenderRequest

    /// `render` lets the check measure text over a face on the finished picture (scene plan, package 2, item 3); without it,
    /// or with no text on screen, the check renders nothing.
    public static func run(project: Project, clipID: String, names: [String], shared: SharedResources?, projectURL: URL?,
                           render: Render? = nil) async -> JSONValue {
        var bounds: [String: MediaInterval] = [:]
        if let clip = project.edits.clips.first(where: { $0.id == clipID }),
           clip.playParts.dropFirst().contains(where: { $0.transition != nil && $0.transition != .cut }) {
            let clock = ProjectClock.build(project)
            let references = [project.media.source] + project.media.additionalSources
            for region in clock.regions {
                guard let reference = references.first(where: { $0.contentKey == region.key }),
                      let url = try? HarnessTools.sourceURL(reference, projectURL: projectURL),
                      let recording = try? await CompositionRecording(url: url, includesAudio: false) else { continue }
                bounds[region.key] = StoryPictureLayer.pictureBounds(recording.videoRange, scale: Int32(clock.sampleRate), offset: Int64(region.offsetSamples))
            }
        }
        let checked = HarnessTools.timelineCheck(project: project, clipID: clipID, names: names, shared: shared,
                                                 projectURL: projectURL, pictureBounds: bounds)
        guard let render, TextOverFaceCheck.hasText(project, clipID: clipID),
              case .object(var fields) = checked, case .array(var lines)? = fields["lines"] else { return checked }
        // A clip that can't be drawn already has its blocker above; the note only adds what it measured.
        guard let notes = try? await TextOverFaceCheck.lines(project: project, clipID: clipID, render: render), !notes.isEmpty else { return checked }
        lines += notes.map { line in
            var value: [String: JSONValue] = ["rule": .string(line.rule), "severity": .string(line.severity.rawValue), "text": .string(line.text)]
            if let fix = line.fix { value["fix"] = .string(fix) }
            return .object(value)
        }
        fields["lines"] = .array(lines)
        return .object(fields)
    }
}

/// The text-over-face note's measurement: a few frames of the finished clip while its text is on screen, the text boxes
/// as drawn and the eyes and mouth from Vision on the camera's picture without text, decided by `TextOverFace`.
enum TextOverFaceCheck {
    /// Frames looked at per text while it is on screen, and per check in all.
    static let samplesPerText = 4
    static let samplesPerCheck = 8
    /// Vision looks at the camera's picture at most this many pixels on its long edge.
    static let faceEdge = 640

    /// Whether anything the note measures is on screen in the clip: read from the project alone, so a clip without text
    /// never builds a render.
    static func hasText(_ project: Project, clipID: String) -> Bool {
        if ClipEffects.rendered(in: project, clipID: clipID).contains(where: { kind(of: $0) != nil }) { return true }
        return project.captionSettings(forClip: clipID).styleId != "off"
    }

    static func kind(of effect: ClipEffect) -> TextOverFace.Kind? {
        switch effect.kind {
        case .title: .title
        case .lowerThird: .lowerThird
        case .sticker: .sticker
        case .motionTemplate:
            if case .titleCard? = effect.template { nil } else { .graphic }
        default: nil
        }
    }

    static func lines(project: Project, clipID: String, render: MediaTimelineCheck.Render) async throws -> [TimelineCheck.Line] {
        let request = try await render(project, clipID)
        let timeline = request.timeline
        let timing = request.speedTiming
        var items: [TextOverFace.Item] = []
        var visible: [[Range<Double>]] = []
        for effect in request.effects?.effects ?? [] {
            guard let kind = kind(of: effect) else { continue }
            let start = timing.rendered(timeline.mapTime(effect.start)), end = timing.rendered(timeline.mapEndTime(effect.end))
            guard end > start else { continue }
            let text: String? = kind == .graphic ? effect.template.flatMap(Self.text) : effect.text
            items.append(.init(id: effect.id, kind: kind, text: text))
            visible.append([start..<end])
        }
        // The captions show only while a page does: pages can have gaps between them.
        let pages = (request.captionLayout?.track.pages ?? request.captions.pages).compactMap { page -> Range<Double>? in
            let start = timing.rendered(page.start), end = timing.rendered(page.end)
            return end > start ? start..<end : nil
        }
        if !pages.isEmpty {
            items.append(.captions)
            visible.append(pages)
        }
        guard !items.isEmpty else { return [] }
        let times = sampleTimes(visible)
        // Without the clip's graphics: the check looks for the speaker, and graphics not drawn yet never stop it (review 4b, 11).
        var camera = request
        camera.scene = nil
        let graph = try await CompositionBuilder().build(camera, pictureOnly: true)
        let capturer = try ClipStillCapturer(graph)
        // Two items never share a key: an effect is its id and the captions their own case, so no id can collide with them.
        let kinds = Dictionary(items.map { ($0.key, $0.kind) }, uniquingKeysWith: { first, _ in first })
        var samples: [TextOverFace.Sample] = []
        for time in times {
            try Task.checkCancellation()
            let still = try await capturer.frame(at: time)
            // The picture is drawn into a bitmap on the Vision queue too, never on a Swift worker.
            let geometry = try still.textGeometry(kinds: kinds)
            var face: ClipEffect.Rect?
            if let camera = geometry.camera, !geometry.boxes.isEmpty {
                face = try await VisionQueue.run(camera) { try AppleFrameVision.faceFeatures(try $0.bitmap(edge: faceEdge)) }
            }
            samples.append(.init(time: still.renderedTime.seconds, face: face, boxes: geometry.boxes))
        }
        return withExtendedLifetime(graph) { TextOverFace.lines(items, samples: samples) }
    }

    /// `samplesPerText` times spread evenly over the time each text is really on screen (the union of its intervals, so
    /// caption pages with gaps between them are sampled where a page shows), at most `samplesPerCheck` in all, evenly
    /// chosen, in order.
    static func sampleTimes(_ visible: [[Range<Double>]]) -> [Double] {
        var times: Set<Double> = []
        for intervals in visible {
            var union: [Range<Double>] = []
            for interval in intervals.filter({ !$0.isEmpty }).sorted(by: { $0.lowerBound < $1.lowerBound }) {
                if let last = union.last, interval.lowerBound <= last.upperBound {
                    union[union.count - 1] = last.lowerBound..<max(last.upperBound, interval.upperBound)
                } else { union.append(interval) }
            }
            let total = union.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
            guard total > 0 else { continue }
            for index in 0..<samplesPerText {
                var offset = total * (Double(index) + 0.5) / Double(samplesPerText)
                for interval in union {
                    let length = interval.upperBound - interval.lowerBound
                    if offset < length {
                        times.insert(((interval.lowerBound + offset) * 1000).rounded() / 1000)
                        break
                    }
                    offset -= length
                }
            }
        }
        let all = times.sorted()
        guard all.count > samplesPerCheck else { return all }
        return (0..<samplesPerCheck).map { all[$0 * all.count / samplesPerCheck] }
    }

    static func text(_ template: MotionTemplate) -> String? {
        switch template {
        case .titleCard(let text), .kineticCaption(let text, _), .logoSting(let text, _): text
        case .counter(_, let to, _): String(to)
        }
    }
}

import Foundation

/// One frame a host drew for `read_frames` with `picture` finished: the clip as its export draws it.
public struct HarnessFinishedFrame: Sendable, Equatable {
    /// The frame drawn, on the clip's rendered clock (seconds into the finished clip, on its frame grid).
    public let renderedSeconds: Double
    /// The frame as a base64 JPEG, at most 480 px on its long edge, as the source thumbnails are.
    public let jpeg: String
    /// The creator's own Context demo picture or recording is on screen in this frame.
    public let showsContextDemo: Bool

    public init(renderedSeconds: Double, jpeg: String, showsContextDemo: Bool = false) {
        self.renderedSeconds = renderedSeconds
        self.jpeg = jpeg
        self.showsContextDemo = showsContextDemo
    }
}

/// A host's drawing of `clipID` in `project` at rendered seconds, in order, through the export's own route; the render is
/// built once for the call and let go of when it returns.
public typealias HarnessFinishedDraw = @Sendable (_ project: Project, _ clipID: String, _ renderedSeconds: [Double]) async throws
    -> [HarnessFinishedFrame]

/// `read_frames` with `picture` finished (scene plan, package 2): the times Claude already knows, on the project clock,
/// mapped onto one clip's rendered clock through its edit plan and speed, then drawn by the host.
public enum HarnessFinishedPicture {
    /// The creator's own Context demo picture or recording never goes to the chat in a finished frame. The spec lets only
    /// the creator's own Send share an edited frame (a mark, ADR-R48 point 6), and the chat never reads the creator's files
    /// (agent-chat-proposals.md, "Open Context Demo"), so a frame that shows it is left out and the answer says so.
    public static let showsContextDemo = false

    /// What a host says when it can't draw, beyond the errors the render itself throws.
    public enum Failure: Error, Sendable { case captionStyle }

    /// The words the app already uses for what stopped the drawing: a missing recording, a caption style that can't load,
    /// or a picture that can't be drawn.
    static func reason(_ error: any Error) -> String {
        switch error {
        case Failure.captionStyle: return "Captions are not available in this build. Your video and edits are still here."
        case VoxClipError.mediaMissing: return "The project's source video is missing. Relink it in VoxClip."
        case let error as VoxClipError:
            if case .recordingMissing = error, let text = error.errorDescription { return text }
            if case .everythingCut = error { return "The clip has nothing to play." }
            return "VoxClip couldn’t draw the finished picture."
        case let error as HarnessError: return error.localizedDescription
        default: return "VoxClip couldn’t draw the finished picture."
        }
    }

    /// Where one requested project-clock time plays in the clip.
    struct Target: Equatable {
        let requested: Double
        let edited: Double
        let rendered: Double
    }

    static func targets(_ times: [Double], clipID: String, project: Project) throws -> (targets: [Target], timeline: RenderTimeline, timing: ClipSpeedTiming) {
        guard let timeline = try? RenderCallerInputs.timeline(project: project, clipID: clipID), timeline.outputSamples > 0 else {
            throw HarnessError.invalid("The clip has nothing to play.")
        }
        let speed = ClipControlsProject.controls(for: clipID, in: project)?.speed ?? 1
        let timing = ClipSpeedTiming(speed: speed, timeline: timeline, effects: ClipEffects.rendered(in: project, clipID: clipID))
        let pieces = TimelinePieces(timeline).pieces.filter { !$0.source.isEmpty }
        let targets = try times.map { time in
            let edited = timeline.mapTime(time)
            // A cut or outside time maps to a kept edge, which maps back to another moment: never shown in its place.
            guard abs(timeline.sourceTime(edited) - time) < AgentAim.markFrameTolerance,
                  pieces.contains(where: { $0.source.contains(time) }) else {
                throw HarnessError.invalid(refusal(time, nearest: nearest(time, in: pieces, rate: timeline.sampleRate)))
            }
            return Target(requested: time, edited: edited, rendered: timing.rendered(edited))
        }
        return (targets, timeline, timing)
    }

    /// The refusal for a time that doesn't play in the clip, naming the nearest one that does.
    static func refusal(_ time: Double, nearest: Double?) -> String {
        guard let nearest else { return "Time \(seconds(time)) is cut from this clip or outside it." }
        return "Time \(seconds(time)) is cut from this clip or outside it; the nearest time that plays is \(seconds(nearest))."
    }

    /// The project-clock time nearest `time` that plays in the clip: inside a kept piece, its last frame for a later one.
    static func nearest(_ time: Double, in pieces: [TimelinePiece], rate: Double) -> Double? {
        pieces.map { piece in
            let last = max(piece.source.lowerBound, piece.source.upperBound - 1 / rate)
            return min(max(time, piece.source.lowerBound), last)
        }.min { abs($0 - time) < abs($1 - time) }
    }

    /// Seconds as the tool's numbers read: at most two decimals, no trailing zeros.
    static func seconds(_ value: Double) -> String {
        var text = String(format: "%.2f", (value * 100).rounded() / 100)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    static func read(_ fields: [String: JSONValue], times: [Double], project: Project, draw: HarnessFinishedDraw?) async throws -> HarnessResult {
        guard case .string(let clipID)? = fields["clipId"], project.edits.clips.contains(where: { $0.id == clipID }) else {
            throw HarnessError.invalid("Choose a clip id from read_clips.")
        }
        let (targets, timeline, timing) = try targets(times, clipID: clipID, project: project)
        guard let draw else { throw HarnessError.invalid("The finished picture isn’t available in this host.") }
        let drawn: [HarnessFinishedFrame]
        do { drawn = try await draw(project, clipID, targets.map(\.rendered)) }
        catch is CancellationError { throw CancellationError() }
        catch { throw HarnessError.invalid(reason(error)) }
        guard drawn.count == targets.count else { throw HarnessError.invalid("VoxClip couldn’t draw the finished picture.") }
        var entries: [JSONValue] = []
        var images: [HarnessResult.Frame] = []
        var withheld: [String] = []
        for (target, frame) in zip(targets, drawn) {
            let actual = timeline.sourceTime(timing.edited(frame.renderedSeconds))
            var entry: [String: JSONValue] = ["requested": .number(target.requested), "actual": .number(actual),
                                              "clipSeconds": .number(frame.renderedSeconds)]
            if frame.showsContextDemo && !showsContextDemo {
                entry["shown"] = .bool(false)
                withheld.append(seconds(target.requested))
            } else {
                images.append(.init(requested: target.requested, actual: actual, jpeg: frame.jpeg))
            }
            entries.append(.object(entry))
        }
        var result: [String: JSONValue] = ["picture": .string("finished"), "clipId": .string(clipID), "frames": .array(entries)]
        if !withheld.isEmpty {
            let list = withheld.joined(separator: ", ")
            result["notShown"] = .string("The creator's own Context demo picture or recording is on screen at \(list), and the chat doesn't look at it, so \(withheld.count == 1 ? "that frame isn't" : "those frames aren't") shown.")
        }
        return .init(result, images: images)
    }
}

import Foundation

/// One frame a host drew for `read_frames` with `picture` finished: the clip as its export draws it.
public struct HarnessFinishedFrame: Sendable, Equatable {
    /// The frame drawn, on the clip's rendered clock (seconds into the finished clip, on its frame grid).
    public let renderedSeconds: Double
    /// The frame as a base64 JPEG, at most 480 px on its long edge, as the source thumbnails are.
    public let jpeg: String
    /// A picture the chat may not see is on screen in this frame (`HarnessFinishedPicture.showsPrivatePictures`); unless
    /// that switch is on, the host drew no JPEG for it.
    public let showsPrivatePicture: Bool

    public init(renderedSeconds: Double, jpeg: String, showsPrivatePicture: Bool = false) {
        self.renderedSeconds = renderedSeconds
        self.jpeg = jpeg
        self.showsPrivatePicture = showsPrivatePicture
    }
}

/// A host's drawing of `clipID` in `project` at rendered seconds, in order, through the export's own route; the render is
/// built once for the call and let go of when it returns.
public typealias HarnessFinishedDraw = @Sendable (_ project: Project, _ clipID: String, _ renderedSeconds: [Double]) async throws
    -> [HarnessFinishedFrame]

/// `read_frames` with `picture` finished (scene plan, package 2): the times Claude already knows, on the project clock,
/// mapped onto one clip's rendered clock through its edit plan and speed, then drawn by the host.
public enum HarnessFinishedPicture {
    /// Pictures the chat may not see never go to it in a finished frame: the creator's own Context demo picture or
    /// recording, and footage a source read can't show (a companion recording outside the project clock, such as an
    /// untranscribed screen recording, and a screenshot or stack made from one). The spec lets only the creator's own Send
    /// share an edited frame (a mark, ADR-R48 point 6), and the chat never reads the creator's files (agent-chat-proposals.md,
    /// "Open Context Demo"), so a frame that shows one is left out and the answer says so. This one line turns them on.
    public static let showsPrivatePictures = false

    /// What a host says when it can't draw, beyond the errors the render itself throws.
    public enum Failure: Error, Sendable { case captionStyle }

    /// The words the app already uses for what stopped the drawing: a missing recording, a caption style that can't load,
    /// or a picture that can't be drawn.
    static func reason(_ error: any Error) -> String {
        switch error {
        case Failure.captionStyle: return "Captions are not available in this build. Your video and edits are still here."
        case VoxClipError.mediaMissing: return "The project's source video is missing. Relink it in VoxClip."
        case let error as VoxClipError:
            // Never the recording's label: it can be the file's own name.
            if case .recordingMissing = error { return "A recording of the clip is missing. Relink it in VoxClip." }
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

    /// What `read` draws: the project, and the paid things a proposal asks for that aren't bought, which stay out of it.
    struct Basis {
        var project: Project
        var clipID: String?
        var unbought: [AgentTurn.Offer.Kind] = []
    }

    /// The staged proposal `id` applied for one look (the command line and its MCP server): the review Keep would make, in
    /// memory only. A proposal that was replaced, kept or dismissed in VoxClip, or that the project moved past, is refused.
    /// Each timeline is its own Keep row and its own look: the proposal's id names a clip's only timeline, and `id#index`
    /// one of several timelines on one clip. One of several is never picked silently.
    static func staged(_ id: String, clipID: String?, project: Project, projectURL: URL?, shared: SharedResources?, cache: URL?) throws -> Basis {
        guard let projectURL, let proposal = try HarnessInbox.read(for: projectURL) else {
            throw HarnessError.invalid("No proposal is waiting for review, so there's none to show. Propose the timeline again.")
        }
        let parts = id.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let base = parts[0]
        guard proposal.id.uuidString.lowercased() == base.lowercased() else {
            throw HarnessError.invalid("Proposal \(base) isn't the one waiting for review: it was replaced, kept or undone in VoxClip.")
        }
        try proposal.validateRevision(of: project)
        let clips = try proposal.timelines.indices.map { try proposal.clipID(at: $0) }
        func names(_ indices: [Int]) -> String { indices.map { "\(base)#\($0)" }.joined(separator: ", ") }
        let index: Int
        if parts.count == 2 {
            guard let number = Int(parts[1]), String(number) == parts[1], clips.indices.contains(number) else {
                throw HarnessError.invalid("Proposal \(base) has no timeline \(parts[1]). Name one: \(names(Array(clips.indices))).")
            }
            if let clipID, clips[number] != clipID {
                throw HarnessError.invalid("Timeline \(number) of proposal \(base) changes clip \(clips[number]), not \(clipID).")
            }
            index = number
        } else if let clipID {
            let matching = clips.indices.filter { clips[$0] == clipID }
            guard let found = matching.first else {
                let unique = clips.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
                throw HarnessError.invalid("Proposal \(id) doesn't change clip \(clipID). Choose one of its clips: \(unique.joined(separator: ", ")).")
            }
            guard matching.count == 1 else {
                throw HarnessError.invalid("Proposal \(id) changes clip \(clipID) in more than one timeline. Name one: \(names(matching)).")
            }
            index = found
        } else {
            guard clips.count == 1 else {
                throw HarnessError.invalid(Set(clips).count == clips.count
                    ? "Choose one of the proposal's clips: \(clips.joined(separator: ", "))."
                    : "Name one of the proposal's timelines: \(names(Array(clips.indices))).")
            }
            index = 0
        }
        let transcript = proposal.timelines[index].recordingKey.flatMap { HarnessRecording.cachedTranscript($0, cache: cache ?? DataLocations().cache) }
        let review = try proposal.review(project, shared: shared ?? SharedResources.locate(), at: index, recordingTranscript: transcript, preview: true)
        let unbought: [AgentTurn.Offer.Kind] = review.pending.compactMap { operation in
            switch operation.action {
            case .music: .generateMusic
            case .rewrite: .revoice
            case .asset(let asset) where asset.kind == .illustration: .illustration
            default: nil
            }
        }
        return Basis(project: review.project, clipID: clips[index], unbought: unbought)
    }

    /// The sentence that says which paid things the picture leaves out because nobody bought them yet; nil when none.
    public static func notInPicture(_ kinds: [AgentTurn.Offer.Kind]) -> String? {
        let order: [(AgentTurn.Offer.Kind, String)] = [(.revoice, "the voice rewrite"), (.lipSync, "the lip sync"),
                                                       (.illustration, "the illustration"), (.generateMusic, "the generated music")]
        let names = order.filter { kinds.contains($0.0) }.map(\.1)
        guard let last = names.last else { return nil }
        let list = names.count == 1 ? last : names.dropLast().joined(separator: ", ") + " and " + last
        return "Not in the picture: \(list), which \(names.count == 1 ? "isn't" : "aren't") bought yet."
    }

    static func read(_ fields: [String: JSONValue], times: [Double], project: Project, chat: Bool, projectURL: URL?,
                     shared: SharedResources?, cache: URL?, draw: HarnessFinishedDraw?) async throws -> HarnessResult {
        var basis = Basis(project: project, clipID: fields["clipId"]?.aiString)
        if let named = fields["clipId"], named.aiString == nil { throw HarnessError.invalid("Choose a clip id from read_clips.") }
        var proposalID: String?
        if let value = fields["proposal"] {
            guard case .string(let id) = value, !id.isEmpty, id.count <= 200 else {
                throw HarnessError.invalid("Name a proposal that propose_timeline returned.")
            }
            proposalID = id
            // The in-app chat's project already holds its proposals; its dispatch checked this one belongs to the turn.
            if !chat { basis = try staged(id, clipID: basis.clipID, project: project, projectURL: projectURL, shared: shared, cache: cache) }
        }
        let project = basis.project
        guard let clipID = basis.clipID, project.edits.clips.contains(where: { $0.id == clipID }) else {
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
            if frame.showsPrivatePicture && !showsPrivatePictures {
                entry["shown"] = .bool(false)
                withheld.append(seconds(target.requested))
            } else {
                images.append(.init(requested: target.requested, actual: actual, jpeg: frame.jpeg))
            }
            entries.append(.object(entry))
        }
        var result: [String: JSONValue] = ["picture": .string("finished"), "clipId": .string(clipID), "frames": .array(entries)]
        if let proposalID { result["proposal"] = .string(proposalID) }
        if let unbought = notInPicture(basis.unbought) { result["notInPicture"] = .string(unbought) }
        if !withheld.isEmpty {
            let list = withheld.joined(separator: ", ")
            result["notShown"] = .string("The creator's own picture, or a recording the chat can't read, is on screen at \(list), so \(withheld.count == 1 ? "that frame isn't" : "those frames aren't") shown.")
        }
        return .init(result, images: images)
    }
}

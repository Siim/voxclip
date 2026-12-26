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
    /// The clip's graphics were drawn with a plain grey card in place of each of the creator's own pictures (scene plan
    /// package 5, decision 5): the chat sees the layout, never the picture.
    public let greyCards: Bool

    public init(renderedSeconds: Double, jpeg: String, showsPrivatePicture: Bool = false, greyCards: Bool = false) {
        self.renderedSeconds = renderedSeconds
        self.jpeg = jpeg
        self.showsPrivatePicture = showsPrivatePicture
        self.greyCards = greyCards
    }
}

/// One moment a host draws: where it plays in the finished clip, and the rendered span of the kept stretch it is in.
public struct HarnessFinishedTime: Sendable, Equatable {
    /// Seconds into the finished clip.
    public let seconds: Double
    /// The rendered span of the stretch `seconds` is in, half open.
    public let piece: Range<Double>

    public init(seconds: Double, piece: Range<Double>) {
        self.seconds = seconds
        self.piece = piece
    }

    /// The first output frame at or after `seconds` that starts inside `piece`, on a grid of `fps` frames a second, or the
    /// stretch's last frame when none starts after it (review 2 of the finished picture, finding I), held to the `count`
    /// frames the render writes (second review, J). The paused picture and the cover show the frame that contains a time;
    /// a moment asked for here is usually where something starts, and a beat or a title starts on the first frame at or
    /// after its start (`SceneTiming.clusters`), so that frame is its first picture. The start of a stretch never shows
    /// the frame of the stretch before it, which can be another shot, and a stretch after the last written frame holds
    /// none; nil when the stretch holds no frame of its own.
    public func frame(fps: Double, count: Int = .max) -> Double? {
        guard fps.isFinite, fps > 0, seconds.isFinite, count > 0 else { return nil }
        let first = max(0, (piece.lowerBound * fps - 1e-9).rounded(.up))
        let last = min(Double(count - 1), (piece.upperBound * fps - 1e-9).rounded(.up) - 1)
        guard first <= last else { return nil }
        return min(max((seconds * fps - 1e-9).rounded(.up), first), last) / fps
    }
}

/// A host's drawing of `clipID` in `project` at the given moments, in order, through the export's own route; the render is
/// built once for the call and let go of when it returns.
public typealias HarnessFinishedDraw = @Sendable (_ project: Project, _ clipID: String, _ times: [HarnessFinishedTime]) async throws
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
    /// What a look says when the clip's graphics hold one of the creator's own pictures.
    static let greyCardsNote = "The creator's own pictures in the graphics show as plain grey cards of the same size: judge the layout, not the picture."

    /// What a host says when it can't draw, beyond the errors the render itself throws: a caption style that can't load, or
    /// the moment at `noFrame`'s index whose stretch holds no output frame of its own (said before anything is drawn).
    public enum Failure: Error, Sendable, Equatable { case captionStyle, noFrame(Int) }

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

    /// A stretch of the clip that plays without a cut: its project-clock span and its rendered span, both half open.
    struct Span: Equatable {
        let source: Range<Double>
        let rendered: Range<Double>
    }

    /// Where one requested project-clock time plays in the clip, and the stretch it plays in.
    struct Target: Equatable {
        let requested: Double
        let edited: Double
        let rendered: Double
        let span: Span
    }

    /// The clip's kept stretches, with the picture cut out of revoiced footage split off first: a time in such a cut plays
    /// no picture of its own, so it is cut like any other.
    static func spans(_ timeline: RenderTimeline, timing: ClipSpeedTiming) -> [Span] {
        var stretches: [(source: Range<Double>, edited: Range<Double>)] = []
        switch timeline {
        case .legacy:
            stretches = TimelinePieces(timeline).pieces.map { ($0.source, $0.edited) }
        case .voiceLab(let plan):
            let rate = plan.sampleRate
            for piece in plan.pieces where piece.outputEndSample > piece.outputStartSample {
                let end = max(piece.sourceStartSample, piece.sourceEndSample)
                let edited = Double(piece.outputStartSample) / rate..<Double(piece.outputEndSample) / rate
                let cuts = (piece.segmentId.flatMap { plan.videoCuts[$0] } ?? []).sorted { $0.startSample < $1.startSample }
                guard !cuts.isEmpty else {
                    stretches.append((Double(piece.sourceStartSample) / rate..<Double(end) / rate, edited))
                    continue
                }
                var start = piece.sourceStartSample
                func keep(_ upper: Int64) {
                    guard upper > start else { return }
                    let lower = start == piece.sourceStartSample ? edited.lowerBound : plan.mapTime(Double(start) / rate)
                    let higher = upper == end ? edited.upperBound : plan.mapTime(Double(upper) / rate)
                    stretches.append((Double(start) / rate..<Double(upper) / rate, lower..<max(lower, higher)))
                }
                for cut in cuts where cut.endSample > start && cut.startSample < end {
                    keep(max(start, cut.startSample))
                    start = max(start, cut.endSample)
                }
                keep(end)
            }
        }
        return stretches.filter { !$0.source.isEmpty }.map { stretch in
            let lower = timing.rendered(stretch.edited.lowerBound), upper = timing.rendered(stretch.edited.upperBound)
            return Span(source: stretch.source, rendered: lower..<max(lower, upper))
        }
    }

    /// The stretch `time` plays in, or nil when it is cut or outside the clip. A cut or outside time maps to a kept edge,
    /// which maps back to another moment: never shown in its place.
    static func span(of time: Double, in spans: [Span], timeline: RenderTimeline) -> Span? {
        guard time.isFinite, abs(timeline.sourceTime(timeline.mapTime(time)) - time) < AgentAim.markFrameTolerance else { return nil }
        return spans.first { $0.source.contains(time) }
    }

    static func targets(_ times: [Double], clipID: String, project: Project) throws -> (targets: [Target], timeline: RenderTimeline, timing: ClipSpeedTiming, spans: [Span]) {
        guard let timeline = try? RenderCallerInputs.timeline(project: project, clipID: clipID), timeline.outputSamples > 0 else {
            throw HarnessError.invalid("The clip has nothing to play.")
        }
        let speed = ClipControlsProject.controls(for: clipID, in: project)?.speed ?? 1
        let timing = ClipSpeedTiming(speed: speed, timeline: timeline, effects: ClipEffects.rendered(in: project, clipID: clipID))
        let spans = spans(timeline, timing: timing)
        let targets = try times.map { time in
            guard let span = span(of: time, in: spans, timeline: timeline) else {
                throw HarnessError.invalid(refusal(time, nearest: nearest(time, in: spans, timeline: timeline, fps: OutputSizing.frameRate(of: project))))
            }
            let edited = timeline.mapTime(time)
            return Target(requested: time, edited: edited, rendered: timing.rendered(edited), span: span)
        }
        return (targets, timeline, timing, spans)
    }

    /// The refusal for a time that doesn't play in the clip, naming the nearest one that does.
    static func refusal(_ time: Double, nearest: String?) -> String {
        guard let nearest else { return "Time \(seconds(time)) is cut from this clip or outside it." }
        return "Time \(seconds(time)) is cut from this clip or outside it; the nearest time that plays is \(nearest)."
    }

    /// The project-clock time nearest `time` that plays in the clip, written so that it plays when it is asked for: inside
    /// a stretch other than `excluding` that holds a frame at `fps` by `HarnessFinishedTime.frame(fps:)`, the rule the
    /// drawing uses, with as many decimals as staying inside takes.
    static func nearest(_ time: Double, in spans: [Span], timeline: RenderTimeline, fps: Double, excluding: Span? = nil) -> String? {
        var best: (distance: Double, text: String)?
        for span in spans where span != excluding
            && HarnessFinishedTime(seconds: span.rendered.lowerBound, piece: span.rendered).frame(fps: fps) != nil {
            let last = max(span.source.lowerBound, span.source.upperBound - 1 / timeline.sampleRate)
            let candidate = min(max(time, span.source.lowerBound), last)
            for decimals in 2...6 {
                let text = seconds(candidate, decimals: decimals)
                guard let value = Double(text), Self.span(of: value, in: spans, timeline: timeline) == span else { continue }
                if best.map({ abs(value - time) < $0.distance }) ?? true { best = (abs(value - time), text) }
                break
            }
        }
        return best?.text
    }

    /// Seconds as the tool's numbers read: at most `decimals` decimals (two unless more are needed), no trailing zeros.
    static func seconds(_ value: Double, decimals: Int = 2) -> String {
        let scale = pow(10, Double(decimals))
        var text = String(format: "%.\(decimals)f", (value * scale).rounded() / scale)
        while text.contains("."), text.hasSuffix("0") { text.removeLast() }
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
        let (targets, timeline, timing, spans) = try targets(times, clipID: clipID, project: project)
        guard let draw else { throw HarnessError.invalid("The finished picture isn’t available in this host.") }
        let drawn: [HarnessFinishedFrame]
        do { drawn = try await draw(project, clipID, targets.map { HarnessFinishedTime(seconds: $0.rendered, piece: $0.span.rendered) }) }
        catch is CancellationError { throw CancellationError() }
        catch Failure.noFrame(let index) where targets.indices.contains(index) {
            let target = targets[index]
            let nearest = nearest(target.requested, in: spans, timeline: timeline, fps: OutputSizing.frameRate(of: project), excluding: target.span)
            throw HarnessError.invalid("Time \(seconds(target.requested)) plays for less than one frame of the finished clip"
                + (nearest.map { "; the nearest time that plays is \($0)." } ?? "."))
        }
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
        if drawn.contains(where: \.greyCards) { result["greyCards"] = .string(greyCardsNote) }
        if !withheld.isEmpty {
            let list = withheld.joined(separator: ", ")
            result["notShown"] = .string("The creator's own picture, or a recording the chat can't read, is on screen at \(list), so \(withheld.count == 1 ? "that frame isn't" : "those frames aren't") shown.")
        }
        return .init(result, images: images)
    }
}

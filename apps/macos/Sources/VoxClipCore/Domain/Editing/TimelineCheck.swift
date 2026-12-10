import Foundation

public enum TimelineCheck {
    public struct Line: Codable, Equatable, Sendable {
        public enum Severity: String, Codable, Sendable { case blocker, note }
        public let rule: String
        public let severity: Severity
        public let text: String
        public let fix: String?
    }

    public struct Targets: Sendable {
        public var names: [String]
        public var captionStyle: CaptionStyle?
        public var missingMediaKeys: Set<String>
        public var pictureBounds: [String: MediaInterval]

        public init(names: [String] = [], captionStyle: CaptionStyle? = nil, missingMediaKeys: Set<String> = [], pictureBounds: [String: MediaInterval] = [:]) {
            self.names = names
            self.captionStyle = captionStyle
            self.missingMediaKeys = missingMediaKeys
            self.pictureBounds = pictureBounds
        }
    }

    static func namedPlatforms(in request: String) -> [String] {
        request.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains {
            $0 == "X" || $0.lowercased() == "twitter"
        } ? ["X"] : []
    }

    public static func run(project: Project, clipId: String, targets: Targets = .init()) -> [Line] {
        let empty = Line(rule: "empty_clip", severity: .blocker, text: "The clip has nothing to play.", fix: "Keep part of the clip")
        guard let clip = project.edits.clips.first(where: { $0.id == clipId }) else { return [empty] }
        var lines: [Line] = []
        func add(_ rule: String, _ text: String, _ fix: String, severity: Line.Severity = .blocker) {
            lines.append(.init(rule: rule, severity: severity, text: text, fix: fix))
        }

        let clock = ProjectClock.build(project)
        let parts = clip.singlePartClips()
        var recordings: Set<String> = []
        var crossing = false
        var missingRecording = false
        let unavailable = targets.missingMediaKeys
        let missingPrefixes = (project.media.spokenSources ?? []).filter { source in
            !clock.regions.contains { $0.key == source.sourceKey }
        }.map(\.wordIdPrefix)
        for part in parts {
            let bounds = [part.startWordId, part.endWordId]
            let regions = bounds.compactMap { clock.region(of: $0) }
            recordings.formUnion(regions.map(\.key))
            if regions.count == 2, regions[0].key != regions[1].key { crossing = true }
            if bounds.contains(where: { id in missingPrefixes.contains { id.hasPrefix($0) } }) { missingRecording = true }
        }
        if crossing { add("part_crosses_recordings", "A part crosses recordings.", "Split the part by recording") }
        if missingRecording || !recordings.isDisjoint(with: unavailable) {
            add("missing_recording", "A recording file is missing.", "Relink the recording")
        }
        let media = [project.media.source] + project.media.additionalSources
        if project.media.footage.contains(where: { item in
            item.clipID == clipId && !media.contains { $0.footageKey == item.footage.sourceKey && !unavailable.contains($0.contentKey) }
        }) {
            add("missing_footage", "A footage file is missing.", "Relink the footage")
        }
        if project.agentThread?.turns.contains(where: { turn in
            turn.isPending && turn.changes.contains { change in
                change.state == .applied &&
                    (try? AgentTurns.planUndo(project, turnId: turn.id, changeId: change.id).conflictingPaths.isEmpty) == false
            }
        }) == true {
            add("pending_conflict", "A pending change conflicts with a later edit.", "Resolve the pending change")
        }
        guard !crossing else { return lines }
        guard let timeline = try? RenderCallerInputs.timeline(project: project, clipID: clipId), timeline.outputSamples > 0 else {
            return missingRecording ? lines : lines + [empty]
        }
        let speed = ClipControlsProject.controls(for: clipId, in: project)?.speed ?? 1
        let timing = ClipSpeedTiming(speed: speed, timeline: timeline, effects: ClipEffects.rendered(in: project, clipID: clipId))
        let duration = timing.rendered(timeline.duration)
        let plan: EditPlan?
        switch timeline {
        case .legacy(let legacy): plan = legacy
        case .voiceLab: plan = try? RenderCallerInputs.editPlan(project: project, clipID: clipId)
        }
        let words = clock.words
        if let plan, cutsThroughWord(plan, words: words) { add("cut_inside_word", "A cut lands inside a word.", "Move the cut between words") }
        if let plan, !missingRecording {
            for join in StoryJoins.resolve(clip, clock: clock, plan: plan, pictureBounds: targets.pictureBounds) {
                if let warning = join.warning(rate: plan.sampleRate) { add("shortened_transition", warning, "Shorten the transition", severity: .note) }
            }
            for join in StoryJoins.audio(clip, clock: clock, plan: plan, edits: project.edits) {
                if let warning = join.warning(rate: plan.sampleRate) { add("shortened_audio_join", warning, "Shorten the audio offset", severity: .note) }
            }
        }
        if let limit = project.clipStyle?.maxLengthSec, duration > Double(limit) {
            add("style_length", "The edited clip is longer than the \(limit)-second clip style limit.", "Shorten the clip", severity: .note)
        }
        if targets.names.contains(where: { ["x", "twitter"].contains($0.lowercased()) }), duration > 140 {
            add("platform_length", "The edited clip is longer than X's 2:20 limit.", "Shorten the clip")
        }
        if let music = MusicProject.entry(for: clipId, in: project) {
            let voice = clock.regions.filter { recordings.contains($0.key) }.map(\.gainDb).min() ?? 0
            let peak = music.segments?.map { $0.gainDb + max(0, $0.gainPoints?.map(\.db).max() ?? 0) }.max() ?? 0
            let headroom = music.ducking ? abs(music.duckDb ?? MusicMix.duckDb) : 0
            if music.gainDb + peak > voice - headroom {
                add("music_duck", "Music is too close to the voice level.", "Lower the music", severity: .note)
            }
        }
        if let plan { lines += placement(project, clipId: clipId, targets: targets, plan: plan, words: words) }
        return lines
    }

    private static func cutsThroughWord(_ plan: EditPlan, words: [TimedWord]) -> Bool {
        let rate = plan.sampleRate
        let edges = plan.kept.flatMap { [$0.startSample, $0.endSample] }.sorted()
        var index = 0
        for word in words where word.kind == .word {
            let start = EditingPrimitives.jsRound(word.start * rate), end = EditingPrimitives.jsRound(word.end * rate)
            while index < edges.count, Double(edges[index]) <= start { index += 1 }
            if index < edges.count, Double(edges[index]) < end { return true }
        }
        return false
    }

    private static func placement(_ project: Project, clipId: String, targets: Targets, plan: EditPlan, words: [TimedWord]) -> [Line] {
        let settings = project.captionSettings(forClip: clipId)
        let kept = plan.kept.sorted { $0.startSample < $1.startSample }
        var interval = 0
        let wordCount = words.count { word in
            let sample = EditingPrimitives.jsRound(word.start * plan.sampleRate)
            while interval < kept.count, Double(kept[interval].endSample) <= sample { interval += 1 }
            return word.kind == .word && !word.text.isEmpty && interval < kept.count && Double(kept[interval].startSample) <= sample
        }
        let title = ClipEffects.rendered(in: project, clipID: clipId).filter { $0.kind == .title && !($0.text ?? "").isEmpty }
        let shapes = targets.names.compactMap(AspectRatio.init(rawValue:))
        let defaults = project.clipStyle?.shapes ?? []
        let requested = shapes.isEmpty ? (defaults.isEmpty ? [project.export.aspect] : defaults) : shapes
        var seen: Set<AspectRatio> = []
        return requested.filter { seen.insert($0).inserted }.flatMap { shape -> [Line] in
            let frame = frame(for: shape, project: project)
            let width = Double(frame.width), height = Double(frame.height)
            let aspect = CaptionStyleResolver.aspect(width: frame.width, height: frame.height)
            let bands = CaptionSafeZones.bands(aspectClass: aspect)
            var lines: [Line] = []
            if wordCount > 0, settings.styleId != "off", let style = targets.captionStyle {
                let input = CaptionLayoutInput(style: style.id, frame: frame, language: "und", duration: 0,
                    captions: .init(overrides: settings.overrides, position: settings.position, positionByAspect: settings.positionByAspect), words: [])
                if let resolved = try? CaptionStyleResolver.resolve(style, input: input) {
                    let rect = captionRect(resolved, width: width, height: height, portrait: aspect == "portrait", wordCount: wordCount)
                    for band in bands where CaptionSafeZones.reaches(band, rect: rect) {
                        lines.append(.init(rule: "caption_band", severity: .blocker,
                            text: "Captions reach into the \(shape.rawValue) \(band.edge.rawValue) band.", fix: "Centre captions"))
                    }
                }
            }
            let titleHeight = min(width, height) / height * 0.075 * 1.81
            for band in bands where title.contains(where: { effect in
                let center = effect.position == .center ? 0.5 : effect.position == .bottom ? 0.76 : 0.14
                return CaptionSafeZones.reaches(band, rect: .init(x: 0, y: center - titleHeight / 2, width: 1, height: titleHeight))
            }) {
                lines.append(.init(rule: "title_band", severity: .blocker,
                    text: "A title reaches into the \(shape.rawValue) \(band.edge.rawValue) band.", fix: "Centre the title"))
            }
            return lines
        }
    }

    private static func captionRect(_ style: CaptionStyle, width: Double, height: Double, portrait: Bool, wordCount: Int) -> CaptionRect {
        let reference = style.font.sizeRef == .shortEdge ? min(width, height) : style.font.sizeRef == .height ? height : width
        let font = style.font.sizeSh * style.font.sizeScale * reference / height
        let lines = max(1, min(wordCount, style.layout.maxWords, style.layout.maxLines))
        let padding = style.box.map { $0.scope == .word ? 0 : $0.paddingYEm * 2 } ?? 0
        let envelope = font * (Double(lines) * style.font.lineHeightEm + Double(lines - 1) * style.layout.lineGapEm + padding)
        let y = style.position.y - (style.position.anchorY == .center ? envelope / 2 : style.position.anchorY == .bottom ? envelope : 0)
        let top = portrait ? 0.06 : 0.05, bottom = portrait ? 0.90 : 0.93
        let placed = envelope > bottom - top ? (top + bottom - envelope) / 2 : max(top, min(y, bottom - envelope))
        return .init(x: 0, y: placed, width: 1, height: envelope)
    }

    private static func frame(for shape: AspectRatio, project: Project) -> CaptionLayoutInput.Frame {
        switch shape {
        case .landscape: return .init(width: 1920, height: 1080)
        case .portrait: return .init(width: 1080, height: 1920)
        case .square: return .init(width: 1080, height: 1080)
        case .source:
            if let video = project.media.source.video, video.width > 0, video.height > 0 {
                let rotated = Int(video.rotationDegrees) % 180 != 0
                return .init(width: rotated ? video.height : video.width, height: rotated ? video.width : video.height)
            }
            return .init(width: 1920, height: 1080)
        }
    }
}

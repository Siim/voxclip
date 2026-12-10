enum AgentAimBounds {
    struct Range {
        let wordIDs: Set<String>
        let pauses: [String: TimeRange]
        let caption: String
        let context: JSONValue
    }

    static func resolveRange(_ aim: AgentAim?, project: Project) -> Range? {
        guard let aim, aim.kind == .range, let start = aim.start, let end = aim.end else { return nil }
        let timeline = AgentAimContext.timeline(project, clipID: aim.clipId)
        let lower = min(max(0, start), timeline?.duration ?? 0)
        let upper = min(max(lower, end), timeline?.duration ?? 0)
        var wordIDs: Set<String> = []
        var pauses: [String: TimeRange] = [:]
        if let timeline, aim.normalized(duration: timeline.duration, frameRate: project.media.source.video?.frameRate ?? 30,
                                        sampleRate: timeline.sampleRate) != nil {
            func contains(_ start: Double, _ end: Double) -> Bool {
                let first = timeline.mapTime(start)
                let last = timeline.mapEndTime(end)
                return last > first && first >= lower && last <= upper
            }
            let clock = ProjectClock.build(project)
            for word in clock.words where contains(word.start, word.end) { wordIDs.insert(word.id) }
            for pause in (try? clock.pauses(thresholdSeconds: project.edits.pauseThresholdSeconds)) ?? [] where contains(pause.start, pause.end) {
                pauses[pause.id] = TimeRange(start: pause.start, end: pause.end)
            }
        }
        return Range(wordIDs: wordIDs, pauses: pauses, caption: AgentAim.span(lower, upper), context: AgentAimContext.build(aim, project: project))
    }

    static let changeRefusal = "Outside what the creator pointed at (this change). Change only inside it, or ask."

    static func require(_ aim: AgentAim?, range: Range?, project: Project, arguments: JSONValue, revision: String?, appliesStyleKit: Bool) throws {
        if let aim, aim.kind == .change {
            let change = project.agentThread?.turns.first { $0.id == aim.turnId }?.changes.first { $0.id == aim.changeId }
            let clipIDs = Set((change?.patch ?? []).compactMap { patch -> String? in
                guard let tokens = AgentPatchPath.tokens(patch.path) else { return nil }
                if tokens.starts(with: [.key("edits"), .key("clips")]), tokens.count > 2, case .member(let id) = tokens[2] { return id }
                if tokens.first == .key("clipControls"), tokens.count > 1, case .member(let id) = tokens[1] { return id }
                return nil
            })
            let clips = project.edits.clips
            let target = change?.clipId ?? (clipIDs.count == 1 ? clipIDs.first : (clips.count == 1 ? clips.first?.id : nil))
            let proposals = arguments[ai: "timelines"].aiArray.isEmpty ? [arguments] : arguments[ai: "timelines"].aiArray
            guard !appliesStyleKit, let target, proposals.count == 1, proposals.first?[ai: "clipId"].aiString == target else {
                throw HarnessError.invalid(changeRefusal)
            }
            return
        }
        guard let aim, aim.kind == .range || aim.kind == .words else { return }
        let proposals = arguments[ai: "timelines"].aiArray.isEmpty ? [arguments] : arguments[ai: "timelines"].aiArray
        let clock = ProjectClock.build(project)
        let words = clock.words
        let selected = Set(aim.wordIds ?? [])
        var allowedPauses: [Int: Pause]? = nil
        if let range {
            let pauses = (try? clock.pauses(thresholdSeconds: project.edits.pauseThresholdSeconds)) ?? []
            allowedPauses = Dictionary(uniqueKeysWithValues: pauses.compactMap { pause in
                range.pauses[pause.id] == TimeRange(start: pause.start, end: pause.end) ? (pause.afterIndex, pause) : nil
            })
        }
        for proposal in proposals {
            let target = proposal[ai: "clipId"].aiString
            let timeline = AgentAimContext.timeline(project, clipID: aim.kind == .range ? aim.clipId : target)
            var caption = range?.caption ?? "these words"
            var allowed: Set<Int> = []
            if let range, let timeline {
                for (index, word) in words.enumerated() where range.wordIDs.contains(word.id) {
                    if timeline.mapEndTime(word.end) > timeline.mapTime(word.start) { allowed.insert(index) }
                }
            }
            if aim.kind == .words, let timeline {
                for (index, word) in words.enumerated() where selected.contains(word.id) && clock.region(of: word.id)?.key == aim.recordingKey {
                    if timeline.mapEndTime(word.end) > timeline.mapTime(word.start) { allowed.insert(index) }
                }
                if let first = allowed.min(), let last = allowed.max() {
                    caption = AgentAim.span(timeline.mapTime(words[first].start), timeline.mapEndTime(words[last].end))
                }
            }
            guard !appliesStyleKit, revision == nil, let timeline, let target, aim.clipId == nil || target == aim.clipId,
                  !allowed.isEmpty || allowedPauses?.isEmpty == false, let fields = proposal.aiObject,
                  fields.allSatisfy({ fits($0.key, $0.value, allowed: allowed, allowedPauses: allowedPauses) }) else {
                throw HarnessError.invalid("Outside what the creator pointed at (\(caption)). Change only inside it, or ask.")
            }
            if let allowedPauses, let cuts = fields["pauseCuts"]?.aiArray, !cuts.isEmpty {
                let targetTimeline = aim.clipId == nil ? AgentAimContext.timeline(project, clipID: target) : nil
                // The pause edit runs in the active scope, so a story there that already tightened the pause counts too.
                let activeTimeline = project.edits.activeClipId.flatMap { $0 == target ? nil : AgentAimContext.timeline(project, clipID: $0) }
                for cut in cuts {
                    guard let after = cut[ai: "afterWord"].aiInt, let pause = allowedPauses[after],
                          !allowed.contains(after) || !allowed.contains(after + 1) else { continue }
                    if shortened(pause, on: timeline) || targetTimeline.map({ shortened(pause, on: $0) }) == true
                        || activeTimeline.map({ shortened(pause, on: $0) }) == true {
                        throw HarnessError.invalid("This pause is already tightened. Point at the words around it, or ask.")
                    }
                }
            }
        }
    }

    private static func shortened(_ pause: Pause, on timeline: RenderTimeline) -> Bool {
        let visible = timeline.mapEndTime(pause.end) - timeline.mapTime(pause.start)
        return visible + 1 / timeline.sampleRate < pause.end - pause.start
    }

    private static func fits(_ field: String, _ value: JSONValue, allowed: Set<Int>, allowedPauses: [Int: Pause]?) -> Bool {
        if field == "clipId" || field == "reason" { return true }
        guard ["cuts", "pauseCuts", "corrections", "rewrites", "effects"].contains(field), case .array(let entries) = value else { return false }
        for entry in entries {
            let first = entry[ai: field == "corrections" ? "word" : field == "pauseCuts" ? "afterWord" : "startWord"].aiInt
            guard let first else { return false }
            if field == "pauseCuts", let allowedPauses {
                guard allowedPauses[first] != nil else { return false }
                continue
            }
            guard allowed.contains(first) else { return false }
            let last = field == "corrections" ? first : field == "pauseCuts" ? first + 1 : entry[ai: "endWord"].aiInt
            guard let last, allowed.contains(last), last >= first, last - first < allowed.count,
                  (first...last).allSatisfy(allowed.contains) else { return false }
        }
        return true
    }
}

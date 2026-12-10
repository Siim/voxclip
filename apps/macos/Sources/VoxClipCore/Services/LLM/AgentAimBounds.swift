enum AgentAimBounds {
    struct Range {
        let wordIDs: Set<String>
        let caption: String
        let context: JSONValue
    }

    static func resolveRange(_ aim: AgentAim?, project: Project) -> Range? {
        guard let aim, aim.kind == .range, let start = aim.start, let end = aim.end else { return nil }
        let timeline = AgentAimContext.timeline(project, clipID: aim.clipId)
        let lower = min(max(0, start), timeline?.duration ?? 0)
        let upper = min(max(lower, end), timeline?.duration ?? 0)
        var wordIDs: Set<String> = []
        if let timeline, aim.normalized(duration: timeline.duration, frameRate: project.media.source.video?.frameRate ?? 30,
                                        sampleRate: timeline.sampleRate) != nil {
            for word in ProjectClock.build(project).words {
                let first = timeline.mapTime(word.start)
                let last = timeline.mapEndTime(word.end)
                if last > first, first >= lower, last <= upper { wordIDs.insert(word.id) }
            }
        }
        return Range(wordIDs: wordIDs, caption: AgentAim.span(lower, upper), context: AgentAimContext.build(aim, project: project))
    }

    static func require(_ aim: AgentAim?, range: Range?, project: Project, arguments: JSONValue, revision: String?) throws {
        guard let aim, aim.kind == .range || aim.kind == .words else { return }
        let proposals = arguments[ai: "timelines"].aiArray.isEmpty ? [arguments] : arguments[ai: "timelines"].aiArray
        let clock = ProjectClock.build(project)
        let words = clock.words
        let selected = Set(aim.wordIds ?? [])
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
            guard revision == nil, timeline != nil, let target, aim.clipId == nil || target == aim.clipId,
                  !allowed.isEmpty, let fields = proposal.aiObject, fields.allSatisfy({ fits($0.key, $0.value, allowed: allowed) }) else {
                throw HarnessError.invalid("Outside what the creator pointed at (\(caption)). Change only inside it, or ask.")
            }
        }
    }

    private static func fits(_ field: String, _ value: JSONValue, allowed: Set<Int>) -> Bool {
        if field == "clipId" || field == "reason" { return true }
        guard ["cuts", "pauseCuts", "corrections", "rewrites", "effects"].contains(field), case .array(let entries) = value else { return false }
        for entry in entries {
            let first = entry[ai: field == "corrections" ? "word" : field == "pauseCuts" ? "afterWord" : "startWord"].aiInt
            guard let first, allowed.contains(first) else { return false }
            let last = field == "corrections" ? first : field == "pauseCuts" ? first + 1 : entry[ai: "endWord"].aiInt
            guard let last, allowed.contains(last), last >= first, last - first < allowed.count,
                  (first...last).allSatisfy(allowed.contains) else { return false }
        }
        return true
    }
}

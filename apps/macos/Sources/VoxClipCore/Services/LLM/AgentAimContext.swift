import Foundation

enum AgentAimContext {
    static func timeline(_ project: Project, clipID: String?) -> RenderTimeline? { AgentAim.timeline(project, clipID: clipID) }

    static func build(_ aim: AgentAim, project: Project) -> JSONValue {
        var result: [String: JSONValue] = ["kind": .string(aim.kind.rawValue)]
        if let clipID = aim.clipId { result["clipId"] = .string(clipID) }
        switch aim.kind {
        case .clip: break
        case .moment, .mark:
            if let seconds = aim.seconds {
                result["seconds"] = .number(min(max(0, seconds), timeline(project, clipID: aim.clipId)?.duration ?? 0))
            }
            if let shape = aim.shape, let region = shape.region {
                let encoder = JSONEncoder(), decoder = JSONDecoder()
                result["shape"] = (try? encoder.encode(shape)).flatMap { try? decoder.decode(JSONValue.self, from: $0) }
                result["region"] = (try? encoder.encode(region)).flatMap { try? decoder.decode(JSONValue.self, from: $0) }
            }
        case .range:
            var words: [JSONValue] = []
            if let start = aim.start, let end = aim.end, let timeline = timeline(project, clipID: aim.clipId) {
                let lower = min(max(0, start), timeline.duration)
                let upper = min(max(lower, end), timeline.duration)
                result["start"] = .number(lower)
                result["end"] = .number(upper)
                if upper > lower {
                    for word in ProjectClock.build(project).words {
                        let start = max(lower, timeline.mapTime(word.start))
                        let end = min(upper, timeline.mapEndTime(word.end))
                        guard end > start else { continue }
                        words.append(row(word, project: project, start: start, end: end))
                    }
                }
            }
            result["words"] = .array(words)
        case .words:
            if let key = aim.recordingKey { result["recordingKey"] = .string(key) }
            let clock = ProjectClock.build(project)
            let ids = Set(aim.wordIds ?? [])
            result["words"] = .array(clock.words.compactMap { word in
                guard ids.contains(word.id), clock.region(of: word.id)?.key == aim.recordingKey else { return nil }
                return row(word, project: project, start: word.start, end: word.end)
            })
        case .change:
            result["turnId"] = aim.turnId.map(JSONValue.string)
            result["changeId"] = aim.changeId.map(JSONValue.string)
            if let change = project.agentThread?.turns.first(where: { $0.id == aim.turnId })?.changes.first(where: { $0.id == aim.changeId }) {
                result["changes"] = .array(change.patch.map { .object(["path": .string($0.path), "before": $0.before, "after": $0.after]) })
                if let alternates = change.alternates, alternates.count > 1 {
                    result["alternates"] = .array(alternates.map { .object(["id": .string($0.id), "label": .string($0.label)]) })
                    if let chosen = change.chosenAlternate { result["chosenAlternate"] = .string(chosen) }
                }
            }
        }
        return .object(result)
    }

    private static func row(_ word: TimedWord, project: Project, start: Double, end: Double) -> JSONValue {
        .object(["id": .string(word.id), "text": .string(project.edits.corrections[word.id] ?? word.text),
                 "start": .number(start), "end": .number(end)])
    }
}

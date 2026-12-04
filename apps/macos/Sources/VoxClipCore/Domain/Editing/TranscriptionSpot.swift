import Foundation

public struct TranscriptionSpot: Equatable, Sendable {
    public let id: String
    public let start: Double
    public let end: Double
    public let sourceKey: String?
    private let markerStart: Double
    private let markerEnd: Double
    private let previousId: String?
    private let nextId: String?
    private var isCut = false
    private var cutEdge: Double?

    public func matchesMarker(_ other: Self) -> Bool {
        id == other.id && sourceKey == other.sourceKey && markerStart == other.markerStart && markerEnd == other.markerEnd
            && previousId == other.previousId && nextId == other.nextId && isCut == other.isCut && cutEdge == other.cutEdge
    }

    public static func targets(in transcript: Transcript, ids: Set<String>? = nil) -> [Self] {
        targets(in: transcript, ids: ids, sourceKey: nil, prefix: "")
    }

    public static func targets(in project: Project, ids: Set<String>? = nil) -> [Self] {
        guard let transcript = project.transcript else { return [] }
        let primary = targets(in: transcript, ids: ids, sourceKey: project.media.source.contentKey, prefix: "")
        let companions = (project.media.spokenSources ?? []).flatMap {
            targets(in: $0.transcript, ids: ids, sourceKey: $0.sourceKey, prefix: $0.wordIdPrefix)
        }
        let cutWords = Set(project.edits.cutWordIds)
        return (primary + companions).compactMap { spot in
            guard project.edits.corrections[spot.id] == nil else { return nil }
            var target = spot
            target.isCut = cutWords.contains(spot.id)
            target.cutEdge = project.edits.cutEdges[spot.id]
            return target
        }
    }

    private static func targets(in transcript: Transcript, ids: Set<String>?, sourceKey: String?, prefix: String) -> [Self] {
        transcript.words.enumerated().compactMap { index, word in
            let id = prefix + word.id
            guard word.isUnclearSpeech, ids?.contains(id) != false else { return nil }
            let start = max(0, word.start - 0.15)
            let end = min(transcript.durationSeconds, word.end + 0.15)
            guard end > start else { return nil }
            return Self(id: id, start: start, end: end, sourceKey: sourceKey, markerStart: word.start, markerEnd: word.end,
                        previousId: index > 0 ? transcript.words[index - 1].id : nil,
                        nextId: index + 1 < transcript.words.count ? transcript.words[index + 1].id : nil)
        }
    }

    static func merge(_ recovered: [String: [TimedWord]], into state: EditState) -> EditState {
        var merge = Merge(recovered: recovered, corrections: state.corrections, cutWordIds: state.cutWordIds, usedIds: Set(state.transcript.words.map(\.id)))
        let words = merge.replaceWords(in: state.transcript.words, prefix: "")
        guard !merge.endIds.isEmpty else { return state }
        var result = merge.remapEdits(state)
        result.transcript.words = words
        result.pauses = (try? detectPauses(words, thresholdSeconds: state.pauseThresholdSeconds))?.filter { pause in
            guard let clock = state.projectClock else { return true }
            let before = words[pause.afterIndex].id, after = words[pause.afterIndex + 1].id
            return clock.region(of: merge.markerByWord[before] ?? before) == clock.region(of: merge.markerByWord[after] ?? after)
        } ?? state.pauses
        return result
    }

    public static func merge(_ recovered: [String: [TimedWord]], into project: Project) throws -> Project {
        guard !recovered.isEmpty, let state = try EditState(project: project) else { return project }
        var merge = Merge(recovered: recovered, corrections: state.corrections, cutWordIds: state.cutWordIds, usedIds: Set(state.transcript.words.map(\.id)))
        var result = project
        if var primary = project.transcript {
            primary.words = merge.replaceWords(in: primary.words, prefix: "")
            result.transcript = primary
        }
        if var sources = project.media.spokenSources {
            for index in sources.indices {
                let source = sources[index]
                sources[index].transcript.words = merge.replaceWords(in: source.transcript.words, prefix: source.wordIdPrefix)
            }
            result.media.spokenSources = sources
        }
        guard !merge.endIds.isEmpty else { return project }
        let clock = ProjectClock.build(result)
        guard let transcript = clock.transcript else { return project }
        var updated = merge.remapEdits(state)
        updated.transcript = transcript
        updated.pauses = try clock.pauses(thresholdSeconds: state.pauseThresholdSeconds)
        result.edits = updated.projectEdits
        return result
    }

    private struct Merge {
        let recovered: [String: [TimedWord]]
        let corrections: [String: String]
        let cutWordIds: Set<String>
        var usedIds: Set<String>
        var endIds: [String: String] = [:]
        var markerByWord: [String: String] = [:]

        mutating func replaceWords(in words: [TimedWord], prefix: String) -> [TimedWord] {
            let markers = words.filter { $0.isUnclearSpeech && corrections[prefix + $0.id] == nil && recovered[prefix + $0.id] != nil }
            guard !markers.isEmpty else { return words }
            var owned: [String: [TimedWord]] = [:]
            for marker in markers {
                for var word in recovered[prefix + marker.id] ?? [] {
                    guard word.kind == .word, !word.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          word.start.isFinite, word.end.isFinite, word.start < word.end else { continue }
                    let midpoint = word.start / 2 + word.end / 2
                    guard let owner = markers.first(where: { $0.start <= midpoint && midpoint < $0.end }) else { continue }
                    word.start = max(word.start, owner.start)
                    word.end = min(word.end, owner.end)
                    owned[owner.id, default: []].append(word)
                }
            }
            let recovering = markers.filter { owned[$0.id] != nil }
            let nextMarkers = Dictionary(uniqueKeysWithValues: zip(recovering.map(\.id), recovering.dropFirst()))
            let merged = words.flatMap { marker -> [TimedWord] in
                guard let candidates = owned[marker.id] else { return [marker] }
                let nextMarker = nextMarkers[marker.id]
                let cut = cutWordIds.contains(prefix + marker.id)
                var accepted: [TimedWord] = []
                var lastEnd = marker.start
                var suffix = 2
                for var word in candidates.sorted(by: { $0.start < $1.start }) {
                    guard word.start >= lastEnd, word.start < word.end else { continue }
                    lastEnd = word.end
                    if !accepted.isEmpty, let nextMarker, word.start >= nextMarker.start, word.end <= nextMarker.end {
                        owned[nextMarker.id, default: []].append(word)
                        continue
                    }
                    if accepted.isEmpty { word.id = marker.id } else {
                        if cut { accepted[accepted.count - 1].end = word.start }
                        repeat {
                            let ending = "-spot-\(suffix)"
                            word.id = String(marker.id.prefix(64 - prefix.count - ending.count)) + ending
                            suffix += 1
                        } while !usedIds.insert(prefix + word.id).inserted
                        markerByWord[prefix + word.id] = prefix + marker.id
                    }
                    accepted.append(word)
                }
                guard !accepted.isEmpty else { return [marker] }
                accepted[0].start = marker.start
                accepted[accepted.count - 1].end = marker.end
                endIds[prefix + marker.id] = prefix + accepted[accepted.count - 1].id
                return accepted
            }
            return merged.sorted { $0.start < $1.start }
        }

        func remapEdits(_ state: EditState) -> EditState {
            var result = state
            for (word, marker) in markerByWord where state.cutWordIds.contains(marker) { result.cutWordIds.insert(word) }
            func remapPause(_ id: String) -> String {
                let prefix = "pause-after-"
                guard id.hasPrefix(prefix), let end = endIds[String(id.dropFirst(prefix.count))] else { return id }
                return pauseId(after: end)
            }
            result.cutPauseIds = Set(state.cutPauseIds.map(remapPause))
            result.keptPauseIds = Set(state.keptPauseIds.map(remapPause))
            for index in result.clips.indices {
                if let end = endIds[result.clips[index].endWordId] { result.clips[index].endWordId = end }
                if var parts = result.clips[index].parts {
                    for part in parts.indices {
                        if let end = endIds[parts[part].endWordId] { parts[part].endWordId = end }
                    }
                    result.clips[index].parts = parts
                }
                result.clips[index].pacingPauseCuts = result.clips[index].pacingPauseCuts.map { cuts in
                    Dictionary(uniqueKeysWithValues: cuts.map { (remapPause($0.key), $0.value) })
                }
            }
            return result
        }
    }
}

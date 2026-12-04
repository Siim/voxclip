import Foundation

public struct TranscriptionSpot: Equatable, Sendable {
    public let id: String
    public let start: Double
    public let end: Double

    public static func targets(in transcript: Transcript, ids: Set<String>? = nil) -> [Self] {
        transcript.words.compactMap { word in
            guard word.isUnclearSpeech, ids?.contains(word.id) != false else { return nil }
            let start = max(0, word.start - 0.15)
            let end = min(transcript.durationSeconds, word.end + 0.15)
            guard end > start else { return nil }
            return Self(id: word.id, start: start, end: end)
        }
    }

    static func merge(_ recovered: [String: [TimedWord]], into state: EditState) -> EditState {
        var result = state
        var usedIds = Set(state.transcript.words.map(\.id))
        var endIds: [String: String] = [:]
        var markerByWord: [String: String] = [:]
        let markers = state.transcript.words.filter { $0.isUnclearSpeech && state.corrections[$0.id] == nil && recovered[$0.id] != nil }
        var owned: [String: [TimedWord]] = [:]
        for marker in markers {
            for var word in recovered[marker.id] ?? [] {
                guard word.kind == .word, !word.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      word.start.isFinite, word.end.isFinite, word.start < word.end else { continue }
                let midpoint = word.start / 2 + word.end / 2
                guard let owner = markers.first(where: { $0.start <= midpoint && midpoint < $0.end }) else { continue }
                word.start = max(word.start, owner.start)
                word.end = min(word.end, owner.end)
                owned[owner.id, default: []].append(word)
            }
        }
        result.transcript.words = state.transcript.words.flatMap { marker -> [TimedWord] in
            guard let candidates = owned[marker.id] else { return [marker] }
            var accepted: [TimedWord] = []
            var lastEnd = marker.start
            var suffix = 2
            for var word in candidates.sorted(by: { $0.start < $1.start }) {
                guard word.start >= lastEnd, word.start < word.end else { continue }
                lastEnd = word.end
                if accepted.isEmpty { word.id = marker.id } else {
                    repeat {
                        let ending = "-spot-\(suffix)"
                        word.id = String(marker.id.prefix(64 - ending.count)) + ending
                        suffix += 1
                    } while !usedIds.insert(word.id).inserted
                    markerByWord[word.id] = marker.id
                }
                if state.cutWordIds.contains(marker.id) { result.cutWordIds.insert(word.id) }
                accepted.append(word)
            }
            guard !accepted.isEmpty else { return [marker] }
            accepted[0].start = marker.start
            accepted[accepted.count - 1].end = marker.end
            endIds[marker.id] = accepted.last?.id
            return accepted
        }
        guard !endIds.isEmpty else { return state }
        func remapPause(_ id: String) -> String {
            let prefix = "pause-after-"
            guard id.hasPrefix(prefix), let end = endIds[String(id.dropFirst(prefix.count))] else { return id }
            return pauseId(after: end)
        }
        result.cutPauseIds = Set(state.cutPauseIds.map(remapPause))
        result.keptPauseIds = Set(state.keptPauseIds.map(remapPause))
        let words = result.transcript.words
        result.pauses = (try? detectPauses(words, thresholdSeconds: state.pauseThresholdSeconds))?.filter { pause in
            guard let clock = state.projectClock else { return true }
            let before = words[pause.afterIndex].id, after = words[pause.afterIndex + 1].id
            return clock.region(of: markerByWord[before] ?? before) == clock.region(of: markerByWord[after] ?? after)
        } ?? state.pauses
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

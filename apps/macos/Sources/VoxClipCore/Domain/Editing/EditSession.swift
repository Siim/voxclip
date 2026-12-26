import Foundation

extension EditState {
    public init?(project: Project) throws {
        let clock = ProjectClock.build(project)
        guard let transcript = clock.transcript else { return nil }
        let edits = project.edits
        self.init(transcript: transcript, pauses: try clock.pauses(thresholdSeconds: edits.pauseThresholdSeconds),
                  pauseThresholdSeconds: edits.pauseThresholdSeconds, pauseKeepSeconds: edits.pauseKeepSeconds,
                  cutWordIds: Set(edits.cutWordIds), cutPauseIds: Set(edits.cutPauseIds), corrections: edits.corrections,
                  clips: edits.clips, activeClipId: edits.activeClipId, cutEdges: edits.cutEdges)
        keptPauseIds = Set(edits.keptPauseIds)
        if clock.regions.count > 1 { projectClock = clock }
    }

    public init(transcript: Transcript, edits: ProjectEdits) throws {
        self.init(transcript: transcript, pauses: try detectPauses(transcript.words, thresholdSeconds: edits.pauseThresholdSeconds),
                  pauseThresholdSeconds: edits.pauseThresholdSeconds, pauseKeepSeconds: edits.pauseKeepSeconds,
                  cutWordIds: Set(edits.cutWordIds), cutPauseIds: Set(edits.cutPauseIds), corrections: edits.corrections, clips: edits.clips, activeClipId: edits.activeClipId,
                  cutEdges: edits.cutEdges)
        keptPauseIds = Set(edits.keptPauseIds)
    }

    public var activeClip: ClipRange? { clips.first { $0.id == activeClipId } }
    public func textOf(_ word: TimedWord) -> String { corrections[word.id] ?? word.text }
    public var transcriptText: String { transcript.words.filter { $0.kind == .word }.map(textOf).joined(separator: " ") }
    public var projectEdits: ProjectEdits {
        var edits = ProjectEdits(pauseThresholdSeconds: pauseThresholdSeconds, pauseKeepSeconds: pauseKeepSeconds,
                     cutWordIds: transcript.words.map(\.id).filter { cutWordIds.contains($0) }, cutPauseIds: pauses.map(\.id).filter { cutPauseIds.contains($0) },
                     corrections: corrections, clips: clips, activeClipId: activeClipId, cutEdges: cutEdges)
        edits.keptPauseIds = keptPauseIds.sorted()
        return edits
    }
    func filler(_ word: TimedWord) -> Bool { isFiller(word, correctedText: corrections[word.id]) }

    public var summary: EditSummary {
        let bounds = activeClip?.playPartIndices(in: transcript.words)
        let words = transcript.words.enumerated().filter { inScope($0.offset, bounds: bounds) }.map(\.element)
        let scopedPauses = pauses.filter { pauseInScope($0, bounds: bounds) }
        let fillers = words.filter { !cutWordIds.contains($0.id) && filler($0) }.count
        let cutWords = words.filter { cutWordIds.contains($0.id) }.count
        let cutPauses = scopedPauses.filter { cutPauseIds.contains($0.id) }.count
        return EditSummary(fillerCount: fillers, cutWordCount: cutWords, pauseCount: scopedPauses.count, cutPauseCount: cutPauses,
                           canCutFillers: fillers > 0, canTighten: !scopedPauses.isEmpty && cutPauses != scopedPauses.count,
                           hasEdits: cutWords > 0 || cutPauses > 0, canExport: words.isEmpty || cutWords != words.count)
    }
}

func inScope(_ index: Int, bounds: [ClosedRange<Int>]?) -> Bool { bounds?.contains { $0.contains(index) } ?? true }
func pauseInScope(_ pause: Pause, bounds: [ClosedRange<Int>]?) -> Bool {
    bounds?.contains { $0.contains(pause.afterIndex) && $0.contains(pause.afterIndex + 1) } ?? true
}

func reduceEditingState(_ state: EditState, command: EditCommand, aiResults: [ProjectAIResult]? = nil, project: Project? = nil,
                        copySuffix: String = "story") throws -> EditState {
    var result = state
    let words = state.transcript.words
    let bounds = state.activeClip?.playPartIndices(in: words)
    let wordIDs = Set(words.map(\.id)), pauseIDs = Set(state.pauses.map(\.id))
    let activeStoryIndex = result.clips.firstIndex { $0.id == state.activeClipId && $0.playParts.count > 1 }
    func heard(_ clip: ClipRange, in edits: EditState) -> [String]? {
        guard let parts = clip.playPartIndices(in: words) else { return nil }
        return ClipListenThrough.heardParts(parts, words: words,
            excluded: { edits.cutWordIds.contains(words[$0].id) }, text: { edits.textOf(words[$0]) })
    }
    func isCut(_ id: String) -> Bool {
        result.cutPauseIds.contains(id) || (!result.keptPauseIds.contains(id) && activeStoryIndex.flatMap { result.clips[$0].pacingPauseCuts?[id] } == true) || result.cutWordIds.contains(id)
    }
    func setCut(_ id: String, _ cut: Bool) {
        if !cut, let index = activeStoryIndex,
           result.cutPauseIds.contains(id) || result.clips[index].pacingPauseCuts?[id] == true {
            var overrides = result.clips[index].pacingPauseCuts ?? [:]
            overrides[id] = false
            result.clips[index].pacingPauseCuts = overrides
            result.clips[index].manualPacingRecutIds.remove(id)
        } else if !cut, activeStoryIndex == nil, result.cutPauseIds.contains(id) {
            result.keptPauseIds.insert(id)
        }
        if pauseIDs.contains(id) {
            if cut { result.cutPauseIds.insert(id) } else { result.cutPauseIds.remove(id) }
        } else if cut, let index = activeStoryIndex, result.clips[index].pacingPauseCuts?[id] == false {
            result.clips[index].pacingPauseCuts?[id] = true
            result.clips[index].manualPacingRecutIds.insert(id)
        } else if wordIDs.contains(id) {
            if cut { result.cutWordIds.insert(id) } else { result.cutWordIds.remove(id) }
        }
    }
    func validClipID(_ id: String) -> Bool { id.range(of: "\\A(?:" + EditingLimits.clipIDPattern + ")\\z", options: .regularExpression) != nil }
    func validClip(_ clip: ClipRange) -> Bool {
        guard validClipID(clip.id), (clip.title?.unicodeScalars.count ?? 0) <= EditingLimits.maxClipTitleScalars,
              clip.playPartIndices(in: words) != nil, StoryClips.valid(clip, words: words), clip.aiResultId.map(validClipID) ?? true,
              (clip.aiClipIndex ?? 0) >= 0 else { return false }
        if let clock = state.projectClock,
           !clip.playParts.allSatisfy({ clock.containsRange(startWordId: $0.startWordId, endWordId: $0.endWordId) }) { return false }
        guard let aiResults else { return true }
        guard let id = clip.aiResultId else { return clip.aiClipIndex == nil }
        guard let result = aiResults.first(where: { $0.id == id }) else { return false }
        return clip.aiClipIndex.map { result.clips.indices.contains($0) } ?? true
    }
    switch command {
    case .mergeTranscribedSpots(let recovered):
        return TranscriptionSpot.merge(recovered, into: state)
    case .toggle(let id): setCut(id, !isCut(id))
    case .cutSelection(let ids):
        let cut = !ids.allSatisfy(isCut)
        for id in ids { setCut(id, cut) }
    case .restoreSelection(let ids): for id in ids { setCut(id, false) }
    case .cutFillers:
        for (index, word) in words.enumerated() where inScope(index, bounds: bounds) && state.filler(word) { result.cutWordIds.insert(word.id) }
    case .tightenPauses:
        for pause in state.pauses where pauseInScope(pause, bounds: bounds) { result.cutPauseIds.insert(pause.id) }
    case .restoreCuts:
        for (index, word) in words.enumerated() where inScope(index, bounds: bounds) { result.cutWordIds.remove(word.id) }
        let paced = activeStoryIndex == nil ? [] : StoryClips.pacingPauses(words, clock: state.projectClock)
        for pause in state.pauses + paced where pauseInScope(pause, bounds: bounds) { setCut(pause.id, false) }
    case .setClipPacingPauseCuts(let id, let cuts):
        guard let index = result.clips.firstIndex(where: { $0.id == id }) else { return state }
        result.clips[index].pacingPauseCuts = cuts
        result.clips[index].manualPacingRecutIds = result.clips[index].manualPacingRecutIds.filter { cuts?[$0] == true }
    case .restoreClipPacingPauseCuts(let id, let before, let after):
        guard let index = result.clips.firstIndex(where: { $0.id == id }) else { return state }
        let current = result.clips[index].pacingPauseCuts ?? [:]
        var cuts = current
        let manualRecuts = result.clips[index].manualPacingRecutIds
        for key in Set(before.keys).union(after.keys) where current[key] == after[key] && !manualRecuts.contains(key) {
            cuts[key] = before[key]
        }
        if cuts != current { result.clips[index].pacingPauseCuts = cuts.isEmpty ? nil : cuts }
    case .correct(let id, let text):
        let corrected = EditingPrimitives.jsTrim(EditingPrimitives.nfc(text))
        guard corrected.unicodeScalars.count <= EditingLimits.maxCorrectionScalars else { return state }
        if let word = words.first(where: { $0.id == id && $0.kind == .word }), !corrected.isEmpty, corrected != state.textOf(word) {
            if corrected == word.text { result.corrections.removeValue(forKey: id) } else { result.corrections[id] = corrected }
        }
    case .setActiveClip(let id):
        if id == nil || state.clips.contains(where: { $0.id == id }) { result.activeClipId = id }
    case .addClip(var clip):
        if validClip(clip), !result.clips.contains(where: { $0.id == clip.id }) {
            if let project, clip.parts != nil { try StoryClips.validatePlacement(clip, project: project, words: words) }
            clip.selected = true; result.clips.append(clip)
        }
    case .addAIClips(let resultID, let clips):
        guard validClipID(resultID) else { return state }
        if let aiResults {
            guard let result = aiResults.first(where: { $0.id == resultID }), clips.count <= result.clips.count else { return state }
        }
        for (index, prepared) in clips.enumerated() {
            var clip = prepared
            clip.origin = .ai; clip.aiResultId = resultID; clip.aiClipIndex = index; clip.selected = true
            guard validClip(clip), !result.clips.contains(where: { $0.id == clip.id || $0.playParts.map { ClipWordRange(startWordId: $0.startWordId, endWordId: $0.endWordId) } == clip.playParts.map { ClipWordRange(startWordId: $0.startWordId, endWordId: $0.endWordId) } }) else { continue }
            if let project, clip.parts != nil { try StoryClips.validatePlacement(clip, project: project, words: words) }
            result.clips.append(clip)
        }
    case .updateClip(let id, let start, let end):
        if start >= 0, end >= start, end < words.count, let index = result.clips.firstIndex(where: { $0.id == id && $0.parts == nil }) {
            if state.projectClock?.containsRange(startWordId: words[start].id, endWordId: words[end].id) == false { return state }
            // An opening lead-in was chosen for the clip's first word (ADR-R48): a new first word drops it.
            if result.clips[index].startWordId != words[start].id { result.clips[index].leadInSeconds = nil }
            result.clips[index].startWordId = words[start].id; result.clips[index].endWordId = words[end].id
        }
    case .setClipParts(let id, let parts, let kind):
        guard let index = result.clips.firstIndex(where: { $0.id == id }), let first = parts.first,
              let ranges = StoryClips.indices(parts.map { ($0.startWordId, $0.endWordId) }, words: words),
              let lower = ranges.map(\.lowerBound).min(), let upper = ranges.map(\.upperBound).max() else { return state }
        let original = result.clips[index]
        var clip = original
        clip.parts = parts.count > 1 ? parts : nil
        clip.kind = clip.parts != nil ? kind ?? original.kind ?? .story : nil
        clip.startWordId = words[lower].id; clip.endWordId = words[upper].id
        if original.playParts.first?.startWordId != first.startWordId { clip.leadInSeconds = nil }
        if let clock = state.projectClock,
           !clip.playParts.allSatisfy({ clock.containsRange(startWordId: $0.startWordId, endWordId: $0.endWordId) }) {
            throw VoxClipError.projectUnreadable("A part comes from one recording.")
        }
        guard clip != original, validClip(clip) else { return state }
        if clip.listenThrough != nil, heard(original, in: state) != heard(clip, in: result) { clip.listenThrough = nil }
        if let project {
            let before = StoryClips.times(original, words: words), after = StoryClips.times(clip, words: words)
            let keyed = project.voiceLab.wholeClipRevoices?.contains { $0.clipId == id } == true
            let protected = copySuffix == "copy" ? RecordingEdits.protectedSpans(for: original.id, project: project, words: words) : []
            let losesLipsync = StoryClips.lipsyncWindows(project).contains { window in
                before.contains { StoryClips.overlaps($0, window) } && !after.contains { StoryClips.overlaps($0, window) } &&
                    !protected.contains { $0.start <= window.start && $0.end >= window.end }
            }
            if (keyed && before != after) || losesLipsync {
                clip.id = uniqueID(id, suffix: copySuffix)
                let suffix = " " + copySuffix
                let title = original.title ?? "Clip \(index + 1)"
                if copySuffix == "copy" {
                    clip.title = String(title.unicodeScalars.prefix(EditingLimits.maxClipTitleScalars - suffix.count)) + suffix
                } else {
                    clip.title = String((title + suffix).prefix(EditingLimits.maxClipTitleScalars))
                }
                try StoryClips.validatePlacement(clip, project: project, words: words)
                result.clips.append(clip); result.activeClipId = clip.id
                return result
            }
            try StoryClips.validatePlacement(clip, project: project, words: words)
        }
        result.clips[index] = clip
    case .makeClipOfPart(let clipId, let partId):
        guard let clip = result.clips.first(where: { $0.id == clipId }), let part = clip.playParts.first(where: { $0.id == partId }) else { return state }
        let id = uniqueID(clipId, suffix: "part")
        result.clips.append(ClipRange(id: id, startWordId: part.startWordId, endWordId: part.endWordId))
        result.activeClipId = id
    case .renameClip(let id, let title):
        if validClipID(id), let index = result.clips.firstIndex(where: { $0.id == id }) {
            let trimmed = title.map(EditingPrimitives.jsTrim)
            guard (trimmed?.unicodeScalars.count ?? 0) <= EditingLimits.maxClipTitleScalars else { return state }
            result.clips[index].title = trimmed?.isEmpty == false ? trimmed : nil
        }
    case .setClipSelected(let id, let selected):
        if let index = result.clips.firstIndex(where: { $0.id == id }) { result.clips[index].selected = selected }
    case .removeClip(let id):
        result.clips.removeAll { $0.id == id }
        if result.activeClipId == id { result.activeClipId = nil }
    case .setPauseKeep(let seconds):
        if seconds.isFinite, (0...1).contains(seconds) { result.pauseKeepSeconds = seconds }
    case .setPauseThreshold(let seconds):
        if seconds.isFinite, seconds > 0, seconds <= 10,
           let pauses = try? (state.projectClock?.pauses(thresholdSeconds: seconds) ?? detectPauses(words, thresholdSeconds: seconds)) {
            result.pauseThresholdSeconds = seconds; result.pauses = pauses; result.cutPauseIds.formIntersection(pauses.map(\.id))
        }
    }
    let textChanged = state.cutWordIds != result.cutWordIds || state.corrections != result.corrections
    for (index, clip) in result.clips.enumerated() where clip.listenThrough != nil {
        guard let original = state.clips.first(where: { $0.id == clip.id }),
              textChanged || clip.playParts.map(\.startWordId) != original.playParts.map(\.startWordId)
                || clip.playParts.map(\.endWordId) != original.playParts.map(\.endWordId) else { continue }
        if heard(original, in: state) != heard(clip, in: result) { result.clips[index].listenThrough = nil }
    }
    return result

    func uniqueID(_ original: String, suffix: String) -> String {
        var number = 1
        while true {
            let ending = number == 1 ? "-\(suffix)" : "-\(suffix)-\(number)"
            let id = String(original.prefix(64 - ending.count)) + ending
            if !result.clips.contains(where: { $0.id == id }) { return id }
            number += 1
        }
    }
}

extension Project {
    public mutating func applyEditing(_ command: EditCommand) throws {
        guard let state = try EditState(project: self) else { return }
        let changed = try reduceEditingState(state, command: command, aiResults: ai.results, project: self,
                                             copySuffix: media.spokenSources == nil ? "story" : "copy")
        guard changed != state else { return }
        var next = self
        next.edits = changed.projectEdits
        if case .setClipParts(let id, _, _) = command, media.spokenSources != nil, changed.clips.count > state.clips.count,
           let copy = changed.activeClipId { RecordingEdits.recordCopy(copy, of: id, in: &next) }
        if case .removeClip(let id) = command {
            next.share.captions.removeValue(forKey: id)
            next.motionCues.removeAll { $0.clipID == id }
            next.music.removeAll { $0.clipId == id }
            next.clipEffects.removeAll { $0.clipId == id }
            next.clipControls.removeAll { $0.clipId == id }
            next.captionTranslations.removeAll { $0.clipId == id }
            next.scenes.removeAll { $0.clipId == id }
        }
        // A whole-clip revoice names its clip: when any command removes that clip, its record goes in the same step.
        WholeClipRevoice.pruneDangling(&next)
        self = try StoryClips.forWriting(next)
    }

    public mutating func replaceTranscript(_ replacement: Transcript) {
        transcript = replacement
        edits = ProjectEdits(pauseThresholdSeconds: replacement.refined ? 0.8 : 1, pauseKeepSeconds: edits.pauseKeepSeconds)
        if schemaVersion == 5 { schemaVersion = 4 }
        ai = ProjectAI()
        share = ProjectShare()
        voiceLab.segments = [] // New source words invalidate replacement ranges; retain paid assets.
        voiceLab.wholeClipRevoices = nil // Their clips and segments are gone with the old words.
        motionCues = []
        music.removeAll { $0.clipId != nil } // Clips are gone; a full-video track stays.
        clipEffects = [] // Effects name the old words and times.
        clipControls = []
        captionTranslations = [] // Translations name the old words.
        contextDemo = nil // This explicit transcript replacement resets narration placement; Undo retains the prior Project.
        scenes = [] // Their beats name the old words and their clips are gone.
    }
}

import Foundation

enum AgentAlternates {
    enum Kind: Equatable, Sendable { case hook, ending, pause, music, part, rewrite }

    struct AlternateInput: Sendable {
        let timeline: JSONValue
        let label: String?
        let checks: [String: String]
    }

    struct ValidatedAlternate: Sendable {
        let timeline: HarnessTimeline
        let label: String?
        let checks: [String: String]
    }

    struct VersionInput {
        let timeline: HarnessTimeline
        let project: Project
        let pending: [ClipAutopilotOperation]
        let label: String?
        let checks: [String: String]
    }

    struct Slot: Equatable {
        let kind: Kind
        let key: String
        let partIndex: Int?
        let isJoin: Bool

        init(kind: Kind, key: String, partIndex: Int? = nil, isJoin: Bool = false) {
            self.kind = kind; self.key = key; self.partIndex = partIndex; self.isJoin = isJoin
        }
    }

    struct ClaudeCandidate {
        let project: Project
        let patch: [AgentPatch]
        let check: String?
        let offerId: String?
    }

    /// What a version changes, so versions of one change can be matched field by field.
    private enum Field: Hashable { case parts, cuts, pauseCuts, hookTitle, music, rewrites, edits }

    static let letters = ["A", "B", "C"]
    private static let musicOps: Set<String> = ["setDuck", "setTrackGain", "fade", "setGain", "setLoop"]
    private static let trackOps: Set<String> = ["setDuck", "setTrackGain"]

    static func defaultCardLabel(_ slot: Slot) -> String {
        switch slot.kind {
        case .hook: "Hook"
        case .ending: "Ending"
        case .pause: "Pause"
        case .music: "Music"
        case .part: slot.isJoin ? "Join" : "Part choice"
        case .rewrite: "Voice"
        }
    }

    /// Why a version set is refused when a version needs a purchase (a voice rewrite or a bed that must be made) while
    /// `AgentPaidVersions.generationEnabled` is off.
    static let freeOnly = "Versions are for free changes only. Offer a paid rewrite or a new music bed as one change, not as a version."

    static var tasteOnly: String {
        AgentPaidVersions.generationEnabled
            ? "Alternates are only for taste calls: hook, ending, pause length, music bed, part choice, or voice rewrite."
            : "Alternates are only for taste calls: hook, ending, pause length, music bed, or part choice."
    }

    static func validate(_ versions: [VersionInput], basis: Project, clipID: String) throws -> Slot {
        guard (2...3).contains(versions.count) else {
            throw HarnessError.invalid("Offer 2 or 3 versions (1 or 2 alternates) for one change.")
        }
        if !AgentPaidVersions.generationEnabled,
           versions.contains(where: { !$0.pending.isEmpty || $0.timeline.proposal.rewrites != nil }) {
            throw HarnessError.invalid(freeOnly)
        }
        let firstTarget = versions[0].timeline.proposal.target
        for version in versions.dropFirst() {
            let target = version.timeline.proposal.target
            let sameExisting = firstTarget.clipId != nil && target.clipId == firstTarget.clipId
            let sameNew = firstTarget.new != nil && target.new != nil && target.new?.kind == firstTarget.new?.kind
            guard sameExisting || sameNew else {
                throw HarnessError.invalid("All alternate versions must target the same clip.")
            }
        }
        for version in versions {
            guard version.pending.count <= 1 else {
                throw HarnessError.invalid("Each alternate must change only one slot of the same kind.")
            }
            for op in version.pending {
                switch op.action {
                case .rewrite, .music: break
                default:
                    throw HarnessError.invalid(tasteOnly)
                }
            }
            guard !AgentChatSession.proposalInputsMatch(basis, version.project) || !version.pending.isEmpty else {
                throw HarnessError.invalid("Every alternate version must change the project.")
            }
        }
        let fieldSets = try versions.map(activeTasteFields)
        let slot: Slot
        if fieldSets.allSatisfy({ $0 == [.parts] }) {
            slot = try validatePartsSlot(versions, basis: basis, clipID: clipID)
        } else {
            var slots: [Slot] = []
            for (index, version) in versions.enumerated() {
                slots.append(try classifyNonParts(version, fields: fieldSets[index], basis: basis, clipID: clipID))
            }
            slot = slots[0]
            guard slots.allSatisfy({ $0.kind == slot.kind && $0.key == slot.key }) else {
                throw HarnessError.invalid("All alternate versions must replace the same slot of the same kind.")
            }
        }
        for i in versions.indices {
            for j in (i + 1)..<versions.count {
                if AgentChatSession.proposalInputsMatch(versions[i].project, versions[j].project) &&
                   samePending(versions[i].pending, versions[j].pending) {
                    throw HarnessError.invalid("Alternate versions must be different.")
                }
            }
        }
        return slot
    }

    static func versionLabel(for version: VersionInput, all: [VersionInput], slot: Slot, basis: Project,
                             clipID: String, isMain: Bool) -> String {
        let proposal = version.timeline.proposal
        if slot.kind == .hook, let hookText = proposal.hook, !hookText.isEmpty { return hookText }
        if slot.kind == .rewrite, let rewrites = proposal.rewrites, rewrites.count == 1, !rewrites[0].text.isEmpty {
            return rewrites[0].text
        }
        if let partIndex = slot.partIndex, let parts = proposal.parts, parts.indices.contains(partIndex) {
            if slot.isJoin {
                if !isMain, let explicit = version.label, !explicit.isEmpty { return explicit }
                return formatJoin(parts[partIndex])
            }
            let spoken = partWords(parts[partIndex], in: version.project)
            if !spoken.isEmpty { return spoken }
        }
        if slot.kind == .music {
            if !isMain, let explicit = version.label, !explicit.isEmpty { return explicit }
            if let brief = proposal.music?.brief, !brief.isEmpty {
                let sameBriefCount = all.filter { $0.timeline.proposal.music?.brief == brief }.count
                if sameBriefCount > 1, let duck = proposal.music?.shape?.duckDb {
                    let formatted = formatNumber(abs(duck))
                    return "\(brief) · −\(formatted) dB"
                }
                return brief
            }
            if let track = MusicProject.entry(for: clipID, in: version.project) {
                let sameTitleCount = all.filter { $0.timeline.proposal.music?.brief == nil &&
                    MusicProject.entry(for: clipID, in: $0.project)?.title == track.title }.count
                if sameTitleCount > 1, let duck = track.duckDb {
                    let formatted = formatNumber(abs(duck))
                    return "\(track.title) · −\(formatted) dB"
                }
                return track.title
            }
        }
        if !isMain, let explicit = version.label, !explicit.isEmpty { return explicit }
        return proposal.reason
    }

    static func pickForClaudeMode(_ candidates: [ClaudeCandidate], basis: Project, clipID: String,
                                  shared: SharedResources, projectURL: URL?) -> Int {
        let baseLines: Set<String>
        if basis.edits.clips.contains(where: { $0.id == clipID }) {
            let targets = checkTargets(for: basis, clipID: clipID, shared: shared)
            let ran = TimelineCheck.run(project: basis, clipId: clipID, targets: targets)
            baseLines = Set(ran.map { "\($0.rule)|\($0.severity.rawValue)|\($0.text)" })
        } else {
            baseLines = []
        }
        var bestIndex = 0
        var bestScore = (Int.max, Int.max, Int.max, Int.max)
        for (index, candidate) in candidates.enumerated() {
            let requiresPaid = candidate.offerId != nil && candidate.patch.isEmpty
            var hasBlocker = false
            var hasNote = false
            if !requiresPaid {
                let targets = checkTargets(for: candidate.project, clipID: clipID, shared: shared)
                let lines = TimelineCheck.run(project: candidate.project, clipId: clipID, targets: targets)
                    .filter { !baseLines.contains("\($0.rule)|\($0.severity.rawValue)|\($0.text)") }
                hasBlocker = lines.contains { $0.severity == .blocker }
                hasNote = lines.contains { $0.severity == .note }
            }
            let score = (requiresPaid ? 1 : 0, hasBlocker ? 1 : 0, hasNote ? 1 : 0, candidate.check != nil ? 1 : 0)
            if score < bestScore { bestScore = score; bestIndex = index }
        }
        return bestIndex
    }

    private static func checkTargets(for project: Project, clipID: String, shared: SharedResources) -> TimelineCheck.Targets {
        let styleID = project.captionSettings(forClip: clipID).styleId
        let style = try? CaptionStyleLibrary(shared: shared).style(id: styleID)
        return TimelineCheck.Targets(names: [], captionStyle: style)
    }

    private static func activeTasteFields(_ version: VersionInput) throws -> Set<Field> {
        let proposal = version.timeline.proposal
        let hasMechanical = proposal.corrections != nil || proposal.captionStyle != nil || proposal.font != nil ||
            proposal.textCase != nil || proposal.wordsPerCaption != nil || proposal.look != nil ||
            proposal.speed != nil || proposal.title != nil || proposal.postText != nil ||
            proposal.coverTitle != nil || proposal.effects != nil || version.timeline.recordingKey != nil
        if hasMechanical {
            throw HarnessError.invalid(tasteOnly)
        }
        var fields: Set<Field> = []
        if proposal.parts != nil { fields.insert(.parts) }
        if proposal.cuts != nil { fields.insert(.cuts) }
        if proposal.pauseCuts != nil { fields.insert(.pauseCuts) }
        if proposal.hook != nil { fields.insert(.hookTitle) }
        if proposal.music != nil { fields.insert(.music) }
        if proposal.rewrites != nil { fields.insert(.rewrites) }
        if !version.timeline.edits.isEmpty { fields.insert(.edits) }
        guard !fields.isEmpty else {
            throw HarnessError.invalid("Every alternate version must change the project.")
        }
        return fields
    }

    private static func classifyNonParts(_ version: VersionInput, fields: Set<Field>, basis: Project, clipID: String) throws -> Slot {
        let proposal = version.timeline.proposal
        if fields == [.hookTitle] { return Slot(kind: .hook, key: "title") }
        // A new bed replaces the clip's own bed track, so it targets that track (or the clip's first bed).
        if fields == [.music] { return musicSlot([MusicProject.entry(for: clipID, in: basis)?.id ?? "clip:\(clipID)"]) }
        if fields == [.edits] {
            if version.timeline.edits.allSatisfy({ musicOps.contains($0.operation) }) {
                return musicSlot(try musicTargets(version.timeline.edits, basis: basis, clipID: clipID))
            }
            if version.timeline.edits.count == 1, let edit = version.timeline.edits.first,
               edit.operation == "trim" || edit.operation == "nudge" {
                let item = edit.wire[ai: "item"].aiString ?? ""
                let edge = edit.wire[ai: "edge"].aiString ?? ""
                return Slot(kind: .pause, key: "\(edit.operation):\(item):\(edge)")
            }
            throw HarnessError.invalid(tasteOnly)
        }
        if fields == [.rewrites], let rewrites = proposal.rewrites, rewrites.count == 1 {
            let rewrite = rewrites[0]
            return Slot(kind: .rewrite, key: "rewrite:\(rewrite.startWord)-\(rewrite.endWord)")
        }
        if fields.contains(.pauseCuts), fields.isSubset(of: [.pauseCuts, .cuts]),
           let pauses = proposal.pauseCuts, pauses.count == 1 {
            let pause = pauses[0]
            if let cuts = proposal.cuts, cuts.contains(where: { $0.startWord < pause.afterWord || $0.endWord > pause.afterWord + 1 }) {
                throw HarnessError.invalid("Each alternate must change only one slot of the same kind.")
            }
            return Slot(kind: .pause, key: "pause:\(pause.afterWord)")
        }
        if fields == [.cuts], let wordCuts = proposal.cuts, !wordCuts.isEmpty {
            let clip = basis.edits.clips.first { $0.id == clipID }
            let words = ProjectClock.build(basis).words
            if let ranges = clip?.playPartIndices(in: words), let firstRange = ranges.first, let lastRange = ranges.last,
               let first = wordCuts.map(\.startWord).min(), let last = wordCuts.map(\.endWord).max() {
                if first == firstRange.lowerBound && last < lastRange.upperBound { return Slot(kind: .hook, key: "cut-start") }
                if last == lastRange.upperBound && first > firstRange.lowerBound { return Slot(kind: .ending, key: "cut-end") }
            }
            throw HarnessError.invalid(tasteOnly)
        }
        throw HarnessError.invalid("Each alternate must change only one slot of the same kind.")
    }

    private static func validatePartsSlot(_ versions: [VersionInput], basis: Project, clipID: String) throws -> Slot {
        let partLists = versions.compactMap(\.timeline.proposal.parts)
        guard partLists.count == versions.count, let firstParts = partLists.first, !firstParts.isEmpty,
              partLists.allSatisfy({ $0.count == firstParts.count }) else {
            throw HarnessError.invalid("All alternate versions must replace the same part or join.")
        }
        let count = firstParts.count
        let baseClip = versions[0].timeline.proposal.target.clipId != nil
            ? basis.edits.clips.first { $0.id == clipID } : nil
        let baseParts = baseClip.flatMap { mapBaseParts($0, in: basis) }

        if count == 1 {
            if let baseParts, baseParts.count == 1 {
                let baseOnly = baseParts[0]
                let kinds = try partLists.map { parts -> Kind in
                    let part = parts[0]
                    let startDiff = part.startWord != baseOnly.startWord
                    let endDiff = part.endWord != baseOnly.endWord
                    if startDiff && !endDiff { return .hook }
                    if !startDiff && endDiff { return .ending }
                    if startDiff && endDiff { return .part }
                    throw HarnessError.invalid("Every alternate version must change the project.")
                }
                guard let kind = kinds.first, kinds.allSatisfy({ $0 == kind }) else {
                    throw HarnessError.invalid("All alternate versions must replace the same slot of the same kind.")
                }
                return Slot(kind: kind, key: "part:0", partIndex: 0)
            }
            return Slot(kind: .part, key: "part-0", partIndex: 0)
        }

        var differing: [Int] = []
        for k in 0..<count {
            if partLists.dropFirst().contains(where: { !samePart($0[k], firstParts[k]) }) {
                differing.append(k)
            }
        }
        if differing.isEmpty { throw HarnessError.invalid("Alternate versions must be different.") }
        guard differing.count == 1 else {
            throw HarnessError.invalid("All alternate versions must replace the same part or join.")
        }
        let index = differing[0]

        if let baseParts {
            if baseParts.count == count {
                for j in 0..<count where j != index {
                    guard samePart(firstParts[j], baseParts[j]) else {
                        throw HarnessError.invalid("All alternate versions must replace the same part or join.")
                    }
                }
            } else if baseParts.count == count - 1 {
                var remaining: [ClipProposal.Part] = []
                for j in 0..<count where j != index { remaining.append(firstParts[j]) }
                guard zip(remaining, baseParts).allSatisfy({ samePart($0.0, $0.1) }) else {
                    throw HarnessError.invalid("All alternate versions must replace the same part or join.")
                }
            } else {
                throw HarnessError.invalid("All alternate versions must replace the same part or join.")
            }
        }

        let firstSpan = (firstParts[index].startWord, firstParts[index].endWord)
        let allSameSpan = partLists.allSatisfy { $0[index].startWord == firstSpan.0 && $0[index].endWord == firstSpan.1 }
        if allSameSpan {
            guard index > 0 else { throw HarnessError.invalid("Alternate versions must be different.") }
            return Slot(kind: .part, key: "join:\(index)", partIndex: index, isJoin: true)
        }
        if let baseParts, baseParts.count == count {
            let basePart = baseParts[index]
            let anyOnlyJoin = partLists.contains { $0[index].startWord == basePart.startWord && $0[index].endWord == basePart.endWord }
            if anyOnlyJoin {
                throw HarnessError.invalid("All alternate versions must replace the same slot of the same kind.")
            }
        }
        let slotKind: Kind = index == 0 ? .hook : index == count - 1 ? .ending : .part
        return Slot(kind: slotKind, key: "part:\(index)", partIndex: index)
    }

    /// A music version's slot is the exact set of tracks it changes: a version that touches two tracks only matches
    /// versions that touch the same two.
    private static func musicSlot(_ tracks: [String]) -> Slot {
        Slot(kind: .music, key: "tracks:" + Set(tracks).sorted().joined(separator: ","))
    }

    /// The music tracks a list of music edits changes: a track edit names its track, and an item edit names a music item
    /// on the clip's timeline (`music:<track>/<segment>` or a bare segment or bed ID). Any other item is not music.
    private static func musicTargets(_ edits: [TimelineEditRequest], basis: Project, clipID: String) throws -> [String] {
        let clipTracks = basis.music.filter { $0.clipId == clipID }
        var tracks: [String] = []
        for edit in edits {
            if trackOps.contains(edit.operation) {
                tracks.append(edit.wire[ai: "track"].aiString ?? "")
                continue
            }
            let names = edit.wire[ai: "item"].aiString.map { [$0] } ?? edit.wire[ai: "items"].aiArray.compactMap(\.aiString)
            for name in names {
                let track: ProjectMusic?
                if name.hasPrefix("music:") {
                    let trackID = name.dropFirst("music:".count).split(separator: "/", maxSplits: 1).first.map(String.init) ?? ""
                    track = clipTracks.first { $0.id == trackID }
                } else {
                    track = clipTracks.first { $0.id == name || $0.segments?.contains(where: { $0.id == name }) == true }
                }
                guard let track else {
                    throw HarnessError.invalid(tasteOnly)
                }
                tracks.append(track.id)
            }
        }
        return tracks
    }

    private static func mapBaseParts(_ clip: ClipRange, in project: Project) -> [ClipProposal.Part]? {
        let words = ProjectClock.build(project).words
        var indices: [String: Int] = [:]
        for (i, word) in words.enumerated() where indices[word.id] == nil { indices[word.id] = i }
        var mapped: [ClipProposal.Part] = []
        for part in clip.playParts {
            guard let start = indices[part.startWordId], let end = indices[part.endWordId] else { return nil }
            mapped.append(.init(startWord: start, endWord: end, transition: part.transition,
                                transitionSeconds: part.transitionSeconds, audioOffsetSeconds: part.audioOffsetSeconds))
        }
        return mapped
    }

    private static func samePart(_ left: ClipProposal.Part, _ right: ClipProposal.Part) -> Bool {
        let leftTransition = left.transition ?? .cut
        let rightTransition = right.transition ?? .cut
        let leftSeconds = left.transitionSeconds ?? (leftTransition == .cut ? 0 : 0.4)
        let rightSeconds = right.transitionSeconds ?? (rightTransition == .cut ? 0 : 0.4)
        let leftAudio = left.audioOffsetSeconds ?? 0
        let rightAudio = right.audioOffsetSeconds ?? 0
        return left.startWord == right.startWord && left.endWord == right.endWord &&
            leftTransition == rightTransition && abs(leftSeconds - rightSeconds) < 1e-6 &&
            abs(leftAudio - rightAudio) < 1e-6
    }

    private static func partWords(_ part: ClipProposal.Part, in project: Project) -> String {
        let words = ProjectClock.build(project).words
        guard part.startWord >= 0, part.endWord < words.count, part.endWord >= part.startWord else { return "" }
        let cut = Set(project.edits.cutWordIds)
        var pieces: [String] = []
        for i in part.startWord...part.endWord {
            let word = words[i]
            if word.kind == .event || cut.contains(word.id) { continue }
            pieces.append(project.edits.corrections[word.id] ?? word.text)
        }
        let text = pieces.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count <= 120 { return text }
        let prefix = String(text.prefix(119)).trimmingCharacters(in: .whitespacesAndNewlines)
        return prefix + "…"
    }

    private static func formatJoin(_ part: ClipProposal.Part) -> String {
        var pieces: [String] = []
        let transition = part.transition ?? .cut
        if transition != .cut {
            let name: String = switch transition {
            case .dissolve: "Dissolve"
            case .dipBlack: "Dip to black"
            case .dipWhite: "Dip to white"
            case .push: "Push"
            case .whip: "Whip"
            case .cut: "Plain cut"
            }
            pieces.append("\(name) \(formatNumber(part.transitionSeconds ?? 0.4)) s")
        }
        if let offset = part.audioOffsetSeconds, abs(offset) > 1e-6 {
            let kind = offset < 0 ? "J-cut" : "L-cut"
            let sign = offset < 0 ? "−" : "+"
            pieces.append("\(kind) \(sign)\(formatNumber(abs(offset))) s")
        }
        return pieces.isEmpty ? "Plain cut" : pieces.joined(separator: " · ")
    }

    private static func samePending(_ left: [ClipAutopilotOperation], _ right: [ClipAutopilotOperation]) -> Bool {
        guard left.count == right.count else { return false }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func key(_ op: ClipAutopilotOperation) -> String {
            switch op.action {
            case .rewrite(.selection(let range), let text):
                return "rewrite:\(range.lowerBound):\(range.upperBound):\(text)"
            case .music(let cue):
                let shapeKey = cue.picked.timelineShape.flatMap { try? encoder.encode($0) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
                return "music:\(cue.picked.prompt):\(shapeKey)"
            case .asset(let asset):
                return "asset:\(asset.kind):\(asset.text)"
            default:
                return op.id
            }
        }
        return left.map(key) == right.map(key)
    }

    private static func formatNumber(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        if rounded == rounded.rounded() { return String(Int(rounded)) }
        return String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), rounded)
    }
}

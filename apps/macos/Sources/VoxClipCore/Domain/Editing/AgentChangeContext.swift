import Foundation

public struct AgentChangeContext: Equatable, Sendable {
    public enum Mark: Equatable, Sendable { case unchanged, removed, added }
    public struct Segment: Equatable, Sendable {
        public let text: String
        public let mark: Mark
    }

    public private(set) var before: [Segment] = []
    public private(set) var after: [Segment] = []
    public private(set) var sourceSpan: ClosedRange<Double>?
    public static let previewPadding = 1.5

    /// `project` is the version that plays on `timeline`; `before` is the project before the change (its checkpoint), where an
    /// item the change deleted still has its place.
    public static func previewSpan(_ change: AgentChange, in project: Project, before: Project? = nil, on timeline: RenderTimeline,
                                   clipID: String?) -> ClosedRange<Double> {
        func padded(_ first: Double, _ last: Double) -> ClosedRange<Double> {
            max(0, min(first, last) - previewPadding)...min(timeline.duration, max(first, last) + previewPadding)
        }
        let source = build(change, in: project).sourceSpan ?? before.flatMap { build(change, in: $0).sourceSpan }
        if let source { return padded(timeline.mapTime(source.lowerBound), timeline.mapTime(source.upperBound)) }
        let seams: [Int64] = switch timeline {
        case .legacy(let plan): plan.partSeams
        case .voiceLab(let plan): plan.partSeams
        }
        let patches = change.patch.compactMap { patch in AgentPatchPath.tokens(patch.path).map { (patch, $0) } }
        if let clipID {
            let order: [AgentPatchPath.Token] = [.key("edits"), .key("clips"), .member(clipID), .key("parts"), .key("@order")]
            for (patch, tokens) in patches where tokens == order {
                // Seams sit between parts that render, so the changed join is where the parts that render on each side first
                // differ: a part whose words are all cut doesn't count, even when it moves.
                let oldRendered = renderedPartIDs(before ?? project, clipID: clipID), newRendered = renderedPartIDs(project, clipID: clipID)
                let old = patch.before.aiArray.compactMap(\.aiString).filter(oldRendered.contains)
                let new = patch.after.aiArray.compactMap(\.aiString).filter(newRendered.contains)
                if let changed = zip(old, new).enumerated().first(where: { $0.element.0 != $0.element.1 })?.offset {
                    let join = max(0, changed - 1)
                    if seams.indices.contains(join) {
                        let time = Double(seams[join]) / timeline.sampleRate
                        return padded(time, time)
                    }
                }
            }
        }
        func touches(_ item: TimelineItemID, _ tokens: [AgentPatchPath.Token]) -> Bool {
            let prefix: [AgentPatchPath.Token]
            switch item {
            case .effect(let id): prefix = [.key("clipEffects"), .member(id)]
            case .motion(let id): prefix = [.key("motionCues"), .member(id)]
            case .music(let id): prefix = [.key("music"), .member(id)]
            case .footage(let id): prefix = [.key("media"), .key("footage"), .member(id)]
            case .clip(let id):
                if tokens.starts(with: [.key("clipControls"), .member(id)]) { return true }
                prefix = [.key("edits"), .key("clips"), .member(id)]
            case .part(let id):
                guard let clipID else { return false }
                prefix = [.key("edits"), .key("clips"), .member(clipID), .key("parts"), .member(id)]
            case .contextDemo, .voice, .scene: return false
            }
            return tokens.starts(with: prefix) || prefix.starts(with: tokens)
        }
        func anchor(in layout: Project) -> Double? {
            let items: [TimelineItem] = (try? RenderCallerInputs.editPlan(project: layout, clipID: clipID)).map {
                TimelineItems.layout(project: layout, plan: $0, scope: clipID, axis: .edited).items
            } ?? []
            return items.filter { item in patches.contains { touches(item.id, $0.1) } }.map { timeline.mapTime($0.sourceAnchor) }.min()
        }
        let anchor = anchor(in: project) ?? before.flatMap { anchor(in: $0) } ?? 0
        return padded(anchor, anchor)
    }

    public static func build(_ change: AgentChange, in project: Project) -> Self {
        let clock = ProjectClock.build(project)
        let words = clock.words.filter { $0.kind != .event }
        let byID = Dictionary(words.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result = Self()
        for patch in change.patch {
            let keys = (AgentPatchPath.tokens(patch.path) ?? []).compactMap { token -> String? in
                if case .key(let key) = token { return key }; return nil
            }
            guard let field = keys.last, !["activeClipId", "selected", "cutEdges"].contains(field) else { continue }
            if field == "cutWordIds" {
                let old = Set(patch.before.aiArray.compactMap(\.aiString))
                let new = Set(patch.after.aiArray.compactMap(\.aiString))
                let changed = old.symmetricDifference(new)
                let indices = words.indices.filter { changed.contains(words[$0].id) }
                if !indices.isEmpty {
                    var last: Int?
                    let context = Set(indices.flatMap { Array(max(0, $0 - 3)...min(words.count - 1, $0 + 3)) })
                    for index in context.sorted() {
                        if let last, index > last + 1 {
                            result.before.append(.init(text: "…", mark: .unchanged))
                            result.after.append(.init(text: "…", mark: .unchanged))
                        }
                        last = index
                        let word = words[index]
                        let text = project.edits.corrections[word.id] ?? word.text
                        if !old.contains(word.id) { result.before.append(.init(text: text, mark: new.contains(word.id) ? .removed : .unchanged)) }
                        if !new.contains(word.id) { result.after.append(.init(text: text, mark: old.contains(word.id) ? .added : .unchanged)) }
                        if changed.contains(word.id) { result.include(word.start, word.end) }
                    }
                    continue
                }
            }
            if field == "cutPauseIds" {
                let old = Set(patch.before.aiArray.compactMap(\.aiString)), new = Set(patch.after.aiArray.compactMap(\.aiString))
                let changed = old.symmetricDifference(new)
                let pauses = (try? clock.pauses(thresholdSeconds: project.edits.pauseThresholdSeconds)) ?? []
                for pause in pauses where changed.contains(pause.id) { result.include(pause.start, pause.end) }
                result.append(old.isSuperset(of: new) ? "Shortened pause" : "Original pause",
                              new.isSuperset(of: old) ? "Shortened pause" : "Original pause")
                continue
            }
            if keys.dropLast().last == "corrections", let word = byID[field] {
                result.include(word.start, word.end)
                result.append(patch.before.aiString ?? word.text, patch.after.aiString ?? word.text)
                continue
            }
            let heading = ["startWordId": "Start", "endWordId": "End", "@order": "Order"][field]
                ?? field.prefix(1).uppercased() + field.dropFirst()
            func value(_ value: JSONValue) -> String {
                if ["startWordId", "endWordId"].contains(field), let id = value.aiString, let word = byID[id] {
                    return project.edits.corrections[id] ?? word.text
                }
                return Self.display(value)
            }
            if ["startWordId", "endWordId"].contains(field) {
                for id in [patch.before.aiString, patch.after.aiString].compactMap({ $0 }) {
                    if let word = byID[id] { result.include(field == "startWordId" ? word.start : word.end, field == "startWordId" ? word.start : word.end) }
                }
            }
            result.append("\(heading): \(value(patch.before))", "\(heading): \(value(patch.after))")
        }
        return result
    }

    /// The clip's parts with at least one word left uncut: the parts its render plan plays.
    static func renderedPartIDs(_ project: Project, clipID: String) -> Set<String> {
        guard let parts = project.edits.clips.first(where: { $0.id == clipID })?.parts else { return [] }
        let words = ProjectClock.build(project).words
        let cut = Set(project.edits.cutWordIds)
        return Set(parts.compactMap { part in
            guard let range = StoryClips.indices([(part.startWordId, part.endWordId)], words: words)?.first,
                  words[range].contains(where: { !cut.contains($0.id) }) else { return nil }
            return part.id
        })
    }

    /// What a change added, removed or modified: clips, effects and overlays, motion cues, music and sound by id,
    /// voice segments by id, music offers by clip id, cut words and pauses by id, and any other field by its path.
    enum Item: Hashable { case clip(String), effect(String), motion(String), music(String), voiceSegment(String), musicOffer(String), word(String), pause(String), field([AgentPatchPath.Token]) }

    /// The change's items, in the order its patch first names them.
    static func items(_ change: AgentChange) -> [Item] {
        func item(_ tokens: [AgentPatchPath.Token]) -> Item {
            guard let index = tokens.firstIndex(where: { if case .member = $0 { true } else { false } }),
                  case .member(let id) = tokens[index] else { return .field(tokens) }
            let collection = Array(tokens[..<index])
            if collection == [.key("edits"), .key("clips")] || collection == [.key("clipControls")] { return .clip(id) }
            if collection == [.key("clipEffects")] { return .effect(id) }
            if collection == [.key("motionCues")] { return .motion(id) }
            if collection == [.key("music")] { return .music(id) }
            if collection == [.key("voiceLab"), .key("segments")] { return .voiceSegment(id) }
            return .field(Array(tokens[...index]))
        }
        var items: [Item] = [], seen = Set<Item>()
        func insert(_ item: Item) { if seen.insert(item).inserted { items.append(item) } }
        for patch in change.patch {
            guard let tokens = AgentPatchPath.tokens(patch.path), tokens.last != .key("activeClipId"), tokens.last != .key("selected") else { continue }
            if let members = AgentPatchPath.cutDelta(patch) {
                for id in members.compactMap(\.aiString) { insert(patch.path == "/edits/cutWordIds" ? .word(id) : .pause(id)) }
            } else if tokens.starts(with: [.key("edits"), .key("cutEdges")]), tokens.count > 2, case .key(let id) = tokens[2] {
                insert(.word(id))
            } else if tokens.last == .key("@order") {
                let before = patch.before.aiArray.compactMap(\.aiString), after = patch.after.aiArray.compactMap(\.aiString)
                for (index, id) in before.enumerated() where after.firstIndex(of: id) != index {
                    insert(item(Array(tokens.dropLast()) + [.member(id)]))
                }
            } else {
                insert(item(tokens))
            }
        }
        return items
    }

    /// The ids a revision of `original` gives the effects and motion cues it proposes, before the item rule runs
    /// (doc/spec/agent-chat-proposals.md, Revise). First, one that proposes the id of an item the original change touched, or
    /// of an effect or cue of the same kind and clip it added that the project does not hold yet, keeps that id. Then each
    /// other takes, by kind and clip in the original's patch order, an added id still free. Any other keeps its id unless it
    /// is taken or the project or `applied` already uses it for an item the original change did not touch; then it gets an
    /// id nothing uses. `basis` is the project without the original change and `applied` with it.
    static func revisionIDs(_ original: AgentChange, basis: Project, applied: Project)
        -> @Sendable ([ClipAutopilotOperation], Project) -> [ClipAutopilotOperation] {
        let originalItems = items(original)
        let added = originalItems.compactMap { item -> (scope: String, id: String)? in
            switch item {
            case .effect(let id) where !basis.clipEffects.contains { $0.id == id }:
                applied.clipEffects.first { $0.id == id }.map { ("effect \($0.clipId ?? "")", id) }
            case .motion(let id) where !basis.motionCues.contains { $0.id == id }:
                applied.motionCues.first { $0.id == id }.map { ("motion \($0.clipID)", id) }
            default: nil
            }
        }
        let touched = Set(originalItems.compactMap { item -> String? in
            switch item {
            case .effect(let id) where basis.clipEffects.contains { $0.id == id }: id
            case .motion(let id) where basis.motionCues.contains { $0.id == id }: id
            default: nil
            }
        })
        let appliedIDs = Set(applied.clipEffects.map(\.id) + applied.motionCues.map(\.id))
        return { operations, project in
            let used = appliedIDs.union(project.clipEffects.map(\.id)).union(project.motionCues.map(\.id))
            let heldEffects = Set(project.clipEffects.map(\.id)), heldCues = Set(project.motionCues.map(\.id))
            let proposals = operations.map { operation -> (id: String, scope: String, held: Set<String>)? in
                switch operation.action {
                case .effect(let effect): (effect.id, "effect \(effect.clipId ?? "")", heldEffects)
                case .motion(let cue): (cue.id, "motion \(cue.clipID)", heldCues)
                default: nil
                }
            }
            var taken = Set<String>(), chosen = [String?](repeating: nil, count: operations.count)
            // First pass: an id the original change touched or added stays with the operation that proposes it.
            for (index, proposal) in proposals.enumerated() {
                guard let proposal, !taken.contains(proposal.id), touched.contains(proposal.id)
                    || !proposal.held.contains(proposal.id) && added.contains(where: { $0.scope == proposal.scope && $0.id == proposal.id })
                else { continue }
                taken.insert(proposal.id)
                chosen[index] = proposal.id
            }
            // Second pass: the others take the added ids left, in the original's patch order, or an id nothing uses.
            for (index, proposal) in proposals.enumerated() where chosen[index] == nil {
                guard let proposal else { continue }
                var id = proposal.id
                if let reused = added.first(where: { $0.scope == proposal.scope && !proposal.held.contains($0.id) && !taken.contains($0.id) }) {
                    id = reused.id
                } else if taken.contains(id) || used.contains(id) && !touched.contains(id) {
                    id = unusedID(proposal.id, used: used.union(taken))
                }
                taken.insert(id)
                chosen[index] = id
            }
            return zip(operations, chosen).map { operation, chosen in
                guard let chosen else { return operation }
                switch operation.action {
                case .effect(var effect):
                    effect.id = chosen
                    return .init(id: operation.id, decision: operation.decision, action: .effect(effect), reason: operation.reason)
                case .motion(let cue):
                    return .init(id: operation.id, decision: operation.decision, action: .motion(renamed(cue, id: chosen)), reason: operation.reason)
                default: return operation
                }
            }
        }
    }

    /// The ids a proposal that revises nothing gives its effects and motion cues (doc/spec/agent-chat-proposals.md, Proposal
    /// ids). A proposal plans its ids by position, counting its own effects from 0, so a later proposal's id can name another
    /// item. A text effect (title, lower third, sticker) with the clip, kind and text of one `addedThisTurn` holds, still in the
    /// project, takes that one's id: a fix that proposes this turn's text again replaces it. Every other keeps its planned id
    /// when nothing in the project uses it, and otherwise gets one nothing uses, so it never lands on the creator's effects or
    /// those of earlier changes. Outside a chat turn `addedThisTurn` is empty.
    static func proposalIDs(addedThisTurn: [ClipEffect] = []) -> @Sendable ([ClipAutopilotOperation], Project) -> [ClipAutopilotOperation] {
        { operations, project in
            var used = Set(project.clipEffects.map(\.id) + project.motionCues.map(\.id))
            var open = addedThisTurn.filter { added in project.clipEffects.contains { $0.id == added.id } }
            return operations.map { operation in
                switch operation.action {
                case .effect(var effect):
                    if effect.kind.usesText, let index = open.firstIndex(where: {
                        $0.clipId == effect.clipId && $0.kind == effect.kind && $0.text == effect.text
                    }) {
                        effect.id = open.remove(at: index).id
                    } else {
                        effect.id = unusedID(effect.id, used: used)
                        used.insert(effect.id)
                    }
                    return .init(id: operation.id, decision: operation.decision, action: .effect(effect), reason: operation.reason)
                case .motion(let cue):
                    let id = unusedID(cue.id, used: used)
                    used.insert(id)
                    return .init(id: operation.id, decision: operation.decision, action: .motion(renamed(cue, id: id)), reason: operation.reason)
                default: return operation
                }
            }
        }
    }

    /// `operations` with each new footage placement under an id no placement in `project` has (review 2 of the finished
    /// picture, finding C). Planned ids count from 0 in every proposal and a placement replaces the one with its id, so
    /// without this a second picture removes the first. Footage has no change row whose id a revision could keep, so every
    /// proposal takes fresh ones; the run's earlier placements are in `project`.
    static func footageIDs(_ operations: [ClipAutopilotOperation], in project: Project) -> [ClipAutopilotOperation] {
        var used = Set(project.media.footage.map(\.id))
        return operations.map { operation in
            guard case .footage(var entry) = operation.action else { return operation }
            entry.id = unusedID(entry.id, used: used)
            used.insert(entry.id)
            return .init(id: operation.id, decision: operation.decision, action: .footage(entry), reason: operation.reason)
        }
    }

    /// The effects the applied changes of `turn` added that `project` still holds, in the order they were added.
    static func addedEffects(_ turn: AgentTurn, in project: Project) -> [ClipEffect] {
        let ids = turn.changes.filter { $0.state == .applied }.flatMap(\.patch).compactMap { patch -> String? in
            guard patch.beforeMissing == true, let tokens = AgentPatchPath.tokens(patch.path), tokens.count == 2,
                  tokens[0] == .key("clipEffects"), case .member(let id) = tokens[1] else { return nil }
            return id
        }
        return ids.compactMap { id in project.clipEffects.first { $0.id == id } }
    }

    /// `id` when `used` doesn't hold it, else the first of `id-2`, `id-3` … that it doesn't.
    static func unusedID(_ id: String, used: Set<String>) -> String {
        guard used.contains(id) else { return id }
        var suffix = 2
        while used.contains("\(id)-\(suffix)") { suffix += 1 }
        return "\(id)-\(suffix)"
    }

    /// `cue` under `id`, everything else (its marked region too) as it was.
    static func renamed(_ cue: MotionCue, id: String) -> MotionCue {
        guard id != cue.id else { return cue }
        return MotionCue(id: id, clipID: cue.clipID, sourceStart: cue.sourceStart, sourceEnd: cue.sourceEnd, keyframes: cue.keyframes,
                         region: cue.region)
    }

    /// All items owned by `change`: its patch items, covered words of any bound voice segments, and offer-derived items
    /// from its alternates' offers (#129 Invariant 1).
    static func originalItems(for change: AgentChange, in turn: AgentTurn, basis: Project, applied: Project) -> [Item] {
        originalItems(for: change, originalOffers: turn.offers, basis: basis, applied: applied)
    }

    static func originalItems(for change: AgentChange, originalOffers: [AgentTurn.Offer], basis: Project, applied: Project) -> [Item] {
        var result = items(change)
        var seen = Set(result)
        func insert(_ item: Item) { if seen.insert(item).inserted { result.append(item) } }

        let words = ProjectClock.build(applied).words
        let positions = Dictionary(words.indices.map { (words[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
        for item in Array(result) {
            guard case .voiceSegment(let id) = item else { continue }
            guard let segment = applied.voiceLab.segments.first(where: { $0.id == id })
                    ?? basis.voiceLab.segments.first(where: { $0.id == id }),
                  let first = positions[segment.replace.firstWordId],
                  let last = positions[segment.replace.lastWordId], first <= last else { continue }
            for index in first...last { insert(.word(words[index].id)) }
        }

        if let alternates = change.alternates, !originalOffers.isEmpty {
            let offersByID = Dictionary(originalOffers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for alt in alternates {
                guard let offerID = alt.offerId, let offer = offersByID[offerID] else { continue }
                switch offer.kind {
                case .revoice:
                    for wordID in offer.words ?? [] where !wordID.isEmpty { insert(.word(wordID)) }
                case .generateMusic:
                    if let target = offer.target, !target.isEmpty { insert(.musicOffer(target)) }
                default: break
                }
            }
        }
        return result
    }

    /// Whether a paid alternate offer in a revision stays on `original`'s touched items (#129 Invariant 1).
    static func revisionOfferStaysOnChange(_ original: AgentChange, originalOffers: [AgentTurn.Offer],
                                           offer: AgentTurn.Offer, basis: Project, applied: Project) -> Bool {
        let targetClip = AgentTurns.revisionClipID(original, in: applied) ?? original.clipId
        guard let target = offer.target, !target.isEmpty, targetClip == nil || target == targetClip else { return false }
        let orig = originalItems(for: original, originalOffers: originalOffers, basis: basis, applied: applied)
        switch offer.kind {
        case .revoice:
            guard let offerWords = offer.words, !offerWords.isEmpty else { return false }
            let words = ProjectClock.build(applied).words
            let positions = Dictionary(words.indices.map { (words[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
            guard let clip = applied.edits.clips.first(where: { $0.id == target }),
                  let clipRanges = clip.playPartIndices(in: words) else { return false }
            let offerIndices = offerWords.compactMap { positions[$0] }
            guard offerIndices.count == offerWords.count,
                  offerIndices.allSatisfy({ idx in clipRanges.contains { $0.contains(idx) } }) else { return false }
            let origWordIndices = orig.compactMap { item -> Int? in
                if case .word(let id) = item { return positions[id] }
                return nil
            }
            guard let minOrig = origWordIndices.min(), let maxOrig = origWordIndices.max() else { return false }
            return offerIndices.allSatisfy { (minOrig...maxOrig).contains($0) }
        case .generateMusic:
            return orig.contains { item in
                switch item {
                case .musicOffer(let clipID): return clipID == target
                case .music(let id):
                    let clipID = applied.music.first(where: { $0.id == id })?.clipId
                        ?? basis.music.first(where: { $0.id == id })?.clipId
                    return clipID == target
                default: return false
                }
            }
        default:
            return false
        }
    }

    /// Whether a revision stays on its change (doc/spec/agent-chat-proposals.md, Revise): it touches only the original change's
    /// items, adding none except cut words inside the original cut's span and replacements, and each clip, effect or cue
    /// overlaps its own span before or after the original change. Items match by id first. Each new item the revision adds
    /// then stands in, one to one and in order, for an item of the same kind on the same clip that the original change added
    /// and the revision drops, and must overlap that item's span. `basis` is the project without the original change,
    /// `applied` with it, and `proposed` with the revision.
    static func revisionStaysOnChange(_ original: AgentChange, revised: AgentChange, basis: Project, applied: Project,
                                      proposed: Project, originalOffers: [AgentTurn.Offer] = []) -> Bool {
        let words = ProjectClock.build(applied).words
        let positions = Dictionary(words.indices.map { (words[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
        let fallbackClip = AgentTurns.revisionClipID(original, in: applied) ?? original.clipId ?? ""
        func spans(_ item: Item, in project: Project) -> [ClosedRange<Double>]? {
            switch item {
            case .clip(let id):
                guard let clip = project.edits.clips.first(where: { $0.id == id }),
                      let ranges = StoryClips.indices(clip.playParts.map { ($0.startWordId, $0.endWordId) }, words: words) else { return nil }
                return ranges.map { Double($0.lowerBound)...Double($0.upperBound) }
            case .effect(let id):
                return project.clipEffects.first { $0.id == id }.map { [min($0.start, $0.end)...max($0.start, $0.end)] }
            case .motion(let id):
                return project.motionCues.first { $0.id == id }.map { [min($0.sourceStart, $0.sourceEnd)...max($0.sourceStart, $0.sourceEnd)] }
            case .voiceSegment(let id):
                guard let seg = project.voiceLab.segments.first(where: { $0.id == id }),
                      let first = positions[seg.replace.firstWordId], let last = positions[seg.replace.lastWordId], first <= last else { return nil }
                return [Double(first)...Double(last)]
            case .music, .musicOffer, .word, .pause, .field: return nil
            }
        }
        /// The item's kind and clip when it is in `project` and may be replaced: a clip, an effect, a cue, a voice segment or a track.
        func scope(_ item: Item, in project: Project, isApplied: Bool = false) -> String? {
            switch item {
            case .clip(let id): project.edits.clips.contains { $0.id == id } ? "clip" : nil
            case .effect(let id): project.clipEffects.first { $0.id == id }.map { "effect \($0.clipId ?? "")" }
            case .motion(let id): project.motionCues.first { $0.id == id }.map { "motion \($0.clipID)" }
            case .music(let id): project.music.first { $0.id == id }.map { "music \($0.clipId ?? "")" }
            case .musicOffer(let clipID): isApplied ? "music \(clipID)" : nil
            case .voiceSegment(let id): project.voiceLab.segments.contains { $0.id == id } ? "voiceLab \(fallbackClip)" : nil
            case .word, .pause, .field: nil
            }
        }
        let originalItems = originalItems(for: original, originalOffers: originalOffers, basis: basis, applied: applied)
        let revisedItems = items(revised)
        let known = Set(originalItems), touched = Set(revisedItems)
        var dropped = originalItems.filter { !touched.contains($0) && scope($0, in: basis) == nil && scope($0, in: applied, isApplied: true) != nil }
        var partners: [Item: Item] = [:]
        for item in revisedItems where !known.contains(item) && scope(item, in: basis) == nil {
            guard let kind = scope(item, in: proposed), let index = dropped.firstIndex(where: { scope($0, in: applied, isApplied: true) == kind }) else { continue }
            partners[item] = dropped.remove(at: index)
        }
        let cut = originalItems.compactMap { item -> Int? in if case .word(let id) = item { positions[id] } else { nil } }
        for item in revisedItems {
            guard let counterpart = known.contains(item) ? item : partners[item] else {
                guard case .word(let id) = item, let index = positions[id], let first = cut.min(), let last = cut.max(),
                      (first...last).contains(index) else { return false }
                continue
            }
            guard let revisedSpans = spans(item, in: proposed) ?? spans(item, in: basis) else { continue }
            let originalSpans = [basis, applied].compactMap { spans(counterpart, in: $0) }.flatMap { $0 }
            if !originalSpans.isEmpty, !revisedSpans.contains(where: { span in originalSpans.contains { $0.overlaps(span) } }) { return false }
        }
        return true
    }

    private mutating func append(_ old: String, _ new: String) {
        before.append(.init(text: old, mark: .removed))
        after.append(.init(text: new, mark: .added))
    }

    private mutating func include(_ start: Double, _ end: Double) {
        sourceSpan = min(start, sourceSpan?.lowerBound ?? start)...max(end, sourceSpan?.upperBound ?? end)
    }

    static func display(_ value: JSONValue) -> String {
        switch value {
        case .string(let text): text
        case .number(let number): number.formatted(.number.locale(Locale(identifier: "en_US_POSIX")).grouping(.never))
        case .bool(let flag): flag ? "On" : "Off"
        case .null: "None"
        case .array(let items): items.map(display).joined(separator: " → ")
        case .object(let fields): fields.keys.sorted().compactMap { key in
            guard !["id", "kind"].contains(key), let item = fields[key], item != .null else { return nil }
            return "\(key): \(display(item))"
        }.joined(separator: " · ")
        }
    }
}

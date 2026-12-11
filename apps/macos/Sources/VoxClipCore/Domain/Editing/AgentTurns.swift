import Foundation

public enum AgentTurns {
    /// Revise's reason when no single clip owns an older change row (`revisionClipID` is nil).
    public static let olderRevisionReason = "This older change can't be revised. Undo it and ask again."

    /// The clip a revision of `change` targets: its own `clipId`, the one clip its paths name, the only clip, or for an older
    /// row the one clip whose parts contain every word and pause its cuts touch. Nil when no clip or several do.
    public static func revisionClipID(_ change: AgentChange, in project: Project) -> String? {
        if let clipId = change.clipId { return clipId }
        let named = Set(change.patch.compactMap { patch -> String? in
            guard let tokens = AgentPatchPath.tokens(patch.path) else { return nil }
            if tokens.starts(with: [.key("edits"), .key("clips")]), tokens.count > 2, case .member(let id) = tokens[2] { return id }
            if tokens.first == .key("clipControls"), tokens.count > 1, case .member(let id) = tokens[1] { return id }
            return nil
        })
        if named.count == 1 { return named.first }
        let clips = project.edits.clips
        let members = change.patch.reduce(into: Set<String>()) { $0.formUnion((AgentPatchPath.cutDelta($1) ?? []).compactMap(\.aiString)) }
        // A cut belongs only to a clip that contains it, even when that is the last clip left.
        if clips.count == 1, members.isEmpty { return clips.first?.id }
        guard named.isEmpty, !members.isEmpty else { return nil }
        let clock = ProjectClock.build(project)
        let words = clock.words
        let pauses = (try? clock.pauses(thresholdSeconds: project.edits.pauseThresholdSeconds)) ?? []
        let owners = clips.filter { clip in
            let ranges = clip.playPartIndices(in: words) ?? []
            return members.allSatisfy { member in
                if let index = words.firstIndex(where: { $0.id == member }) { return ranges.contains { $0.contains(index) } }
                guard let pause = pauses.first(where: { $0.id == member }) else { return false }
                return ranges.contains { words[$0.lowerBound].start <= pause.start && pause.end <= words[$0.upperBound].end }
            }
        }
        return owners.count == 1 ? owners.first?.id : nil
    }

    public enum Refusal: Error, Equatable {
        case wrongProject, unknownTurn, unknownChange, notPending, unavailable(String)
        case invalidPatch(String), conflict(String), confirmationRequired, stalePlan, threadFull, outsideAim
    }

    public static let prunedReason = "This turn is too old to undo from the chat. Undo its changes by hand, or use File › Revert To."

    public struct Dependency: Equatable, Sendable {
        public var turnId: String
        public var changeId: String?
        public var undoName: String
        public var target: String?
    }

    public struct UndoPlan: Equatable, Sendable {
        public let turnId: String
        public let changeId: String?
        public let dependants: [Dependency]
        public let conflictingPaths: [String]
        public var requiresConfirmation: Bool { !dependants.isEmpty || !conflictingPaths.isEmpty }
        fileprivate let projectId: String
        fileprivate let checkpoint: [AgentPatch]
        fileprivate let liveValues: [String: JSONValue]

        public func conflictValue(for path: String) -> String {
            AgentChangeContext.display(liveValues[path] ?? .null)
        }
    }

    public static func change(from before: Project, to after: Project, id: String, label: String, undoName: String) throws -> AgentChange? {
        let patch = try diff(before, after)
        guard !patch.isEmpty else { return nil }
        let order = before.agentThread?.turns.last.flatMap { $0.state == .running ? latestHandOrder($0) : nil }
        let orderedID = order.flatMap { UTCTimestamp.string(milliseconds: $0) }.map { id + handOrderMarker + $0 } ?? id
        return AgentChange(id: orderedID, label: label, undoName: undoName, patch: patch)
    }

    public static func record(_ turn: AgentTurn, in project: Project, threadId: String) throws -> Project {
        var thread = project.agentThread ?? AgentThread(id: threadId)
        guard thread.id == threadId else { throw Refusal.wrongProject }
        var turn = turn
        turn.summary = String(String.UnicodeScalarView(turn.summary.unicodeScalars.prefix(600)))
        turn.steps = Array(turn.steps.suffix(24))
        if let index = thread.turns.firstIndex(where: { $0.id == turn.id }) {
            guard index == thread.turns.count - 1, thread.turns[index].state == .running else { throw Refusal.notPending }
            thread.turns[index] = turn
        } else {
            thread.turns.append(turn)
        }
        return try finish(project, thread)
    }

    public static func keep(_ project: Project, turnId: String) throws -> Project {
        var thread = try thread(in: project)
        let index = try index(of: turnId, in: thread)
        guard thread.turns[index].isPending else { throw Refusal.notPending }
        markKept(&thread.turns[index])
        return try finish(project, thread)
    }

    public static func keepAll(_ project: Project) throws -> Project {
        guard var thread = project.agentThread else { return project }
        for index in thread.turns.indices where thread.turns[index].isPending { markKept(&thread.turns[index]) }
        return try finish(project, thread)
    }

    public static func keepSafe(_ project: Project) throws -> Project {
        guard var thread = project.agentThread else { return project }
        var next = project
        var changed = false
        for index in thread.turns.indices where thread.turns[index].isPending {
            var turn = thread.turns[index]
            for changeIndex in turn.changes.indices {
                let change = turn.changes[changeIndex]
                guard change.check == nil, !change.hasAlternates, turn.reviewState(for: change) == .applied else { continue }
                turn.keepAddedClips(change, in: &next)
                turn.changes[changeIndex].review = .kept
                turn.changes[changeIndex].version = change.reviewVersion
                changed = true
            }
            resolveKeptClipChanges(&turn)
            thread.turns[index] = turn
        }
        return changed ? try finish(next, thread) : project
    }

    public static func keepChange(_ project: Project, turnId: String, changeId: String) throws -> Project {
        var thread = try thread(in: project)
        let turnIndex = try index(of: turnId, in: thread)
        var turn = thread.turns[turnIndex]
        guard turn.isPending, let changeIndex = turn.changes.firstIndex(where: { $0.id == changeId }) else { return project }
        let change = turn.changes[changeIndex]
        if change.hasAlternates, let chosen = change.chosenAlternate {
            return try chooseAlternate(project, turnId: turnId, changeId: changeId, alternateId: chosen)
        }
        guard [.applied, .needsYou].contains(turn.reviewState(for: change)) else { return project }
        var next = project
        turn.keepAddedClips(change, in: &next)
        turn.changes[changeIndex].review = .kept
        turn.changes[changeIndex].version = change.reviewVersion
        resolveKeptClipChanges(&turn)
        thread.turns[turnIndex] = turn
        return try finish(next, thread)
    }

    /// Claude mode keeps the version it chose for one row and leaves that row's other versions one click away under Done.
    /// The turn's other rows keep their own review state.
    public static func keepVersions(_ project: Project, turnId: String, changeId: String) throws -> Project {
        var thread = try thread(in: project)
        let turnIndex = try index(of: turnId, in: thread)
        var turn = thread.turns[turnIndex]
        guard let changeIndex = turn.changes.firstIndex(where: { $0.id == changeId && $0.state == .applied }) else {
            throw Refusal.unknownChange
        }
        var next = project
        turn.keepAddedClips(turn.changes[changeIndex], in: &next)
        turn.changes[changeIndex].review = .kept
        turn.changes[changeIndex].version = turn.changes[changeIndex].reviewVersion
        resolveKeptClipChanges(&turn)
        thread.turns[turnIndex] = turn
        return try finish(next, thread)
    }

    public static func previewAlternate(_ project: Project, turnId: String, changeId: String, alternateId: String) throws -> Project {
        let thread = try thread(in: project)
        let turnIndex = try index(of: turnId, in: thread)
        let turn = thread.turns[turnIndex]
        guard let change = turn.changes.first(where: { $0.id == changeId && $0.state == .applied }),
              let alternate = change.alternates?.first(where: { $0.id == alternateId }) else { throw Refusal.unknownChange }
        if alternate.id == change.chosenAlternate { return project }
        if let offerId = alternate.offerId, alternate.patch.isEmpty,
           turn.offers.first(where: { $0.id == offerId })?.state != .bought {
            throw Refusal.unavailable("Generate to hear this version first.")
        }
        let prepared = try prepareUndo(project, turnId: turnId, changeId: changeId)
        guard !prepared.plan.requiresConfirmation else { throw Refusal.confirmationRequired }
        var wire = prepared.document
        for patch in alternate.patch { try AgentPatchPath.apply(patch, to: &wire, reverse: false) }
        return try Self.project(from: wire, basedOn: project)
    }

    /// Why a version can't be chosen while its turn can still publish (`AgentChatSession.publishingTurnID`).
    public static let waitForTurn = "Wait for this turn to finish."
    public static let withdrawnTake = "This version was withdrawn, so its take wasn't placed. The take and its receipt are kept."

    public static let generateBeforeBinding = "Generate this version's take before using it here."

    /// Use Takes on a version's tagged Rewrite session (#114 S3). `placed` is `project` after Rewrite placed the bought take.
    /// Its diff against the version's basis (this change undone) becomes that version's patch, which preview, Keep and
    /// per-change Undo then use. A version that isn't playing leaves the timeline as it is and keeps the take's assets for
    /// later; the playing version plays the take in this same step. A withdrawn version binds nothing: its receipt and asset
    /// stay on the offer (S8).
    public static func bindAlternateTake(_ project: Project, placed: Project, turnId: String, changeId: String, alternateId: String,
                                         publishingTurnID: String? = nil) throws -> Project {
        if let publishingTurnID, publishingTurnID == turnId { throw Refusal.unavailable(waitForTurn) }
        var thread = try thread(in: project)
        let turnIndex = try index(of: turnId, in: thread)
        var turn = thread.turns[turnIndex]
        guard let changeIndex = turn.changes.firstIndex(where: { $0.id == changeId && $0.state == .applied }),
              let alternateIndex = turn.changes[changeIndex].alternates?.firstIndex(where: { $0.id == alternateId }) else {
            throw Refusal.unavailable(withdrawnTake)
        }
        var change = turn.changes[changeIndex]
        if let offerId = change.alternates?[alternateIndex].offerId, turn.offers.first(where: { $0.id == offerId })?.state != .bought {
            throw Refusal.unavailable(generateBeforeBinding)
        }
        let prepared = try prepareUndo(project, turnId: turnId, changeId: changeId)
        guard !prepared.plan.requiresConfirmation else { throw Refusal.confirmationRequired }
        let patch = try diff(Self.project(from: prepared.document, basedOn: project), placed)
        let next: Project
        if alternateId == change.chosenAlternate {
            let delta = try diff(project, placed)
            let later = thread.turns.dropFirst(turnIndex + 1).flatMap(\.changes).filter { $0.state == .applied }.flatMap(\.patch)
            if let conflict = delta.first(where: { item in later.contains { AgentPatchPath.overlaps($0, item) } }) {
                throw Refusal.conflict(conflict.path)
            }
            next = placed
            change.patch = patch
        } else {
            // The timeline stays as it plays; what patches don't track (the take's assets and voice) comes from `placed`.
            next = try Self.project(from: document(project), basedOn: placed)
        }
        change.alternates?[alternateIndex].patch = patch
        turn.changes[changeIndex] = change
        thread.turns[turnIndex] = turn
        return try finish(next, thread)
    }

    public static func chooseAlternate(_ project: Project, turnId: String, changeId: String, alternateId: String,
                                       publishingTurnID: String? = nil) throws -> Project {
        if let publishingTurnID, publishingTurnID == turnId { throw Refusal.unavailable(waitForTurn) }
        var thread = try thread(in: project)
        let turnIndex = try index(of: turnId, in: thread)
        var turn = thread.turns[turnIndex]
        guard let changeIndex = turn.changes.firstIndex(where: { $0.id == changeId && $0.state == .applied }) else {
            throw Refusal.unknownChange
        }
        let change = turn.changes[changeIndex]
        guard let alternates = change.alternates, let chosen = alternates.first(where: { $0.id == alternateId }) else {
            throw Refusal.unknownChange
        }
        if let offerId = chosen.offerId, turn.offers.first(where: { $0.id == offerId })?.state != .bought {
            throw Refusal.unavailable("Generate this version before keeping it.")
        }
        var next = project
        if chosen.id != change.chosenAlternate {
            let prepared = try prepareUndo(project, turnId: turnId, changeId: changeId)
            guard !prepared.plan.requiresConfirmation else { throw Refusal.confirmationRequired }
            var wire = prepared.document
            for patch in chosen.patch { try AgentPatchPath.apply(patch, to: &wire, reverse: false) }
            next = try Self.project(from: wire, basedOn: project)
            let swapDelta = try diff(project, next)
            let later = thread.turns.dropFirst(turnIndex + 1).flatMap(\.changes).filter { $0.state == .applied }.flatMap(\.patch)
            if let conflict = swapDelta.first(where: { item in later.contains { AgentPatchPath.overlaps($0, item) } }) {
                throw Refusal.conflict(conflict.path)
            }
        }
        let withdrawnOffers = Set(alternates.filter { $0.id != chosen.id }.compactMap(\.offerId))
        if !withdrawnOffers.isEmpty {
            for idx in turn.offers.indices where withdrawnOffers.contains(turn.offers[idx].id) && turn.offers[idx].state == .offered {
                turn.offers[idx].state = .declined
            }
        }
        var updated = change
        updated.patch = chosen.patch
        updated.check = chosen.check
        updated.review = .kept
        updated.version = change.reviewVersion
        updated.alternates = nil
        updated.chosenAlternate = nil
        turn.keepAddedClips(updated, in: &next)
        turn.changes[changeIndex] = updated
        resolveKeptClipChanges(&turn)
        thread.turns[turnIndex] = turn
        return try finish(next, thread)
    }

    public static func keepEffect(_ card: AgentEffectCard, in project: Project, at time: Date = Date()) throws -> Project {
        guard let live = AgentEffectCard.actionable(card, in: project) else { throw Refusal.unknownChange }
        var thread = try thread(in: project)
        let turnIndex = try index(of: live.turnID, in: thread)
        let turn = thread.turns[turnIndex]
        guard live.state == .preview, turn.isPending else { throw Refusal.notPending }
        thread.turns[turnIndex].events += live.patchPaths.map { .init(kind: .keep, undoName: "Keep effect: \($0)", target: live.title, at: time) }
        resolveKeptClipChanges(&thread.turns[turnIndex])
        return try finish(project, thread)
    }

    public static func updatingEffect(_ effect: ClipEffect, for card: AgentEffectCard, in project: Project) throws -> Project {
        guard let live = AgentEffectCard.actionable(card, in: project), let original = live.effect, effect.id == original.id else {
            throw Refusal.unknownChange
        }
        try ClipEffects.validate(effect, projectId: project.id)
        var thread = try thread(in: project)
        let turnIndex = try index(of: live.turnID, in: thread)
        guard let changeIndex = thread.turns[turnIndex].changes.firstIndex(where: { $0.id == live.changeID && $0.state == .applied }),
              let patchIndex = thread.turns[turnIndex].changes[changeIndex].patch.firstIndex(where: { $0.path == live.path && $0.beforeMissing == true }) else {
            throw Refusal.unknownChange
        }
        let next = try ClipEffects.adding([effect], to: project)
        let data = try ProjectJSON.encoder().encode(effect)
        thread.turns[turnIndex].changes[changeIndex].patch[patchIndex].after = try ProjectJSON.decoder().decode(JSONValue.self, from: data)
        return try finish(next, thread)
    }

    public static func undoEffects(_ cards: [AgentEffectCard], in project: Project) throws -> Project {
        var next = project
        for card in cards.reversed() {
            guard let live = AgentEffectCard.actionable(card, in: next) else { throw Refusal.unknownChange }
            var history = try thread(in: next)
            let turnIndex = try index(of: live.turnID, in: history)
            let turn = history.turns[turnIndex]
            guard let changeIndex = turn.changes.firstIndex(where: { $0.id == live.changeID }) else { throw Refusal.unknownChange }
            let original = turn.changes[changeIndex]
            let paths = Set(live.patchPaths)
            let patches = original.patch.filter { paths.contains($0.path) }
            guard !patches.isEmpty else { throw Refusal.unknownChange }
            let changeID: String
            if original.patch.count == patches.count {
                changeID = original.id
            } else {
                let parts = original.id.components(separatedBy: handOrderMarker)
                changeID = ([parts[0] + ":" + live.path] + parts.dropFirst()).joined(separator: handOrderMarker)
                history.turns[turnIndex].changes[changeIndex].patch.removeAll { paths.contains($0.path) }
                history.turns[turnIndex].changes.insert(.init(id: changeID, label: live.title, undoName: original.undoName,
                    patch: patches), at: changeIndex + 1)
                next.agentThread = history
            }
            let plan = try planUndo(next, turnId: live.turnID, changeId: changeID)
            guard !plan.requiresConfirmation else { throw Refusal.unavailable("A later change depends on this effect. Undo that change first.") }
            next = try undo(next, plan: plan)
        }
        return next
    }

    public static func recoveringAfterRelaunch(_ project: Project) -> Project {
        var project = project
        guard var thread = project.agentThread else { return project }
        for index in thread.turns.indices where thread.turns[index].state == .running { thread.turns[index].state = .stopped }
        project.agentThread = thread
        return project
    }

    public static func logHandEdit(from before: Project, to after: Project, undoName: String, target: String, at: Date,
                                   openClipID: String? = nil) throws -> Project {
        guard var thread = before.agentThread, let last = thread.turns.indices.last else { return after }
        let watched = thread.turns.flatMap(\.changes).filter { $0.state == .applied }.flatMap(\.patch)
        let openClip = openClipID.flatMap { id in
            thread.turns.contains(where: \.isPending) ? before.edits.clips.first { $0.id == id } : nil
        }
        let words = before.transcript?.words ?? []
        let openWordIDs = Set((openClip?.playPartIndices(in: words) ?? []).flatMap { words[$0].map(\.id) })
        let patch = try diff(before, after).compactMap { item in
            if openClip.map({ isOpenClipPatch(item, clipID: $0.id, wordIDs: openWordIDs) }) == true { return item }
            return AgentPatchPath.handFields(item, watched: watched)
        }
        guard !patch.isEmpty else { return after }
        let orderedAt = UTCTimestamp.milliseconds(from: at).map { milliseconds in
            UTCTimestamp.date(milliseconds: max(milliseconds, latestHandOrder(thread.turns[last]).map { $0 + 1 } ?? milliseconds))
        } ?? at
        thread.turns[last].events.append(.init(kind: .hand, undoName: undoName, target: target, at: orderedAt, patch: patch))
        return try finish(after, thread)
    }

    private static func isOpenClipPatch(_ patch: AgentPatch, clipID: String, wordIDs: Set<String>) -> Bool {
        guard let tokens = AgentPatchPath.tokens(patch.path) else { return false }
        if tokens.starts(with: [.key("edits"), .key("clips"), .member(clipID)])
            || tokens.starts(with: [.key("clipControls"), .member(clipID)]) { return true }
        if tokens.count == 3, tokens[0] == .key("edits"),
           tokens[1] == .key("corrections") || tokens[1] == .key("cutEdges"), case .key(let id) = tokens[2] {
            return wordIDs.contains(id)
        }
        if tokens == [.key("edits"), .key("cutWordIds")],
           case .array(let before) = patch.before, case .array(let after) = patch.after {
            return Set(before).symmetricDifference(after).allSatisfy { value in
                if case .string(let id) = value { return wordIDs.contains(id) }
                return false
            }
        }
        return false
    }

    public static func planUndo(_ project: Project, turnId: String, changeId: String? = nil) throws -> UndoPlan {
        try prepareUndo(project, turnId: turnId, changeId: changeId).plan
    }

    public static func undoHandEdit(_ project: Project, turnId: String, at eventIndex: Int, event: AgentTurn.Event) throws -> Project {
        var thread = try thread(in: project)
        let turnIndex = try index(of: turnId, in: thread)
        let events = thread.turns[turnIndex].events
        guard events.indices.contains(eventIndex), events[eventIndex] == event, event.kind == .hand else {
            throw Refusal.unavailable("This hand edit is no longer available to undo.")
        }
        guard let patch = event.patch, !patch.isEmpty else { throw Refusal.unavailable(prunedReason) }
        let laterPatches = thread.turns[turnIndex...].enumerated().flatMap { offset, turn in
            let order = editOrder(turn)
            let later = offset == 0 ? order.drop(while: { $0.change || $0.index != eventIndex }).dropFirst() : order[...]
            return later.flatMap { item in
                if !item.change { return turn.events[item.index].patch ?? [] }
                let change = turn.changes[item.index]
                return change.state == .applied ? change.patch : []
            }
        }
        let conflict = Refusal.unavailable("A later change touched this edit. Undo it first or edit the item by hand.")
        guard !laterPatches.contains(where: { later in patch.contains { AgentPatchPath.overlaps($0, later) } }) else { throw conflict }
        var wire = try document(project)
        for item in patch.reversed() {
            do { try AgentPatchPath.apply(item, to: &wire, reverse: true) }
            catch Refusal.conflict { throw conflict }
        }
        thread.turns[turnIndex].events.remove(at: eventIndex)
        return try finish(Self.project(from: wire, basedOn: project), thread)
    }

    public static func undo(_ project: Project, plan: UndoPlan, confirmed: Bool = false) throws -> Project {
        let prepared = try prepareUndo(project, turnId: plan.turnId, changeId: plan.changeId)
        guard prepared.plan == plan else { throw Refusal.stalePlan }
        guard confirmed || !plan.requiresConfirmation else { throw Refusal.confirmationRequired }
        return try finish(Self.project(from: prepared.document, basedOn: project), prepared.thread)
    }

    public static func redo(_ project: Project, turnId: String, changeId: String) throws -> Project {
        var thread = try thread(in: project)
        let turnIndex = try index(of: turnId, in: thread)
        guard let changeIndex = thread.turns[turnIndex].changes.firstIndex(where: { $0.id == changeId }) else { throw Refusal.unknownChange }
        let change = thread.turns[turnIndex].changes[changeIndex]
        guard !change.patch.isEmpty else { throw Refusal.unavailable(prunedReason) }
        guard change.state == .undone else { throw Refusal.unknownChange }
        var wire = try document(project)
        for patch in change.patch { try AgentPatchPath.apply(patch, to: &wire, reverse: false) }
        thread.turns[turnIndex].changes[changeIndex].state = .applied
        refreshState(&thread.turns[turnIndex])
        return try finish(Self.project(from: wire, basedOn: project), thread)
    }

    public static func revise(_ project: Project, proposed: Project, turnId: String, revisionId: String,
                              changeId: String, label: String, undoName: String,
                              checkFromBasis: ((Project) -> String?)? = nil,
                              reviewIfChecked: AgentChange.Review = .applied,
                              replacingChangeID: String? = nil,
                              alternates: [AgentChange.Alternate]? = nil,
                              chosenAlternate: String? = nil,
                              offers: [AgentTurn.Offer] = []) throws -> Project {
        var thread = try thread(in: project)
        let index = try index(of: turnId, in: thread)
        guard replacingChangeID != nil || thread.turns[index].isPending else { throw Refusal.notPending }
        let selected = replacingChangeID.flatMap { id in thread.turns[index].changes.firstIndex { $0.id == id } }
        if replacingChangeID != nil, selected == nil { throw Refusal.unknownChange }
        let prepared = try prepareUndo(project, turnId: turnId, changeId: replacingChangeID)
        guard !prepared.plan.requiresConfirmation else { throw Refusal.confirmationRequired }
        let basis = try Self.project(from: prepared.document, basedOn: project)
        var revised = try change(from: basis, to: proposed, id: replacingChangeID ?? changeId, label: label, undoName: undoName)
        let oldChange = selected.map { thread.turns[index].changes[$0] }
        if let oldChange, let revised,
           !AgentChangeContext.revisionStaysOnChange(oldChange, revised: revised, basis: basis, applied: project, proposed: proposed) {
            throw Refusal.outsideAim
        }
        // Every stored version must pass the same item rule a lone revised proposal gets, since choosing one later
        // applies its patch over this basis (preview and Keep do the same).
        if let oldChange, let alternates, alternates.count > 1 {
            for alternate in alternates where alternate.id != chosenAlternate && !alternate.patch.isEmpty {
                var wire = prepared.document
                for patch in alternate.patch { try AgentPatchPath.apply(patch, to: &wire, reverse: false) }
                let version = try Self.project(from: wire, basedOn: project)
                guard let versionChange = try change(from: basis, to: version, id: oldChange.id, label: label, undoName: undoName) else { continue }
                if !AgentChangeContext.revisionStaysOnChange(oldChange, revised: versionChange, basis: basis, applied: project, proposed: version) {
                    throw Refusal.outsideAim
                }
            }
        }
        // A revision made only of offers (quotes) replaces the set: the row holds the new versions and no patch until one
        // of them is bought.
        if revised == nil, let oldChange, alternates?.contains(where: { $0.offerId != nil }) == true {
            revised = AgentChange(id: oldChange.id, label: label, undoName: undoName, state: .applied, patch: [])
        }
        let version = oldChange?.reviewVersion ?? thread.turns[index].changes.map(\.reviewVersion).max() ?? 1
        revised?.version = min(version, Int(Int32.max) - 1) + 1
        revised?.previousLabel = oldChange?.label
        revised?.clipId = oldChange?.clipId
        revised?.alternates = alternates
        revised?.chosenAlternate = chosenAlternate
        if revised != nil {
            let check = checkFromBasis?(basis)
            revised?.check = check
            revised?.review = (alternates?.count ?? 0) > 1 || check != nil ? reviewIfChecked : .applied
        }
        let revisionDelta = try diff(project, proposed)
        let later = thread.turns.dropFirst(index + 1).flatMap(\.changes).filter { $0.state == .applied }.flatMap(\.patch)
        if let conflict = revisionDelta.first(where: { item in later.contains { AgentPatchPath.overlaps($0, item) } }) {
            throw Refusal.conflict(conflict.path)
        }
        if let selected {
            guard let revised else { return project }
            let original = thread.turns[index]
            let oldOfferIDs = Set((oldChange?.alternates ?? []).compactMap(\.offerId))
            if !oldOfferIDs.isEmpty {
                for idx in thread.turns[index].offers.indices where oldOfferIDs.contains(thread.turns[index].offers[idx].id) && thread.turns[index].offers[idx].state == .offered {
                    thread.turns[index].offers[idx].state = .declined
                }
            }
            for other in original.changes.indices where other != selected && original.reviewState(for: original.changes[other]) == .kept {
                thread.turns[index].changes[other].review = .kept
            }
            thread.turns[index].wasKept = nil
            thread.turns[index].changes[selected] = revised
        } else {
            thread.turns[index].changes = revised.map { [$0] } ?? []
        }
        // The new versions' offers live on the row's own turn, where preview, choose and withdraw look for them.
        thread.turns[index].offers += offers
        thread.turns[index].revisionOf = revisionId
        thread.turns[index].state = .pending
        return try finish(proposed, thread)
    }

    private struct Action {
        var turn: Int
        var index: Int
        var change: Bool
        var patch: [AgentPatch]
        var dependency: Dependency?
    }

    private static let handOrderMarker = "~hand@"

    private static func handOrder(_ change: AgentChange) -> Int64? {
        change.id.range(of: handOrderMarker, options: .backwards)
            .flatMap { UTCTimestamp.milliseconds(from: String(change.id[$0.upperBound...])) }
    }

    private static func latestHandOrder(_ turn: AgentTurn) -> Int64? {
        (turn.changes.compactMap(handOrder) + turn.events.filter { $0.kind == .hand }.compactMap { UTCTimestamp.milliseconds(from: $0.at) }).max()
    }

    private static func editOrder(_ turn: AgentTurn) -> [(change: Bool, index: Int)] {
        let changes = turn.changes.enumerated().map { (order: handOrder($0.element) ?? Int64.min, phase: 1, index: $0.offset) }
        let hands = turn.events.enumerated().filter { $0.element.kind == .hand }
            .map { (order: UTCTimestamp.milliseconds(from: $0.element.at) ?? Int64.min, phase: 0, index: $0.offset) }
        return (changes + hands).sorted { ($0.order, $0.phase, $0.index) < ($1.order, $1.phase, $1.index) }
            .map { (change: $0.phase == 1, index: $0.index) }
    }

    private static func prepareUndo(_ project: Project, turnId: String, changeId: String?) throws -> (plan: UndoPlan, document: JSONValue, thread: AgentThread) {
        var thread = try thread(in: project)
        let start = try index(of: turnId, in: thread)
        let target = thread.turns[start]
        let pendingOnly = changeId == nil && target.isPending
        let selected = target.changes.indices.filter { index in
            let change = target.changes[index]
            return change.state == .applied && (changeId == nil || change.id == changeId)
                && (!pendingOnly || !target.isIndividuallyKept(change))
        }
        guard !selected.isEmpty else { throw Refusal.unknownChange }
        guard selected.allSatisfy({ !target.changes[$0].patch.isEmpty || isUnboughtPaidAlternate(target.changes[$0]) }) else {
            throw Refusal.unavailable(prunedReason)
        }
        func targetPatch(_ change: AgentChange) -> [AgentPatch] {
            pendingOnly ? change.patch.filter { !target.isIndividuallyKept($0) } : change.patch
        }
        var paths = selected.flatMap { targetPatch(target.changes[$0]) }
        var actions: [Action] = []
        var keptPatches: [(position: Int, patch: AgentPatch)] = []
        for turnIndex in start..<thread.turns.count {
            let turn = thread.turns[turnIndex]
            var started = turnIndex != start
            for (isChange, index) in editOrder(turn) {
                if isChange {
                    let change = turn.changes[index]
                    if pendingOnly && turnIndex == start && turn.reviewState(for: change) == .kept {
                        if started { keptPatches.append(contentsOf: change.patch.map { (actions.count, $0) }) }
                        continue
                    }
                    let own = turnIndex == start && selected.contains(index)
                    started = started || own
                    guard started, change.state == .applied,
                          own || change.patch.contains(where: { item in paths.contains { AgentPatchPath.overlaps($0, item) } }) else { continue }
                    let dependency = own ? nil : Dependency(turnId: turn.id, changeId: change.id, undoName: change.undoName, target: nil)
                    actions.append(Action(turn: turnIndex, index: index, change: true, patch: own ? targetPatch(change) : change.patch, dependency: dependency))
                    if !own { paths.append(contentsOf: change.patch) }
                    continue
                }
                guard started else { continue }
                let event = turn.events[index]
                let relevant = (event.patch ?? []).compactMap { AgentPatchPath.handFields($0, watched: paths) }
                if !relevant.isEmpty {
                    let dependency = Dependency(turnId: turn.id, changeId: nil, undoName: event.undoName, target: event.target)
                    actions.append(Action(turn: turnIndex, index: index, change: false, patch: relevant, dependency: dependency))
                    paths.append(contentsOf: relevant)
                }
            }
        }
        var wire = try document(project)
        let liveWire = wire
        var conflicts: [String] = []
        for (position, action) in actions.enumerated().reversed() {
            for patch in action.patch.reversed() {
                let overlaps = keptPatches.filter { $0.position > position && AgentPatchPath.overlaps($0.patch, patch) }
                if !overlaps.isEmpty {
                    guard patch.path == "/edits/cutWordIds", overlaps.allSatisfy({ $0.patch.path == patch.path }),
                          let actual = wire[ai: "edits"].aiObject?["cutWordIds"] else {
                        throw Refusal.unavailable("This undo would take back a kept change.")
                    }
                    func words(_ value: JSONValue) -> Set<String> { Set(value.aiArray.compactMap(\.aiString)) }
                    let locked = overlaps.reduce(into: Set<String>()) { result, item in
                        result.formUnion(words(item.patch.before).symmetricDifference(words(item.patch.after)))
                    }
                    let before = words(patch.before), after = words(patch.after)
                    let restored = words(actual).subtracting(after.subtracting(before).subtracting(locked))
                        .union(before.subtracting(after).subtracting(locked))
                    if restored != words(actual) {
                        let inverse = AgentPatch(path: patch.path, before: .array(restored.sorted().map(JSONValue.string)), after: actual)
                        try AgentPatchPath.apply(inverse, to: &wire, reverse: true)
                    }
                    if !conflicts.contains(patch.path) { conflicts.append(patch.path) }
                    continue
                }
                do { try AgentPatchPath.apply(patch, to: &wire, reverse: true) }
                catch Refusal.conflict {
                    try AgentPatchPath.apply(patch, to: &wire, reverse: true, force: true)
                    if !conflicts.contains(patch.path) { conflicts.append(patch.path) }
                }
            }
            if action.change {
                if thread.turns[action.turn].state == .kept { thread.turns[action.turn].wasKept = true }
                let remaining = thread.turns[action.turn].changes[action.index].patch.filter { !action.patch.contains($0) }
                if remaining.isEmpty { thread.turns[action.turn].changes[action.index].state = .undone }
                else { thread.turns[action.turn].changes[action.index].patch = remaining }
            } else {
                let remaining = thread.turns[action.turn].events[action.index].patch?.compactMap {
                    AgentPatchPath.handFields($0, watched: action.patch, remainder: true)
                } ?? []
                if remaining.isEmpty { thread.turns[action.turn].events.remove(at: action.index) }
                else { thread.turns[action.turn].events[action.index].patch = remaining }
            }
        }
        for turnIndex in Set(actions.filter(\.change).map(\.turn)) { refreshState(&thread.turns[turnIndex]) }
        let liveValues = conflicts.reduce(into: [String: JSONValue]()) { values, path in
            values[path] = AgentPatchPath.value(at: path, in: liveWire)
        }
        return (UndoPlan(turnId: turnId, changeId: changeId, dependants: actions.compactMap(\.dependency), conflictingPaths: conflicts,
                         projectId: project.id, checkpoint: actions.flatMap(\.patch), liveValues: liveValues), wire, thread)
    }

    private static func markKept(_ turn: inout AgentTurn) {
        turn.wasKept = true
        if turn.state != .partial { turn.state = .kept }
    }

    static func resolveKeptClipChanges(_ turn: inout AgentTurn) {
        guard turn.isPending, !turn.changes.isEmpty,
              turn.changes.allSatisfy({ $0.state != .applied || turn.isIndividuallyKept($0) }) else { return }
        markKept(&turn)
    }

    private static func refreshState(_ turn: inout AgentTurn) {
        let applied = turn.changes.filter { $0.state == .applied }.count
        if applied == 0 { turn.state = .undone }
        else if applied != turn.changes.count { turn.state = .partial }
        else { turn.state = turn.wasKept == true ? .kept : .pending }
        resolveKeptClipChanges(&turn)
    }

    private static func thread(in project: Project) throws -> AgentThread {
        guard let thread = project.agentThread else { throw Refusal.unknownTurn }
        return thread
    }

    private static func index(of id: String, in thread: AgentThread) throws -> Int {
        guard let index = thread.turns.firstIndex(where: { $0.id == id }) else { throw Refusal.unknownTurn }
        return index
    }

    private static func finish(_ project: Project, _ source: AgentThread) throws -> Project {
        var thread = source
        while thread.turns.count > AgentThreadWire.maxTurns {
            guard let index = thread.turns.firstIndex(where: { !$0.isPending && $0.state != .running }) else { throw Refusal.threadFull }
            thread.turns.remove(at: index)
        }
        let kept = thread.turns.indices.filter { thread.turns[$0].state == .kept || thread.turns[$0].wasKept == true }
        for index in kept.dropLast(min(kept.count, AgentThreadWire.maxKeptCheckpoints)) { prune(&thread.turns[index]) }
        for index in thread.turns.indices where try AgentThreadWire.size(thread) > AgentThreadWire.maxBytes {
            thread.turns[index].steps = []
            if !thread.turns[index].isPending && thread.turns[index].state != .running { prune(&thread.turns[index]) }
        }
        guard try AgentThreadWire.size(thread) <= AgentThreadWire.maxBytes else { throw Refusal.threadFull }
        var result = project
        result.agentThread = thread
        result = try ProjectMigrations.forWriting(result)
        _ = try ProjectJSON.encode(result)
        return result
    }

    private static func isUnboughtPaidAlternate(_ change: AgentChange) -> Bool {
        guard let list = change.alternates, list.count > 1 else { return false }
        return list.allSatisfy { $0.offerId != nil }
    }

    private static func prune(_ turn: inout AgentTurn) {
        for index in turn.changes.indices {
            turn.changes[index].patch = []
            turn.changes[index].alternates = nil
            turn.changes[index].chosenAlternate = nil
        }
        for index in turn.events.indices { turn.events[index].patch = nil }
    }

    private static func diff(_ before: Project, _ after: Project) throws -> [AgentPatch] {
        guard before.id == after.id else { throw Refusal.wrongProject }
        let old = try ProjectValidation.map(document(before), at: "/"), new = try ProjectValidation.map(document(after), at: "/")
        var patches: [AgentPatch] = []
        for root in AgentPatchPath.roots.sorted() {
            if root == "voiceLab" {
                let older = try ProjectValidation.map(old[root], at: root), newer = try ProjectValidation.map(new[root], at: root)
                for key in AgentPatchPath.voiceUses.sorted() { AgentPatchPath.diff(older[key], newer[key], path: "/\(root)/\(key)", into: &patches) }
            } else {
                AgentPatchPath.diff(old[root], new[root], path: "/\(root)", into: &patches)
            }
        }
        if let invalid = patches.first(where: { !AgentPatchPath.isValid($0) }) { throw Refusal.invalidPatch(invalid.path) }
        return patches
    }

    private static func document(_ project: Project) throws -> JSONValue {
        var project = project.schemaVersion < 4 ? try ContextDemoProject.upgradeToV4(project) : project
        project.agentThread = nil
        let data = try ProjectJSON.encoder().encode(project)
        var wire = try ProjectValidation.map(ProjectJSON.decoder().decode(JSONValue.self, from: data), at: "/")
        for root in AgentPatchPath.optionalCollections where wire[root] == nil { wire[root] = .array([]) }
        // No cut edges is an empty map, so a turn's first or last edge is a patch at /edits/cutEdges/<id>, never the whole
        // map; the file still omits an empty one.
        if case .object(var edits) = wire["edits"], edits["cutEdges"] == nil {
            edits["cutEdges"] = .object([:])
            wire["edits"] = .object(edits)
        }
        return .object(wire)
    }

    private static func project(from wire: JSONValue, basedOn basis: Project) throws -> Project {
        func object(_ data: Data) throws -> [String: Any] {
            guard let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw Refusal.invalidPatch("/")
            }
            return fields
        }
        var project = basis
        project.agentThread = AgentThread(id: "checkpoint")
        var original = try object(ProjectJSON.encoder().encode(project))
        let edited = try object(ProjectJSON.encoder().encode(wire))
        for key in AgentPatchPath.roots where key != "voiceLab" {
            original[key] = AgentPatchPath.optionalCollections.contains(key) && (edited[key] as? [Any])?.isEmpty == true ? nil : edited[key]
        }
        if var voice = original["voiceLab"] as? [String: Any], let uses = edited["voiceLab"] as? [String: Any] {
            for key in AgentPatchPath.voiceUses { voice[key] = uses[key] }
            original["voiceLab"] = voice
        }
        // A change in memory, Undo and Redo included, is read at the newest version rather than the one the file has now:
        // Redo of the only regional edit brings back a v10 field to a project Undo left at v8. The writer picks the version.
        if project.schemaVersion >= ProjectMigrations.frameVersion { original["schemaVersion"] = ProjectMigrations.currentVersion }
        return try ProjectJSON.decode(JSONSerialization.data(withJSONObject: original))
    }
}

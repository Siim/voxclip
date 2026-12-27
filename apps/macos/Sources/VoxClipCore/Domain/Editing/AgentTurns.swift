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

    public static func change(from before: Project, to after: Project, id: String, label: String, undoName: String,
                              turnId: String? = nil) throws -> AgentChange? {
        let patch = try diff(before, after)
        guard !patch.isEmpty else { return nil }
        let targetTurn = turnId.flatMap { target in before.agentThread?.turns.first { $0.id == target } } ?? before.agentThread?.turns.last { $0.state != .queued }
        let order = targetTurn.flatMap { $0.state == .running ? latestHandOrder($0) : nil }
        let orderedID = order.flatMap { UTCTimestamp.string(milliseconds: $0) }.map { id + handOrderMarker + $0 } ?? id
        return AgentChange(id: orderedID, label: label, undoName: undoName, patch: patch)
    }

    /// A resumed turn's row as it goes out again (#112): its new state and stamp replace the saved row through the same
    /// bounded pass as a recorded turn, so a row the thread can't hold is refused and the saved checkpoint stays.
    public static func resume(_ turn: AgentTurn, in project: Project, pinned: Set<String> = []) throws -> Project {
        guard var thread = project.agentThread, let index = thread.turns.firstIndex(where: { $0.id == turn.id }) else {
            throw Refusal.notPending
        }
        thread.turns[index] = turn
        return try finish(project, thread, pinned: pinned)
    }

    /// Records a turn checkpoint. Retention never evicts, prunes or trims a `pinned` row, as a turn that is resuming. A new
    /// queued row goes before the queued row `queuedBefore` when that one is saved, so the file keeps the queue's order (#112).
    public static func record(_ turn: AgentTurn, in project: Project, threadId: String, pinned: Set<String> = [],
                              queuedBefore: String? = nil) throws -> Project {
        var thread = project.agentThread ?? AgentThread(id: threadId)
        guard thread.id == threadId else { throw Refusal.wrongProject }
        var turn = turn
        turn.summary = String(String.UnicodeScalarView(turn.summary.unicodeScalars.prefix(600)))
        turn.steps = Array(turn.steps.suffix(24))
        if let index = thread.turns.firstIndex(where: { $0.id == turn.id }) {
            let previousState = thread.turns[index].state
            guard [.running, .queued].contains(previousState) else { throw Refusal.notPending }
            // A turn only moves forward: a late queued snapshot never replaces one that started.
            guard !(previousState == .running && turn.state == .queued) else { throw Refusal.notPending }
            if previousState == .queued && turn.state != .queued {
                thread.turns.remove(at: index)
                let insertAt = thread.turns.firstIndex(where: { $0.state == .queued }) ?? thread.turns.endIndex
                thread.turns.insert(turn, at: insertAt)
            } else {
                thread.turns[index] = turn
            }
        } else if turn.state == .queued {
            if let queuedBefore, let at = thread.turns.firstIndex(where: { $0.id == queuedBefore && $0.state == .queued }) {
                thread.turns.insert(turn, at: at)
            } else {
                thread.turns.append(turn)
            }
        } else {
            let insertAt = thread.turns.firstIndex(where: { $0.state == .queued }) ?? thread.turns.endIndex
            thread.turns.insert(turn, at: insertAt)
        }
        return try finish(project, thread, pinned: pinned)
    }

    public static func removeQueued(_ project: Project, turnId: String, pinned: Set<String> = []) throws -> Project {
        guard var thread = project.agentThread,
              let index = thread.turns.firstIndex(where: { $0.id == turnId && $0.state == .queued }) else {
            return project
        }
        let removed = thread.turns.remove(at: index)
        // A paid receipt never leaves with a queued request: it moves to the history (#112).
        file(removed.events.filter { $0.kind == .bought }, sourceTurnId: nil, in: &thread)
        return try finish(project, thread, pinned: pinned)
    }

    /// Records a paid charge that has no offer row, as a learning request (#113). The receipt goes on its source turn while
    /// that turn is in the history, else on the latest history row, never on a queued request that × can remove (#112).
    /// With no history row, a kept receipt row holds it, so a reopened editor still counts the charge against the cap.
    public static func recordCharge(_ receipt: AgentTurn.Event, sourceTurnId: String?, in project: Project,
                                    mode: AgentThread.Mode = .propose, receiptRowID: String? = nil) -> Project {
        var next = project
        var thread = project.agentThread ?? AgentThread(id: "agent-\(project.id)", mode: mode)
        file([receipt], sourceTurnId: sourceTurnId, in: &thread, receiptRowID: receiptRowID)
        next.agentThread = thread
        return next
    }

    /// Whether the thread has somewhere durable for a paid receipt (#112): a history row that isn't a queued request, or room
    /// for the kept receipt row a charge adds. Without it a priced action is disabled with the full-chat reason, before any
    /// charge. Byte room for receipts is follow-up #132.
    public static func hasReceiptRoom(_ project: Project) -> Bool {
        let turns = project.agentThread?.turns ?? []
        return turns.contains { $0.state != .queued } || turns.count < AgentThreadWire.maxTurns
    }

    /// The amount a paid receipt records, from its "$" amount.
    public static func receiptAmount(_ event: AgentTurn.Event) -> Decimal? {
        guard event.kind == .bought, let separator = event.undoName.lastIndex(of: "$") else { return nil }
        return Decimal(string: String(event.undoName[event.undoName.index(after: separator)...]), locale: Locale(identifier: "en_US_POSIX"))
    }

    /// What the project's receipts add up to: the video's spend a reopened editor counts against its cap.
    public static func spentUSD(in project: Project) -> Decimal {
        (project.agentThread?.turns ?? []).flatMap(\.events).compactMap(receiptAmount).reduce(0, +)
    }

    /// The receipts `live` holds that `other` doesn't, each as often as it was filed. A receipt is never edited, so an older
    /// state's receipts are always among the live ones.
    public static func owedReceipts(from live: Project, to other: Project) -> [AgentTurn.Event] {
        func receipts(_ project: Project) -> [AgentTurn.Event] {
            (project.agentThread?.turns ?? []).flatMap(\.events).filter { $0.kind == .bought }
        }
        return unfiled(receipts(live), in: receipts(other))
    }

    /// The events `filed` doesn't hold, each as often as it is missing: a repeat that happened is never taken for a copy.
    public static func unfiled(_ events: [AgentTurn.Event], in filed: [AgentTurn.Event]) -> [AgentTurn.Event] {
        var missing = events
        for event in filed { if let index = missing.firstIndex(of: event) { missing.remove(at: index) } }
        return missing
    }

    /// An older state of a project put back in place of `live` (Undo, Redo, File › Revert) keeps what was paid for since: every
    /// receipt, and every bought offer's state and stored audio, found by the offer's stable ID. So no charge leaves the
    /// video's spend, and a version that was paid for is never priced again. With `placed`, a version placed since stays
    /// placed while its change is as it was; any other is there to place for free.
    public static func keepingPurchases(of live: Project, in restored: Project, placed: Bool, pinned: Set<String> = []) -> Project {
        guard live.id == restored.id else { return restored }
        var next = restored
        let owed = owedReceipts(from: live, to: restored)
        if !owed.isEmpty, next.agentThread == nil, let thread = live.agentThread {
            next.agentThread = AgentThread(id: thread.id, mode: thread.mode)
        }
        for receipt in owed {
            let source = live.agentThread?.turns.first { $0.events.contains(receipt) }?.id
            next = recordCharge(receipt, sourceTurnId: source, in: next)
        }
        return keepingBoughtOffers(of: live, in: next, placed: placed, pinned: pinned)
    }

    /// The offers half of `keepingPurchases`: what `live` bought is bought in `restored` too, with its stored audio.
    public static func keepingBoughtOffers(of live: Project, in restored: Project, placed: Bool, pinned: Set<String> = []) -> Project {
        guard live.id == restored.id, let liveThread = live.agentThread, var thread = restored.agentThread else { return restored }
        let bought = Dictionary(liveThread.turns.flatMap(\.offers).filter { $0.state == .bought }.map { ($0.id, $0) },
                                uniquingKeysWith: { first, _ in first })
        guard !bought.isEmpty else { return restored }
        for turn in thread.turns.indices {
            for offer in thread.turns[turn].offers.indices {
                guard let paid = bought[thread.turns[turn].offers[offer].id] else { continue }
                thread.turns[turn].offers[offer].state = .bought
                if let assetID = paid.assetId { thread.turns[turn].offers[offer].assetId = assetID }
            }
        }
        var next = restored
        next.agentThread = thread
        guard placed else { return next }
        for turn in liveThread.turns {
            for change in turn.changes {
                for alternate in change.alternates ?? [] where alternate.hasBoundPatch {
                    guard let id = alternate.offerId, bought[id] != nil else { continue }
                    // One that no longer fits what was restored stays bought and unplaced.
                    next = (try? keepingPlaced(alternate, offerId: id, of: change, in: turn, from: live, to: next, pinned: pinned)) ?? next
                }
            }
        }
        return next
    }

    private static func keepingPlaced(_ alternate: AgentChange.Alternate, offerId: String, of change: AgentChange, in turn: AgentTurn,
                                      from live: Project, to restored: Project, pinned: Set<String>) throws -> Project {
        guard let olderTurn = restored.agentThread?.turns.first(where: { $0.id == turn.id }),
              let older = olderTurn.changes.first(where: { $0.id == change.id }),
              older.alternates?.first(where: { $0.offerId == offerId })?.hasBoundPatch == false,
              withoutPlacedVersions(older) == withoutPlacedVersions(change),
              olderTurn.reviewState(for: older) == turn.reviewState(for: change) else { return restored }
        let basis = try alternateBasis(restored, offerId: offerId).basis
        var wire = try document(basis)
        for item in alternate.patch { try AgentPatchPath.apply(item, to: &wire, reverse: false) }
        var pools = live
        let used = alternate.patch.reduce(into: Set<String>()) { collectStrings($1.after, into: &$0) }
        pools.voiceLab.assets = live.voiceLab.assets?.filter { used.contains($0.id) }
        pools.voiceLab.voices = live.voiceLab.voices?.filter { used.contains($0.id) }
        pools.voiceLab.videoAssets = live.voiceLab.videoAssets?.filter { used.contains($0.id) }
        let placed = try project(from: wire, basedOn: mergeVoiceLabPools(from: pools, into: basis))
        return try bindAlternateByOffer(restored, basis: basis, placed: placed, offerId: offerId, pinned: pinned)
    }

    /// A change as it is apart from the paid versions placed on it.
    private static func withoutPlacedVersions(_ change: AgentChange) -> AgentChange {
        var change = change
        if change.alternates?.first(where: { $0.id == change.chosenAlternate })?.offerId != nil { change.patch = [] }
        change.alternates = change.alternates?.map { alternate in
            var alternate = alternate
            if alternate.offerId != nil { alternate.patch = [] }
            return alternate
        }
        return change
    }

    private static func collectStrings(_ value: JSONValue, into strings: inout Set<String>) {
        switch value {
        case .string(let text): strings.insert(text)
        case .array(let items): for item in items { collectStrings(item, into: &strings) }
        case .object(let fields): for item in fields.values { collectStrings(item, into: &strings) }
        case .number, .bool, .null: break
        }
    }

    /// When the charge number `index` of a purchase started at `start` is filed. One purchase's receipts are a millisecond
    /// apart, so each stays its own receipt and the chat still shows them as one purchase (`purchaseReceipts`).
    public static func receiptTime(_ start: Date, charge index: Int) -> Date {
        Date(timeIntervalSince1970: ((start.timeIntervalSince1970 * 1_000).rounded() + Double(index)) / 1_000)
    }

    private static func file(_ receipts: [AgentTurn.Event], sourceTurnId: String?, in thread: inout AgentThread, receiptRowID: String? = nil) {
        guard let first = receipts.first else { return }
        let source: Int? = sourceTurnId.flatMap { id in thread.turns.lastIndex { $0.id == id && $0.state != .queued } }
        let history: Int? = source ?? thread.turns.lastIndex { $0.state != .queued }
        let full: Int? = thread.turns.count >= AgentThreadWire.maxTurns ? thread.turns.indices.last : nil
        if let index = history ?? full {
            thread.turns[index].events += receipts
            return
        }
        let availableID = thread.turns.contains { $0.id == receiptRowID } ? nil : receiptRowID
        var row = AgentTurn(id: availableID ?? "run-\(UUID().uuidString)", kind: .run, createdAt: first.at, request: .init(text: first.target),
                            connector: "", model: "", state: .kept)
        row.completedAt = first.at
        row.events = receipts
        thread.turns.insert(row, at: thread.turns.firstIndex { $0.state == .queued } ?? thread.turns.endIndex)
    }

    /// Removes a turn that started but did nothing yet (no changes, offers or events), as when a CLI
    /// couldn't reach VoxClip's tools. Any other turn stays.
    public static func removeUnstarted(_ project: Project, turnId: String, pinned: Set<String> = []) throws -> Project {
        guard var thread = project.agentThread,
              let index = thread.turns.firstIndex(where: {
                  $0.id == turnId && ($0.state == .running || $0.state == .queued)
                      && $0.changes.isEmpty && $0.offers.isEmpty && $0.events.isEmpty
              }) else { return project }
        thread.turns.remove(at: index)
        return try finish(project, thread, pinned: pinned)
    }

    /// Settles a turn whose run ended without a saved terminal state, because its terminal save failed or a CLI couldn't
    /// reach VoxClip's tools (#112). A truly empty reservation goes. Any other row keeps its last saved checkpoint, with its
    /// steps, changes and paid events, and takes a terminal state, so no saved row is left running without a live run.
    public static func settleUnsaved(_ project: Project, turnId: String, stopped: Bool, at: Date, pinned: Set<String> = []) throws -> Project {
        guard var thread = project.agentThread,
              let index = thread.turns.firstIndex(where: { $0.id == turnId && ($0.state == .running || $0.state == .queued) })
        else { return project }
        let turn = thread.turns[index]
        if turn.steps.isEmpty && turn.changes.isEmpty && turn.offers.isEmpty && turn.events.isEmpty {
            thread.turns.remove(at: index)
        } else {
            thread.turns[index].state = stopped ? .stopped : turn.changes.isEmpty ? .failed : .partial
            thread.turns[index].completedAt = turn.completedAt ?? at
            // The smallest terminal change that fits (#112): when the time it ended doesn't fit the thread, the row settles
            // without it rather than being left running.
            if let settled = try? finish(project, thread, pinned: pinned) { return settled }
            thread.turns[index].completedAt = turn.completedAt
        }
        return try finish(project, thread, pinned: pinned)
    }

    /// `at` is when the creator decided; Claude mode's automatic keep passes nil, so it records no decision (#113).
    public static func keep(_ project: Project, turnId: String, at: Date? = Date(), pinned: Set<String> = []) throws -> Project {
        var thread = try thread(in: project)
        let index = try index(of: turnId, in: thread)
        guard thread.turns[index].isPending else { throw Refusal.notPending }
        if hasUnboundChosenAlternate(in: thread.turns[index]) {
            throw Refusal.unavailable("Generate a version before keeping this change.")
        }
        markKept(&thread.turns[index])
        return try finish(project, thread, pinned: pinned, decidedAt: at)
    }

    public static func keepAll(_ project: Project, at: Date? = Date(), pinned: Set<String> = []) throws -> Project {
        guard var thread = project.agentThread else { return project }
        var changed = false
        for index in thread.turns.indices where thread.turns[index].isPending {
            if hasUnboundChosenAlternate(in: thread.turns[index]) { continue }
            markKept(&thread.turns[index])
            changed = true
        }
        return changed ? try finish(project, thread, pinned: pinned, decidedAt: at) : project
    }

    public static func keepSafe(_ project: Project, at: Date? = Date(), pinned: Set<String> = []) throws -> Project {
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
        return changed ? try finish(next, thread, pinned: pinned, decidedAt: at) : project
    }

    public static func keepChange(_ project: Project, turnId: String, changeId: String, at: Date? = Date(), pinned: Set<String> = []) throws -> Project {
        var thread = try thread(in: project)
        let turnIndex = try index(of: turnId, in: thread)
        var turn = thread.turns[turnIndex]
        guard turn.isPending, let changeIndex = turn.changes.firstIndex(where: { $0.id == changeId }) else { return project }
        let change = turn.changes[changeIndex]
        if change.hasAlternates, let chosen = change.chosenAlternate {
            return try chooseAlternate(project, turnId: turnId, changeId: changeId, alternateId: chosen, at: at, pinned: pinned)
        }
        guard [.applied, .needsYou].contains(turn.reviewState(for: change)) else { return project }
        var next = project
        turn.keepAddedClips(change, in: &next)
        turn.changes[changeIndex].review = .kept
        turn.changes[changeIndex].version = change.reviewVersion
        resolveKeptClipChanges(&turn)
        thread.turns[turnIndex] = turn
        return try finish(next, thread, pinned: pinned, decidedAt: at)
    }

    /// Claude mode keeps the version it chose for one row and leaves that row's other versions one click away under Done.
    /// The turn's other rows keep their own review state.
    public static func keepVersions(_ project: Project, turnId: String, changeId: String, pinned: Set<String> = []) throws -> Project {
        var thread = try thread(in: project)
        let turnIndex = try index(of: turnId, in: thread)
        var turn = thread.turns[turnIndex]
        guard let changeIndex = turn.changes.firstIndex(where: { $0.id == changeId && $0.state == .applied }) else {
            throw Refusal.unknownChange
        }
        if isChosenAlternateUnbound(turn.changes[changeIndex], in: turn) {
            throw Refusal.unavailable("Generate a version before keeping this change.")
        }
        var next = project
        turn.keepAddedClips(turn.changes[changeIndex], in: &next)
        turn.changes[changeIndex].review = .kept
        turn.changes[changeIndex].version = turn.changes[changeIndex].reviewVersion
        resolveKeptClipChanges(&turn)
        thread.turns[turnIndex] = turn
        return try finish(next, thread, pinned: pinned)
    }

    /// Why a version can't be bound while its turn can still publish.
    public static let waitForTurn = "Wait for this turn to finish."
    /// Why a late bind is refused when its offer was withdrawn (via Keep, Undo or Revise).
    public static let withdrawnTake = "This version was withdrawn, so its take wasn't placed. The take and its receipt are kept."
    /// Why binding requires a bought offer first.
    public static let generateBeforeBinding = "Generate this version's take before using it here."

    /// Returns the basis snapshot on which a paid alternate should be built, without any sibling version's applied edits (#129 Invariant 2).
    public static func alternateBasis(_ project: Project, offerId: String, publishingTurnID: String? = nil)
        throws -> (basis: Project, turnId: String, changeId: String, alternateId: String, offer: AgentTurn.Offer) {
        let found = try findAlternateByOffer(project, offerId: offerId, publishingTurnID: publishingTurnID)
        if found.change.patch.isEmpty {
            return (project, found.turn.id, found.change.id, found.alternate.id, found.offer)
        }
        let prepared = try prepareUndo(project, turnId: found.turn.id, changeId: found.change.id)
        guard !prepared.plan.requiresConfirmation else { throw Refusal.confirmationRequired }
        let basis = try Self.project(from: prepared.document, basedOn: project)
        return (basis, found.turn.id, found.change.id, found.alternate.id, found.offer)
    }

    /// Binds a generated take or music bed to the alternate matching `offerId` (#129 Invariants 2, 4, 5).
    public static func bindAlternateByOffer(_ project: Project, basis: Project, placed: Project, offerId: String,
                                            publishingTurnID: String? = nil, pinned: Set<String> = []) throws -> Project {
        guard var thread = project.agentThread,
              let loc = locateAlternateByOffer(thread, offerId: offerId) else {
            throw Refusal.unavailable(withdrawnTake)
        }
        var turn = thread.turns[loc.turnIndex]
        if let publishingTurnID, publishingTurnID == turn.id { throw Refusal.unavailable(waitForTurn) }
        guard let offer = turn.offers.first(where: { $0.id == offerId }) else { throw Refusal.unavailable(withdrawnTake) }
        guard offer.state == .bought else { throw Refusal.unavailable(generateBeforeBinding) }

        let patch = try diff(basis, placed)
        guard !patch.isEmpty else { throw Refusal.invalidPatch("/") }
        try validateAlternateOfferPatch(patch, offer: offer, basis: basis, placed: placed)

        var change = turn.changes[loc.changeIndex]
        var alternates = change.alternates!
        var alternate = alternates[loc.alternateIndex]

        var liveBasisWire: JSONValue
        if change.patch.isEmpty {
            liveBasisWire = try document(project)
        } else {
            let prepared = try prepareUndo(project, turnId: turn.id, changeId: change.id)
            guard !prepared.plan.requiresConfirmation else { throw Refusal.confirmationRequired }
            liveBasisWire = prepared.document
        }

        let mergedProject = try mergeVoiceLabPools(from: placed, into: project)
        for item in patch { try AgentPatchPath.apply(item, to: &liveBasisWire, reverse: false) }
        let liveWithPatch = try Self.project(from: liveBasisWire, basedOn: mergedProject)
        do {
            try VoiceLabProject.validate(liveWithPatch)
            try MusicProject.validate(liveWithPatch)
        } catch {
            throw Refusal.conflict(patch[0].path)
        }

        let next: Project
        if alternate.id == change.chosenAlternate {
            let delta = try diff(project, liveWithPatch)
            let later = thread.turns.dropFirst(loc.turnIndex + 1).flatMap(\.changes).filter { $0.state == .applied }.flatMap(\.patch)
            if let conflict = delta.first(where: { item in later.contains { AgentPatchPath.overlaps($0, item) } }) {
                throw Refusal.conflict(conflict.path)
            }
            next = liveWithPatch
            change.patch = patch
        } else {
            next = mergedProject
        }

        alternate.patch = patch
        alternates[loc.alternateIndex] = alternate
        change.alternates = alternates
        turn.changes[loc.changeIndex] = change
        thread.turns[loc.turnIndex] = turn
        return try finish(next, thread, pinned: pinned)
    }

    public static func previewAlternate(_ project: Project, turnId: String, changeId: String, alternateId: String) throws -> Project {
        let thread = try thread(in: project)
        let turnIndex = try index(of: turnId, in: thread)
        let turn = thread.turns[turnIndex]
        guard let change = turn.changes.first(where: { $0.id == changeId && $0.state == .applied }),
              let alternate = change.alternates?.first(where: { $0.id == alternateId })
        else { throw Refusal.unknownChange }
        if alternate.patch.isEmpty {
            throw alternate.offerId != nil ? Refusal.unavailable("Generate to hear this version first.") : Refusal.unknownChange
        }
        if alternate.id == change.chosenAlternate && !change.patch.isEmpty { return project }
        var wire: JSONValue
        if change.patch.isEmpty {
            wire = try document(project)
        } else {
            let prepared = try prepareUndo(project, turnId: turnId, changeId: changeId)
            guard !prepared.plan.requiresConfirmation else { throw Refusal.confirmationRequired }
            wire = prepared.document
        }
        for patch in alternate.patch { try AgentPatchPath.apply(patch, to: &wire, reverse: false) }
        return try Self.project(from: wire, basedOn: project)
    }

    /// Why a revision is refused when its aimed change was kept, chosen or undone while the turn ran (#114 T4).
    public static let staleRevision = "stale: the aimed change was kept or undone while this turn ran. Nothing changed."

    /// Keeps one version of a change. `at` is when the creator chose it; Claude mode's own keep passes nil, so it records no
    /// decision (#113).
    public static func chooseAlternate(_ project: Project, turnId: String, changeId: String, alternateId: String,
                                       at: Date? = Date(), pinned: Set<String> = []) throws -> Project {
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
        if chosen.patch.isEmpty {
            throw chosen.offerId != nil ? Refusal.unavailable("Generate this version before keeping it.") : Refusal.unknownChange
        }
        if let chosenOfferId = chosen.offerId,
           turn.offers.first(where: { $0.id == chosenOfferId })?.state != .bought {
            throw Refusal.unavailable("Generate this version before keeping it.")
        }
        var next = project
        if chosen.id != change.chosenAlternate || change.patch.isEmpty {
            var wire: JSONValue
            if change.patch.isEmpty {
                wire = try document(project)
            } else {
                let prepared = try prepareUndo(project, turnId: turnId, changeId: changeId)
                guard !prepared.plan.requiresConfirmation else { throw Refusal.confirmationRequired }
                wire = prepared.document
            }
            for patch in chosen.patch { try AgentPatchPath.apply(patch, to: &wire, reverse: false) }
            next = try Self.project(from: wire, basedOn: project)
            let swapDelta = try diff(project, next)
            let later = thread.turns.dropFirst(turnIndex + 1).flatMap(\.changes).filter { $0.state == .applied }.flatMap(\.patch)
            if let conflict = swapDelta.first(where: { item in later.contains { AgentPatchPath.overlaps($0, item) } }) {
                throw Refusal.conflict(conflict.path)
            }
        }
        let otherOfferIDs = Set(alternates.filter { $0.id != chosen.id }.compactMap(\.offerId))
        if !otherOfferIDs.isEmpty {
            turn.offers = declineOffers(turn.offers, ids: otherOfferIDs)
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
        return try finish(next, thread, pinned: pinned, decidedAt: at)
    }

    public static func keepEffect(_ card: AgentEffectCard, in project: Project, at time: Date = Date(), pinned: Set<String> = []) throws -> Project {
        guard let live = AgentEffectCard.actionable(card, in: project) else { throw Refusal.unknownChange }
        var thread = try thread(in: project)
        let turnIndex = try index(of: live.turnID, in: thread)
        let turn = thread.turns[turnIndex]
        guard live.state == .preview, turn.isPending else { throw Refusal.notPending }
        thread.turns[turnIndex].events += live.patchPaths.map { .init(kind: .keep, undoName: "Keep effect: \($0)", target: live.title, at: time) }
        resolveKeptClipChanges(&thread.turns[turnIndex])
        return try finish(project, thread, pinned: pinned, decidedAt: time)
    }

    public static func updatingEffect(_ effect: ClipEffect, for card: AgentEffectCard, in project: Project, pinned: Set<String> = []) throws -> Project {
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
        return try finish(next, thread, pinned: pinned)
    }

    public static func undoEffects(_ cards: [AgentEffectCard], in project: Project, at: Date? = Date(), pinned: Set<String> = []) throws -> Project {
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
            next = try undo(next, plan: plan, at: at, pinned: pinned)
        }
        return next
    }

    /// A running turn with no live session behind it is stopped: on load, and when Undo or Redo restores a snapshot, which
    /// never brings back a live turn. `liveTurnIDs` are the turns a session runs right now, if any (#114 round 7, #112).
    /// A restored snapshot's queued rows are the chat's (#112): the snapshot's own are replaced by `rows`, the saved rows of
    /// the requests the chat still holds queued or held, in its order. Undo never brings back a request that ran or was
    /// removed, and never drops one that still waits. `thread` gives a snapshot without a chat its thread back.
    public static func replacingQueuedRows(_ project: Project, with rows: [AgentTurn], thread fallback: AgentThread?) -> Project {
        guard var thread = project.agentThread ?? (rows.isEmpty ? nil : fallback.map { AgentThread(id: $0.id, mode: $0.mode) })
        else { return project }
        let replacementIDs = Set(rows.filter { $0.state == .queued }.map(\.id))
        let dropped = thread.turns.filter { $0.state == .queued && !replacementIDs.contains($0.id) }
            .flatMap(\.events).filter { $0.kind == .bought }
        thread.turns.removeAll { $0.state == .queued }
        let present = Set(thread.turns.map(\.id))
        thread.turns += rows.filter { $0.state == .queued && !present.contains($0.id) }
        // A legacy queued row can hold a receipt. Dropping the row on Undo must not drop the spend (MERGE4).
        let filed = thread.turns.filter { $0.state != .queued }.flatMap(\.events).filter { $0.kind == .bought }
        file(unfiled(dropped, in: filed), sourceTurnId: nil, in: &thread)
        var next = project
        next.agentThread = thread
        return next
    }

    public static func recoveringAfterRelaunch(_ project: Project, keeping liveTurnIDs: Set<String> = []) -> Project {
        var project = project
        guard var thread = project.agentThread else { return project }
        for index in thread.turns.indices where thread.turns[index].state == .running && !liveTurnIDs.contains(thread.turns[index].id) {
            thread.turns[index].state = .stopped
        }
        project.agentThread = thread
        return project
    }

    public static func logHandEdit(from before: Project, to after: Project, undoName: String, target: String, at: Date,
                                   openClipID: String? = nil, pinned: Set<String> = []) throws -> Project {
        // Hand edits belong to the history, never to a queued request: removing that request must not take them along.
        guard var thread = before.agentThread, let last = thread.turns.lastIndex(where: { $0.state != .queued }) else { return after }
        let watched = thread.turns.flatMap(\.changes).filter { $0.state == .applied }.flatMap(\.patch)
        let openClip = openClipID.flatMap { id in
            thread.turns.contains(where: \.isPending) ? before.edits.clips.first { $0.id == id } : nil
        }
        // With no applied change to watch and no pending clip, `handFields` drops every patch: nothing is logged, so the
        // two patch documents aren't built. A hand edit across projects is still refused, as `diff` refuses it.
        if watched.isEmpty, openClip == nil {
            guard before.id == after.id else { throw Refusal.wrongProject }
            return after
        }
        let words = before.transcript?.words ?? []
        let openWordIDs = Set((openClip?.playPartIndices(in: words) ?? []).flatMap { words[$0].map(\.id) })
        let all = try diff(before, after)
        let patch = withClipsAndScenes(all.compactMap { item in
            if openClip.map({ isOpenClipPatch(item, clipID: $0.id, wordIDs: openWordIDs) }) == true { return item }
            return AgentPatchPath.handFields(item, watched: watched)
        }, from: all, scenes: before.scenes + after.scenes)
        guard !patch.isEmpty else { return after }
        let orderedAt = UTCTimestamp.milliseconds(from: at).map { milliseconds in
            UTCTimestamp.date(milliseconds: max(milliseconds, latestHandOrder(thread.turns[last]).map { $0 + 1 } ?? milliseconds))
        } ?? at
        thread.turns[last].events.append(.init(kind: .hand, undoName: undoName, target: target, at: orderedAt, patch: patch))
        return try finish(after, thread, pinned: pinned)
    }

    /// A clip and everything of its own go and come back together: removing a clip removes its graphics, music, effects,
    /// controls, motion, caption translations and whole-clip voice in the same step, so a hand edit that logs a whole clip,
    /// or a whole scene, logs every whole entry of that clip the same edit added or removed, and the chat's Undo beside it
    /// brings them all back (lead, review of the scene engine; review 5, cause 4). `kept` are the patches the event keeps,
    /// `all` the edit's.
    static func withClipsAndScenes(_ kept: [AgentPatch], from all: [AgentPatch], scenes: [ProjectScene]) -> [AgentPatch] {
        func clipID(_ item: AgentPatch) -> String? {
            guard let tokens = AgentPatchPath.tokens(item.path) else { return nil }
            if tokens.count == 3, tokens[0] == .key("edits"), tokens[1] == .key("clips"), case .member(let id) = tokens[2] { return id }
            if tokens.count == 2, tokens[0] == .key("scenes"), case .member(let id) = tokens[1] { return scenes.first { $0.id == id }?.clipId }
            return nil
        }
        func ownerClipID(_ item: AgentPatch) -> String? {
            if let id = clipID(item) { return id }
            guard let tokens = AgentPatchPath.tokens(item.path), case .member(let id)? = tokens.last else { return nil }
            let entry = item.beforeMissing == true ? item.after : item.before
            switch Array(tokens.dropLast()) {
            case [.key("clipControls")]: return id
            case [.key("music")], [.key("clipEffects")], [.key("captionTranslations")], [.key("voiceLab"), .key("wholeClipRevoices")]:
                return entry[ai: "clipId"].aiString
            case [.key("motionCues")]: return entry[ai: "clipID"].aiString
            default: return nil
            }
        }
        let clips = Set(kept.compactMap(clipID))
        guard !clips.isEmpty else { return kept }
        let paths = Set(kept.map(\.path))
        return kept + all.filter { item in !paths.contains(item.path) && ownerClipID(item).map(clips.contains) == true }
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

    public static func undoHandEdit(_ project: Project, turnId: String, at eventIndex: Int, event: AgentTurn.Event, pinned: Set<String> = []) throws -> Project {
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
        return try finish(Self.project(from: wire, basedOn: project), thread, pinned: pinned)
    }

    /// Whether every field `patch` wrote still holds what it wrote in `project`, read as Undo reads it: Undo, a later change
    /// or a hand edit of one of them, a deletion too, makes it false.
    static func holds(_ patch: [AgentPatch], in project: Project) -> Bool {
        guard var wire = try? document(project) else { return false }
        for item in patch.reversed() {
            do { try AgentPatchPath.apply(item, to: &wire, reverse: true) } catch { return false }
        }
        return true
    }

    public static func undo(_ project: Project, plan: UndoPlan, confirmed: Bool = false, at: Date? = Date(), pinned: Set<String> = []) throws -> Project {
        let prepared = try prepareUndo(project, turnId: plan.turnId, changeId: plan.changeId)
        guard prepared.plan == plan else { throw Refusal.stalePlan }
        guard confirmed || !plan.requiresConfirmation else { throw Refusal.confirmationRequired }
        return try finish(Self.project(from: prepared.document, basedOn: project), prepared.thread, pinned: pinned, decidedAt: at)
    }

    public static func redo(_ project: Project, turnId: String, changeId: String, at: Date? = Date(), pinned: Set<String> = []) throws -> Project {
        var thread = try thread(in: project)
        let turnIndex = try index(of: turnId, in: thread)
        guard let changeIndex = thread.turns[turnIndex].changes.firstIndex(where: { $0.id == changeId }) else { throw Refusal.unknownChange }
        let change = thread.turns[turnIndex].changes[changeIndex]
        guard !change.patch.isEmpty else { throw Refusal.unavailable(prunedReason) }
        guard change.state == .undone else { throw Refusal.unknownChange }
        // A page's data comes back only with the files and layers it was written on (review 5, cause 4): an earlier change
        // of the same page undone with this one, or after it, is redone first, as a dependent row's base is.
        let earlier = thread.turns[...turnIndex].enumerated().flatMap { offset, turn -> [AgentChange] in
            let rows = editOrder(turn).filter(\.change).map { turn.changes[$0.index] }
            return offset == turnIndex ? Array(rows.prefix { $0.id != changeId }) : rows
        }
        if let base = earlier.last(where: { row in
            row.state == .undone && (row.decidedAt.flatMap { undone in change.decidedAt.map { undone >= $0 } } ?? true)
                && row.patch.contains { patch in change.patch.contains { AgentPatchPath.samePage(patch, $0) } }
        }) {
            throw Refusal.unavailable("Redo \u{201C}\(base.label)\u{201D} first: this change was made on it.")
        }
        var wire = try document(project)
        for patch in change.patch { try AgentPatchPath.apply(patch, to: &wire, reverse: false) }
        thread.turns[turnIndex].changes[changeIndex].state = .applied
        refreshState(&thread.turns[turnIndex])
        return try finish(Self.project(from: wire, basedOn: project), thread, pinned: pinned, decidedAt: at)
    }

    public static func revise(_ project: Project, proposed: Project, turnId: String, revisionId: String,
                              changeId: String, label: String, undoName: String,
                              checkFromBasis: ((Project) -> String?)? = nil,
                              reviewIfChecked: AgentChange.Review = .applied,
                              replacingChangeID: String? = nil,
                              alternates: [AgentChange.Alternate]? = nil,
                              chosenAlternate: String? = nil, pinned: Set<String> = [],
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
        if revised == nil, let alternates, alternates.count > 1, alternates.contains(where: { $0.offerId != nil }) {
            revised = AgentChange(id: replacingChangeID ?? changeId, label: label, undoName: undoName, state: .applied, patch: [])
        }
        let oldChange = selected.map { thread.turns[index].changes[$0] }
        let originalOffers = thread.turns[index].offers
        if let oldChange, let revised, !revised.patch.isEmpty,
           !AgentChangeContext.revisionStaysOnChange(oldChange, revised: revised, basis: basis, applied: project, proposed: proposed, originalOffers: originalOffers) {
            throw Refusal.outsideAim
        }
        // Every stored version (free patches and paid offers alike) must pass the original row's item rule (#129 Invariant 1).
        if let oldChange, let alternates, alternates.count > 1 {
            for alternate in alternates {
                if alternate.id != chosenAlternate && !alternate.patch.isEmpty {
                    var wire = prepared.document
                    for patch in alternate.patch { try AgentPatchPath.apply(patch, to: &wire, reverse: false) }
                    let version = try Self.project(from: wire, basedOn: project)
                    if let versionChange = try change(from: basis, to: version, id: oldChange.id, label: label, undoName: undoName),
                       !AgentChangeContext.revisionStaysOnChange(oldChange, revised: versionChange, basis: basis, applied: project, proposed: version, originalOffers: originalOffers) {
                        throw Refusal.outsideAim
                    }
                }
                if let altOfferId = alternate.offerId {
                    guard let altOffer = offers.first(where: { $0.id == altOfferId }),
                          AgentChangeContext.revisionOfferStaysOnChange(oldChange, originalOffers: originalOffers, offer: altOffer, basis: basis, applied: project) else {
                        throw Refusal.outsideAim
                    }
                }
            }
        }
        let version = oldChange?.reviewVersion ?? thread.turns[index].changes.map(\.reviewVersion).max() ?? 1
        let chosenIsUnbound = chosenAlternate.flatMap { id in alternates?.first(where: { $0.id == id }) }?.patch.isEmpty == true
        revised?.version = min(version, Int(Int32.max) - 1) + 1
        revised?.previousLabel = oldChange?.label
        revised?.clipId = oldChange?.clipId
        revised?.alternates = alternates
        revised?.chosenAlternate = chosenAlternate
        if revised != nil {
            let check = checkFromBasis?(basis)
            revised?.check = check
            revised?.review = chosenIsUnbound ? .needsYou
                : (alternates?.count ?? 0) > 1 || check != nil ? reviewIfChecked : .applied
        }
        let revisionDelta = try diff(project, proposed)
        let later = thread.turns.dropFirst(index + 1).flatMap(\.changes).filter { $0.state == .applied }.flatMap(\.patch)
        if let conflict = revisionDelta.first(where: { item in later.contains { AgentPatchPath.overlaps($0, item) } }) {
            throw Refusal.conflict(conflict.path)
        }
        let replacedChanges = oldChange.map { [$0] } ?? thread.turns[index].changes
        let withdrawnOfferIDs = Set(replacedChanges.flatMap { $0.alternates ?? [] }.compactMap(\.offerId))
        var updatedOffers = withdrawnOfferIDs.isEmpty ? thread.turns[index].offers : declineOffers(thread.turns[index].offers, ids: withdrawnOfferIDs)
        if !offers.isEmpty {
            var existingOfferIDs = Set(updatedOffers.map(\.id))
            for offer in offers {
                guard existingOfferIDs.insert(offer.id).inserted else { throw Refusal.conflict("/agentThread/offers") }
            }
            updatedOffers.append(contentsOf: offers)
        }
        if let selected {
            guard let revised else { return project }
            let original = thread.turns[index]
            for other in original.changes.indices where other != selected && original.reviewState(for: original.changes[other]) == .kept {
                thread.turns[index].changes[other].review = .kept
            }
            thread.turns[index].wasKept = nil
            thread.turns[index].changes[selected] = revised
        } else {
            thread.turns[index].changes = revised.map { [$0] } ?? []
            if chosenIsUnbound { thread.turns[index].wasKept = nil }
        }
        thread.turns[index].offers = updatedOffers
        thread.turns[index].revisionOf = revisionId
        thread.turns[index].state = .pending
        return try finish(proposed, thread, pinned: pinned)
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
        guard selected.allSatisfy({ !target.changes[$0].patch.isEmpty || target.changes[$0].hasAlternates }) else {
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
                let change = thread.turns[action.turn].changes[action.index]
                let remaining = change.patch.filter { !action.patch.contains($0) }
                if remaining.isEmpty {
                    thread.turns[action.turn].changes[action.index].state = .undone
                    if let alternates = change.alternates {
                        let undoneOfferIDs = Set(alternates.compactMap(\.offerId))
                        if !undoneOfferIDs.isEmpty {
                            thread.turns[action.turn].offers = declineOffers(thread.turns[action.turn].offers, ids: undoneOfferIDs)
                        }
                    }
                } else {
                    thread.turns[action.turn].changes[action.index].patch = remaining
                }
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

    /// Writes the thread back: the one retention pass every save goes through. A change the creator moves into Keep
    /// or Undo records `decidedAt`; one that leaves them (redo, revise) drops it. `pinned` rows (those the live session
    /// is running or resuming) are exempt from every pass: count eviction, kept-checkpoint pruning and byte-limit step
    /// clearing. When the thread can't fit without touching one, the save is refused as a full thread.
    private static func finish(_ project: Project, _ source: AgentThread, pinned: Set<String> = [],
                               decidedAt: Date? = nil) throws -> Project {
        var thread = source
        stampDecisions(&thread, before: project.agentThread, at: decidedAt)
        thread = try retainCheckpoints(thread, pinned: pinned)
        var result = project
        result.agentThread = thread
        result = try ProjectMigrations.forWriting(result)
        _ = try ProjectJSON.encode(result)
        return result
    }

    /// The one retention pass every save goes through, and a restored snapshot's thread too (r17 R4). `pinned` rows (those
    /// the live session is running or resuming) are exempt from every pass: count eviction, kept-checkpoint pruning and
    /// byte-limit step clearing. When the thread can't fit without touching one, it is refused as a full thread.
    public static func retainCheckpoints(_ source: AgentThread, pinned: Set<String> = []) throws -> AgentThread {
        var thread = source
        func size(_ thread: AgentThread) throws -> Int {
            ProjectJSONCounters.count(\.threadSizes)
            return try AgentThreadWire.size(thread)
        }
        // The thread's wire size is measured (a whole-thread encode) once, and again only after a turn is cleared: the
        // loop used to measure it before every turn, though a skipped turn leaves the thread as it was.
        var bytes: Int?
        func measured() throws -> Int {
            if let bytes { return bytes }
            let measured = try size(thread)
            bytes = measured
            return measured
        }
        func retained(_ turn: AgentTurn) -> Bool {
            turn.isPending || turn.state == .running || turn.state == .queued || pinned.contains(turn.id)
        }
        // Count eviction never takes a row that holds a purchase, so its receipt can't vanish (#112; the ledger is #132).
        func evictable(_ turn: AgentTurn) -> Bool { !retained(turn) && !turn.events.contains { $0.kind == .bought } }
        while thread.turns.count > AgentThreadWire.maxTurns {
            guard let index = thread.turns.firstIndex(where: evictable) else { throw Refusal.threadFull }
            thread.turns.remove(at: index)
        }
        // Pinned kept rows still count toward the checkpoint limit; the oldest unpinned ones give way.
        let kept = thread.turns.indices.filter { thread.turns[$0].state == .kept || thread.turns[$0].wasKept == true }
        let prunable = kept.filter { !pinned.contains(thread.turns[$0].id) }
        let keepCount = max(0, AgentThreadWire.maxKeptCheckpoints - (kept.count - prunable.count))
        for index in prunable.dropLast(min(prunable.count, keepCount)) { prune(&thread.turns[index]) }
        for index in thread.turns.indices where try measured() > AgentThreadWire.maxBytes {
            guard !pinned.contains(thread.turns[index].id) else { continue }
            thread.turns[index].steps = []
            if !retained(thread.turns[index]) { prune(&thread.turns[index]) }
            bytes = nil
        }
        guard try measured() <= AgentThreadWire.maxBytes else { throw Refusal.threadFull }
        return thread
    }

    private static func stampDecisions(_ thread: inout AgentThread, before: AgentThread?, at: Date?) {
        let decided: Set<AgentChange.Review> = [.kept, .undone]
        var previous: [String: AgentChange.Review] = [:]
        for turn in before?.turns ?? [] {
            for change in turn.changes { previous[turn.id + "/" + change.id] = turn.reviewState(for: change) }
        }
        for turnIndex in thread.turns.indices {
            let turn = thread.turns[turnIndex]
            for changeIndex in turn.changes.indices {
                let change = turn.changes[changeIndex]
                let now = turn.reviewState(for: change)
                if !decided.contains(now) {
                    thread.turns[turnIndex].changes[changeIndex].decidedAt = nil
                } else if let at, previous[turn.id + "/" + change.id] != now {
                    thread.turns[turnIndex].changes[changeIndex].decidedAt = at
                }
            }
        }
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
        // Only the patch roots are read from a patch document (here, and by `project(from:basedOn:)`), and every field of
        // a project encodes on its own: the transcript, spoken recordings, AI results and notes (most of a long take's
        // document) are left out rather than encoded and thrown away. The words stay when the encoder checks something
        // against them: a caption translation's or an effect's words, or a motion cue's end on a later recording's clock.
        if project.captionTranslations.isEmpty, !project.clipEffects.contains(where: { $0.wordIds != nil }),
           project.media.spokenSources == nil || project.motionCues.isEmpty {
            project.transcript = nil
            project.media.spokenSources = nil
        }
        project.ai = ProjectAI()
        project.notes = []
        ProjectJSONCounters.count(\.patchDocuments)
        ProjectJSONCounters.count(\.patchDocumentWords, by: (project.transcript?.words.count ?? 0)
            + (project.media.spokenSources ?? []).reduce(0) { $0 + $1.transcript.words.count })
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

    private static func isChosenAlternateUnbound(_ change: AgentChange, in turn: AgentTurn) -> Bool {
        guard change.state == .applied, change.hasAlternates else { return false }
        guard let chosen = change.alternates?.first(where: { $0.id == change.chosenAlternate }),
              !chosen.patch.isEmpty else { return true }
        if let offerId = chosen.offerId {
            return turn.offers.first(where: { $0.id == offerId })?.state != .bought
        }
        return false
    }

    private static func hasUnboundChosenAlternate(in turn: AgentTurn) -> Bool {
        turn.changes.contains { isChosenAlternateUnbound($0, in: turn) }
    }

    private static func declineOffers(_ offers: [AgentTurn.Offer], ids: Set<String>) -> [AgentTurn.Offer] {
        offers.map { offer in
            guard ids.contains(offer.id), offer.state == .offered else { return offer }
            var copy = offer
            copy.state = .declined
            return copy
        }
    }

    private static func locateAlternateByOffer(_ thread: AgentThread, offerId: String)
        -> (turnIndex: Int, changeIndex: Int, alternateIndex: Int)? {
        for (turnIndex, turn) in thread.turns.enumerated() {
            for (changeIndex, change) in turn.changes.enumerated() {
                guard change.state == .applied, let alternates = change.alternates else { continue }
                if let alternateIndex = alternates.firstIndex(where: { $0.offerId == offerId }) {
                    return (turnIndex, changeIndex, alternateIndex)
                }
            }
        }
        return nil
    }

    private static func findAlternateByOffer(_ project: Project, offerId: String, publishingTurnID: String?)
        throws -> (turn: AgentTurn, change: AgentChange, alternate: AgentChange.Alternate, offer: AgentTurn.Offer) {
        guard let thread = project.agentThread, let loc = locateAlternateByOffer(thread, offerId: offerId) else {
            throw Refusal.unavailable(withdrawnTake)
        }
        let turn = thread.turns[loc.turnIndex]
        if let publishingTurnID, publishingTurnID == turn.id { throw Refusal.unavailable(waitForTurn) }
        guard let offer = turn.offers.first(where: { $0.id == offerId }) else { throw Refusal.unavailable(withdrawnTake) }
        let change = turn.changes[loc.changeIndex]
        return (turn, change, change.alternates![loc.alternateIndex], offer)
    }

    private static func validateAlternateOfferPatch(_ patch: [AgentPatch], offer: AgentTurn.Offer, basis: Project, placed: Project) throws {
        guard let target = offer.target, !target.isEmpty else { throw Refusal.invalidPatch(patch[0].path) }
        switch offer.kind {
        case .generateMusic:
            for item in patch {
                guard let tokens = AgentPatchPath.tokens(item.path), tokens.count >= 2,
                      tokens[0] == .key("music"), case .member(let trackID) = tokens[1] else {
                    throw Refusal.invalidPatch(item.path)
                }
                let clipID = placed.music.first(where: { $0.id == trackID })?.clipId
                    ?? basis.music.first(where: { $0.id == trackID })?.clipId
                    ?? item.after[ai: "clipId"].aiString
                    ?? item.before[ai: "clipId"].aiString
                guard clipID == target else { throw Refusal.invalidPatch(item.path) }
            }
        case .revoice:
            guard let clip = basis.edits.clips.first(where: { $0.id == target }) else {
                throw Refusal.invalidPatch(patch[0].path)
            }
            let clock = ProjectClock.build(basis)
            let words = clock.words
            var targetWordIDs = Set<String>()
            for range in clip.playPartIndices(in: words) ?? [] {
                for i in range where words.indices.contains(i) { targetWordIDs.insert(words[i].id) }
            }
            let pauses = (try? clock.pauses(thresholdSeconds: basis.edits.pauseThresholdSeconds)) ?? []
            let targetPauseIDs = Set(pauses.filter { pause in
                words.indices.contains(pause.afterIndex) && words.indices.contains(pause.afterIndex + 1) &&
                (targetWordIDs.contains(words[pause.afterIndex].id) || targetWordIDs.contains(words[pause.afterIndex + 1].id))
            }.map(\.id))

            for item in patch {
                guard let tokens = AgentPatchPath.tokens(item.path), !tokens.isEmpty else {
                    throw Refusal.invalidPatch(item.path)
                }
                if tokens[0] == .key("voiceLab"), tokens.count >= 2 {
                    if tokens[1] == .key("segments") {
                        if tokens.count >= 3, case .member(let segID) = tokens[2] {
                            let seg = placed.voiceLab.segments.first(where: { $0.id == segID })
                                ?? basis.voiceLab.segments.first(where: { $0.id == segID })
                            guard let seg, targetWordIDs.contains(seg.replace.firstWordId), targetWordIDs.contains(seg.replace.lastWordId) else {
                                throw Refusal.invalidPatch(item.path)
                            }
                        }
                        continue
                    }
                    if tokens.count == 2, tokens[1] == .key("cleanAudio"),
                       item.before == .null, item.after[ai: "mode"].aiString == "off" {
                        continue
                    }
                    throw Refusal.invalidPatch(item.path)
                }
                if tokens[0] == .key("edits") {
                    if item.path == "/edits/cutWordIds", let cutWords = AgentPatchPath.cutDelta(item)?.compactMap(\.aiString),
                       cutWords.allSatisfy(targetWordIDs.contains) { continue }
                    if item.path == "/edits/cutPauseIds", let cutPauses = AgentPatchPath.cutDelta(item)?.compactMap(\.aiString),
                       cutPauses.allSatisfy(targetPauseIDs.contains) { continue }
                    if tokens.count == 3, (tokens[1] == .key("cutEdges") || tokens[1] == .key("corrections")),
                       case .key(let wordID) = tokens[2], targetWordIDs.contains(wordID) { continue }
                }
                throw Refusal.invalidPatch(item.path)
            }
        default:
            throw Refusal.unavailable(withdrawnTake)
        }
    }

    private static func mergeVoiceLabPools(from placed: Project, into live: Project) throws -> Project {
        var result = live
        if let incomingAssets = placed.voiceLab.assets, !incomingAssets.isEmpty {
            var list = result.voiceLab.assets ?? []
            var byID = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for asset in incomingAssets {
                if let existing = byID[asset.id] {
                    guard existing == asset else { throw Refusal.conflict("/voiceLab/assets[id=\(asset.id)]") }
                } else {
                    list.append(asset)
                    byID[asset.id] = asset
                }
            }
            result.voiceLab.assets = list
        }
        if let incomingVoices = placed.voiceLab.voices, !incomingVoices.isEmpty {
            var list = result.voiceLab.voices ?? []
            var byID = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for voice in incomingVoices {
                if let existing = byID[voice.id] {
                    guard existing.provider == voice.provider && existing.voiceId == voice.voiceId &&
                          existing.consentRecordId == voice.consentRecordId && existing.displayName == voice.displayName else {
                        throw Refusal.conflict("/voiceLab/voices[id=\(voice.id)]")
                    }
                } else {
                    list.append(voice)
                    byID[voice.id] = voice
                }
            }
            result.voiceLab.voices = list
        }
        if let incomingVideos = placed.voiceLab.videoAssets, !incomingVideos.isEmpty {
            var list = result.voiceLab.videoAssets ?? []
            var byID = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for video in incomingVideos {
                if let existing = byID[video.id] {
                    guard existing == video else { throw Refusal.conflict("/voiceLab/videoAssets[id=\(video.id)]") }
                } else {
                    list.append(video)
                    byID[video.id] = video
                }
            }
            result.voiceLab.videoAssets = list
        }
        if let incomingRates = placed.voiceLab.speakingRateSamples, !incomingRates.isEmpty {
            var merged = result.voiceLab.speakingRateSamples ?? [:]
            for (key, samples) in incomingRates {
                var list = merged[key] ?? []
                var byID = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                for sample in samples {
                    if let existing = byID[sample.id] {
                        guard existing == sample else { throw Refusal.conflict("/voiceLab/speakingRateSamples/\(key)") }
                    } else {
                        list.append(sample)
                        byID[sample.id] = sample
                    }
                }
                if list.count > 10 { list = Array(list.suffix(10)) }
                merged[key] = list
            }
            result.voiceLab.speakingRateSamples = merged
        }
        return result
    }
}

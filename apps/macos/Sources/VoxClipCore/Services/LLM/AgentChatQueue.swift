import Foundation
import Synchronization

public enum AgentChatScope: Hashable, Sendable, Codable {
    case clip(String)
    case wholeProject

    public var clipID: String? {
        if case .clip(let id) = self { return id }
        return nil
    }

    public static func resolve(request: AgentTurn.Request, in project: Project, defaultClipID: String? = nil) -> AgentChatScope {
        if request.styleKit != nil { return .wholeProject }
        let aim = request.aim ?? .clip(defaultClipID)
        switch aim.kind {
        case .clip, .moment, .range:
            if let id = aim.clipId, !id.isEmpty { return .clip(id) }
            return .wholeProject
        case .words:
            return .wholeProject
        case .change:
            return resolveChangeScope(turnID: aim.turnId, changeID: aim.changeId, in: project)
        }
    }

    private static func resolveChangeScope(turnID: String?, changeID: String?, in project: Project) -> AgentChatScope {
        guard let turnID, let turn = project.agentThread?.turns.first(where: { $0.id == turnID }) else { return .wholeProject }
        let change = changeID.flatMap { id in turn.changes.first(where: { $0.id == id }) }
        var clipIDs: Set<String> = []
        if let change {
            for patch in change.patch {
                guard let tokens = AgentPatchPath.tokens(patch.path), let first = tokens.first else { return .wholeProject }
                switch first {
                case .key("clipStyle"):
                    if tokens.count >= 3, tokens[1] == .key("captionPicks"), case .key(let clip) = tokens[2], !clip.isEmpty {
                        clipIDs.insert(clip)
                    } else {
                        return .wholeProject
                    }
                case .key("edits"):
                    if tokens.count >= 3, tokens[1] == .key("clips"), case .member(let clip) = tokens[2], !clip.isEmpty {
                        clipIDs.insert(clip)
                    }
                case .key("clipControls"):
                    if tokens.count >= 2, case .member(let clip) = tokens[1], !clip.isEmpty {
                        clipIDs.insert(clip)
                    }
                case .key("clipEffects"):
                    if tokens.count >= 2, case .member(let id) = tokens[1],
                       let clip = project.clipEffects.first(where: { $0.id == id })?.clipId
                           ?? patch.after[ai: "clipId"].aiString ?? patch.before[ai: "clipId"].aiString {
                        clipIDs.insert(clip)
                    }
                case .key("motionCues"):
                    if tokens.count >= 2, case .member(let id) = tokens[1],
                       let clip = project.motionCues.first(where: { $0.id == id })?.clipID
                           ?? patch.after[ai: "clipID"].aiString ?? patch.before[ai: "clipID"].aiString {
                        clipIDs.insert(clip)
                    }
                case .key("music"):
                    if tokens.count >= 2, case .member(let id) = tokens[1],
                       let clip = project.music.first(where: { $0.id == id })?.clipId
                           ?? patch.after[ai: "clipId"].aiString ?? patch.before[ai: "clipId"].aiString {
                        clipIDs.insert(clip)
                    }
                default:
                    return .wholeProject
                }
            }
        }
        if clipIDs.count == 1, let only = clipIDs.first { return .clip(only) }
        if clipIDs.isEmpty, let aimClip = turn.request.aim?.clipId, !aimClip.isEmpty { return .clip(aimClip) }
        return .wholeProject
    }
}

public protocol AgentSpendHold: AnyObject, Sendable {
    var held: Decimal { get }
    func capture(_ actual: Decimal)
    func release()
}

public protocol AgentSpendBudget: AnyObject, Sendable {
    var cap: Decimal { get }
    var remaining: Decimal { get }
    func reserve(_ amount: Decimal) -> (any AgentSpendHold)?
}

public final class AgentSpendPool: AgentSpendBudget, Sendable {
    private struct State: Sendable {
        var cap: Decimal
        var addedApproval: Decimal = 0
        var spent: Decimal = 0
        var reserved: Decimal = 0

        var remaining: Decimal { max(0, cap + addedApproval - spent - reserved) }
    }

    private final class Hold: AgentSpendHold, Sendable {
        private let pool: AgentSpendPool
        private let amount: Mutex<Decimal>

        init(pool: AgentSpendPool, amount: Decimal) {
            self.pool = pool
            self.amount = Mutex(amount)
        }

        deinit { release() }

        var held: Decimal { amount.withLock { $0 } }

        func capture(_ actual: Decimal) {
            let safeActual = max(0, actual)
            let taken = amount.withLock { current -> Decimal in
                let captured = min(current, safeActual)
                current -= captured
                return captured
            }
            pool.settle(released: taken, charged: safeActual)
        }

        func release() {
            let remaining = amount.withLock { current -> Decimal in
                let value = current
                current = 0
                return value
            }
            if remaining > 0 { pool.releaseReserved(remaining) }
        }
    }

    private let state: Mutex<State>

    public init(cap: Decimal) {
        state = Mutex(State(cap: max(0, cap)))
    }

    public var cap: Decimal { state.withLock { $0.cap } }
    public var spent: Decimal { state.withLock { $0.spent } }
    public var reserved: Decimal { state.withLock { $0.reserved } }
    public var remaining: Decimal { state.withLock { $0.remaining } }

    public func setCap(_ value: Decimal) {
        state.withLock { $0.cap = max(0, value) }
    }

    public func addApproval(_ amount: Decimal) {
        guard amount > 0 else { return }
        state.withLock { $0.addedApproval += amount }
    }

    public func reserve(_ amount: Decimal) -> (any AgentSpendHold)? {
        guard amount >= 0 else { return nil }
        if amount == 0 { return Hold(pool: self, amount: 0) }
        let ok = state.withLock { current -> Bool in
            guard amount <= current.remaining else { return false }
            current.reserved += amount
            return true
        }
        return ok ? Hold(pool: self, amount: amount) : nil
    }

    fileprivate func settle(released: Decimal, charged: Decimal) {
        state.withLock { current in
            current.reserved = max(0, current.reserved - released)
            current.spent += charged
        }
    }

    fileprivate func releaseReserved(_ amount: Decimal) {
        state.withLock { current in
            current.reserved = max(0, current.reserved - amount)
        }
    }
}

public struct AgentChatScheduler {
    public static let defaultMaxConcurrent = 3

    public enum Placement: Equatable, Sendable {
        case upNext
        case queued
        case waitingForCap(shortfallUSD: Decimal, remainingUSD: Decimal, capUSD: Decimal)
    }

    public struct Entry: Equatable, Sendable {
        public let id: String
        public let scope: AgentChatScope
        public let holdUSD: Decimal
        public var isResume: Bool

        public init(id: String, scope: AgentChatScope, holdUSD: Decimal = 0, isResume: Bool = false) {
            self.id = id
            self.scope = scope
            self.holdUSD = max(0, holdUSD)
            self.isResume = isResume
        }
    }

    public struct QueuedItem: Equatable, Sendable {
        public let entry: Entry
        public let placement: Placement
    }

    public let maxConcurrent: Int
    public private(set) var running: [Entry] = []
    public private(set) var paused: [Entry] = []
    public private(set) var queued: [Entry] = []
    private let spendBudget: (any AgentSpendBudget)?
    private var holds: [String: any AgentSpendHold] = [:]
    /// While set, nothing is promoted, so no hold is taken for an entry the session cannot launch yet
    /// (spending approval pending, or a queue waiting for explicit Resume).
    public var holdsPromotion = false
    /// Extra reply quotes held for running entries, as when the creator steers a paid turn.
    private var stepHolds: [String: [any AgentSpendHold]] = [:]

    public init(maxConcurrent: Int = defaultMaxConcurrent, spendBudget: (any AgentSpendBudget)? = nil) {
        self.maxConcurrent = max(1, maxConcurrent)
        self.spendBudget = spendBudget
    }

    public func heldUSD(for id: String) -> Decimal {
        holds[id]?.held ?? 0
    }

    public func activeClips(excluding id: String) -> [String] {
        var result: [String] = []
        for entry in running + paused where entry.id != id {
            if case .clip(let clip) = entry.scope, !result.contains(clip) { result.append(clip) }
        }
        return result
    }

    public func hasOtherActive(excluding id: String) -> Bool {
        (running + paused).contains { $0.id != id }
    }

    public func activeOwner(for clipID: String, excluding id: String) -> Entry? {
        (running + paused).first { $0.id != id && $0.scope == .clip(clipID) }
    }

    @discardableResult
    public mutating func enqueue(_ entry: Entry) -> [Entry] {
        queued.append(entry)
        return schedule()
    }

    @discardableResult
    public mutating func enqueueFront(_ entry: Entry) -> [Entry] {
        queued.insert(entry, at: 0)
        return schedule()
    }

    public mutating func enqueueWithoutScheduling(_ entry: Entry) {
        queued.append(entry)
    }

    public mutating func enqueueFrontWithoutScheduling(_ entry: Entry) {
        queued.insert(entry, at: 0)
    }

    public mutating func requeueFront(id: String) {
        guard let index = running.firstIndex(where: { $0.id == id }) else { return }
        let entry = running.remove(at: index)
        releaseHolds(id: id)
        queued.insert(entry, at: 0)
    }

    /// Holds one more reply's quote for a running entry, as when the creator steers a paid turn. False
    /// when the cap can't cover it; nothing is held then.
    public mutating func addStepHold(id: String, usd: Decimal) -> Bool {
        guard usd > 0, let spendBudget else { return true }
        guard running.contains(where: { $0.id == id }), let hold = spendBudget.reserve(usd) else { return false }
        stepHolds[id, default: []].append(hold)
        return true
    }

    /// The video cap and what is left of it, when a spend budget applies.
    public var spendState: (capUSD: Decimal, remainingUSD: Decimal)? {
        spendBudget.map { ($0.cap, $0.remaining) }
    }

    private mutating func releaseHolds(id: String) {
        holds.removeValue(forKey: id)?.release()
        for hold in stepHolds.removeValue(forKey: id) ?? [] { hold.release() }
    }

    /// Raises a running entry's hold when its billing turns out to be metered at launch. False when the
    /// cap can't cover the new amount: the entry goes back to the front of the queue holding nothing and
    /// waits for the cap like any other request.
    public mutating func raiseHold(id: String, to amount: Decimal) -> Bool {
        guard let index = running.firstIndex(where: { $0.id == id }) else { return false }
        let existing = running[index]
        guard amount > existing.holdUSD else { return true }
        let raised = Entry(id: existing.id, scope: existing.scope, holdUSD: amount, isResume: existing.isResume)
        running[index] = raised
        holds.removeValue(forKey: id)?.release()
        if tryAcquireHold(for: raised) { return true }
        requeueFront(id: id)
        return false
    }

    public mutating func clearQueued() {
        queued.removeAll()
    }

    @discardableResult
    public mutating func removeQueued(id: String) -> (removed: Bool, started: [Entry]) {
        guard let index = queued.firstIndex(where: { $0.id == id && !$0.isResume }) else {
            return (false, [])
        }
        queued.remove(at: index)
        return (true, schedule())
    }

    @discardableResult
    public mutating func removeQueuedWithoutScheduling(id: String) -> Bool {
        guard let index = queued.firstIndex(where: { $0.id == id && !$0.isResume }) else {
            return false
        }
        queued.remove(at: index)
        return true
    }

    public mutating func updateQueuedEntry(id: String, scope: AgentChatScope, holdUSD: Decimal) {
        guard let index = queued.firstIndex(where: { $0.id == id }) else { return }
        let existing = queued[index]
        queued[index] = Entry(id: existing.id, scope: scope, holdUSD: max(0, holdUSD), isResume: existing.isResume)
    }

    /// Pauses a running entry on a question. Its first hold and its steer holds pay for what it spent as one pool and
    /// the rest of each is released, so a paused turn never counts the same money as both charged and reserved.
    @discardableResult
    public mutating func pause(id: String, chargedUSD: Decimal = 0) -> [Entry] {
        settle(id: id, chargedUSD: chargedUSD)
        guard let index = running.firstIndex(where: { $0.id == id }) else { return [] }
        let entry = running.remove(at: index)
        paused.append(entry)
        return schedule()
    }

    /// Queues a paused entry first in line to resume. It held nothing while paused, so it takes a fresh hold of
    /// `holdUSD` (the answer's reply quote; by default its original quote) when it starts.
    @discardableResult
    public mutating func resume(id: String, holdUSD: Decimal? = nil) -> [Entry] {
        guard let index = paused.firstIndex(where: { $0.id == id }) else { return [] }
        let entry = paused.remove(at: index)
        queued.insert(Entry(id: entry.id, scope: entry.scope, holdUSD: holdUSD ?? entry.holdUSD, isResume: true), at: 0)
        return schedule()
    }

    /// True when the cap can hold `usd` more right now.
    public func canHold(_ usd: Decimal) -> Bool {
        guard usd > 0, let spendBudget else { return true }
        return usd <= spendBudget.remaining
    }

    @discardableResult
    public mutating func finish(id: String, chargedUSD: Decimal = 0) -> [Entry] {
        removeActive(id: id)
        settle(id: id, chargedUSD: chargedUSD)
        return schedule()
    }

    /// Charges what the entry spent and releases only the unused rest of its hold.
    private mutating func settle(id: String, chargedUSD: Decimal) {
        var taken = holds.removeValue(forKey: id).map { [$0] } ?? []
        taken += stepHolds.removeValue(forKey: id) ?? []
        if let first = taken.first {
            // Capture charges the whole amount once; the other holds just free what they reserved.
            if chargedUSD > 0 { first.capture(chargedUSD) }
            for hold in taken { hold.release() }
        } else if chargedUSD > 0, let charge = spendBudget?.reserve(0) {
            charge.capture(chargedUSD)
            charge.release()
        }
    }

    @discardableResult
    public mutating func stop(id: String) -> [Entry] {
        removeActive(id: id)
        releaseHolds(id: id)
        return schedule()
    }

    public mutating func stopWithoutScheduling(id: String) {
        removeActive(id: id)
        releaseHolds(id: id)
    }

    public mutating func close() {
        running.removeAll()
        paused.removeAll()
        queued.removeAll()
        let activeHolds = Array(holds.values) + stepHolds.values.flatMap { $0 }
        holds.removeAll()
        stepHolds.removeAll()
        for hold in activeHolds { hold.release() }
    }

    @discardableResult
    public mutating func schedule() -> [Entry] {
        guard !holdsPromotion else { return [] }
        var started: [Entry] = []
        var progressed = true
        while progressed {
            progressed = false
            guard running.count < maxConcurrent else { break }
            if running.contains(where: { $0.scope == .wholeProject }) || paused.contains(where: { $0.scope == .wholeProject }) {
                break
            }
            var seenClips: Set<String> = []
            var candidateIndex: Int?
            for index in queued.indices {
                let entry = queued[index]
                switch entry.scope {
                case .wholeProject:
                    let canRunAlone = running.isEmpty && paused.isEmpty && index == 0
                    if canRunAlone && tryAcquireHold(for: entry) {
                        candidateIndex = index
                    }
                    // Whole-project is a barrier: later items must wait for it.
                    break
                case .clip(let clipID):
                    let blockedByClip = running.contains { $0.scope == .clip(clipID) }
                        || paused.contains { $0.scope == .clip(clipID) }
                        || seenClips.contains(clipID)
                    seenClips.insert(clipID)
                    if !blockedByClip && tryAcquireHold(for: entry) {
                        candidateIndex = index
                        break
                    }
                    continue
                }
                break
            }
            if let index = candidateIndex {
                let entry = queued.remove(at: index)
                running.append(entry)
                started.append(entry)
                progressed = true
            }
        }
        return started
    }

    public func queuedItems() -> [QueuedItem] {
        let activeWholeProject = running.contains { $0.scope == .wholeProject } || paused.contains { $0.scope == .wholeProject }
        var seenWholeProject = false
        var seenClips: Set<String> = []
        var assignedUpNext = false
        var items: [QueuedItem] = []

        for (index, entry) in queued.enumerated() {
            let scopeReady: Bool
            switch entry.scope {
            case .wholeProject:
                scopeReady = !activeWholeProject && !seenWholeProject && running.isEmpty && paused.isEmpty && index == 0
                seenWholeProject = true
            case .clip(let clipID):
                scopeReady = !activeWholeProject && !seenWholeProject
                    && !running.contains { $0.scope == .clip(clipID) }
                    && !paused.contains { $0.scope == .clip(clipID) }
                    && !seenClips.contains(clipID)
                seenClips.insert(clipID)
            }

            let placement: Placement
            if scopeReady, entry.holdUSD > 0, holds[entry.id] == nil,
               let budget = spendBudget, entry.holdUSD > budget.remaining {
                placement = .waitingForCap(
                    shortfallUSD: Self.roundUpCents(entry.holdUSD - budget.remaining),
                    remainingUSD: budget.remaining,
                    capUSD: budget.cap
                )
            } else if !assignedUpNext {
                placement = .upNext
                assignedUpNext = true
            } else {
                placement = .queued
            }
            items.append(QueuedItem(entry: entry, placement: placement))
        }
        return items
    }

    private mutating func removeActive(id: String) {
        if let index = running.firstIndex(where: { $0.id == id }) {
            running.remove(at: index)
        } else if let index = paused.firstIndex(where: { $0.id == id }) {
            paused.remove(at: index)
        }
    }

    private mutating func tryAcquireHold(for entry: Entry) -> Bool {
        guard entry.holdUSD > 0, let spendBudget else { return true }
        // Only a hold that still covers the quote funds the entry; an empty or spent one never does.
        if let existing = holds[entry.id] {
            if existing.held >= entry.holdUSD { return true }
            holds.removeValue(forKey: entry.id)?.release()
        }
        guard let hold = spendBudget.reserve(entry.holdUSD) else { return false }
        holds[entry.id] = hold
        return true
    }

    public static func roundUpCents(_ amount: Decimal) -> Decimal {
        guard amount > 0 else { return 0 }
        var scaled = amount * 100
        var rounded = Decimal()
        NSDecimalRound(&rounded, &scaled, 0, .up)
        return rounded / 100
    }
}

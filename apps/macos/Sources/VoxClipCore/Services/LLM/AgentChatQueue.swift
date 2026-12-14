import Foundation

public enum AgentChatScope: Hashable, Sendable, Codable {
    case clip(String)
    case wholeProject

    public var clipID: String? {
        if case .clip(let id) = self { return id }
        return nil
    }

    /// Whether work in the two scopes could touch the same clip: the whole project overlaps everything.
    public func overlaps(_ other: AgentChatScope) -> Bool {
        if case .clip(let mine) = self, case .clip(let theirs) = other { return mine == theirs }
        return true
    }

    public static func resolve(request: AgentTurn.Request, in project: Project, defaultClipID: String? = nil) -> AgentChatScope {
        if request.styleKit != nil { return .wholeProject }
        let aim = request.aim ?? .clip(defaultClipID)
        switch aim.kind {
        case .clip, .moment, .range, .mark:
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
            // A change's scope covers every version of it (#114): choosing another version edits those paths too.
            for patch in change.patch + (change.alternates?.flatMap(\.patch) ?? []) {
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

public struct AgentChatScheduler {
    public static let defaultMaxConcurrent = 3

    public enum Placement: Equatable, Sendable {
        case upNext
        case queued
    }

    public struct Entry: Equatable, Sendable {
        public let id: String
        public let scope: AgentChatScope
        public var isResume: Bool

        public init(id: String, scope: AgentChatScope, isResume: Bool = false) {
            self.id = id
            self.scope = scope
            self.isResume = isResume
        }
    }

    public struct QueuedItem: Equatable, Sendable {
        public let entry: Entry
        public let placement: Placement
    }

    public let maxConcurrent: Int
    public private(set) var running: [Entry] = []
    public private(set) var queued: [Entry] = []
    /// While set, nothing is promoted: the session can't launch an entry yet (spending approval pending, or a queue
    /// waiting for explicit Resume).
    public var holdsPromotion = false
    /// The order each entry was first queued in, so a check sent back to the queue returns to its own place. Converted
    /// steers arrive in the tier ahead of every other request, as the queue runs them (r19 W4).
    private var arrival: [String: Arrival] = [:]
    private var nextArrival = 0

    private struct Arrival: Comparable {
        let tier: Int
        let order: Int
        static func < (lhs: Arrival, rhs: Arrival) -> Bool { (lhs.tier, lhs.order) < (rhs.tier, rhs.order) }
    }

    public init(maxConcurrent: Int = defaultMaxConcurrent) {
        self.maxConcurrent = max(1, maxConcurrent)
    }

    public func activeClips(excluding id: String) -> [String] {
        var result: [String] = []
        for entry in running where entry.id != id {
            if case .clip(let clip) = entry.scope, !result.contains(clip) { result.append(clip) }
        }
        return result
    }

    public func hasOtherActive(excluding id: String) -> Bool {
        running.contains { $0.id != id }
    }

    public func activeOwner(for clipID: String, excluding id: String) -> Entry? {
        running.first { $0.id != id && $0.scope == .clip(clipID) }
    }

    @discardableResult
    public mutating func enqueue(_ entry: Entry) -> [Entry] {
        enqueueWithoutScheduling(entry)
        return schedule()
    }

    @discardableResult
    public mutating func enqueueFront(_ entry: Entry) -> [Entry] {
        queued.insert(entry, at: 0)
        return schedule()
    }

    public mutating func enqueueWithoutScheduling(_ entry: Entry) {
        if arrival[entry.id] == nil {
            arrival[entry.id] = Arrival(tier: 1, order: nextArrival)
            nextArrival += 1
        }
        queued.append(entry)
    }

    public mutating func enqueueFrontWithoutScheduling(_ entry: Entry) {
        queued.insert(entry, at: 0)
    }

    /// Sends a running entry back to the queue ahead of everything queued after it, so checks held together keep the
    /// order they were sent in whichever returns first.
    public mutating func requeueFront(id: String) {
        guard let index = running.firstIndex(where: { $0.id == id }) else { return }
        let entry = running.remove(at: index)
        guard let mine = arrival[id] else {
            queued.insert(entry, at: 0)
            return
        }
        let place = queued.firstIndex { arrival[$0.id].map { $0 > mine } ?? false } ?? queued.count
        queued.insert(entry, at: place)
    }

    /// `entries` with those that have an arrival in the order they first arrived, each in one of their own places; the
    /// rest stay where they are (r18 S8). A check promoted past a blocked entry keeps its place in the saved order, and a
    /// converted steer keeps its place ahead of the creator's requests (r19 W4).
    public func inArrivalOrder(_ entries: [Entry]) -> [Entry] {
        let slots = entries.indices.filter { arrival[entries[$0].id] != nil }
        let arrived = slots.map { entries[$0] }.sorted { arrival[$0.id]! < arrival[$1.id]! }
        var ordered = entries
        for (slot, entry) in zip(slots, arrived) { ordered[slot] = entry }
        return ordered
    }

    public mutating func clearQueued() {
        for entry in queued { arrival[entry.id] = nil }
        queued.removeAll()
    }

    @discardableResult
    public mutating func removeQueued(id: String) -> (removed: Bool, started: [Entry]) {
        guard let index = queued.firstIndex(where: { $0.id == id && !$0.isResume }) else {
            return (false, [])
        }
        arrival[queued.remove(at: index).id] = nil
        return (true, schedule())
    }

    @discardableResult
    public mutating func removeQueuedWithoutScheduling(id: String) -> Bool {
        guard let index = queued.firstIndex(where: { $0.id == id && !$0.isResume }) else {
            return false
        }
        arrival[queued.remove(at: index).id] = nil
        return true
    }

    /// Removes a queued resume (a held Continue), which `removeQueued` never touches.
    @discardableResult
    public mutating func removeQueuedResume(id: String) -> Bool {
        guard let index = queued.firstIndex(where: { $0.id == id && $0.isResume }) else { return false }
        arrival[queued.remove(at: index).id] = nil
        return true
    }

    /// Puts an entry into the queue at `index` without scheduling, keeping a run's converted steers in their own order. It
    /// arrives in the steers' tier: the steers still queued take fresh arrivals in their queue order, after the ones already
    /// promoted, so the saved order is the order the queue runs them in (r19 W4).
    public mutating func insertQueuedWithoutScheduling(_ entry: Entry, at index: Int) {
        queued.insert(entry, at: min(max(index, 0), queued.count))
        arrival[entry.id] = Arrival(tier: 0, order: nextArrival)
        for steer in queued where arrival[steer.id]?.tier == 0 {
            arrival[steer.id] = Arrival(tier: 0, order: nextArrival)
            nextArrival += 1
        }
    }

    public mutating func updateQueuedEntry(id: String, scope: AgentChatScope) {
        guard let index = queued.firstIndex(where: { $0.id == id }) else { return }
        let existing = queued[index]
        queued[index] = Entry(id: existing.id, scope: scope, isResume: existing.isResume)
    }

    @discardableResult
    public mutating func finish(id: String) -> [Entry] {
        removeActive(id: id)
        return schedule()
    }

    @discardableResult
    public mutating func stop(id: String) -> [Entry] {
        removeActive(id: id)
        return schedule()
    }

    public mutating func stopWithoutScheduling(id: String) {
        removeActive(id: id)
    }

    public mutating func close() {
        running.removeAll()
        queued.removeAll()
        arrival.removeAll()
    }

    @discardableResult
    public mutating func schedule() -> [Entry] {
        guard !holdsPromotion else { return [] }
        var started: [Entry] = []
        var progressed = true
        while progressed {
            progressed = false
            // A question ends its turn, so it holds no slot (#114).
            guard running.count < maxConcurrent else { break }
            if running.contains(where: { $0.scope == .wholeProject }) { break }
            var seenClips: Set<String> = []
            var candidateIndex: Int?
            for index in queued.indices {
                let entry = queued[index]
                switch entry.scope {
                case .wholeProject:
                    if running.isEmpty && index == 0 {
                        candidateIndex = index
                    }
                    // Whole-project is a barrier: later items must wait for it.
                    break
                case .clip(let clipID):
                    let blockedByClip = running.contains { $0.scope == .clip(clipID) } || seenClips.contains(clipID)
                    seenClips.insert(clipID)
                    if !blockedByClip {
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
        queued.enumerated().map { index, entry in
            QueuedItem(entry: entry, placement: index == 0 ? .upNext : .queued)
        }
    }

    private mutating func removeActive(id: String) {
        arrival[id] = nil
        if let index = running.firstIndex(where: { $0.id == id }) { running.remove(at: index) }
    }
}

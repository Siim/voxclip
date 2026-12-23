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

    /// One request's place.
    public struct Entry: Equatable, Sendable {
        public let id: String
        public var scope: AgentChatScope
        public var isResume: Bool
        /// Its turn's row, once the request runs or resumes.
        public var turnID: String?
        /// The turn whose change it is aimed at.
        public var sourceTurnID: String?

        public init(id: String, scope: AgentChatScope, isResume: Bool = false, turnID: String? = nil, sourceTurnID: String? = nil) {
            self.id = id
            self.scope = scope
            self.isResume = isResume
            self.turnID = turnID
            self.sourceTurnID = sourceTurnID
        }

        init(id: String, request: AgentTurn.Request, scope: AgentChatScope, isResume: Bool = false, turnID: String? = nil) {
            self.init(id: id, scope: scope, isResume: isResume, turnID: turnID, sourceTurnID: Self.source(of: request))
        }

        static func source(of request: AgentTurn.Request) -> String? {
            request.aim.flatMap { $0.kind == .change ? $0.turnId : nil }
        }

        /// Whether the two can't run side by side: their scopes overlap, or one is aimed at a change the other's turn made,
        /// whatever clip that turn works on now. Deciding on a running turn's change would end its row under it.
        public func overlaps(_ other: Entry) -> Bool {
            scope.overlaps(other.scope) || aims(at: other) || other.aims(at: self)
        }

        private func aims(at other: Entry) -> Bool { sourceTurnID != nil && sourceTurnID == other.turnID }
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
    /// Each waiting entry's place in the one order every waiting row runs, saves and reopens in (r20 Z3): the session's
    /// acceptance number, which a converted steer keeps from its steer. A check sent back to the queue returns to its own
    /// place. An entry queued without a number takes the next one after every number seen.
    private var order: [String: UInt64] = [:]
    private var lastOrder: UInt64 = 0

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
    public mutating func enqueue(_ entry: Entry, order number: UInt64? = nil) -> [Entry] {
        enqueueWithoutScheduling(entry, order: number)
        return schedule()
    }

    @discardableResult
    public mutating func enqueueFront(_ entry: Entry) -> [Entry] {
        guard !isSecond(entry) else { return [] }
        queued.insert(entry, at: 0)
        return schedule()
    }

    /// Whether an entry with `id` is queued or running. An ID names one request (r25 E7): a second entry under it is never
    /// created.
    public func holds(_ id: String) -> Bool {
        queued.contains { $0.id == id } || running.contains { $0.id == id }
    }

    /// Whether `entry` would be a second entry for its request. A resume continues the request whose run may still be
    /// finishing, so only a queued entry under its ID makes it one.
    private func isSecond(_ entry: Entry) -> Bool {
        entry.isResume ? queued.contains { $0.id == entry.id } : holds(entry.id)
    }

    /// Queues `entry` at its place in acceptance order: ahead of the first waiting entry accepted after it, behind the
    /// held Continues at the front. An ID already queued or running is refused (r25 E7).
    public mutating func enqueueWithoutScheduling(_ entry: Entry, order number: UInt64? = nil) {
        guard !isSecond(entry) else { return }
        let mine = number ?? lastOrder &+ 1
        lastOrder = max(lastOrder, mine)
        order[entry.id] = mine
        queued.insert(entry, at: place(of: mine))
    }

    private func place(of number: UInt64) -> Int {
        queued.firstIndex { order[$0.id].map { $0 > number } ?? false } ?? queued.count
    }

    public mutating func enqueueFrontWithoutScheduling(_ entry: Entry) {
        guard !isSecond(entry) else { return }
        queued.insert(entry, at: 0)
    }

    /// Sends a running entry back to the queue ahead of everything queued after it, so checks held together keep the
    /// order they were sent in whichever returns first.
    public mutating func requeueFront(id: String) {
        guard let index = running.firstIndex(where: { $0.id == id }) else { return }
        let entry = running.remove(at: index)
        guard let mine = order[id] else {
            queued.insert(entry, at: 0)
            return
        }
        queued.insert(entry, at: place(of: mine))
    }

    /// `entries` with those that have a place in acceptance order sorted by it, each in one of their own slots; the rest
    /// stay where they are (r18 S8). A check promoted past a blocked entry keeps its place in the saved order, and a
    /// converted steer takes its steer's place among every other waiting request (r20 Z3).
    public func inAcceptanceOrder(_ entries: [Entry]) -> [Entry] {
        let slots = entries.indices.filter { order[entries[$0].id] != nil }
        let arrived = slots.map { entries[$0] }.sorted { order[$0.id]! < order[$1.id]! }
        var ordered = entries
        for (slot, entry) in zip(slots, arrived) { ordered[slot] = entry }
        return ordered
    }

    public mutating func clearQueued() {
        for entry in queued { order[entry.id] = nil }
        queued.removeAll()
    }

    @discardableResult
    public mutating func removeQueued(id: String) -> (removed: Bool, started: [Entry]) {
        guard let index = queued.firstIndex(where: { $0.id == id && !$0.isResume }) else {
            return (false, [])
        }
        order[queued.remove(at: index).id] = nil
        return (true, schedule())
    }

    @discardableResult
    public mutating func removeQueuedWithoutScheduling(id: String) -> Bool {
        guard let index = queued.firstIndex(where: { $0.id == id && !$0.isResume }) else {
            return false
        }
        order[queued.remove(at: index).id] = nil
        return true
    }

    /// Removes a queued resume (a held Continue), which `removeQueued` never touches.
    @discardableResult
    public mutating func removeQueuedResume(id: String) -> Bool {
        guard let index = queued.firstIndex(where: { $0.id == id && $0.isResume }) else { return false }
        order[queued.remove(at: index).id] = nil
        return true
    }

    public mutating func updateQueuedEntry(id: String, scope: AgentChatScope) {
        guard let index = queued.firstIndex(where: { $0.id == id }) else { return }
        queued[index].scope = scope
    }

    /// Names the turn a running entry's request became.
    mutating func setTurn(id: String, turnID: String) {
        guard let index = running.firstIndex(where: { $0.id == id }) else { return }
        running[index].turnID = turnID
    }

    /// Moves a running entry to `target`, its new scope and source, without promoting the queue. False when that overlaps
    /// another running entry.
    @discardableResult
    mutating func moveRunning(to target: Entry) -> Bool {
        guard let index = running.firstIndex(where: { $0.id == target.id }),
              !running.contains(where: { $0.id != target.id && $0.overlaps(target) }) else { return false }
        running[index] = target
        return true
    }

    /// Moves a running entry onto `scope`, aimed at a change of the turn `source` when it is set, and promotes whatever that
    /// frees.
    public mutating func retargetRunning(id: String, to scope: AgentChatScope, source: String? = nil) -> (moved: Bool, started: [Entry]) {
        guard var target = running.first(where: { $0.id == id }) else { return (false, []) }
        target.scope = scope
        target.sourceTurnID = source
        guard moveRunning(to: target) else { return (false, []) }
        return (true, schedule())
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
        order.removeAll()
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
            // Each request waits for whatever overlaps it: the running ones, and those waiting ahead of it.
            var ahead: [Entry] = []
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
                case .clip:
                    let blocked = (running + ahead).contains { $0.overlaps(entry) }
                    ahead.append(entry)
                    if !blocked {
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
        order[id] = nil
        if let index = running.firstIndex(where: { $0.id == id }) { running.remove(at: index) }
    }
}

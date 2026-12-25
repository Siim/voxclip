import Foundation

public enum AgentReviewLevel: String, Codable, Sendable, CaseIterable { case less, balanced, more }

public struct AgentThread: Codable, Sendable, Equatable {
    public enum Mode: String, Codable, Sendable { case propose, claude, askFirst }
    public var id: String
    public var mode: Mode
    public var turns: [AgentTurn]

    public init(id: String, mode: Mode = .propose, turns: [AgentTurn] = []) {
        self.id = id; self.mode = mode; self.turns = turns
    }
}

public struct AgentTurn: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case agent, run, outside }
    public enum State: String, Codable, Sendable { case queued, running, pending, kept, undone, partial, stopped, failed }
    public var id: String
    public var kind: Kind
    public var createdAt: Date
    public var completedAt: Date?
    public var request: Request
    public var connector: String
    public var model: String
    public var summary: String
    public var steps: [Step]
    public var state: State
    public var revisionOf: String?
    public var changes: [AgentChange]
    public var offers: [Offer]
    public private(set) var links: [Link]?
    public var check: Check?
    public var events: [Event]
    public var wasKept: Bool?
    public var proposedClips: [AgentClipReference]?

    public init(id: String, kind: Kind = .agent, createdAt: Date, request: Request, connector: String, model: String,
                summary: String = "", steps: [Step] = [], state: State = .running, revisionOf: String? = nil,
                changes: [AgentChange] = [], offers: [Offer] = [], check: Check? = nil, events: [Event] = []) {
        self.id = id; self.kind = kind; self.createdAt = createdAt; self.request = request
        self.connector = connector; self.model = model; self.summary = summary; self.steps = steps; self.state = state
        self.revisionOf = revisionOf; self.changes = changes; self.offers = offers; self.check = check; self.events = events
    }

    public var isPending: Bool {
        state == .pending || ((state == .partial || state == .stopped) && wasKept != true && changes.contains { $0.state == .applied })
    }

    /// The receipts of the purchase that `events[index]` belongs to, in order: a voice take is charged for its speech and
    /// its word checks one by one, and reads as one purchase. Empty when that event isn't a receipt.
    public func purchaseReceipts(at index: Int) -> [Int] {
        guard events[index].kind == .bought else { return [] }
        let same = events.indices.filter { events[$0].kind == .bought && events[$0].target == events[index].target }
            .sorted { (events[$0].at, $0) < (events[$1].at, $1) }
        var purchase: [Int] = []
        for item in same {
            if let last = purchase.last, events[item].at.timeIntervalSince(events[last].at) > 0.0025 {
                if purchase.contains(index) { break }
                purchase = []
            }
            purchase.append(item)
        }
        return purchase.sorted()
    }

    public func reviewState(for change: AgentChange) -> AgentChange.Review {
        if change.state == .undone || state == .undone { return .undone }
        if state == .kept || wasKept == true || isIndividuallyKept(change) { return .kept }
        return change.review ?? .applied
    }

    public struct Request: Codable, Sendable, Equatable {
        public var text: String
        public var context: [Context]
        public var aim: AgentAim?
        public var skill: ResolvedSkill?
        public var styleKit: StyleKit?
        /// The order the live chat accepted this request in (#112), stamped by the session so whatever it hands back is
        /// shown in that order. Memory only: it is never saved and never makes two requests differ.
        public var acceptance: UInt64? = nil
        /// True only when the creator typed or pasted this text in the composer, as a request or a steer: an answer button,
        /// a chip or Notes sends text that is not, and the session never sets it. Memory only, like `acceptance`: never
        /// saved, so a request read back from the file or the saved queue is false, and it never makes two requests differ.
        /// Only addresses in such text can fill in Open Context Demo (`ContextDemoChatLink.creatorMessages`).
        public var writtenByCreator = false

        private enum CodingKeys: String, CodingKey { case text, context, aim, skill, styleKit }

        public static func == (left: Request, right: Request) -> Bool {
            left.text == right.text && left.context == right.context && left.aim == right.aim && left.skill == right.skill
                && left.styleKit == right.styleKit
        }

        public init(text: String, context: [Context] = [], aim: AgentAim? = nil, skill: ResolvedSkill? = nil, styleKit: StyleKit? = nil,
                    writtenByCreator: Bool = false) {
            self.text = text
            self.context = context
            self.aim = aim
            self.skill = skill
            self.styleKit = styleKit
            self.writtenByCreator = writtenByCreator
        }
    }

    public struct Context: Codable, Sendable, Equatable {
        public enum Kind: String, Codable, Sendable { case clip, part, recording, words, line, panel, laneItem, timeRange }
        public var kind: Kind
        public var clipId: String?
        public var part: Int?
        public var sourceKey: String?
        public var startWordId: String?
        public var endWordId: String?
        public var line: Int?
        public var panel: String?
        public var itemId: String?
        public var itemKind: String?
        public var startSeconds: Double?
        public var endSeconds: Double?

        public init(kind: Kind, clipId: String? = nil, part: Int? = nil, sourceKey: String? = nil,
                    startWordId: String? = nil, endWordId: String? = nil, line: Int? = nil, panel: String? = nil,
                    itemId: String? = nil, itemKind: String? = nil, startSeconds: Double? = nil, endSeconds: Double? = nil) {
            self.kind = kind; self.clipId = clipId; self.part = part; self.sourceKey = sourceKey
            self.startWordId = startWordId; self.endWordId = endWordId; self.line = line; self.panel = panel
            self.itemId = itemId; self.itemKind = itemKind; self.startSeconds = startSeconds; self.endSeconds = endSeconds
        }
    }

    public struct Step: Codable, Sendable, Equatable {
        public var tool: String
        public var ok: Bool
        public var digest: String
        public var ms: Int
        public init(tool: String, ok: Bool, digest: String, ms: Int) { self.tool = tool; self.ok = ok; self.digest = digest; self.ms = ms }
    }

    public struct Link: Codable, Sendable, Equatable {
        public let panel: String
        public let label: String
        public let target: String?
        /// Open Context Demo only, written in schema v10: the web address the creator wrote, a range in seconds on the
        /// target clip's edited clock (the full take's with no target), and the starting point it opens on.
        public let url: String?
        public let start: Double?
        public let end: Double?
        /// `webPage` or `picture` (Image file).
        public let source: String?
        /// True only when the dispatch made this link in this session and its `url` passed `ContextDemoChatLink.isCreators`
        /// (review 3c). Memory only, like `Request.writtenByCreator`: never saved and never makes two links differ, so a link
        /// read back from the file is false and opens the panel without its address.
        public var addressFromCreator = false
        /// A range the reply gave on a clock nobody knows (review 3c): its request was reopened from the saved queue or was a
        /// steer turned into a request. Memory only: the file keeps the link without a range, and the panel shows these
        /// times with the reason beside Use the playhead, never on a guessed clip or Full Take.
        public var unknownClockRange: ClosedRange<Double>? = nil

        private enum CodingKeys: String, CodingKey { case panel, label, target, url, start, end, source }

        public static func == (left: Link, right: Link) -> Bool {
            left.panel == right.panel && left.label == right.label && left.target == right.target && left.url == right.url
                && left.start == right.start && left.end == right.end && left.source == right.source
        }

        public init(panel: String, label: String, target: String?, url: String? = nil, start: Double? = nil, end: Double? = nil,
                    source: String? = nil, addressFromCreator: Bool = false, unknownClockRange: ClosedRange<Double>? = nil) {
            self.panel = panel; self.label = label; self.target = target; self.url = url; self.start = start; self.end = end
            self.source = source; self.addressFromCreator = addressFromCreator; self.unknownClockRange = unknownClockRange
        }

        var hasContextDemoFields: Bool { url != nil || start != nil || end != nil || source != nil }

        /// Context demo fields only on contextDemo: an address of 1 to 2,048 Unicode scalars, as Windows and the schema count
        /// them (never with a picture), both ends of a range of at most 30 seconds from 0 or neither, and a webPage or picture
        /// starting point.
        var isValid: Bool {
            guard hasContextDemoFields else { return true }
            guard panel == "contextDemo", url.map({ (1...2048).contains($0.unicodeScalars.count) }) ?? true, (start == nil) == (end == nil),
                  source.map({ ["webPage", "picture"].contains($0) }) ?? true, source != "picture" || url == nil else { return false }
            guard let start, let end else { return true }
            return start.isFinite && end.isFinite && start >= 0 && end > start && end - start <= ContextDemoChatLink.maximumSeconds
        }
    }

    mutating func addLink(_ link: Link) {
        links = (links ?? []) + [link]
    }

    public struct Offer: Codable, Sendable, Equatable {
        public enum Kind: String, Codable, Sendable { case generateMusic, revoice, illustration, lipSync, makeItPostable }
        public enum State: String, Codable, Sendable { case offered, bought, declined, failed }
        public var id: String
        public var kind: Kind
        public var label: String
        public var quoteUSD: String
        public var state: State
        public var assetId: String?
        public var target: String?
        public var brief: String?
        public var words: [String]?
        public var musicShape: ClipPlanMusicShape?
        public init(id: String, kind: Kind, label: String, quoteUSD: String, state: State = .offered, assetId: String? = nil,
                    target: String? = nil, brief: String? = nil, words: [String]? = nil, musicShape: ClipPlanMusicShape? = nil) {
            self.id = id; self.kind = kind; self.label = label; self.quoteUSD = quoteUSD; self.state = state; self.assetId = assetId
            self.target = target; self.brief = brief; self.words = words; self.musicShape = musicShape
        }
    }

    public struct Check: Codable, Sendable, Equatable {
        public var ok: Bool
        public var lines: [String]
        public init(ok: Bool, lines: [String]) { self.ok = ok; self.lines = lines }
    }

    public struct Event: Codable, Sendable, Equatable {
        public enum Kind: String, Codable, Sendable { case hand, keep, undo, redo, bought }
        public var kind: Kind
        public var undoName: String
        public var target: String
        public var at: Date
        public var patch: [AgentPatch]?
        public init(kind: Kind, undoName: String, target: String, at: Date, patch: [AgentPatch]? = nil) {
            self.kind = kind; self.undoName = undoName; self.target = target; self.at = at; self.patch = patch
        }
        /// The file keeps whole milliseconds, so an event is the same one as its saved copy (release review R2).
        public static func == (left: Event, right: Event) -> Bool {
            func written(_ date: Date) -> Int64? { UTCTimestamp.milliseconds(from: date) }
            return left.kind == right.kind && left.undoName == right.undoName && left.target == right.target && left.patch == right.patch
                && (left.at == right.at || (written(left.at) != nil && written(left.at) == written(right.at)))
        }
    }
}

public struct AgentChange: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable { case applied, undone }
    public enum Review: String, Codable, Sendable { case needsYou, applied, kept, undone, revising }
    public struct Alternate: Codable, Sendable, Equatable {
        public var id: String
        public var label: String
        public var patch: [AgentPatch]
        public var check: String?
        public var offerId: String?
        public var hasBoundPatch: Bool { !patch.isEmpty }

        public init(id: String, label: String, patch: [AgentPatch], check: String? = nil, offerId: String? = nil) {
            self.id = id; self.label = label; self.patch = patch; self.check = check; self.offerId = offerId
        }
    }
    public var id: String
    public var label: String
    public var undoName: String
    public var state: State
    public var patch: [AgentPatch]
    public var check: String?
    public var review: Review?
    public var version: Int?
    public var previousLabel: String?
    public var clipId: String? = nil
    public var alternates: [Alternate]? = nil
    public var chosenAlternate: String? = nil
    /// When the creator last kept or undid this change. Claude mode's automatic keeps leave it empty: they aren't the
    /// creator's decisions (#113).
    public var decidedAt: Date?
    public var reviewVersion: Int { version ?? 1 }
    public var hasAlternates: Bool { (alternates?.count ?? 0) > 1 }
    public var otherVersionCount: Int { max(0, (alternates?.count ?? 0) - 1) }

    public init(id: String, label: String, undoName: String, state: State = .applied, patch: [AgentPatch],
                check: String? = nil, review: Review? = nil, version: Int? = nil, previousLabel: String? = nil,
                alternates: [Alternate]? = nil, chosenAlternate: String? = nil, decidedAt: Date? = nil) {
        self.id = id; self.label = label; self.undoName = undoName; self.state = state; self.patch = patch
        self.check = check; self.review = review; self.version = version
        self.previousLabel = previousLabel; self.alternates = alternates; self.chosenAlternate = chosenAlternate
        self.decidedAt = decidedAt
    }

    static func isValidCheck(_ reason: String) -> Bool {
        !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && reason.unicodeScalars.count <= 140 &&
            !reason.unicodeScalars.contains { $0.value < 32 || [0x85, 0x2028, 0x2029].contains($0.value) }
    }
}

public struct AgentPatch: Codable, Sendable, Equatable {
    public var path: String
    public var before: JSONValue
    public var after: JSONValue
    public var beforeMissing: Bool?
    public var afterMissing: Bool?
    public var beforeIndex: Int?
    public var afterIndex: Int?
    public var previousId: String?
    public var nextId: String?

    public init(path: String, before: JSONValue, after: JSONValue, beforeMissing: Bool? = nil, afterMissing: Bool? = nil,
                beforeIndex: Int? = nil, afterIndex: Int? = nil, previousId: String? = nil, nextId: String? = nil) {
        self.path = path; self.before = before; self.after = after; self.beforeMissing = beforeMissing; self.afterMissing = afterMissing
        self.beforeIndex = beforeIndex; self.afterIndex = afterIndex
        self.previousId = previousId; self.nextId = nextId
    }
}

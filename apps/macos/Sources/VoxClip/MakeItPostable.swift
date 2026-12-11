import AppKit
import Foundation
import Observation
import Synchronization
import VoxClipCore
import VoxClipMedia

typealias MakeItSeriesMoment = (id: String, moment: ClipAutopilotMoment)

// ✦ Make it postable (doc/design.md §6.7): one click on a clip lets Claude decide everything at extra high effort (the
// planner, ai.md §16), applies every decision as one undo step within an upfront spend cap, and shows one review with ▶,
// Undo or Change per decision, the post text with Copy, and Export. Questions never block: the plan already follows
// Claude's answer, and the review says "Claude chose X · Change".

/// How clips should be made, as far as Make it postable needs it: the project's `ClipStyle` (the "How should clips be
/// made?" card, design.md §6.6), else the one a new project starts with (`EditorModel.makeItStyle`).
struct MakeItStyle: Equatable {
    /// The creator's caption preference: a caption style they fixed; nil leaves the choice to Claude (Auto).
    var captionPreference: ClipAutopilotCaptionPreference?
    /// Captions at all (ClipStyle captions `off` keeps the project's captions as they are).
    var captions = true
    /// The clip style's longest finished length, seconds; Claude is asked to keep within it and the review flags a clip
    /// that does not.
    var maxSeconds: Int?
    /// How freely Claude may change the words.
    var rewording = ClipRewording.fixOnly
    /// Eleven Music may generate a track when no free one fits (ClipStyle `music: auto`).
    var generatedMusic = true
    /// Music at all (ClipStyle `music: off` turns it off).
    var music = true
    /// Rewrites in the creator's voice (ClipStyle `rewording: off` turns them off).
    var rewrites = true
    /// The shapes Export renders in one click.
    var shapes: [AspectRatio] = [.landscape, .portrait]
    /// The tone Claude writes the words in (the card's Tone row; As I said it whenever Rewording is Never reword).
    var tone = ClipTone.auto

    static let auto = MakeItStyle()

    init(captionPreference: ClipAutopilotCaptionPreference? = nil, captions: Bool = true, maxSeconds: Int? = nil,
         rewording: ClipRewording = .fixOnly, generatedMusic: Bool = true, music: Bool = true, rewrites: Bool = true,
         shapes: [AspectRatio] = [.landscape, .portrait], tone: ClipTone = .auto) {
        self.captionPreference = captionPreference; self.captions = captions; self.maxSeconds = maxSeconds; self.rewording = rewording
        self.generatedMusic = generatedMusic; self.music = music; self.rewrites = rewrites; self.shapes = shapes; self.tone = tone
    }

    /// A fixed caption style becomes the planner's `styleId`; Auto leaves it to Claude; Off keeps captions as they are.
    /// Music Auto allows a generated track when no free one fits; Off adds none. Rewording Off keeps the words.
    init(_ style: ClipStyle) {
        let fixed = style.fixedCaptionStyle
        self.init(captionPreference: fixed.flatMap { $0 == "off" ? nil : ClipAutopilotCaptionPreference(styleId: $0) },
                  captions: fixed != "off", maxSeconds: style.maxLengthSec, rewording: style.rewording,
                  generatedMusic: style.music == .auto, music: style.music != .off, rewrites: style.rewording != .off,
                  shapes: style.shapes.isEmpty ? [.landscape, .portrait] : style.shapes, tone: style.effectiveTone)
    }

    /// What the planner is told about the style that its request has no field for: the length and the rewording.
    var plannerNote: String? {
        var parts: [String] = []
        if let maxSeconds { parts.append("Keep the finished clip at most \(maxSeconds) s.") }
        switch rewording {
        case .off: parts.append("Never reword the speaker: no rewrites.")
        case .fixOnly: parts.append(tone == .asSaid ? "Reword only what sounds wrong." : "Reword only what sounds wrong or what the tone needs.")
        case .tighten: parts.append("Reword freely to tighten.")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}

/// The outside world a run talks to. The app builds the real one (`MakeItServices.live`); tests and the smoke pass stubs.
struct MakeItServices {
    /// The checked plan for a request (a clip, or a series), at extra high effort through the chosen AI.
    /// `frames` gives each clip plan its frames just before it is sent (ADR-R48); the planner passes it on.
    var plan: @MainActor (_ request: ClipAutopilotRequest, _ editor: EditorModel, _ frames: ClipAutopilotFrameSource?,
                          _ progress: @escaping @Sendable (ClipAutopilotProgress) -> Void) async throws -> ClipAutopilotSeries
    /// Voices one rewrite within `budget` (USD); returns what happened. The live one drives Rewrite's own session.
    var voice: @MainActor (_ rewrite: MakeItRewriteRequest, _ editor: EditorModel) async -> MakeItRewriteOutcome
    /// Whether a voice can be made at all now: Voice Lab on with an ElevenLabs key (no money is involved in the check).
    var voiceAvailable: @MainActor (_ editor: EditorModel) async -> Bool
    /// ✦ Claude does it all: whether the clip's rewrites would sound stitched and what revoicing the whole clip costs (free).
    var wholeClipQuote: @MainActor (_ request: WholeClipAutoRequest, _ editor: EditorModel) async -> WholeClipAutoQuote? = { _, _ in nil }
    /// Revoices the whole clip within the request's budget (ADR-R46).
    var revoiceWholeClip: @MainActor (_ request: WholeClipAutoRequest, _ editor: EditorModel) async -> WholeClipAutoOutcome = { _, _ in
        .failed("Revoicing the whole clip isn't available here.", spent: 0)
    }
    /// The whole video's frame pass (ADR-R48): nil when the video can't be looked at (no video, no transcript), and in
    /// tests and smoke scenes that leave the picture out.
    var framePass: @MainActor (_ editor: EditorModel) -> VideoFramePass? = { _ in nil }
    /// The AI the frames go to: its name, whether it takes images, and who pays; nil sends no frames.
    var frameAI: @MainActor (_ editor: EditorModel) async -> MakeItFrameAI? = { _ in nil }
    var effectAssets: ClipPlanAssets?
}

/// One rewrite for the voice step.
struct MakeItRewriteRequest {
    let range: ClosedRange<Int>
    let text: String
    let clipID: String
    /// What this rewrite may still spend, USD; nil means no paid step may run.
    let budget: Decimal?
    var purchaseSaved: (@MainActor (Decimal) -> Void)?
}

/// What voicing one rewrite came to.
struct MakeItRewriteOutcome: Equatable {
    enum Result: Equatable {
        /// Applied in the creator's voice; `segments` are the Voice Lab segments it added.
        case voiced(segments: [String])
        /// It stopped before a step past the cap. Paid takes stay in Rewrite.
        case overCap(nextUSD: Decimal?)
        /// Rewrite needs the creator (a voice to make, a consent, a stuck phrase). Its panel stays open.
        case needsYou(String)
        /// No voice can be made here (Voice Lab off, no key): nothing was sent.
        case unavailable(String)
        /// Every phrase was kept as recorded on its own (the use-time guard blocked it, or the source can't be read):
        /// nothing was voiced; the line says why and whether the rewrite's text fixes were applied.
        case keptAsRecorded(String)
    }
    var result: Result
    /// USD this rewrite spent.
    var spent: Decimal = 0
    /// Phrases whose chosen take only has a join-loudness advisory (autopilot accepts it; the row says so).
    var joinNotes: [Int] = []
    /// Phrases kept as recorded on their own because the use-time guard blocked them.
    var keptAsRecorded = 0
}

struct MakeItPaidVoice {
    let inputs: VoiceTakeIdentity
    let outcome: MakeItRewriteOutcome
}

/// How a decision is taken back on its own (the review's Undo).
enum MakeItInverse {
    case edits([EditCommand])
    /// The clip's caption look before the run's (design.md §6.6): put back, or removed when it had none.
    case captionPick(clipID: String, previous: ClipCaptionPick?)
    case motion(added: MotionCue)
    case share(clipID: String, previous: String?)
    case music(added: ProjectMusic)
    case reusedMusic(added: ProjectMusic, previous: ProjectMusic?)
    case voice(segments: [String])
    /// A whole-clip revoice (ADR-R46): its segments off and its record removed.
    case wholeClip(WholeClipRevoiceRecord)
    /// The clip's whole colour state (look, fine-tuning and grade, Fix included) before Claude's (or the creator's)
    /// choice; the speed and the other controls stay (looks spec §9.6).
    case look(clipID: String, previous: ClipColorState)
    /// The clip's speed before the choice; the look and the other controls stay.
    case speed(clipID: String, previous: Double)
    /// An effect the run added (the hook's title card): removed, or put back as it was when the run replaced one.
    case effect(id: String, previous: ClipEffect?)
    case footage(id: String, previous: ClipFootage?)
    /// The clip's opening lead-in before "Opens on a clear look at you" (ADR-R48).
    case leadIn(clipID: String, previous: Double?)
    /// The clip's crop before "9:16 follows your face".
    case reframe(clipID: String, previous: ReframeSettings?, parts: [ClipPicture.Crop.Part] = [])
    /// The clip's cover before "Cover frame chosen".
    case cover(clipID: String, previous: Double?, previousTitle: String?)
}

/// Where a decision's Change goes.
enum MakeItChange: Equatable {
    case captions, music, rename, post
    case motion(cueID: String)
    /// The hook's title card: Change edits its text inline in the row.
    case hook
    case phrase(ClosedRange<Int>)
    case question(Int)
    /// The clip's look or speed: Change shows the other choices as chips in the row, and a chip applies at once.
    case look, speed
    /// The over-cap offer: "Revoice the Whole Clip · ≈ $X" revoices the clip on that click (ADR-R46).
    case wholeClip
    /// The tone its words were written in: Change shows the tones as chips; one re-plans the clip in that tone.
    case tone
    /// A blurred screen: Change lists the clip's detected screens inline, each with a toggle.
    case screens
    /// A screen left sharp: its action blurs it (the row's title says "Blur").
    case screen(String)
    /// The cover: Change shows the three candidates inline as small frames to pick from.
    case cover
}

/// One line of the review.
struct MakeItRow: Identifiable, Equatable {
    enum Kind: Equatable { case decision, choice, question, note }
    let id: String
    var kind: Kind = .decision
    var text: String
    var detail: String = ""
    /// ▶ jumps here (source seconds) and plays.
    var play: Double?
    var undoable = false
    var change: MakeItChange?
    var undone = false
    /// A question's other answers.
    var options: [String] = []
    /// The row's action title in place of "Change" (the whole-clip offer's priced chip).
    var actionTitle: String?
    /// Small frames the row shows (the opening's before and after, the cover).
    var frames: [MakeItRowFrame] = []
}

/// Claude mode's per-video spend (design.md §6.7): every run of the video draws on one pool. The cap the creator set is
/// the approval for paid voice and generated music; a step that needs more waits at the cap until Continue approves
/// exactly the shortfall, or Stop. Nothing is ever spent past `approved`.
@MainActor @Observable final class MakeItBudget {
    private final class SpendCore: AgentSpendBudget {
        private struct State: Sendable {
            var cap: Decimal
            var addedApproval: Decimal = 0
            var spent: Decimal = 0
            var reserved: Decimal = 0
        }

        private final class CoreHold: AgentSpendHold {
            private let core: SpendCore
            private let amount: Mutex<Decimal>

            init(core: SpendCore, amount: Decimal) {
                self.core = core
                self.amount = Mutex(amount)
            }

            deinit { release() }

            var held: Decimal { amount.withLock { $0 } }

            func capture(_ actual: Decimal) {
                let safeActual = max(0, actual)
                let taken = amount.withLock { current -> Decimal in
                    let used = min(current, safeActual)
                    current -= used
                    return used
                }
                core.settle(released: taken, charged: safeActual)
            }

            func release() {
                let remaining = amount.withLock { current -> Decimal in
                    let rest = current
                    current = 0
                    return rest
                }
                if remaining > 0 { core.releaseReserved(remaining) }
            }
        }

        private let state: Mutex<State>
        private let onChange: Mutex<(@Sendable () -> Void)?> = Mutex(nil)

        init(cap: Decimal) {
            state = Mutex(State(cap: max(0, cap)))
        }

        func setOnChange(_ handler: (@Sendable () -> Void)?) {
            onChange.withLock { $0 = handler }
        }

        private func notify() {
            let handler = onChange.withLock { $0 }
            handler?()
        }

        var cap: Decimal { state.withLock { $0.cap } }
        var approved: Decimal { state.withLock { $0.cap + $0.addedApproval } }
        var spent: Decimal { state.withLock { $0.spent } }
        var reserved: Decimal { state.withLock { $0.reserved } }
        var remaining: Decimal { state.withLock { max(0, $0.cap + $0.addedApproval - $0.spent - $0.reserved) } }

        func setCap(_ value: Decimal) {
            let changed = state.withLock { s -> Bool in
                let next = max(0, value)
                if s.cap == next { return false }
                s.cap = next
                return true
            }
            if changed { notify() }
        }

        func addApproval(_ amount: Decimal) {
            guard amount > 0 else { return }
            state.withLock { $0.addedApproval += amount }
            notify()
        }

        func charge(_ amount: Decimal) {
            guard amount != 0 else { return }
            state.withLock { $0.spent += amount }
            notify()
        }

        func reserve(_ amount: Decimal) -> (any AgentSpendHold)? {
            guard amount >= 0 else { return nil }
            if amount == 0 { return CoreHold(core: self, amount: 0) }
            let reserved = state.withLock { s -> Bool in
                let available = max(0, s.cap + s.addedApproval - s.spent - s.reserved)
                guard amount <= available else { return false }
                s.reserved += amount
                return true
            }
            guard reserved else { return nil }
            notify()
            return CoreHold(core: self, amount: amount)
        }

        func reserveAllowingExtra(_ amount: Decimal, extra: Decimal) -> (included: Decimal, ok: Bool) {
            let result = state.withLock { s -> (Decimal, Bool) in
                let available = max(0, s.cap + s.addedApproval - s.spent - s.reserved)
                guard amount >= 0, amount <= available + extra else { return (available, false) }
                s.reserved += amount
                return (available, true)
            }
            if result.1 { notify() }
            return result
        }

        func settlePurchase(usedExtra: Decimal, captured: Decimal, actual: Decimal) {
            state.withLock { s in
                s.addedApproval += usedExtra
                s.reserved = max(0, s.reserved - captured)
                s.spent += actual
            }
            notify()
        }

        func settle(released: Decimal, charged: Decimal) {
            state.withLock { s in
                s.reserved = max(0, s.reserved - released)
                s.spent += charged
            }
            notify()
        }

        func releaseReserved(_ amount: Decimal) {
            guard amount > 0 else { return }
            state.withLock { $0.reserved = max(0, $0.reserved - amount) }
            notify()
        }
    }

    /// The per-video cap the creator chose (Settings `clips.autopilot.capUSD`).
    var cap: Decimal {
        let value = configuredCap?() ?? initialCap
        core.setCap(value)
        return value
    }
    private let initialCap: Decimal
    private let configuredCap: (@MainActor () -> Decimal)?
    private let fixed: Bool
    @ObservationIgnored private let core: SpendCore
    private var revision: UInt64 = 0
    @ObservationIgnored var onSpendChange: (@MainActor () -> Void)?
    /// The shared core spend budget used by AgentChatSession holds.
    var spendBudget: any AgentSpendBudget {
        syncCap()
        return core
    }
    /// The cap plus every amount Continue approved.
    var approved: Decimal { _ = revision; syncCap(); return core.approved }
    var spent: Decimal { _ = revision; return core.spent }
    private(set) var plannerSpent: Decimal = 0
    private var plannerReserved: Decimal = 0
    /// What the waiting step needs beyond what is left, in whole cents; nil while nothing waits.
    private(set) var needed: Decimal?
    @ObservationIgnored private var waiting: CheckedContinuation<Bool, Never>?

    convenience init(cap: Decimal) { self.init(cap: cap, fixed: false) }
    init(cap: Decimal, fixed: Bool, configuredCap: (@MainActor () -> Decimal)? = nil) {
        initialCap = cap; self.fixed = fixed; self.configuredCap = configuredCap
        core = SpendCore(cap: configuredCap?() ?? cap)
        core.setOnChange { [weak self] in
            Task { @MainActor [weak self] in
                self?.notifySpendChanged()
            }
        }
    }

    func syncCap() {
        core.setCap(configuredCap?() ?? initialCap)
    }

    private func notifySpendChanged() {
        revision &+= 1
        onSpendChange?()
    }

    var remaining: Decimal { _ = revision; syncCap(); return core.remaining }
    /// A $0 cap means no paid voice or music at all: fixes are cuts and wording only, and nothing asks for more.
    var paidAllowed: Bool { cap > 0 }
    func charge(_ usd: Decimal) {
        core.charge(usd)
        revision &+= 1
    }

    func reservePurchase(_ amount: Decimal, extra: Decimal) -> Purchase? {
        syncCap()
        let result = core.reserveAllowingExtra(amount, extra: extra)
        guard result.ok else { return nil }
        revision &+= 1
        return Purchase(budget: self, held: amount, included: result.included, extra: extra)
    }

    @MainActor final class Purchase {
        private let budget: MakeItBudget
        private var held: Decimal
        private var included: Decimal
        private var extra: Decimal

        init(budget: MakeItBudget, held: Decimal, included: Decimal, extra: Decimal) {
            self.budget = budget; self.held = held; self.included = included; self.extra = extra
        }

        func capture(_ actual: Decimal) -> Decimal {
            let usedExtra = min(extra, max(0, actual - included))
            included = max(0, included - actual)
            extra -= usedExtra
            let captured = min(held, actual)
            held -= captured
            budget.core.settlePurchase(usedExtra: usedExtra, captured: captured, actual: actual)
            budget.revision &+= 1
            return usedExtra
        }

        func release() {
            let rest = held
            held = 0
            budget.core.releaseReserved(rest)
            budget.revision &+= 1
        }
    }

    func reservePlanner(_ estimate: Decimal) -> Bool {
        guard estimate > 0, plannerSpent + plannerReserved + estimate <= cap else { return false }
        plannerReserved += estimate
        return true
    }

    func finishPlanner(reserved estimate: Decimal, charged: Decimal) {
        plannerReserved -= estimate
        plannerSpent += charged
    }

    /// Waits at the cap for the creator: true once Continue approved `shortfall` (rounded up to the cent), false after Stop.
    func ask(_ shortfall: Decimal) async -> Bool {
        guard !fixed, paidAllowed, shortfall > 0, waiting == nil else { return false }
        var value = shortfall * 100, cents = Decimal()
        NSDecimalRound(&cents, &value, 0, .up)
        needed = cents / 100
        return await withCheckedContinuation { waiting = $0 }
    }

    /// Continue: approves exactly what the waiting step needs, and it goes on.
    func approveNeeded() {
        guard let needed, let waiting else { return }
        core.addApproval(needed)
        revision &+= 1
        self.needed = nil
        self.waiting = nil
        waiting.resume(returning: true)
    }

    /// Stop while a step waits: it keeps the creator's words, and nothing more is approved.
    func decline() {
        needed = nil
        let waiting = self.waiting
        self.waiting = nil
        waiting?.resume(returning: false)
    }
}

/// One clip's run, from the click to the review.
@MainActor @Observable final class MakeItRun {
    enum Phase: Equatable {
        case planning, applying, ready, stopped, failed(String)
    }

    var rateLimitLine: String? { lines.last.flatMap { $0.hasPrefix("Waiting for Claude (rate limited)") ? $0 : nil } }
    let clipID: String
    /// The click's approved ceiling, USD; nil when nothing can cost anything.
    let cap: Decimal?
    let startedAt = Date()
    var phase = Phase.planning
    /// Progress lines, newest last: "Reading the clip…", "Cutting 6 fillers…", "Voicing 2 fixes…", "Picking music…".
    var lines: [String] = []
    var plan: ClipAutopilotPlan?
    var seriesColourPending = false
    var rows: [MakeItRow] = []
    var illustrationSuggestions: [EditorialIllustrationSuggestion] = []
    var spent: Decimal = 0
    /// What voicing the rewrites spent, for the tone row's "voiced 2 phrases, $0.18".
    var voiceSpent: Decimal = 0
    /// The clip's rendered length: its edited length divided by its speed (design.md §6.9), as the export renders it.
    var seconds = 0.0
    var postText = ""
    var hook = ""
    var copied = false
    var exported: [URL] = []
    /// The whole-clip revoice offered over the cap (ADR-R46), until its row is clicked.
    var wholeClipOffer: WholeClipAutoRequest?
    /// What the plan request carried of the picture (ADR-R48): the send line and strip read it, the picture rows use it.
    var frames: MakeItFrameRecord?
    /// A question row whose options show.
    var openQuestion: Int?
    /// The look or speed row whose other choices show, or the hook row whose text field shows.
    var openChoice: String?
    var proposalOperations: [ClipAutopilotOperation] = []
    var proposalMusic: ProjectMusic?
    var proposalUndone = false
    var proposalKept = false
    var revisionInFlight = false
    var revisionError: String?
    var priorPlan: ClipAutopilotPlan?
    var priorOperations: [ClipAutopilotOperation] = []
    var assetPrices: [String: Decimal] = [:]
    @ObservationIgnored var proposalInput: ClipAutopilotRequest?
    @ObservationIgnored var paidMusic: [ProjectMusic] = []
    @ObservationIgnored var paidCues: [String: ProjectMusic] = [:]
    @ObservationIgnored fileprivate var seriesMusic: MakeItSeriesMusic?
    @ObservationIgnored var paidPhrases: [ClosedRange<Int>: [String: MakeItPaidVoice]] = [:]
    @ObservationIgnored var paidWholeClips: [String: MakeItPaidWholeClip] = [:]
    @ObservationIgnored var task: Task<Void, Never>?
    @ObservationIgnored var inverses: [String: MakeItInverse] = [:]
    @ObservationIgnored var cancelled = false
    /// Claude mode: the video's shared pool this run draws on instead of its own cap.
    let budget: MakeItBudget?
    let videoBudget: MakeItBudget?
    private var reserved: Decimal = 0

    init(clipID: String, cap: Decimal?, budget: MakeItBudget? = nil, videoBudget: MakeItBudget? = nil) {
        self.clipID = clipID; self.cap = cap; self.budget = budget; self.videoBudget = videoBudget
    }

    var running: Bool { phase == .planning || phase == .applying || revisionInFlight }
    /// What the run may still spend from its approval and the video pool.
    var remaining: Decimal? { budget.map(\.remaining) ?? cap.map { min(max(0, $0 - spent - reserved), videoBudget?.remaining ?? $0) } }
    func charge(_ usd: Decimal) { spent += usd; (budget ?? videoBudget)?.charge(usd) }

    func reserveSpend(_ usd: Decimal) -> Spend? {
        guard usd >= 0, usd <= (remaining ?? 0) else { return nil }
        let purchase = (budget ?? videoBudget)?.reservePurchase(usd, extra: 0)
        guard (budget ?? videoBudget) == nil || purchase != nil else { return nil }
        reserved += usd
        return Spend(run: self, usd: usd, purchase: purchase)
    }

    @MainActor final class Spend {
        private let run: MakeItRun
        private var held: Decimal
        private let purchase: MakeItBudget.Purchase?
        private var finished = false

        init(run: MakeItRun, usd: Decimal, purchase: MakeItBudget.Purchase?) {
            self.run = run; self.held = usd; self.purchase = purchase
        }

        func capture(_ actual: Decimal) {
            guard !finished, actual > 0 else { return }
            let captured = min(held, actual)
            held -= captured
            run.reserved -= captured
            if let purchase { _ = purchase.capture(actual) }
            run.spent += actual
        }

        func settle(_ actual: Decimal) {
            capture(actual)
            release()
        }

        func release() {
            guard !finished else { return }
            finished = true
            purchase?.release()
            run.reserved -= held
        }
    }
    func line(_ text: String) { if lines.last != text { lines.append(text) } }
}

/// The editor's Make it postable state: the runs by clip, the queue of a series, and the scores the planner gave.
@MainActor @Observable final class MakeItController {
    let agentWorkers = AgentChatWorkers()
    private(set) var runs: [String: MakeItRun] = [:]
    /// The clip the panel shows.
    var shownClipID: String?
    /// "✦ Make top 3 postable": the clips still waiting, best first.
    private(set) var queue: [String] = []
    /// The series the panel lists while it runs and after: ranked clips.
    private(set) var series: [String] = []
    /// The planner's score and verdict by clip, which rank Suggested and show on its rows.
    private(set) var scores: [String: (score: Int, verdict: ClipAutopilotPlan.Verdict)] = [:]
    /// Whether a voice can be made, checked as the panel or a row shows (no request is made).
    private(set) var voiceReady = false
    @ObservationIgnored var services: MakeItServices?
    @ObservationIgnored var style: MakeItStyle?
    /// Claude mode's pool for the series under way (`makeTopPostable(_:budget:)`).
    private(set) var budget: MakeItBudget?
    /// The tone a Change on the review's tone row asks for, used by the next request only.
    @ObservationIgnored var toneOverride: ClipTone?
    @ObservationIgnored private var queueTask: Task<Void, Never>?
    /// The whole video's frame pass (ADR-R48), started when the transcript exists; `framePassKey` is the video and transcript
    /// it looks at.
    @ObservationIgnored var framePass: VideoFramePass?
    @ObservationIgnored var framePassKey: String?

    var shown: MakeItRun? { shownClipID.flatMap { runs[$0] } }
    var active: MakeItRun? { runs.values.first { $0.running } }
    var running: [MakeItRun] { runs.values.filter(\.running) }
    func run(for clipID: String) -> MakeItRun? { runs[clipID] }

    func refreshVoiceReady(_ editor: EditorModel) async {
        let services = services ?? .live
        voiceReady = await services.voiceAvailable(editor)
    }

    func record(score: Int, verdict: ClipAutopilotPlan.Verdict, for clipID: String) { scores[clipID] = (score, verdict) }
    func forget(_ clipID: String) { runs[clipID] = nil; scores[clipID] = nil; if shownClipID == clipID { shownClipID = nil } }
    func insert(_ run: MakeItRun) { runs[run.clipID] = run; shownClipID = run.clipID }
    func setSeries(_ ids: [String], budget: MakeItBudget? = nil) { series = ids; queue = ids; self.budget = budget }
    func cancelQueue() { queueTask?.cancel() }
    func finishQueue() { queue = []; queueTask = nil }
    func holdQueue(_ task: Task<Void, Never>) { queueTask = task }
    /// Waits until the series' queue has run (the smoke and tests).
    func waitForQueue() async { await queueTask?.value }
}

extension EditorModel {
    /// The clip style Make it postable follows (the seam above).
    var makeItStyle: MakeItStyle { makeIt.style ?? cardClipStyle.map(MakeItStyle.init) ?? .auto }

    // MARK: Price

    /// The click's upfront cap (design.md §6.7): the voice for up to the planner's rewrite limit on this clip's length
    /// (first takes plus the same again for automatic fixes, which Rewrite's own allowance spends), plus a generated track
    /// for the clip's length when the style allows one. Nil when nothing can cost anything: no voice can be made and no
    /// track may be generated.
    func makeItCap(clipID: String) -> Decimal? {
        guard let shared = app.shared, let clip = project.edits.clips.first(where: { $0.id == clipID }),
              let lower = index(clip.startWordId), let upper = index(clip.endWordId), lower <= upper else { return nil }
        let style = makeItStyle
        var total = Decimal(0)
        var priced = false
        if style.rewrites, makeIt.voiceReady, let prompt = try? ClipAutopilotPrompt(shared: shared),
           let catalog = try? VoiceLabPriceCatalog.load(shared: shared) {
            let clipWords = words[lower...upper].filter { $0.kind == .word && !cutWordIDs.contains($0.id) }
            let limit = min(prompt.limits.maxRewrites * prompt.limits.maxRewriteTextWords, clipWords.count)
            let averageCharacters = clipWords.isEmpty ? 6 : Double(clipWords.reduce(0) { $0 + text($1).count }) / Double(clipWords.count)
            let characters = (Double(limit) * (averageCharacters + 1)).rounded(.up)
            if limit > 0, let estimate = try? VoiceLabPricing.estimate(operation: .elevenLabsTextToSpeech, model: VoiceLabWordingFit.modelID,
                                                                        units: characters, catalog: catalog), let usd = estimate.usd {
                total += usd * 2
                priced = true
            }
        }
        if style.music, style.generatedMusic, MusicProject.entry(for: clipID, in: project) == nil,
           let catalog = try? VoiceLabPriceCatalog(data: Data(contentsOf: shared.root.appendingPathComponent(ClipAutopilotPricing.musicCatalogPath))),
           let estimate = try? VoiceLabPricing.estimate(operation: ClipAutopilotPricing.musicOperation, model: nil,
                                                         units: editedDuration(clip).rounded(.up), catalog: catalog), let usd = estimate.usd {
            total += usd
            priced = true
        }
        // The frames an API key bills for (ADR-R48): at most a full sheet, priced before the send.
        if let images = makeItImageEstimate() { total += images; priced = true }
        if makeIt.services == nil, let quote = clipIllustrationQuote {
            total += quote.usdPerImage; priced = true
        }
        return priced && total > 0 ? total : nil
    }

    /// "✦ Make it postable · up to $0.42", or without an amount when nothing can cost anything.
    func makeItTitle(clipID: String) -> String {
        guard let cap = makeItCap(clipID: clipID) else { return "✦ Make it postable" }
        return "✦ Make it postable · up to " + Self.makeItDollars(cap)
    }

    /// Cents, rounded up: a ceiling never reads lower than it is.
    nonisolated static func makeItDollars(_ usd: Decimal) -> String {
        var value = usd * 100, rounded = Decimal()
        NSDecimalRound(&rounded, &value, 0, .up)
        let cents = NSDecimalNumber(decimal: rounded).intValue
        return String(format: "$%d.%02d", cents / 100, cents % 100)
    }

    // MARK: Entry points

    /// ✦ Make it postable can run on this clip: AI editing is available and the clip has words to keep.
    func canMakeItPostable(_ clipID: String) -> Bool {
        makeItRecordingReason(clipID) == nil && canPlanMakeIt(clipID, in: project)
    }

    func canPlanMakeIt(_ clipID: String, in project: Project) -> Bool {
        guard capabilities.ai, capabilities.edit, makeIt.active == nil,
              let clip = project.edits.clips.first(where: { $0.id == clipID }),
              let lower = index(clip.startWordId), let upper = index(clip.endWordId), lower <= upper else { return false }
        let cutIDs = Set(project.edits.cutWordIds)
        return words[lower...upper].contains { $0.kind == .word && !cutIDs.contains($0.id) }
    }

    func makeItRecordingReason(_ clipID: String) -> String? { recordingRenderReason(for: .clip(clipID)) }
    func showsMakeItPostable(_ clipID: String) -> Bool { canMakeItPostable(clipID) || makeItRecordingReason(clipID) != nil }

    /// The click: a suggestion is kept first, in the same undo step as everything the run applies. The click approves
    /// the cap shown on the button; the run never spends past it.
    func makeItPostable(_ clipID: String) { launchMakeIt(clipID, beginsGroup: true) }

    /// Starts a run. `beginsGroup` false continues the undo group the caller opened (the tone row's "Change tone", which
    /// took the clip's decisions back first), so the whole change is one step.
    func launchMakeIt(_ clipID: String, beginsGroup: Bool, approvedCap: Decimal? = nil, completion: (@MainActor (MakeItRun) -> Void)? = nil) {
        guard canMakeItPostable(clipID) else { if !beginsGroup { endUndoGroup() }; return }
        let cap = approvedCap ?? makeItCap(clipID: clipID)
        let run = MakeItRun(clipID: clipID, cap: cap, videoBudget: approvedCap == nil ? videoSpendBudget : nil)
        makeIt.insert(run)
        if beginsGroup { beginUndoGroup("Make it postable") }
        if isSuggestion(clipID) { _ = keepForRowAction(clipID) }
        undoGroup?.ownsEdits = false
        _ = setScope(clipID)
        onShowMakeIt?()
        run.task = Task { [weak self] in
            guard let self else { return }
            await perform(run)
            completion?(run)
        }
    }

    /// "✦ Make top 3 postable": the best three suggestions by score. One request plans them at once (`.clips`, at most
    /// three in flight), each told its rank, Find Clips' title and reason, and the other clips, so the series stays varied.
    /// Each clip is applied as soon as its plan is ready, while the others are still planned: its own cap, its own undo
    /// step, kept first. Claude mode passes the video's `budget` (the runs share it instead of each having its own cap) and
    /// its `clock`, which times each clip's plan and apply.
    func makeTopPostable(_ count: Int = 3) {
        guard count > 0, makeIt.active == nil, !finding else { return }
        findClips(storyCount: count, postAfterFind: true)
    }

    func makeTopPostable(_ count: Int, budget: MakeItBudget?, clock: ClaudeModeClock? = nil, only clipIDs: Set<String>? = nil) {
        let chosen = makeTopEligibleClips.filter { clipIDs?.contains($0.id) ?? true }
        let ranked = chosen.prefix(count).compactMap { clip -> (id: String, span: ClosedRange<Int>, moment: ClipAutopilotMoment)? in
            guard let lower = index(clip.startWordId), let upper = index(clip.endWordId), lower <= upper else { return nil }
            let found = foundSuggestion(clip)
            var moment = ClipAutopilotMoment.found(lower...upper, title: clip.title ?? found?.title ?? "", reason: found?.reason ?? "",
                                                   score: suggestionScore(clip) ?? found?.score ?? 0)
            if clip.parts != nil, let words = project.transcript?.words {
                moment.orderedParts = clip.playPartIndices(in: words)?.map { .init(startWord: $0.lowerBound, endWord: $0.upperBound) }
                moment.shape = clip.kind == .showreel ? .showreel : .story
            }
            moment.missingFromTake = found?.notInTake
            return (clip.id, lower...upper, moment)
        }
        launchPostableSeries(ranked, budget: budget, clock: clock, storyFirst: false)
    }

    func makeStoryRequest(_ transcript: Transcript, findNote: String? = nil) -> ClipAutopilotRequest {
        ClipAutopilotRequest(transcript: transcript, edits: project.edits, mode: .series(nil),
                             captionPreference: makeItStyle.captionPreference, note: findNote ?? makeItNoteText(), tone: makeItPlannerTone(),
                             footageSources: project.media.additionalSources, voiceSegments: project.voiceLab.segments)
    }

    func makeStoryPostable(_ story: [MakeItSeriesMoment], budget: MakeItBudget? = nil, clock: ClaudeModeClock? = nil) {
        launchPostableSeries(story.filter { canMakeItPostable($0.id) }.map { ($0.id, $0.moment.startWord...$0.moment.endWord, $0.moment) }, budget: budget,
                             clock: clock, storyFirst: true)
    }

    func makeItMusicSummary(_ clipIDs: [String]) -> String {
        let tracks = clipIDs.compactMap { MusicProject.entry(for: $0, in: project) }
        let counts = Dictionary(grouping: tracks, by: \.asset.sha256).mapValues(\.count)
        var seen = Set<String>()
        let descriptions = tracks.compactMap { track -> String? in
            guard seen.insert(track.asset.sha256).inserted, let count = counts[track.asset.sha256] else { return nil }
            return "“\(track.title)” for \(count) \(count == 1 ? "clip" : "clips")"
        }
        return descriptions.isEmpty ? "" : "Music: " + descriptions.joined(separator: ", ")
    }

    private func launchPostableSeries(_ ranked: [(id: String, span: ClosedRange<Int>, moment: ClipAutopilotMoment)],
                                      budget: MakeItBudget?, clock: ClaudeModeClock?, storyFirst: Bool) {
        guard !ranked.isEmpty, makeIt.active == nil, capabilities.ai, capabilities.edit, let transcript = project.transcript else { return }
        makeIt.setSeries(ranked.map(\.id), budget: budget)
        let runs = ranked.map { MakeItRun(clipID: $0.id, cap: budget?.cap ?? makeItCap(clipID: $0.id), budget: budget,
                                         videoBudget: budget == nil ? videoSpendBudget : nil) }
        for run in runs.reversed() { makeIt.insert(run); run.line("Waiting for Claude…") }
        onShowMakeIt?()
        var request = makeStoryRequest(transcript)
        if !storyFirst { request.mode = .clips(ranked.map(\.span)) }
        request.moments = ranked.map(\.moment)
        request.creativeShapes = true
        let musicProject = project
        let offerTracks = makeItStyle.music || ranked.contains { $0.moment.kind == .showreel }
        let task = Task { [weak self] () -> Void in
            await self?.performSeries(runs, spans: ranked.map(\.span), request: request, clock: clock,
                                      musicProject: musicProject, offerTracks: offerTracks)
        }
        for run in runs { run.task = task }
        makeIt.holdQueue(task)
    }

    /// Find Clips' own record of a suggestion: its title, reason and score.
    func foundSuggestion(_ clip: ClipRange) -> ProjectAIClip? {
        guard let resultID = clip.aiResultId, let index = clip.aiClipIndex,
              let result = project.ai.results.first(where: { $0.id == resultID }), result.clips.indices.contains(index) else { return nil }
        return result.clips[index]
    }

    /// Applies ready plans as they arrive, except plans that may buy music wait for the full series. A failed plan does not
    /// stop the other clips. Stop cancels planning and stops the clip being applied at its next safe point.
    private func performSeries(_ runs: [MakeItRun], spans: [ClosedRange<Int>], request: ClipAutopilotRequest, clock: ClaudeModeClock?,
                               musicProject: Project, offerTracks: Bool) async {
        let services = makeIt.services ?? .live
        let lookHistory = seriesLookHistory ?? MakeItSeriesLookHistory()
        seriesLookHistory = lookHistory
        let agentWorkers = makeIt.agentWorkers
        let activityID = agentWorkers.begin(clipIDs: runs.map(\.clipID)) { [weak self] snapshot in
            DispatchQueue.main.async { [weak self] in self?.agentChat.updateWorkerActivity(snapshot) }
        }
        defer {
            agentWorkers.finish(activityID)
            for run in runs {
                run.seriesColourPending = false
                if run.running { run.phase = .stopped }
            }
            makeIt.finishQueue()
        }
        let dataRoot = app.locations.root
        let stored = offerTracks ? await MusicAssetStore.reusableTracks(projectId: musicProject.id, dataRoot: dataRoot) : []
        guard !Task.isCancelled else { return }
        let music = MakeItSeriesMusic(project: musicProject, dataRoot: dataRoot, offerTracks: offerTracks, stored: stored)
        var request = request
        request.musicTracks = music.offers
        let (ready, plans) = AsyncStream.makeStream(of: (Int, ClipAutopilotPlan).self)
        let lines = progress(runs)
        let report: @Sendable (ClipAutopilotProgress) -> Void = { event in
            agentWorkers.report(event, in: activityID)
            switch event {
            case .planning(let clip, _): clock?.begin(.plan, clip: clip + 1)
            case .ready(let clip, _, let plan): clock?.end(.plan, clip: clip + 1); plans.yield((clip, plan))
            case .failed(let clip, _): clock?.end(.plan, clip: clip + 1)
            default: break
            }
            lines(event)
        }
        let planning = Task { @MainActor [weak self] () -> Result<ClipAutopilotSeries, any Error> in
            defer { plans.finish() }
            guard let self else { return .failure(CancellationError()) }
            do { return .success(try await services.plan(request, self, self.makeItFrameSource(runs.map(\.clipID)), report)) } catch { return .failure(error) }
        }
        var applied: Set<Int> = []
        let canGenerate = makeItStyle.generatedMusic && runs.contains { $0.remaining != nil && $0.budget?.paidAllowed != false }
        var deferredLooks: [Int: MakeItDeferredLook] = [:]
        defer { for look in deferredLooks.values { look.readyProject = nil } }
        var stopped = false
        await withTaskCancellationHandler {
            for await (index, plan) in ready where runs.indices.contains(index) && !applied.contains(index) {
                if canGenerate, (makeItStyle.music || plan.kind == .showreel),
                   MakeItSeriesMusic.mood(for: makeItMusicPlan(plan, series: music)) != nil,
                   MusicProject.entry(for: runs[index].clipID, in: project) == nil {
                    continue
                }
                applied.insert(index)
                guard !stopped else { continue }
                let run = runs[index]
                let look = ClipControlsProject.controls(for: run.clipID, in: project).map { MakeItDeferredLook(clipID: run.clipID, before: $0.colorState) }
                deferredLooks[index] = look
                run.seriesColourPending = look != nil
                stopped = await applyPlanned(runs[index], plan: plan, span: spans[index], words: request.transcript.words,
                                             services: services, clock: clock, clip: index + 1, music: music, activityID: activityID, deferredLook: look)
                if stopped { planning.cancel() }
            }
        } onCancel: { planning.cancel() }
        let outcome = await planning.value
        if stopped || Task.isCancelled {
            finalizeRetainedSeries(runs, deferredLooks: deferredLooks, history: lookHistory, activityID: activityID)
            return
        }
        let series: ClipAutopilotSeries
        switch outcome {
        case .success(let value): series = value
        case .failure(let error):
            finalizeRetainedSeries(runs, deferredLooks: deferredLooks, history: lookHistory, activityID: activityID)
            if error is CancellationError || (error as? LLMError) == .cancelled { return }
            let message = await app.safeError(error, context: .makeIt, messageContext: "ai:make-it")
            for (index, run) in runs.enumerated() where !applied.contains(index) {
                run.phase = .failed(message.isEmpty ? "Claude couldn't plan these clips. Nothing was changed." : message)
            }
            return
        }
        let finalPlans = runs.indices.map { index in
            let offered = request.moments[index].parts
            return series.plan(atInputIndex: index) ?? series.plans.first { plan in
                plan.parts.allSatisfy { part in offered.contains { $0.startWord <= part.startWord && part.endWord <= $0.endWord } }
            }
        }
        music.collect(finalPlans.compactMap { $0 }.map { makeItMusicPlan($0, series: music) })
        for (index, run) in runs.enumerated() {
            let plan = finalPlans[index]
            if applied.contains(index) {
                if let look = deferredLooks[index], let plan { applySeriesLook(plan, run: run, look: look, history: lookHistory) }
                run.seriesColourPending = false
                agentWorkers.finishApplying(clip: index, succeeded: run.phase == .ready, in: activityID)
                continue
            }
            guard run.running else { continue }
            guard let plan else {
                run.phase = .failed("Claude couldn't plan this clip. Nothing was changed."); continue
            }
            if await applyPlanned(run, plan: plan, span: spans[index], words: request.transcript.words,
                                  services: services, clock: clock, clip: index + 1, music: music, activityID: activityID) {
                for later in runs where later.running { later.phase = .stopped }
                break
            }
        }
    }

    private func finalizeRetainedSeries(_ runs: [MakeItRun], deferredLooks: [Int: MakeItDeferredLook], history: MakeItSeriesLookHistory, activityID: UUID) {
        guard let looks = ClipLookLibrary.app else { return }
        let kept = Set(keptClips.map(\.id))
        let retained = runs.enumerated().map { index, run -> ClipAutopilotPlan? in
            guard run.phase == .ready, kept.contains(run.clipID), let look = deferredLooks[index], look.isActive(in: history) else { return nil }
            return run.plan
        }
        let series = ClipAutopilotValidator.retainedSeries(retained, looks: looks)
        for (index, run) in runs.enumerated() {
            if let plan = series.plan(atInputIndex: index), let look = deferredLooks[index] {
                applySeriesLook(plan, run: run, look: look, history: history)
            }
            if run.seriesColourPending, run.phase == .ready, kept.contains(run.clipID) {
                run.seriesColourPending = false
                makeIt.agentWorkers.finishApplying(clip: index, succeeded: true, in: activityID)
            }
        }
    }

    /// Applies one planned clip of a series as its own undo step, kept first, sharing the planner's AI lease with its own
    /// Rewrite steps while the other clips are still planned. True when the run was stopped.
    private func applyPlanned(_ run: MakeItRun, plan: ClipAutopilotPlan, span: ClosedRange<Int>, words: [TimedWord], services: MakeItServices,
                              clock: ClaudeModeClock?, clip: Int, music: MakeItSeriesMusic, activityID: UUID, deferredLook: MakeItDeferredLook? = nil) async -> Bool {
        defer {
            if !run.seriesColourPending || run.phase != .ready {
                makeIt.agentWorkers.finishApplying(clip: clip - 1, succeeded: run.phase == .ready, in: activityID)
            }
        }
        guard !run.cancelled else { run.phase = .stopped; return true }
        // A plan may tighten its span; it stays inside the span it was asked for.
        guard span.contains(plan.startWord), span.contains(plan.endWord) else {
            run.phase = .failed("Claude couldn't plan this clip. Nothing was changed."); return false
        }
        guard makeItAnchorIsCurrent(run.clipID, words: words, span: span) else {
            run.phase = .failed("This clip changed. Nothing was changed."); return false
        }
        let started = clock?.elapsed
        let reveal = run.budget == nil || claudeModeReady.isEmpty
        if reveal { makeIt.shownClipID = run.clipID }
        beginUndoGroup("Make it postable")
        undoGroup?.deferredLook = deferredLook
        if isSuggestion(run.clipID) { _ = keepForRowAction(run.clipID) }
        if reveal { _ = setScope(run.clipID) }
        run.seriesMusic = music
        defer { run.seriesMusic = nil }
        await llmRuns.sharing { await finish(run, plan: plan, services: services, series: true) }
        endUndoGroup()
        if run.phase == .ready { deferredLook?.readyProject = project }
        if run.phase == .ready, let clock, let started { clock.record(.apply, clip: clip, since: started) }
        return run.phase == .stopped
    }

    private func applySeriesLook(_ plan: ClipAutopilotPlan, run: MakeItRun, look: MakeItDeferredLook, history: MakeItSeriesLookHistory) {
        guard run.phase == .ready, capabilities.edit,
              let index = run.proposalOperations.firstIndex(where: { $0.decision == .look }) else { return }
        let isCurrent = look.isActive(in: history) && look.canReplay(in: project)
        guard var next = isCurrent ? project : (look.hasUndoStep ? look.readyProject : nil), look.canReplay(in: next) else { return }
        let operation = ClipAutopilotOperation(id: run.proposalOperations[index].id, decision: .look,
                                               action: .look(clipID: run.clipID, look: plan.look), reason: plan.look.reason)
        var pick: ClipLookPick?
        guard let (inverse, row) = makeItStep(operation, plan: plan, run: run, in: &next, showOriginalLook: true,
                                              recordLookPick: { pick = $0 }), let row else { return }
        if inverse != nil {
            if look.hasUndoStep {
                if isCurrent { replace(next, name: "Make it postable", joinsEarlierUndo: true) }
            } else {
                beginUndoGroup("Make it postable")
                undoGroup?.deferredLook = look
                replace(next, name: "Make it postable")
                endUndoGroup()
            }
        }
        look.after = ClipControlsProject.controls(for: run.clipID, in: next)?.colorState
        look.updateReview = { [weak self, weak run, pick] visible in
            guard let self, let run, self.makeIt.run(for: run.clipID) === run else { return }
            if !visible {
                run.rows.removeAll { $0.id == row.id }
                run.inverses[operation.id] = nil
                return
            }
            guard !run.rows.contains(where: { $0.id == row.id && !$0.undone }) else { return }
            run.rows.removeAll { $0.id == row.id }
            if let pick { self.looks.picks[run.clipID] = pick }
            if let inverse { run.inverses[operation.id] = inverse }
            run.plan = plan
            run.proposalOperations[index] = operation
            run.rows.insert(row, at: run.rows.firstIndex { $0.change == .hook } ?? run.rows.endIndex)
        }
        if isCurrent { look.updateReview?(true) }
    }

    private func canEditForMakeIt(_ clipID: String) -> Bool {
        capabilities.edit && project.edits.clips.contains { $0.id == clipID }
    }

    private func makeItAnchorIsCurrent(_ clipID: String, words: [TimedWord], span: ClosedRange<Int>) -> Bool {
        guard canEditForMakeIt(clipID), let clip = project.edits.clips.first(where: { $0.id == clipID }),
              words.indices.contains(span.lowerBound), words.indices.contains(span.upperBound),
              clip.startWordId == words[span.lowerBound].id, clip.endWordId == words[span.upperBound].id else { return false }
        return project.transcript?.words == words
    }

    /// Progress lines from the planner (`ClipAutopilotProgress`), on each clip's run.
    private func progress(_ runs: [MakeItRun]) -> @Sendable (ClipAutopilotProgress) -> Void {
        { event in
            Task { @MainActor in
                switch event {
                case .pickingMoments: runs.first?.line("Finding the best moments…")
                case .picked(let moments): runs.first?.line("Picked \(moments.count) \(moments.count == 1 ? "moment" : "moments")…")
                case .planning(let clip, let total):
                    guard runs.indices.contains(clip) else { return }
                    runs[clip].line(total > 1 ? "Reading clip \(clip + 1) of \(total)…" : "Reading the clip…")
                case .waitingForRateLimit(let clip, let seconds):
                    guard runs.indices.contains(clip) else { return }
                    runs[clip].line("Waiting for Claude (rate limited) · retrying in \(seconds) s")
                case .checking: break
                case .planned(let clip, let total):
                    guard runs.indices.contains(clip) else { return }
                    runs[clip].line(total > 1 ? "Planned clip \(clip + 1) of \(total)." : "Planned.")
                case .failed(let clip, let total):
                    guard runs.indices.contains(clip) else { return }
                    runs[clip].line(total > 1 ? "Clip \(clip + 1) of \(total) couldn't be planned." : "The clip couldn't be planned.")
                    if total > 1, runs[clip].phase == .planning { runs[clip].phase = .failed("Claude couldn't plan this clip. Nothing was changed.") }
                case .ready: break
                }
            }
        }
    }

    /// Stop: the run ends at its next safe point and keeps what it applied.
    func stopMakeIt() {
        let running = makeIt.running
        guard !running.isEmpty || !makeIt.queue.isEmpty else { return }
        for run in running { run.cancelled = true; run.line("Stopping after this step…") }
        makeIt.budget?.decline()
        makeIt.cancelQueue()
    }

    var makeTopEligibleClips: [ClipRange] { suggestedClips.filter { canMakeItPostable($0.id) } }
    var canMakeTopPostable: Bool { !makeTopEligibleClips.isEmpty }
    var makeTopRecordingReason: String? {
        guard makeTopEligibleClips.isEmpty else { return nil }
        return suggestedClips.lazy.compactMap { self.makeItRecordingReason($0.id) }.first
    }

    // MARK: The run

    private func perform(_ run: MakeItRun) async {
        let services = makeIt.services ?? .live
        defer { endUndoGroup(); if run.running { run.phase = .stopped } }
        run.line("Reading the clip…")
        guard let request = makeItRequest(run.clipID) else { run.phase = .failed("This clip has no words to plan."); return }
        run.proposalInput = request
        let series: ClipAutopilotSeries
        do { series = try await services.plan(request, self, makeItFrameSource([run.clipID]), progress([run])) }
        catch is CancellationError { run.phase = .stopped; return }
        catch LLMError.cancelled { run.phase = .stopped; return }
        catch {
            let message = await app.safeError(error, context: .makeIt, messageContext: "ai:make-it")
            run.phase = .failed(message.isEmpty ? "Claude couldn't plan this clip. Nothing was changed." : message)
            return
        }
        guard let plan = series.plans.first else { run.phase = .failed("Claude found nothing to keep in this clip. Nothing was changed."); return }
        guard case .clip(let span) = request.mode, makeItAnchorIsCurrent(run.clipID, words: request.transcript.words, span: span),
              span.contains(plan.startWord), span.contains(plan.endWord) else {
            run.phase = .failed("This clip changed. Nothing was changed."); return
        }
        await finish(run, plan: plan, services: services)
    }

    /// Applies a checked plan as the run's step, inside the undo group the caller opened.
    private func finish(_ run: MakeItRun, plan planned: ClipAutopilotPlan, services: MakeItServices, series: Bool = false) async {
        let plan = makeItMusicPlan(planned, series: run.seriesMusic, retained: run.paidMusic)
        if run.proposalInput == nil {
            run.proposalInput = makeItRequest(run.clipID, consumesNote: false)
        }
        run.plan = plan
        makeIt.record(score: plan.score, verdict: plan.verdict, for: run.clipID)
        guard !makeItStopped(run) else { run.phase = .stopped; return }
        run.phase = .applying
        undoGroup?.ownsEdits = true
        await apply(plan, run: run, services: services, series: series)
        guard run.phase == .applying else { return }
        run.phase = makeItStopped(run) ? .stopped : .ready
        if run.phase == .ready, contextDemoUnavailableReason == nil {
            run.illustrationSuggestions = EditorialIllustrationSuggestions.find(in: project, clipID: run.clipID)
        }
        run.line(run.cancelled ? "Stopped. What was done is kept." : "Ready to post.")
        announce(run.cancelled ? "Stopped. What was done is kept." : "Ready to post. Score \(plan.score) of 10.")
    }

    /// Stop was pressed, or an undo landed while the run held its step: the run ends at its next safe point.
    private func makeItStopped(_ run: MakeItRun) -> Bool {
        if undoGroup?.interrupted == true { run.cancelled = true }
        return run.cancelled
    }

    /// The planner's request for one clip: its span, the project's edits and the style's caption preference.
    func makeItRequest(_ clipID: String, consumesNote: Bool = true) -> ClipAutopilotRequest? {
        guard let transcript = project.transcript, let clip = project.edits.clips.first(where: { $0.id == clipID }),
              let lower = index(clip.startWordId), let upper = index(clip.endWordId), lower <= upper else { return nil }
        var edits = project.edits
        edits.activeClipId = clipID
        var request = ClipAutopilotRequest(transcript: transcript, edits: edits, mode: .clip(lower...upper),
                                    captionPreference: makeItStyle.captionPreference, note: consumesNote ? makeItNoteText() : nil,
                                    tone: consumesNote ? makeItPlannerTone() : nil,
                                    footageSources: project.media.additionalSources, voiceSegments: project.voiceLab.segments)
        request.creativeShapes = true
        if clip.parts != nil {
            request.selectedParts = clip.playPartIndices(in: transcript.words)?.map { .init(startWord: $0.lowerBound, endWord: $0.upperBound) }
            request.selectedKind = clip.kind == .showreel ? .showreel : .story
        }
        if makeItStyle.music {
            let tracks = project.music.filter { MakeItSeriesMusic.hasFile($0, dataRoot: app.locations.root) }
            request.musicTracks = Dictionary(tracks.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        }
        return request
    }

    private func availableMakeItTrack(_ id: String, series: MakeItSeriesMusic?, retained: [ProjectMusic] = []) -> ProjectMusic? {
        guard let track = series?.savedTracks[id] ?? retained.first(where: { $0.id == id }) ?? project.music.first(where: { $0.id == id }),
              MakeItSeriesMusic.hasFile(track, dataRoot: app.locations.root) else { return nil }
        return track
    }

    private func makeItMusicPlan(_ plan: ClipAutopilotPlan, series: MakeItSeriesMusic?, retained: [ProjectMusic] = []) -> ClipAutopilotPlan {
        guard let id = plan.savedMusicTrackId, availableMakeItTrack(id, series: series, retained: retained) == nil else { return plan }
        var fallback = plan
        fallback.savedMusicTrackId = nil
        return fallback
    }

    func creativeProposalBlocker(_ run: MakeItRun) -> String? {
        if !canEditForMakeIt(run.clipID) { return "Open a writable clip to change this proposal." }
        if makeIt.active != nil || capabilities.aiBusy { return "Finish the current action first." }
        return nil
    }

    func undoCreativeProposal(_ run: MakeItRun) {
        guard creativeProposalBlocker(run) == nil, !run.proposalKept, !run.proposalUndone else { return }
        beginUndoGroup("Undo Make it postable")
        let seconds = run.seconds
        takeBackMakeIt(run)
        run.seconds = seconds
        endUndoGroup()
        run.proposalUndone = true
        announce("Proposal undone. Paid files stay in this project.")
    }

    func playCreativeProposal(_ run: MakeItRun) {
        guard !run.proposalUndone, setScope(run.clipID),
              let first = project.edits.clips.first(where: { $0.id == run.clipID })?.playParts.first,
              let time = words.first(where: { $0.id == first.startWordId })?.start else { return }
        makeItPlay(MakeItRow(id: "proposal", text: "Play", play: time))
    }

    func reviseCreativeProposal(_ run: MakeItRun, instruction: String) {
        let instruction = String(instruction.trimmingCharacters(in: .whitespacesAndNewlines).prefix(600))
        guard !instruction.isEmpty, creativeProposalBlocker(run) == nil, !run.proposalKept,
              let plan = run.plan, var request = run.proposalInput else { return }
        let saved = run.paidMusic.filter { FileManager.default.fileExists(atPath: MusicRenderInput.url(for: $0.asset, dataRoot: app.locations.root).path) }
        var prior = plan
        prior.orderedParts = plan.parts
        prior.shape = plan.kind
        if let track = run.proposalMusic, saved.contains(track) { prior.savedMusicTrackId = track.id }
        request.note = nil
        request.selectedKind = plan.kind
        request.revision = .init(instruction: instruction, plan: prior)
        request.musicTracks = Dictionary((saved + project.music).map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        run.revisionError = nil
        run.revisionInFlight = true
        run.cancelled = false
        let snapshot = project
        run.task = Task { [weak self] in
            guard let self else { return }
            await reviseCreativeProposal(run, request: request, snapshot: snapshot, saved: saved)
        }
    }

    private func reviseCreativeProposal(_ run: MakeItRun, request: ClipAutopilotRequest, snapshot: Project, saved: [ProjectMusic]) async {
        defer { run.revisionInFlight = false }
        let services = makeIt.services ?? .live
        do {
            let series = try await services.plan(request, self, makeItFrameSource([run.clipID]), progress([run]))
            guard !run.cancelled, !Task.isCancelled, !isLeaving else { return }
            var current = project
            current.edits.activeClipId = snapshot.edits.activeClipId
            guard current == snapshot, canEditForMakeIt(run.clipID) else {
                run.revisionError = "This project changed while Claude was working. Nothing was changed."
                return
            }
            guard let plan = series.plans.first else {
                run.revisionError = "Claude couldn't revise this proposal. Nothing was changed."
                return
            }
            let next = MakeItRun(clipID: run.clipID, cap: run.cap, budget: run.budget, videoBudget: run.videoBudget)
            next.task = run.task
            next.spent = run.spent
            next.paidMusic = saved
            next.paidCues = run.paidCues
            next.paidPhrases = run.paidPhrases
            next.paidWholeClips = run.paidWholeClips
            next.proposalInput = run.proposalInput
            next.priorPlan = run.plan
            next.priorOperations = run.proposalOperations
            next.frames = run.frames
            let priorInverses = run.inverses
            let priorRows = run.rows
            let priorSeconds = run.seconds
            beginUndoGroup("Revise proposal")
            defer { endUndoGroup() }
            if !run.proposalUndone { takeBackMakeIt(run) }
            run.revisionInFlight = false
            makeIt.insert(next)
            await finish(next, plan: plan, services: services)
            if next.phase == .failed("This plan no longer fits the clip. Nothing was changed.") {
                replace(snapshot, name: "Revise proposal")
                undoGroup?.base = nil
                run.inverses = priorInverses
                run.rows = priorRows
                run.seconds = priorSeconds
                if let previous = run.plan { makeIt.record(score: previous.score, verdict: previous.verdict, for: run.clipID) }
                run.revisionError = "This revision no longer fits the clip. Nothing was changed."
                makeIt.insert(run)
            }
        } catch is CancellationError {
        } catch LLMError.cancelled {
        } catch {
            let message = await app.safeError(error, context: .makeIt, messageContext: "ai:make-it")
            run.revisionError = message.isEmpty ? "Claude couldn't revise this proposal. Nothing was changed." : message
        }
    }

    /// The planner's tone (ai.md §16.3): a Change's tone once, else the style's. Auto offers the catalogue tones; a tone
    /// this Mac does not know (a saved tone deleted, or one from another Mac) plans as Auto.
    func makeItPlannerTone() -> ClipAutopilotTone? {
        let tone = makeIt.toneOverride ?? makeItStyle.tone
        makeIt.toneOverride = nil
        guard let catalog = app.rewriteToneCatalog else { return nil }
        switch tone {
        case .asSaid: return .asSaid
        case .auto: return .auto(offered: catalog.tones)
        case .tone(let id): return catalog.tone(id, saved: app.myRewriteTones).map { .fixed($0) } ?? .auto(offered: catalog.tones)
        }
    }

    /// The note to Claude: the style's length and rewording, then a question's other answer (sent once).
    private func makeItNoteText() -> String? {
        let parts = [makeItStyle.plannerNote, makeItNote].compactMap { $0 }
        makeItNote = nil
        return parts.isEmpty ? nil : String(parts.joined(separator: " ").prefix(600))
    }

    /// Applies a plan: cuts, captions, zooms and post text in one change; then each rewrite in the creator's voice; then
    /// the music. Every step stops early once the run is cancelled, keeping what is done.
    private func apply(_ plan: ClipAutopilotPlan, run: MakeItRun, services: MakeItServices, series: Bool) async {
        guard let shared = app.shared, let fonts = try? ClipAutopilotFonts.load(shared: shared),
              let stickers = try? AskClaudePrompt.load(shared: shared).stickers,
              let operations = try? ClipAutopilotMapping.operations(for: plan, clipID: run.clipID, project: project, fonts: fonts, stickers: stickers) else {
            run.phase = .failed("This plan no longer fits the clip. Nothing was changed."); return
        }
        let style = makeItStyle
        run.proposalOperations = operations
        var rows: [MakeItRow] = []
        let cuts = operations.filter { $0.decision == .cut || $0.decision == .pauseCut }
        if !cuts.isEmpty {
            let fillers = plan.cuts.allSatisfy { $0.kind == .filler } && operations.allSatisfy { $0.decision != .pauseCut }
            run.line(fillers ? "Cutting \(cuts.count) \(cuts.count == 1 ? "filler" : "fillers")…" : "Making \(cuts.count) \(cuts.count == 1 ? "cut" : "cuts")…")
        }
        // The edits the editor applies itself, in one change. The hook's card is timed on the clip they leave; its row
        // goes last in the review.
        var next = project
        var hookRow: MakeItRow?
        for operation in operations where operation.decision != .look || undoGroup?.deferredLook == nil {
            guard let (inverse, row) = makeItStep(operation, plan: plan, run: run, in: &next, showOriginalLook: series) else { continue }
            if let inverse { run.inverses[operation.id] = inverse }
            if operation.decision == .hook { hookRow = row } else if let row { rows.append(row) }
        }
        if let position = next.edits.clips.firstIndex(where: { $0.id == run.clipID }), let verdict = plan.listenThrough {
            next.edits.clips[position].listenThrough = verdict
        }
        replace(next, name: "Make it postable")
        // What Claude and this Mac saw in the picture (ADR-R48): the opening, the face-follow crop, blurs and the cover.
        let pictureRows = makeItStopped(run) ? [] : await makeItPictureRows(plan, run: run)
        run.seconds = makeItRenderedSeconds(run.clipID)
        run.postText = project.share.captions[run.clipID] ?? ""
        run.hook = ClipHookTitle.text(plan.hook) ?? ""
        // Rewrites, in the creator's voice, each through Rewrite's own takes; in Claude mode the whole clip in one voice when
        // the patch would sound stitched and the price fits the cap (ADR-R46).
        let rewrites = operations.filter { $0.decision == .rewrite }
        let whole = rewrites.isEmpty || makeItStopped(run) || !style.rewrites ? nil : await makeItWholeClip(rewrites, run: run, services: services)
        if var row = whole?.row {
            // A whole clip that fell back says its phrases are voiced instead, unless Stop came first.
            if whole?.patchFollows == true, makeItStopped(run) { row.text = "Kept your words: the whole clip couldn't be revoiced" }
            rows.append(row)
        }
        // A whole clip holding paid work stays in Rewrite for the creator: its phrases are not voiced again on top of it.
        if !rewrites.isEmpty, !makeItStopped(run), whole?.revoiced != true, whole?.holdsPaidWork != true {
            run.line("Voicing \(rewrites.count) \(rewrites.count == 1 ? "fix" : "fixes")…")
            for operation in rewrites where !makeItStopped(run) {
                guard case .rewrite(let scope, let text) = operation.action, case .selection(let range) = scope else { continue }
                rows.append(await voiceStep(operation, range: range, text: text, run: run, services: services, allowed: style.rewrites))
            }
        }
        if let offer = whole?.offer { rows.append(offer) }
        if let assets = services.effectAssets {
            var illustrated = false
            for operation in operations where !makeItStopped(run) {
                guard case .asset(let asset) = operation.action else { continue }
                if asset.kind == .illustration {
                    guard !illustrated else { continue }
                    illustrated = true
                }
                rows.append(await makeItAssetStep(asset, operation: operation, run: run, client: assets))
            }
        }
        // Music, once the clip's length is final.
        if makeItStyle.music || plan.kind == .showreel, !makeItStopped(run) {
            run.line("Picking music…")
            if plan.savedMusicTrackId == nil, let row = await musicStep(plan.pickedMusic ?? plan.music.first, run: run) { rows.append(row) }
        }
        if let hookRow { rows.append(hookRow) }
        for (index, question) in plan.questions.enumerated() {
            rows.append(MakeItRow(id: "question-\(index)", kind: .question, text: question.question, detail: "Claude chose “\(question.answer)”",
                                  change: .question(index), options: question.options.filter { $0 != question.answer }))
        }
        rows.insert(contentsOf: pictureRows, at: 0)
        if let toneRow = makeItToneRow(plan, run: run, rows: rows) { rows.insert(toneRow, at: 0) }
        run.rows = rows
        run.proposalMusic = MusicProject.entry(for: run.clipID, in: project)
        run.seconds = makeItRenderedSeconds(run.clipID)
        run.postText = MusicCredits.postText(project.share.captions[run.clipID] ?? run.postText, music: MusicProject.entry(for: run.clipID, in: project))
    }

    /// One pure operation applied to `project`, with how to take it back and its review row; nil for the operations a
    /// later step owns (rewrites, music).
    private func makeItStep(_ operation: ClipAutopilotOperation, plan: ClipAutopilotPlan, run: MakeItRun, in project: inout Project,
                            showOriginalLook: Bool = false, recordLookPick: ((ClipLookPick) -> Void)? = nil) -> (MakeItInverse?, MakeItRow?)? {
        let runClipID = run.clipID
        let words = project.transcript?.words ?? []
        func start(_ ids: [String]) -> Double? { ids.compactMap { id in words.first { $0.id == id }?.start }.min() }
        switch operation.action {
        case .edit(let command):
            let before = project
            guard (try? project.applyEditing(command)) != nil, project != before else { return (nil, nil) }
            switch command {
            case .correct(let id, let text):
                let original = words.first { $0.id == id }
                let previous = before.edits.corrections[id] ?? original?.text ?? ""
                return (.edits([.correct(id: id, text: previous)]), MakeItRow(id: operation.id, text: "Corrected “\(previous)” → “\(text)”",
                    detail: operation.reason, play: original.map { max(0, $0.start - 1) }, undoable: true))
            case .cutSelection(let ids):
                let text = ids.compactMap { id in words.first { $0.id == id }.map { project.edits.corrections[$0.id] ?? $0.text } }.joined(separator: " ")
                let isPause = operation.decision == .pauseCut
                return (.edits([.restoreSelection(ids: ids)]), MakeItRow(id: operation.id, text: isPause ? "Tightened a pause" : "Cut “\(text)”",
                    detail: operation.reason, play: start(ids).map { max(0, $0 - 1.5) } ?? pausePlay(ids.first, in: before), undoable: true))
            case .updateClip(let id, _, _):
                guard let old = before.edits.clips.first(where: { $0.id == id }), let lower = words.firstIndex(where: { $0.id == old.startWordId }),
                      let upper = words.firstIndex(where: { $0.id == old.endWordId }) else { return (nil, nil) }
                let seconds = editedSeconds(of: id, in: project)
                return (.edits([.updateClip(id: id, startIndex: lower, endIndex: upper)]),
                        MakeItRow(id: operation.id, text: "Tightened the clip to \(durationLabel(seconds))", play: words[safe: plan.startWord]?.start, undoable: true))
            case .setClipParts(let id, _, _):
                guard let old = before.edits.clips.first(where: { $0.id == id }) else { return (nil, nil) }
                return (.edits([.setClipParts(id: id, parts: old.playParts, kind: old.kind)]),
                        MakeItRow(id: operation.id, text: "Updated the clip parts", play: clipPlay(id, in: project), undoable: true))
            case .setClipPacingPauseCuts(let id, let cuts):
                let previous = before.edits.clips.first { $0.id == id }?.pacingPauseCuts ?? [:]
                let next = cuts ?? [:]
                return (.edits([.restoreClipPacingPauseCuts(id: id,
                    before: previous.filter { next[$0.key] != $0.value }, after: next.filter { previous[$0.key] != $0.value })]),
                        MakeItRow(id: operation.id, text: "Tightened pauses in the clip", undoable: true))
            case .renameClip(let id, let title):
                let old = before.edits.clips.first { $0.id == id }?.title
                return (.edits([.renameClip(id: id, title: old)]), MakeItRow(id: operation.id, kind: .choice, text: "Claude chose the title “\(title ?? "")”", undoable: true, change: .rename))
            case .addClip(let clip):
                return (.edits([.removeClip(id: clip.id)]), MakeItRow(id: operation.id, text: "Added the clip", undoable: true))
            default:
                return (nil, nil)
            }
        case .captions(let settings, let pendingFont):
            // Captions Off in the clip style: the project's captions stay as they are. Otherwise the look is this clip's
            // own pick (design.md §6.6), so every clip of a series exports in its own style; the creator's own pick for
            // the clip stays.
            guard makeItStyle.captions, let style = project.clipStyle ?? cardClipStyle else { return (nil, nil) }
            let previous = style.captionPicks[runClipID]
            let look = ClipCaptionPick(styleId: settings.styleId, reason: String(plan.captions.reason.unicodeScalars.prefix(120)), overrides: settings.overrides)
            guard let recorded = style.recordingLook(look, forClip: runClipID) else { return (nil, nil) }
            project.clipStyle = recorded
            let styles = app.shared.flatMap { try? CaptionStyleLibrary(shared: $0).styles } ?? []
            let name = styles.first { $0.id == settings.styleId }?.name ?? settings.styleId
            let font = pendingFont.map { " · \($0.family) \($0.weight) once bundled" } ?? ""
            let casing: String = switch plan.captions.textCase { case .upper: "UPPER"; case .lower: "lower"; case .asSaid: "as said" }
            return (.captionPick(clipID: runClipID, previous: previous), MakeItRow(id: operation.id, kind: .choice,
                text: "Claude chose \(name) captions, \(casing), \(plan.captions.wordsPerCaption) per line\(font)", undoable: true, change: .captions))
        case .motion(let cue):
            guard let changed = ClipAutopilotMapping.addingMotionCue(cue, to: project) else { return (nil, nil) }
            project = changed
            let peak = String(format: "%.2f", cue.keyframes.map(\.scale).max() ?? 1)
            let start = cue.keyframes.first?.scale ?? 1, end = cue.keyframes.last?.scale ?? 1
            let title = start > end ? "Zoom out from \(peak)×" : start < end ? "Zoom in to \(peak)×" : "Zoom to \(peak)×"
            return (.motion(added: cue), MakeItRow(id: operation.id, text: title,
                detail: operation.reason, play: max(0, cue.sourceStart - 1), undoable: true, change: .motion(cueID: cue.id)))
        case .shareText(let clipID, let text):
            let previous = project.share.captions[clipID]
            project.share.captions[clipID] = text
            return (.share(clipID: clipID, previous: previous), nil)
        case .look(let clipID, let look):
            // The clip's look from the looks file at Claude's amount, with the Fix measured on the clip's sheet frames when
            // Claude asked for it (looks spec §9.6), set by the clip controls' own rule in this same step.
            guard let looks = ClipLookLibrary.app, let preset = looks.look(look.id.rawValue),
                  let before = ClipControlsProject.controls(for: clipID, in: project) else { return (nil, nil) }
            let unavailable = plan.lookWasUnavailable
            let fix = plan.look.fix ? run.frames.flatMap { FrameLightSampling.fix($0.sent.frames, measure: looks.measure) } : nil
            guard let changed = try? ClipControlsProject.settingLookPreset(id: preset.id, amount: look.amount, fix: fix, clipId: clipID,
                                                                           in: project, looks: looks),
                  let after = ClipControlsProject.controls(for: clipID, in: changed) else { return (nil, nil) }
            let applied = after.colorState != before.colorState
            guard applied || unavailable || showOriginalLook || preset.id != ClipLook.original.rawValue else { return (nil, nil) }
            project = changed
            // Picture's Claude line and ✦ tiles hold the pick for the session (looks spec §9.6).
            if !unavailable { (recordLookPick ?? { self.looks.picks[clipID] = $0 })(ClipLookPick(look: look, fix: fix)) }
            let fixLine = fix.map(\.summary).flatMap { $0.isEmpty ? nil : "Fix: " + $0 }
            return (applied ? .look(clipID: clipID, previous: before.colorState) : nil,
                    MakeItRow(id: operation.id, kind: .choice,
                              text: unavailable ? "Claude's look wasn't available; kept as filmed" : "Claude chose " + Self.makeItLookName(preset, amount: look.amount),
                              detail: [look.reason, fixLine].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · "),
                              play: clipPlay(clipID, in: project), undoable: applied, change: .look,
                              options: Self.makeItLookOptions(after, alternatives: plan.look.alternatives, looks: looks)))
        case .speed(let clipID, let speed):
            // The whole clip's speed, pitch kept (design.md §6.9), normalised as the Clip section's slider is.
            guard let previous = ClipControlsProject.controls(for: clipID, in: project)?.speed,
                  let changed = try? ClipControlsProject.settingSpeed(speed.rate, clipId: clipID, in: project),
                  let rate = ClipControlsProject.controls(for: clipID, in: changed)?.speed, rate != 1 || previous != 1 else { return (nil, nil) }
            project = changed
            let applied = previous != rate
            return (applied ? .speed(clipID: clipID, previous: previous) : nil,
                    MakeItRow(id: operation.id, kind: .choice, text: "Claude chose \(ProjectClipControls.speedLabel(rate)) speed", detail: speed.reason,
                              play: clipPlay(clipID, in: project), undoable: applied, change: .speed, options: Self.makeItSpeedOptions(except: rate)))
        case .hook(let clipID, let text):
            // The hook as the clip's title card over its first ~2 s (design.md §6.7), replacing a card an earlier run made.
            let previous = ClipHookTitle.existing(clipID: clipID, in: project)
            guard let card = ClipHookTitle.effect(hook: text, clipID: clipID, in: project),
                  let changed = try? ClipEffects.adding([card], to: project) else { return (nil, nil) }
            project = changed
            return (.effect(id: card.id, previous: previous),
                    MakeItRow(id: operation.id, kind: .choice, text: Self.makeItHookRowText(card.text ?? text, chosenBy: "Claude"),
                              detail: Self.makeItHookDetail, play: clipPlay(clipID, in: project), undoable: true, change: .hook))
        case .rewrite, .music, .asset, .coverTitle, .timeline:
            return nil
        case .savedMusic(let clipID, let trackID, let shape):
            var operation = operation
            guard var track = availableMakeItTrack(trackID, series: run.seriesMusic, retained: run.paidMusic) else { return (nil, nil) }
            if clipID != track.clipId || plan.kind != .stretch {
                track.segments = nil
                operation = .init(id: operation.id, decision: operation.decision,
                                  action: .savedMusic(clipID: clipID, trackID: trackID, shape: shape?.wholeBed), reason: operation.reason)
            }
            guard makeItStyle.music || plan.kind == .showreel,
                  let changed = try? ClipAutopilotMapping.apply([operation], to: project, savedTracks: [track]).project,
                  let entry = MusicProject.entry(for: clipID, in: changed), changed != project else { return (nil, nil) }
            let previous = MusicProject.entry(for: clipID, in: project)
            project = changed
            return (.reusedMusic(added: entry, previous: previous), MakeItRow(id: operation.id, text: "Reused music: \(entry.title)", undoable: true))
        case .effect(let effect):
            let previous = project.clipEffects.first { $0.id == effect.id }
            guard let changed = try? ClipEffects.adding([effect], to: project) else { return (nil, nil) }
            project = changed
            let name = Self.rowTitle(operation)
            return (.effect(id: effect.id, previous: previous),
                    MakeItRow(id: operation.id, text: effect.text.map { "\(name): \($0)" } ?? name, detail: operation.reason,
                              play: max(0, effect.start - 0.5), undoable: true))
        case .stretch, .translateCaptions, .musicDucking:
            return (nil, nil)
        case .footage(let entry):
            let previous = project.media.footage.first { $0.id == entry.id }
            guard project.media.setFootage(entry) else { return (nil, nil) }
            let label = switch entry.kind { case .bRoll: "B-roll"; case .screenshot: "Screenshot"; case .videoStack: "Two-video stack" }
            return (.footage(id: entry.id, previous: previous), MakeItRow(id: operation.id, text: label,
                    detail: operation.reason, play: max(0, entry.start - 0.5), undoable: true))
        }
    }

    /// ▶ on a clip-wide decision: just before the clip starts.
    func clipPlay(_ clipID: String, in project: Project) -> Double? {
        ClipControlsProject.sourceSpan(of: clipID, in: project).map { max(0, $0.lowerBound - 0.5) }
    }

    /// The clip's rendered length: the edited length divided by its speed, as the export renders it (design.md §6.9).
    /// The open clip's edited length is its render timeline's, which counts voiced rewrites at their takes' length.
    func makeItRenderedSeconds(_ clipID: String) -> Double {
        guard let clip = project.edits.clips.first(where: { $0.id == clipID }) else { return 0 }
        let speed = ClipControlsProject.controls(for: clipID, in: project)?.speed ?? 1
        let timeline = (renderedActiveClipID == clipID ? renderTimeline : nil) ?? (try? RenderCallerInputs.timeline(project: project, clipID: clipID))
        guard let timeline else { return ClipSpeedTiming(speed: speed).rendered(editedDuration(clip)) }
        return ClipSpeedTiming(speed: speed, timeline: timeline, effects: ClipEffects.rendered(in: project, clipID: clipID)).rendered(timeline.duration)
    }

    private func pausePlay(_ id: String?, in project: Project) -> Double? {
        guard let id, let pause = pauseIndex[id] else { return nil }
        return max(0, pause.start - 1.5)
    }

    private func editedSeconds(of clipID: String, in project: Project) -> Double {
        project.edits.clips.first { $0.id == clipID }.map { editedDuration($0) } ?? 0
    }

    private func voiceStep(_ operation: ClipAutopilotOperation, range: ClosedRange<Int>, text: String, run: MakeItRun,
                           services: MakeItServices, allowed: Bool) async -> MakeItRow {
        let play = words[safe: range.lowerBound].map { max(0, $0.start - 1) }
        var row = MakeItRow(id: operation.id, text: "Rewrote “\(text)”", detail: operation.reason, play: play, change: .phrase(range))
        guard allowed else { row.kind = .note; row.text = "Claude suggests “\(text)”"; row.detail = "This clip style keeps your words."; return row }
        let inputs = makeItVoiceInputs(.selection(range), clipID: run.clipID)
        if let saved = run.paidPhrases[range]?[text], saved.inputs == inputs,
           case .voiced(let segments) = saved.outcome.result, restoreMakeItVoice(segments, clipID: run.clipID) {
            run.inverses[operation.id] = .voice(segments: segments)
            run.voiceSpent += saved.outcome.spent
            row.undoable = true
            row.text = "Reused your voice for “\(text)”"
            return row
        }
        if run.budget?.paidAllowed == false {
            row.kind = .note; row.text = "Claude suggests “\(text)”"
            row.detail = "Spend is $0 per video, so your words stay. Change voices it in Rewrite."
            return row
        }
        func voice() async -> MakeItRewriteOutcome {
            let allowance = run.remaining
            guard let spend = run.reserveSpend(allowance ?? 0) else { return .init(result: .overCap(nextUSD: allowance)) }
            defer { spend.release() }
            var observed: Decimal = 0
            let outcome = await services.voice(MakeItRewriteRequest(range: range, text: text, clipID: run.clipID, budget: allowance,
                purchaseSaved: { amount in
                    observed += amount
                    spend.capture(amount)
                    run.voiceSpent += amount
                }), self)
            let unreported = max(0, outcome.spent - observed)
            spend.settle(unreported)
            run.voiceSpent += unreported
            return outcome
        }
        var outcome = await voice()
        // Claude mode stops at the video's cap and asks for exactly the shortfall; Continue voices it, Stop keeps the words.
        while case .overCap(let next?) = outcome.result, let budget = run.budget, !makeItStopped(run) {
            let shortfall = next - budget.remaining
            guard shortfall > 0, await makeItWaitAtCap(run, budget: budget, shortfall: shortfall), !makeItStopped(run) else { break }
            outcome = await voice()
        }
        switch outcome.result {
        case .voiced(let segments):
            if outcome.spent > 0, !segments.isEmpty {
                run.paidPhrases[range, default: [:]][text] = MakeItPaidVoice(inputs: inputs, outcome: outcome)
            }
            run.inverses[operation.id] = .voice(segments: segments)
            row.undoable = true
            row.text = "Voiced “\(text)” in your voice"
            if !outcome.joinNotes.isEmpty { row.detail = "Join may sound slightly louder · ▶" }
            if outcome.keptAsRecorded > 0 {
                let kept = outcome.keptAsRecorded == 1 ? "1 phrase kept as recorded" : "\(outcome.keptAsRecorded) phrases kept as recorded"
                row.detail = kept + ": it doesn't sound like your voice there."
            }
        case .overCap(let next):
            row.kind = .note
            row.text = "Kept your words for “\(text)”"
            let price = next.map(Self.makeItDollars) ?? "price unknown"
            row.detail = run.budget == nil ? "The next take (\(price)) would pass this click's cap. Your paid takes stay in Rewrite."
                : "The next take (\(price)) would pass this video's cap. Your paid takes stay in Rewrite."
        case .needsYou(let reason):
            row.kind = .note
            row.text = "“\(text)” needs you"
            row.detail = reason
        case .unavailable(let reason):
            row.kind = .note
            row.text = "Claude suggests “\(text)”"
            row.detail = reason
        case .keptAsRecorded(let reason):
            row.kind = .note
            row.text = "Kept your words for “\(text)”"
            row.detail = reason
        }
        return row
    }

    func makeItVoiceInputs(_ scope: RewriteScope, clipID: String) -> VoiceTakeIdentity {
        var inputs = project.voiceTakeIdentity(scope: scope, enclosingClipID: clipID)
        inputs.inputs.voiceLab.segments.removeAll { !$0.enabled }
        inputs.inputs.edits.clips = project.edits.clips.filter { $0.id == clipID }.map { clip in
            ClipRange(id: clip.id, startWordId: clip.startWordId, endWordId: clip.endWordId, parts: clip.parts, kind: clip.kind)
        }
        return inputs
    }

    func restoreMakeItVoice(_ ids: [String], clipID: String, wholeClip: WholeClipRevoiceRecord? = nil) -> Bool {
        let segments = ids.compactMap { id in project.voiceLab.segments.first { $0.id == id && !$0.enabled } }
        guard !segments.isEmpty, segments.count == ids.count else { return false }
        let root = app.locations.root.appendingPathComponent("VoiceLab", isDirectory: true)
        func exists(_ file: String?) -> Bool {
            file.map { FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) } == true
        }
        for segment in segments {
            guard exists(project.voiceLab.assets?.first { $0.id == segment.audio.assetId }?.file) else { return false }
            if let video = segment.candidates[safe: segment.selectedCandidateIndex]?.recipe?.video.assetId,
               !exists(project.voiceLab.videoAssets?.first { $0.id == video }?.file) { return false }
        }
        var next = project
        if let wholeClip { next.voiceLab.wholeClipRevoices = (next.voiceLab.wholeClipRevoices ?? []) + [wholeClip] }
        for index in next.voiceLab.segments.indices where ids.contains(next.voiceLab.segments[index].id) {
            next.voiceLab.segments[index].enabled = true
        }
        let restored = next.voiceLab.segments.filter { ids.contains($0.id) }
        guard (try? VoiceLabProject.validate(next, scope: .clip(clipID), accepting: restored)) != nil else { return false }
        replace(next, name: "Reuse paid voice")
        return true
    }

    private func musicStep(_ pick: ClipAutopilotPlan.Music?, run: MakeItRun) async -> MakeItRow? {
        let clipID = run.clipID, projectID = project.id
        var active: Bool { !makeItStopped(run) && (makeItStyle.music || run.plan?.kind == .showreel) && project.id == projectID && canEditForMakeIt(clipID) }
        var kept: MakeItRow? {
            MusicProject.entry(for: clipID, in: project).map { MakeItRow(id: "music", kind: .note, text: "Kept music “\($0.title)”", change: .music) }
        }
        if let kept { return kept }
        func note(_ detail: String) -> MakeItRow { MakeItRow(id: "music", kind: .note, text: "No music added", detail: detail + " Change to choose a track.", change: .music) }
        let cueKey = pick.map { [$0.mood, $0.prompt].map { $0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: "\n") }
        let series = run.seriesMusic
        let mood = pick.map { MakeItSeriesMusic.key($0.mood) }
        func place(_ track: ProjectMusic, reused: Bool = false) throws -> MakeItRow? {
            guard active else { return nil }
            if let kept { return kept }
            var entry = track
            entry.clipId = clipID
            if let pick { entry.gainDb = ((-pick.underVoiceDb).clamped(to: ProjectMusic.gainRange) * 2).rounded() / 2 }
            if var shape = pick?.timelineShape {
                if run.plan?.kind == .story || run.plan?.kind == .showreel
                    || (series != nil && entry.asset.durationSeconds < makeItRenderedSeconds(clipID)) {
                    shape = shape.wholeBed
                }
                if let shaped = try? shape.placing(entry, in: project, clipID: clipID) { entry = shaped }
            }
            entry = MusicProject.unique(entry, in: project)
            replace(try MusicProject.setting(entry, clipId: clipID, in: project), name: "Add music")
            run.inverses["music"] = .music(added: entry)
            if let mood { series?.remember(track, mood: mood) }
            if entry.source == .generated, let cueKey {
                run.paidMusic.removeAll { $0.id == entry.id }
                run.paidMusic.append(entry)
                run.paidCues[cueKey] = entry
            }
            let detail = [pick?.reason, "\(Int(-entry.gainDb.rounded())) dB under your voice"].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            let title = reused ? "Reused music: \(entry.title)" : "Claude chose music “\(entry.title)”" + (entry.source == .generated ? " (generated)" : "")
            return MakeItRow(id: "music", kind: .choice, text: title, detail: detail, undoable: true, change: .music)
        }
        if let mood, let track = series?.beds[mood] { return try? place(track, reused: true) }
        if let cueKey, let track = run.paidCues[cueKey], run.paidMusic.contains(where: { $0.asset == track.asset }) {
            return try? place(track, reused: true)
        }
        guard let services = musicPanel.services ?? (document.demo ? nil : defaultMusicServices()) else {
            return note("Music sources are unavailable, so Eleven Music wasn't requested.")
        }
        let brief = MusicBrief(mood: pick?.mood ?? "soft instrumental background", prompt: pick?.prompt ?? "", reason: pick?.reason)
        let suggestions = await services.suggest(brief, makeItRenderedSeconds(clipID))
        guard active else { return nil }
        if let kept { return kept }
        let keywords = brief.keywords
        let folder = MusicLibraryFolder.files(in: services.folder()).sorted {
            keywords.intersection($0.tags).count > keywords.intersection($1.tags).count
        }
        var attempted = Set<String>()
        func use(_ candidate: MusicCandidate, spend: MakeItRun.Spend? = nil) async throws -> MakeItRow? {
            let entry = try await services.importTrack(candidate, projectId: projectID, clipId: clipID, dataRoot: app.locations.root, mood: pick?.mood) {
                await spend?.settle(candidate.estimate?.usd ?? 0)
            }
            if let price = candidate.estimate?.usd, candidate.source == .generated { run.assetPrices["music"] = price }
            return try place(entry)
        }
        let free = suggestions.candidates.filter { $0.source != .generated }
        var freeProblem = suggestions.notes[.library] ?? "No usable free track was found."
        for candidate in free + folder where attempted.insert(candidate.id).inserted {
            guard active else { return nil }
            if let kept { return kept }
            do { return try await use(candidate) }
            catch {
                freeProblem = "The free track couldn't be added: " + UserMessages.message(error)
                Task { await app.logFailure(error, context: .makeIt) }
            }
        }
        guard active else { return nil }
        if let kept { return kept }
        func noTrack(_ reason: String? = nil) -> MakeItRow {
            note([freeProblem, suggestions.notes[.generated], reason].compactMap { $0 }.joined(separator: " "))
        }
        guard pick != nil else { return noTrack("The plan had no music cue, so only free tracks were tried.") }
        guard makeItStyle.generatedMusic else { return noTrack("This clip style allows free music only.") }
        guard run.budget?.paidAllowed != false else { return noTrack("The video's $0 cap rules out generated music.") }
        guard free.isEmpty else { return noTrack("A failed free suggestion doesn't trigger paid generation.") }
        guard let made = suggestions.candidates.first(where: { $0.source == .generated }), let usd = made.estimate?.usd else {
            return noTrack(suggestions.notes[.generated] == nil ? "Eleven Music didn't offer a priced track." : nil)
        }
        guard let remaining = run.remaining else { return noTrack("This click didn't approve a price for generated music.") }
        if let series, let mood, !series.canGenerate(mood) { return noTrack("No shared generation is available for this mood.") }
        if usd > remaining {
            guard let budget = run.budget, await makeItWaitAtCap(run, budget: budget, shortfall: usd - budget.remaining), usd <= budget.remaining else {
                return active ? noTrack("A generated track would pass this click's cap.") : nil
            }
        }
        guard active else { return nil }
        if let kept { return kept }
        guard let spend = run.reserveSpend(usd) else { return noTrack("A generated track would pass this click's cap.") }
        defer { spend.release() }
        if let mood { series?.attempted.insert(mood) }
        do { return try await use(made, spend: spend) }
        catch {
            Task { await app.logFailure(error, context: .makeIt) }
            return note("Eleven Music couldn't add the track: " + UserMessages.message(error))
        }
    }

    /// Claude mode at the cap: the run waits for Continue (exactly `shortfall`) or Stop. The creator's edits meanwhile are
    /// their own undo steps, not the run's.
    private func makeItWaitAtCap(_ run: MakeItRun, budget: MakeItBudget, shortfall: Decimal) async -> Bool {
        guard run.priorPlan == nil, budget.paidAllowed, shortfall > 0 else { return false }
        run.line("Needs about \(Self.makeItDollars(shortfall)) more…")
        let owned = undoGroup?.ownsEdits
        undoGroup?.ownsEdits = false
        let approved = await budget.ask(shortfall)
        if let owned { undoGroup?.ownsEdits = owned }
        return approved
    }

    // MARK: The review's actions

    func makeItIllustrationSuggestions(_ run: MakeItRun) -> [EditorialIllustrationSuggestion] {
        guard run.phase == .ready, makeIt.run(for: run.clipID) === run, contextDemoUnavailableReason == nil else { return [] }
        _ = projectRevision
        return EditorialIllustrationSuggestions.current(run.illustrationSuggestions, in: project, clipID: run.clipID)
    }

    func reviewMakeItIllustration(_ suggestion: EditorialIllustrationSuggestion, in run: MakeItRun) {
        guard panelTask?.confirm == nil else { return }
        endCorrection()
        guard makeItIllustrationSuggestions(run).contains(suggestion), setScope(run.clipID) else {
            announce("That illustration suggestion no longer matches this clip. Your media and edits are safe.")
            return
        }
        selectedPauseIDs = []
        selectedWordIDs = suggestion.wordIDs
        openGeneratedIllustrationReview()
    }

    /// ▶: jumps to the decision and plays.
    func makeItPlay(_ row: MakeItRow) {
        guard playbackRecordingHold == nil, let time = row.play else { return }
        seek(source: time)
        preview.play(); isPlaying = preview.isPlaying
    }

    /// Undo on one row: takes back that decision only, as its own undo step.
    func makeItUndo(_ rowID: String, in run: MakeItRun) {
        if rowID == Self.makeItToneRowID { makeItRemoveTone(run, chose: false); return }
        guard let inverse = run.inverses[rowID], let index = run.rows.firstIndex(where: { $0.id == rowID }), !run.rows[index].undone else { return }
        let name = "Undo " + makeItRowText(run.rows[index], run: run)
        // The post text keeps the hook the card last showed.
        if run.rows[index].change == .hook { run.hook = makeItHook(run) }
        guard undoInverse(inverse, clipID: run.clipID, name: name) else { return }
        run.rows[index].undone = true
        run.inverses[rowID] = nil
        run.seconds = makeItRenderedSeconds(run.clipID)
        announce("Undone.")
    }

    /// Undo all: every decision still applied, taken back as one undo step.
    func makeItUndoAll(_ run: MakeItRun) {
        guard !run.running else { return }
        let ids = run.rows.filter { !$0.undone && run.inverses[$0.id] != nil }.map(\.id)
        beginUndoGroup("Undo Make it postable")
        undoGroup?.ownsEdits = true
        takeBackMakeIt(run, rows: ids)
        endUndoGroup()
        makeIt.forget(run.clipID)
        announce("Make it postable undone.")
    }

    /// Takes back every decision of `run` still applied, inside the caller's undo group.
    func takeBackMakeIt(_ run: MakeItRun, rows: [String]? = nil) {
        let ids = rows ?? makeItAppliedRows(run)
        for id in ids.reversed() { makeItUndo(id, in: run) }
        // Inverses without a row (the post text) go too.
        for (id, inverse) in run.inverses { _ = undoInverse(inverse, clipID: run.clipID, name: "Undo Make it postable"); run.inverses[id] = nil }
    }

    private func makeItAppliedRows(_ run: MakeItRun) -> [String] {
        run.rows.filter { !$0.undone && run.inverses[$0.id] != nil }.map(\.id)
    }

    func makeItPostUndoRenderInputs(_ run: MakeItRun) -> Project {
        let rows = makeItAppliedRows(run)
        let rowIDs = Set(rows)
        let undoOrder = Array(rows.reversed()) + run.inverses.keys.filter { !rowIDs.contains($0) }
        var snapshot = project
        for id in undoOrder {
            guard let inverse = run.inverses[id] else { continue }
            if case .edits(let commands) = inverse, var state = editState(in: snapshot) {
                let keeps = state.keptPauseIds
                for command in commands {
                    state = EditReducer.reduce(state, command: command, aiResults: snapshot.ai.results)
                }
                state.keptPauseIds = keeps
                snapshot.edits = state.projectEdits
            } else if let next = undoMakeItRenderChange(inverse, clipID: run.clipID, in: snapshot) {
                snapshot = next
            }
        }
        return snapshot
    }

    private func undoMakeItRenderChange(_ inverse: MakeItInverse, clipID: String, in project: Project) -> Project? {
        switch inverse {
        case .wholeClip(let record):
            return removingWholeClip(record, from: project)
        case .voice(let segments):
            var next = project
            let output = VoiceLabOutputScope.clip(clipID)
            for id in segments { next = (try? VoiceLabEditCommand.setEnabled(segmentID: id, enabled: false).applying(to: next, outputScope: output)) ?? next }
            return next
        case .leadIn(let clipID, let previous):
            return ClipPicture.settingLeadIn(previous, clipID: clipID, in: project)
        default: return nil
        }
    }

    private func undoInverse(_ inverse: MakeItInverse, clipID: String, name: String) -> Bool {
        switch inverse {
        case .edits(let commands): return apply(commands, name: name, keepingPauseKeeps: true)
        case .captionPick(let clipID, let previous):
            guard var style = project.clipStyle else { return false }
            style.captionPicks[clipID] = previous
            var next = project; next.clipStyle = style; replace(next, name: name); return true
        case .motion(let added):
            guard let current = project.motionCues.first(where: { $0.id == added.id }) else { return true }
            guard current == added else { announce("This cue was edited. Your motion changes are safe."); return false }
            let kept = project.motionCues.filter { $0 != added }
            guard let next = try? ContextDemoProject.settingMotionCues(kept, in: project) else { return false }
            replace(next, name: name); return true
        case .share(let clipID, let previous):
            var next = project; next.share.captions[clipID] = previous; replace(next, name: name); return true
        case .music(let added):
            guard MusicProject.entry(for: added.clipId, in: project) == added else { return true }
            guard let next = try? MusicProject.setting(nil, clipId: added.clipId, in: project) else { return false }
            replace(next, name: name); return true
        case .reusedMusic(let added, let previous):
            guard MusicProject.entry(for: added.clipId, in: project) == added else { return true }
            guard let next = try? MusicProject.setting(previous, clipId: added.clipId, in: project) else { return false }
            replace(next, name: name); return true
        case .wholeClip, .voice:
            guard let next = undoMakeItRenderChange(inverse, clipID: clipID, in: project), next != project else { return false }
            replace(next, name: name); return true
        case .leadIn:
            guard let next = undoMakeItRenderChange(inverse, clipID: clipID, in: project) else { return false }
            if next != project { replace(next, name: name) }
            return true
        case .look(let clipID, let previous):
            guard let next = try? ClipControlsProject.settingColorState(previous, clipId: clipID, in: project) else { return false }
            if next != project { replace(next, name: name) }
            return true
        case .speed(let clipID, let previous):
            guard let next = try? ClipControlsProject.settingSpeed(previous, clipId: clipID, in: project) else { return false }
            if next != project { replace(next, name: name) }
            return true
        case .effect(let id, let previous):
            let next = previous.flatMap { try? ClipEffects.adding([$0], to: project) } ?? (try? ClipEffects.removing([id], from: project))
            guard let next else { return false }
            if next != project { replace(next, name: name) }
            return true
        case .footage(let id, let previous):
            var next = project
            next.media.footage.removeAll { $0.id == id }
            if let previous, !next.media.setFootage(previous) { return false }
            if next != project { replace(next, name: name) }
            return true
        case .reframe(let clipID, let previous, let parts):
            let restored = parts.isEmpty ? ClipPicture.settingControls(clipID, in: project, { $0.reframe = previous }) :
                ClipPicture.restorePartCrops(parts, clipID: clipID, in: project)
            guard let next = restored else { return false }
            if next != project { replace(next, name: name) }
            return true
        case .cover(let clipID, let previous, let previousTitle):
            guard let next = ClipPicture.settingControls(clipID, in: project, { $0.coverSeconds = previous; $0.coverTitle = previousTitle }) else { return false }
            if next != project { replace(next, name: name) }
            return true
        }
    }

    /// Change: opens the section that owns the decision.
    func makeItChange(_ change: MakeItChange, run: MakeItRun) {
        switch change {
        case .captions: _ = setScope(run.clipID); onShowPanelJob?(.captions)
        case .music:
            guard setScope(run.clipID) else { return }
            musicPanel.setDirections(run.plan?.musicBrowserBriefs ?? [], model: self)
            onShowPanelJob?(.music)
        case .motion(let cueID):
            guard makeIt.run(for: run.clipID) === run,
                  run.rows.contains(where: { $0.change == change && !$0.undone }),
                  project.motionCues.contains(where: { $0.id == cueID && $0.clipID == run.clipID }),
                  panelTask?.confirm == nil, setScope(run.clipID), let draft = motionCueDraft(id: cueID) else { return }
            if let reason = motionCueValidation(draft) { announce(reason); return }
            openMotionCueJob(id: cueID, in: app.shell)
        case .rename: onRenameClip?(run.clipID)
        case .post: copyMakeItPostText(run)
        case .hook:
            guard let row = run.rows.first(where: { $0.change == .hook }) else { return }
            run.openChoice = run.openChoice == row.id ? nil : row.id
        case .phrase(let range):
            // The open Rewrite of these words shows on the run's clip, also from another tab (a whole clip kept for the
            // creator); it is never sent again from here.
            if let open = openRewrite, open.isOpen, open.rewriteScope == .selection(range) {
                if rewrite !== open { _ = setScope(open.project.edits.activeClipId) }
                onShowPanelJob?(.rewrite); return
            }
            _ = setScope(run.clipID)
            runRewrite(scope: .selection(range))
        case .question(let index): run.openQuestion = run.openQuestion == index ? nil : index
        case .wholeClip: makeItRevoiceOffered(run)
        case .look, .speed, .tone, .cover:
            guard let row = run.rows.first(where: { $0.change == change }) else { return }
            run.openChoice = run.openChoice == row.id ? nil : row.id
        case .screens: run.openChoice = run.openChoice == Self.makeItScreensID ? nil : Self.makeItScreensID
        case .screen(let id): makeItToggleScreen(id, run: run)
        }
    }

    /// A chip on the look or speed row: applies that look, amount or speed to the clip at once, as one undo step
    /// (`apply(look:)`, `setSpeed`), and the row names the creator's choice. The row's Undo still goes back to the clip
    /// before the run. "All looks in Picture ›" opens the Picture panel instead.
    func makeItChoose(_ option: String, rowID: String, run: MakeItRun) {
        guard !run.running, let index = run.rows.firstIndex(where: { $0.id == rowID }), !run.rows[index].undone,
              let controls = ClipControlsProject.controls(for: run.clipID, in: project) else { return }
        switch run.rows[index].change {
        case .look:
            if option == Self.makeItAllLooks {
                run.openChoice = nil
                self.looks.scrollTarget = ClipLookLibrary.app?.match(controls)?.look.id
                app.shell.choosePanelJob(.picture, for: self)
                return
            }
            guard let looks = ClipLookLibrary.app,
                  let choice = Self.makeItLookChoice(option, controls: controls, alternatives: run.plan?.look.alternatives ?? [], looks: looks),
                  apply(look: ClipAutopilotPlan.Look(id: .init(rawValue: choice.look.id), amount: choice.amount), clipID: run.clipID),
                  let after = ClipControlsProject.controls(for: run.clipID, in: project) else { return }
            if run.inverses[rowID] == nil { run.inverses[rowID] = .look(clipID: run.clipID, previous: controls.colorState) }
            run.rows[index].text = "You chose " + Self.makeItLookName(choice.look, amount: choice.amount)
            run.rows[index].options = Self.makeItLookOptions(after, alternatives: run.plan?.look.alternatives ?? [], looks: looks)
        case .speed:
            guard let rate = ProjectClipControls.speedPresets.first(where: { ProjectClipControls.speedLabel($0) == option }),
                  setSpeed(rate, clipID: run.clipID) else { return }
            if run.inverses[rowID] == nil { run.inverses[rowID] = .speed(clipID: run.clipID, previous: controls.speed) }
            run.rows[index].text = "You chose \(option) speed"
            run.rows[index].options = Self.makeItSpeedOptions(except: rate)
            run.seconds = makeItRenderedSeconds(run.clipID)
        default: return
        }
        run.rows[index].undoable = true
        run.rows[index].detail = ""
        run.openChoice = nil
    }

    /// The hook row's Change, committed from its inline field: the card's text becomes `text` as one undo step
    /// ("Change hook"), the row reads "You chose the hook …", and the post text carries the new hook. The row's Undo still
    /// removes the card.
    func makeItSetHook(_ text: String, rowID: String, run: MakeItRun) {
        guard !run.running, let index = run.rows.firstIndex(where: { $0.id == rowID }), run.rows[index].change == .hook,
              !run.rows[index].undone, case .effect(let id, _)? = run.inverses[rowID], let hook = ClipHookTitle.text(text),
              var card = project.clipEffects.first(where: { $0.id == id }) else { return }
        run.openChoice = nil
        guard card.text != hook else { return }
        card.text = hook
        guard let next = try? ClipEffects.adding([card], to: project) else { return }
        replace(next, name: "Change hook")
        run.hook = hook
        announce("Hook changed.")
    }

    static func makeItHookRowText(_ hook: String, chosenBy who: String) -> String { "\(who) chose the hook “\(hook)”" }

    /// The hook's title card as the project has it now: after the row's Change, Ask Claude's Adjust, the timeline, or an
    /// undo. Nil once the row's Undo removed it.
    func makeItHookCard(_ run: MakeItRun) -> ClipEffect? {
        guard let row = run.rows.first(where: { $0.change == .hook }), !row.undone, case .effect(let id, _)? = run.inverses[row.id] else { return nil }
        return project.clipEffects.first { $0.id == id }
    }

    /// The hook as the clip shows it: the card's text, else (the card removed) the last hook, which the post text keeps.
    func makeItHook(_ run: MakeItRun) -> String { makeItHookCard(run)?.text ?? run.hook }

    /// A row's text as the review shows it. The hook row reads the card, not the run's stored hook: "Claude chose the hook
    /// “…”" while it says what Claude wrote, else "You chose the hook “…”".
    func makeItRowText(_ row: MakeItRow, run: MakeItRun) -> String {
        guard row.change == .hook, !row.undone, let text = makeItHookCard(run)?.text else { return row.text }
        let claude = run.plan.flatMap { ClipHookTitle.text($0.hook) }
        return Self.makeItHookRowText(text, chosenBy: text == claude ? "Claude" : "You")
    }

    /// A press on a hook's title card in the timeline's E1 lane: its review opens with the hook's field, inline. False when
    /// no finished run made that card.
    @discardableResult func makeItEditHook(effectID: String) -> Bool {
        guard let run = makeIt.runs.values.first(where: { !$0.running && makeItHookCard($0)?.id == effectID }),
              let row = run.rows.first(where: { $0.change == .hook }) else { return false }
        makeIt.shownClipID = run.clipID
        run.openChoice = row.id
        app.shell.choosePanelJob(.makeIt, for: self)
        return true
    }
    static let makeItHookDetail = "Title card for the first 2 s · the post text keeps it"

    /// The post text as it is copied and shown: the hook as the card says it now first, unless the post already says it,
    /// then the plan's post text with its music credit.
    func makeItPostCopy(_ run: MakeItRun) -> String {
        let hook = makeItHook(run).trimmingCharacters(in: .whitespacesAndNewlines)
        let post = MusicCredits.postText(project.share.captions[run.clipID] ?? run.postText, music: MusicProject.entry(for: run.clipID, in: project))
        let carries = hook.isEmpty || post.range(of: hook, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        return (carries ? [post] : [hook, post]).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// The look row's last chip: it opens the Picture panel, where every look is.
    static let makeItAllLooks = "All looks in Picture ›"
    static let makeItLookAmounts = [50, 70, 85, 100]

    /// "Warm Print at 70%", or the label alone at the whole look and for As filmed.
    static func makeItLookName(_ look: ClipLookPreset, amount: Int) -> String {
        amount >= 100 || look.id == ClipLook.original.rawValue ? look.label : "\(look.label) at \(amount)%"
    }

    /// The look row's Change chips (looks spec §9.6), for the look the clip shows now: Claude's alternatives (✦), up to three
    /// other looks of its category, As filmed, the other amounts of 50, 70, 85 and 100 (not for As filmed), and All looks in
    /// Picture ›.
    static func makeItLookOptions(_ controls: ProjectClipControls, alternatives: [ClipAutopilotPlan.LookPresetID], looks: ClipLookLibrary) -> [String] {
        let current = looks.match(controls)?.look ?? looks.look(ClipLook.original.rawValue)
        let original = ClipLook.original.rawValue
        let suggested = alternatives.compactMap { looks.look($0.rawValue) }.filter { !$0.hidden && $0.id != current?.id }
        let others = looks.visible.filter { look in
            look.category == current?.category && look.id != current?.id && look.id != original && !suggested.contains { $0.id == look.id }
        }
        var options = suggested.map { "✦ " + $0.label } + others.prefix(3).map(\.label)
        if let current, current.id != original {
            if !suggested.contains(where: { $0.id == original }) { options.append(looks.look(original)?.label ?? ClipLook.original.label) }
            let amount = controls.colorGrade?.amount ?? 100
            options += makeItLookAmounts.filter { $0 != amount }.map { "\($0)%" }
        }
        return options + [makeItAllLooks]
    }

    /// The look and amount a Change chip names: an amount keeps the clip's look; Claude's alternative starts at its planner
    /// amount (within the plan's limits), any other look at the whole look, as a hand pick does.
    static func makeItLookChoice(_ option: String, controls: ProjectClipControls, alternatives: [ClipAutopilotPlan.LookPresetID],
                                 looks: ClipLookLibrary) -> (look: ClipLookPreset, amount: Int)? {
        if option.hasSuffix("%"), let amount = Int(option.dropLast()), let current = looks.match(controls)?.look { return (current, amount) }
        let suggested = option.hasPrefix("✦ ")
        let label = suggested ? String(option.dropFirst(2)) : option
        guard let look = looks.visible.first(where: { $0.label == label }) else { return nil }
        guard suggested, alternatives.contains(where: { $0.rawValue == look.id }) else { return (look, 100) }
        return (look, min(look.strength == .strong ? 85 : 100, max(40, look.plannerAmount)))
    }

    /// The VoiceOver label of a look chip.
    static func makeItLookChipLabel(_ option: String) -> String {
        if option == makeItAllLooks { return "Show all looks in Picture" }
        if option.hasSuffix("%") { return "Set the look's amount to \(option)" }
        return "Use the \(option.replacingOccurrences(of: "✦ ", with: "")) look" + (option.hasPrefix("✦ ") ? ", Claude's alternative" : "")
    }

    /// The speed row's other choices: the Clip section's presets.
    static func makeItSpeedOptions(except rate: Double) -> [String] {
        ProjectClipControls.speedPresets.filter { $0 != rate }.map(ProjectClipControls.speedLabel)
    }


    /// Under the headline: Claude's finished length and anything the plan flags, or a clip longer than the style allows.
    func makeItLengthNotes(_ run: MakeItRun) -> [String] {
        guard let plan = run.plan, !run.running else { return [] }
        var notes: [String] = []
        if plan.seconds > 0 {
            let speed = plan.speed.map { " at " + ProjectClipControls.speedLabel(ProjectClipControls.normalizedSpeed($0.rate)) } ?? ""
            notes.append("Claude's cut: \(durationLabel(plan.seconds)) finished" + speed)
        }
        notes += plan.flags.map { "⚠ " + $0.detail }
        if let limit = makeItStyle.maxSeconds, run.seconds > Double(limit) + 0.5 {
            notes.append("⚠ Longer than this clip style's \(limit) s")
        }
        return notes
    }

    /// A question's other answer: this clip's decisions are taken back and Claude plans it again with that answer.
    func makeItAnswer(_ answer: String, question index: Int, run: MakeItRun) {
        guard let plan = run.plan, plan.questions.indices.contains(index), !run.running else { return }
        let question = plan.questions[index].question
        makeItUndoAll(run)
        makeItNote = "For “\(question)” the creator chose “\(answer)”."
        makeItPostable(run.clipID)
    }

    func copyMakeItPostText(_ run: MakeItRun) {
        let text = makeItPostCopy(run)
        guard !text.isEmpty else { return }
        #if DEBUG
        if let pasteboardOverride { pasteboardOverride(text); run.copied = true; return }
        #endif
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        run.copied = true
        announce("Post text copied.")
    }

    /// Export: one click, in the style's shapes, with the post text (and the music credit) copied beside it.
    func makeItExport(_ run: MakeItRun) {
        guard canMakeItExport(run) else { return }
        let folder = ExportSelection.folder(project.export.folder ?? app.string("export.folder", fallback: "~/Movies/VoxClip"))
        copyMakeItPostText(run)
        beginExport(targets: [.clip(run.clipID)], folder: folder, aspects: makeItStyle.shapes)
    }

    static let seriesColourPendingReason = "Wait for the series colour before exporting."

    func canMakeItExport(_ run: MakeItRun) -> Bool {
        !run.running && !run.seriesColourPending && canExportTarget(.clip(run.clipID)) && mediaExportable && !exporting
    }

    /// The review's headline: "Ready to post · 0:46 · score 8/10".
    func makeItHeadline(_ run: MakeItRun) -> String {
        switch run.phase {
        case .planning: return "Claude is making \(scopeName(run.clipID)) postable…"
        case .applying: return "Applying Claude's decisions…"
        case .stopped: return "Stopped · what was done is kept"
        case .failed: return "Nothing was changed"
        case .ready:
            let score = run.plan.map { " · score \($0.score)/10" } ?? ""
            return "Ready to post · \(durationLabel(run.seconds))" + score
        }
    }

    /// The footer's next step.
    func makeItNextStep(_ run: MakeItRun) -> String {
        switch run.phase {
        case .planning, .applying:
            if run.budget?.needed != nil { return "Next: Continue, or Stop to keep what's done." }
            return "Next: wait, or Stop to keep what's done."
        case .failed: return "Next: try again, or edit the clip yourself."
        case .stopped, .ready:
            if run.seriesColourPending { return "Next: wait for the series colour before exporting." }
            if exporting { return "Next: wait for the export." }
            if !run.exported.isEmpty { return "Next: paste the post text where you post." }
            return "Next: Export. The post text is copied with it."
        }
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

// MARK: - One undo step over a run

/// A run of project changes that undo as one step (`EditorModel.replace`). While `ownsEdits` is false (Make it postable
/// waits for Claude) an edit by the creator closes what the group holds as its own step and goes on as theirs.
@MainActor final class EditorUndoGroup {
    let name: String
    /// The project before the group's first change since it began or last flushed.
    var base: EditorUndoSnapshot?
    var deferredLook: MakeItDeferredLook?
    var ownsEdits = true
    /// An undo or redo landed while it was open.
    var interrupted = false
    init(name: String) { self.name = name }
}

@MainActor final class MakeItDeferredLook {
    let clipID: String
    let before: ClipColorState
    var readyProject: Project?
    var after: ClipColorState?
    var updateReview: (@MainActor (Bool) -> Void)?
    var hasUndoStep = false

    init(clipID: String, before: ClipColorState) { self.clipID = clipID; self.before = before }

    func isActive(in history: MakeItSeriesLookHistory) -> Bool {
        !hasUndoStep || history.active.contains { $0 === self }
    }

    func canReplay(in project: Project) -> Bool { hasColor(before, in: project) }

    func hasColor(_ color: ClipColorState, in project: Project) -> Bool {
        project.edits.clips.contains { $0.id == clipID && ($0.origin == .manual || $0.selected) }
            && ClipControlsProject.controls(for: clipID, in: project)?.colorState == color
    }
}

/// Snapshots taken after a streamed clip's undo step inherit its final colour, but not over a later hand edit.
@MainActor fileprivate final class MakeItSeriesMusic {
    let savedTracks: [String: ProjectMusic]
    let offers: [String: String]
    private var moods: Set<String> = []
    private(set) var beds: [String: ProjectMusic] = [:]
    var attempted: Set<String> = []

    init(project: Project, dataRoot: URL, offerTracks: Bool, stored: [MusicAssetStore.StoredTrack]) {
        let generatedMoods = Dictionary(stored.filter { $0.track.source == .generated }.map { ($0.track.asset.sha256, $0.mood) },
                                        uniquingKeysWith: { first, _ in first })
        let local = (offerTracks ? project.music : []).filter { Self.hasFile($0, dataRoot: dataRoot) }
        savedTracks = Dictionary((local + stored.map(\.track)).map { ($0.id, $0) },
                                 uniquingKeysWith: { first, _ in first })
        offers = savedTracks.mapValues { track in
            let mood = generatedMoods[track.asset.sha256] ?? track.title
            return "\(track.title.prefix(60)) · \(track.asset.durationSeconds) s · Mood: \(mood.prefix(60))"
        }
    }

    private static let moodFillers: Set<String> = ["a", "an", "and", "the", "with"]

    static func key(_ mood: String) -> String {
        let words = mood.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        let meaningful = words.filter { !moodFillers.contains($0) }
        return (meaningful.isEmpty ? words : meaningful).joined(separator: " ")
    }

    static func hasFile(_ track: ProjectMusic, dataRoot: URL) -> Bool {
        var isDirectory: ObjCBool = false
        let path = MusicRenderInput.url(for: track.asset, dataRoot: dataRoot).path
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    static func mood(for plan: ClipAutopilotPlan) -> String? {
        guard plan.savedMusicTrackId == nil else { return nil }
        return (plan.pickedMusic ?? plan.music.first).map { key($0.mood) }
    }

    func collect(_ plans: [ClipAutopilotPlan]) { moods = Set(plans.compactMap(Self.mood(for:))) }

    func canGenerate(_ mood: String) -> Bool { moods.contains(mood) && !attempted.contains(mood) }

    func remember(_ track: ProjectMusic, mood: String) {
        if beds[mood] == nil { beds[mood] = track }
    }
}

@MainActor final class MakeItSeriesLookHistory {
    let id = UUID()
    var active: [MakeItDeferredLook] = []
}

@MainActor struct EditorUndoSnapshot {
    let project: Project
    let seriesID: UUID?
    let looks: [MakeItDeferredLook]
    let pendingLooks: [MakeItDeferredLook]
    let rewriteFinish: RewriteFinishUndo?

    init(project: Project, history: MakeItSeriesLookHistory?, rewriteFinish: RewriteFinishUndo? = nil) {
        self.project = project; seriesID = history?.id; looks = history?.active ?? []
        pendingLooks = looks.filter { $0.after == nil }
        self.rewriteFinish = rewriteFinish
    }

    var resolved: Project {
        var result = project
        for look in pendingLooks {
            guard let after = look.after, look.canReplay(in: result) else { continue }
            result = (try? ClipControlsProject.settingColorState(after, clipId: look.clipID, in: result)) ?? result
        }
        return result
    }
}

extension EditorModel {
    func beginUndoGroup(_ name: String) {
        if let open = undoGroup { flush(open) }
        undoGroup = EditorUndoGroup(name: name)
    }
    /// Registers what the group changed as one step, named for it.
    func endUndoGroup() {
        guard let group = undoGroup else { return }
        flush(group)
        undoGroup = nil
    }
    func flush(_ group: EditorUndoGroup) {
        guard let base = group.base, base.resolved != project else { group.base = nil; return }
        group.base = nil
        // A run ends in a task, outside any event: the step is its own top-level group.
        let opens = undoManager.map { $0.groupingLevel == 0 } ?? false
        if opens { undoManager?.beginUndoGrouping() }
        registerUndo(base, name: group.name)
        if opens { undoManager?.endUndoGrouping() }
        #if DEBUG
        undoSteps += 1
        #endif
    }

    func registerUndo(_ snapshot: EditorUndoSnapshot, name: String, restoresRecordingScope: Bool = false) {
        undoManager?.registerUndo(withTarget: self) { model in
            let redoing = model.undoManager?.isRedoing == true
            if redoing { snapshot.rewriteFinish?.reapply(in: model) }
            else { snapshot.rewriteFinish?.prepareToRestore(in: model, project: snapshot.resolved) }
            model.withRewriteFinish(snapshot.rewriteFinish) {
                model.replace(snapshot.resolved, name: name, restoringSnapshot: true, restoresRecordingScope: restoresRecordingScope)
            }
            if let history = model.seriesLookHistory {
                let restored = snapshot.seriesID == history.id ? snapshot.looks : []
                for look in history.active where !restored.contains(where: { $0 === look }) { look.updateReview?(false) }
                history.active = restored
                for look in restored {
                    if let after = look.after { look.updateReview?(look.hasColor(after, in: model.project)) }
                }
            }
            if !redoing { snapshot.rewriteFinish?.restore(in: model) }
        }
        undoManager?.setActionName(name)
    }
}

// MARK: - The live services

extension MakeItServices {
    /// The app's own: the planner through the chosen AI (an API-key send asks inline first, as every send does), and the
    /// voice through Rewrite's session with automatic takes.
    @MainActor static var live: MakeItServices {
        MakeItServices(
            plan: { request, editor, frames, progress in try await editor.makeItPlanLive(request, frames: frames, progress: progress) },
            voice: { rewrite, editor in await MakeItRewriteDriver(editor: editor, request: rewrite).run() },
            voiceAvailable: { editor in
                guard editor.app.voiceLabRewriteEnabled else { return false }
                return await editor.app.providerKeyStore.hasKey(for: "elevenlabs")
            },
            wholeClipQuote: { request, editor in await liveWholeClipQuote(request, editor: editor) },
            revoiceWholeClip: { request, editor in await liveRevoiceWholeClip(request, editor: editor) },
            framePass: { editor in editor.liveFramePass() },
            frameAI: { editor in await editor.liveFrameAI() }, effectAssets: EditorModel.clipPlanAssets)
    }
}

extension EditorModel {
    /// The planner through the chosen AI, holding the project's AI lease while it runs.
    func makeItPlanLive(_ request: ClipAutopilotRequest, frames: ClipAutopilotFrameSource? = nil,
                        progress: @escaping @Sendable (ClipAutopilotProgress) -> Void) async throws -> ClipAutopilotSeries {
        guard let shared = app.shared, let provider = app.providers.first(where: { $0.id == app.string("llm.connector") }) else {
            throw LLMError.noConnector
        }
        let connector: any LLMConnector = cardPlanConnector.map { $0 as any LLMConnector } ?? app.connector(provider.id)
        let model = app.string("llm.model.\(provider.id)", fallback: provider.defaultModel ?? "")
        guard let lease = llmRuns.acquire() else { throw VoxClipError.providerError("Another AI request on this project is still running. Try again when it finishes.", provider: provider.id) }
        defer { llmRuns.release(lease) }
        let words = request.transcript.words.filter { $0.kind == .word }.count
        if let cardPlanConnector {
            guard cardPlanConnector.isCurrent else { throw CancellationError() }
        } else {
            guard try await app.authorizeConnectorRequest(provider, connector: connector, action: .findClips, wordCount: words,
                                                          confirmation: sendConfirmation, verb: "Make it postable") else { throw CancellationError() }
        }
        let catalog = LLMCatalog(document: try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: shared.root.appendingPathComponent("catalog/llm-providers.json"))))
        let service = ClipAutopilotService(runner: LLMRunner(keys: app.secrets, catalog: catalog, log: app.log), shared: shared)
        // The signed-in CLIs run one process per connector: two more lanes plan a series' clips three at once.
        let lanes: [any LLMConnector] = cardPlanConnector == nil && [ConnectorID.claudeCode, .codex].contains(connector.id)
            ? [app.connector(provider.id), app.connector(provider.id)] : []
        var described = request
        described.footageDescriptions = try await makeItFootageDescriptions(request.footageSources)
        return try await service.plan(described, connector: connector, model: model, lanes: lanes, frames: frames, progress: progress).series
    }
}

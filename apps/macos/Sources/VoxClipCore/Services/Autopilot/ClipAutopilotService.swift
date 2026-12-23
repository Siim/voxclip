import Foundation
import Synchronization

/// A checked plan and where it came from (ai.md §16).
public struct ClipAutopilotResult: Sendable, Equatable {
    /// The ranked clips of a series or of a `clips` request, or the single clip of a clip request.
    public let series: ClipAutopilotSeries
    /// The model that answered the clip plans (the first stage's when no plan came back).
    public let model: String
    /// Whether any send used the connector's fallback model.
    public let usedFallback: Bool
    /// Reply items the shared response parser dropped before validation because their types were wrong, over every send.
    public let droppedItems: Int
    /// Token use over every send, where the connector reports it.
    public let usage: LLMUsage?
    public let promptVersion: Int
    public let promptSHA256: String
    public let skillNotices: [String: String]
    /// The clip request's plan, or the best clip of a series.
    public var plan: ClipAutopilotPlan? { series.plans.first }
}

/// What a running plan is doing, for the progress lines (ai.md §16.3). Sent in order from the service; `clip` indexes the
/// moments of a series or the spans of a `clips` request, and is 0 of 1 for a single clip.
public enum ClipAutopilotProgress: Sendable, Equatable {
    case skillNotice(SkillLibrary.FallbackNotice)
    /// The series' first stage was sent.
    case pickingMoments
    /// The first stage's checked moments, in its rank order; the second stage plans each one.
    case picked([ClipAutopilotMoment])
    case planning(clip: Int, of: Int)
    case waitingForRateLimit(clip: Int, retryInSeconds: Int)
    case checking(clip: Int)
    case planned(clip: Int, of: Int)
    /// That clip's checked plan, sent the moment it is ready and before `planned`, while the other clips are still
    /// planned: Claude mode applies and shows each clip as it comes (ai.md §16.12).
    case ready(clip: Int, of: Int, ClipAutopilotPlan)
    /// That clip's plan failed; the other clips go on.
    case failed(clip: Int, of: Int)
}

/// Supplies a clip's frames just before its plan is sent (ADR-R48, ai.md §19.6): `clip` indexes the spans (0 of 1 for a
/// single clip) and `span` is the clip's transcript span. Each clip asks on its own lane, so one clip's frames never wait
/// for another's plan. Nil sends the clip as text only, as before prompt version 8.
public typealias ClipAutopilotFrameSource = @Sendable (_ clip: Int, _ span: ClosedRange<Int>) async -> ClipAutopilotFrames?

/// The "Make it postable" planner (ai.md §16): asks the selected connector for every decision a postable clip needs and
/// checks the reply item by item. A clip is one send at extra high effort. A series is two stages: the moments worth a clip
/// at high effort over the whole transcript, then each moment's plan at extra high effort with that clip's words only, at
/// most `maxParallelPlans` at once. It never applies, generates or bills anything; the review (`ClipAutopilotMapping`) and
/// the paid steps own that.
public actor ClipAutopilotService {
    /// A clip plan: Claude Code's `--effort xhigh`; other connectors send their highest level below it (`Effort.capped`).
    public static let effort: Effort = .xhigh
    /// The series' first stage, which only picks moments.
    public static let momentsEffort: Effort = .high
    /// Clip plans in flight at once in a series or a `clips` request.
    public static let maxParallelPlans = 3
    public static let connectorRetrySeconds = [2, 8, 30]

    private let runner: LLMRunner
    private let shared: SharedResources
    private let skills: SkillLibrary?
    private let outlineCacheRoot: URL?

    public init(runner: LLMRunner, shared: SharedResources) {
        self.init(runner: runner, shared: shared, skills: nil)
    }

    package init(runner: LLMRunner, shared: SharedResources, data: URL) {
        self.init(runner: runner, shared: shared, skills: SkillLibrary.load(shared: shared.root, data: data))
    }

    init(runner: LLMRunner, shared: SharedResources, skills: SkillLibrary?, outlineCacheRoot: URL? = nil) {
        self.runner = runner; self.shared = shared; self.skills = skills; self.outlineCacheRoot = outlineCacheRoot
    }

    /// The first request a plan sends, built from the shared prompt file: the clip's plan, the series' moments, or the
    /// first span's plan of a `clips` request. Pure apart from reading the shared files.
    public func request(_ input: ClipAutopilotRequest, connector: ConnectorID, frames: ClipAutopilotFrames? = nil) throws -> LLMRequest {
        let resources = try Resources(shared: shared, skills: skills)
        if case .clips(let spans) = input.mode {
            guard let first = spans.first else { throw VoiceLabError.invalidInput }
            return try Self.prepare(input.clip(first), resources: resources, connector: connector,
                                    moment: input.moments.count == spans.count ? Self.briefs(input.moments).first : nil, frames: frames).request
        }
        if input.isSeries, let first = Self.briefs(input.moments).first {
            return try Self.prepare(input.clip(first.moment.startWord...first.moment.endWord), resources: resources,
                                    connector: connector, moment: first, frames: frames).request
        }
        return try Self.prepare(input, resources: resources, connector: connector, frames: input.isSeries ? nil : frames).request
    }

    /// The second stage's requests for a series' checked moments, in their order.
    func requests(_ input: ClipAutopilotRequest, moments: [ClipAutopilotMoment], connector: ConnectorID) throws -> [LLMRequest] {
        let resources = try Resources(shared: shared, skills: skills)
        return try Self.briefs(moments).map { try Self.prepare(input.clip($0.moment.startWord...$0.moment.endWord), resources: resources,
                                                              connector: connector, moment: $0).request }
    }

    /// What the first reply is checked against.
    public func context(_ input: ClipAutopilotRequest) throws -> ClipAutopilotContext {
        let resources = try Resources(shared: shared, skills: skills)
        if case .clips(let spans) = input.mode {
            guard let first = spans.first else { throw VoiceLabError.invalidInput }
            return try Self.prepare(input.clip(first), resources: resources, connector: .claudeCode).context
        }
        return try Self.prepare(input, resources: resources, connector: .claudeCode).context
    }

    /// Plans `input`. `lanes` are extra connectors of the same kind, one per parallel clip plan; each sends one plan at a
    /// time (a CLI connector runs one process at a time). Without lanes the clip plans of a series go one after another.
    /// A clip plan that fails is left out of the series and listed in its repairs; the run fails only when every clip plan
    /// does, or on cancellation.
    public func pickMoments(_ input: ClipAutopilotRequest, connector: any LLMConnector, model: String,
                            skillNotice: (@Sendable (SkillLibrary.FallbackNotice) async -> Void)? = nil) async throws
        -> (result: ClipAutopilotResult, inputSHA256: String) {
        guard input.isSeries, VoiceLabLLMChecks.isValidModel(model) else { throw VoiceLabError.invalidInput }
        var resources = try Resources(shared: shared, skills: skills)
        resources.modelContext = try await resources.catalog.resolvedContextTokens(connector: connector, model: model)
        let prepared = try Self.prepare(input, resources: resources, connector: connector.id)
        var notices: [String: String] = [:]
        for notice in prepared.skillNotices where notices[notice.name] == nil {
            notices[notice.name] = notice.text
            await skillNotice?(notice)
        }
        let (reply, replies) = try await sendMoments(prepared, lane: Lane(runner: runner, connector: connector), model: model, catalog: resources.catalog)
        let (moments, repairs) = ClipAutopilotValidator.moments(reply.object, context: prepared.context)
        let series = ClipAutopilotSeries(plans: [], moments: moments, repairs: repairs)
        return (Self.result(series, replies: replies, model: reply.model, resources: resources, notices: notices),
                AIHash.sha256(prepared.request.cachedBlock ?? ""))
    }

    /// `frames` gives each clip plan its frames when it is about to be sent (never the series' moments stage).
    public func plan(_ input: ClipAutopilotRequest, connector: any LLMConnector, model: String, lanes: [any LLMConnector] = [],
                     frames: ClipAutopilotFrameSource? = nil,
                     progress: (@Sendable (ClipAutopilotProgress) -> Void)? = nil) async throws -> ClipAutopilotResult {
        guard VoiceLabLLMChecks.isValidModel(model), lanes.allSatisfy({ $0.id == connector.id }) else { throw VoiceLabError.invalidInput }
        var resources = try Resources(shared: shared, skills: skills)
        resources.modelContext = try await resources.catalog.resolvedContextTokens(connector: connector, model: model)
        let reported = Mutex<[String: String]>([:])
        let report: @Sendable (Prepared) -> Void = { item in
            for notice in item.skillNotices {
                let added = reported.withLock { notices in
                    guard notices[notice.name] == nil else { return false }
                    notices[notice.name] = notice.text
                    return true
                }
                if added { progress?(.skillNotice(notice)) }
            }
        }
        func result(_ series: ClipAutopilotSeries, replies: [LLMResult], model: String) -> ClipAutopilotResult {
            Self.result(series, replies: replies, model: model, resources: resources, notices: reported.withLock { $0 })
        }
        let all = [Lane(runner: runner, connector: connector)] + lanes.prefix(Self.maxParallelPlans - 1).map {
            Lane(runner: LLMRunner(keys: runner.keys, catalog: runner.catalog, log: runner.log), connector: $0)
        }
        switch input.mode {
        case .clip:
            let text = try Self.prepare(input, resources: resources, connector: connector.id)
            report(text)
            progress?(.planning(clip: 0, of: 1))
            let prepared = try await text.showing(frames, clip: 0, resources: resources)
            let reply = try await Self.send(prepared, lane: all[0], model: model, catalog: resources.catalog)
            let checked = ClipAutopilotValidator.checkedPlan(reply.object, context: prepared.context)
            guard let initial = checked.plan else {
                throw LLMError.invalidOutput(reason: checked.failure ?? "The plan has no words of the clip.")
            }
            progress?(.checking(clip: 0))
            let plan = try await Self.listenThrough(initial, prepared: prepared, lane: all[0], model: model, resources: resources, report: report)
            progress?(.planned(clip: 0, of: 1))
            return result(ClipAutopilotSeries(plans: [plan]), replies: [reply], model: reply.model)
        case .clips(let spans):
            guard !spans.isEmpty, spans.count <= resources.prompt.limits.maxClips,
                  input.moments.isEmpty || input.moments.count == spans.count else { throw VoiceLabError.invalidInput }
            // With Find Clips' moments each plan knows its rank and the other clips, as a series' second stage does.
            let briefs: [ClipAutopilotMomentBrief?] = input.moments.isEmpty ? spans.map { _ in nil } : Self.briefs(input.moments)
            let items = try zip(spans, briefs).map { try Self.prepare(input.clip($0.0), resources: resources, connector: connector.id, moment: $0.1) }
            items.forEach(report)
            let outcome = try await Self.planAll(items, lanes: all, model: model, resources: resources, frames: frames, progress: progress, report: report)
            // Told they are moments of one series, Find Clips' clips share one look (looks spec §9.2); spans alone are planned on their own.
            let series = ClipAutopilotValidator.series(outcome.plans, moments: [], failures: outcome.failures, repairs: [],
                                                       oneLook: input.moments.isEmpty ? nil : resources.prompt.library, dimFaces: outcome.dimFaces)
            return result(series, replies: outcome.replies, model: outcome.replies.first?.model ?? model)
        case .series:
            var moments = input.moments
            var repairs: [ClipAutopilotPlan.Repair] = []
            var selection: [LLMResult] = []
            if moments.isEmpty {
                let prepared = try Self.prepare(input, resources: resources, connector: connector.id)
                report(prepared)
                progress?(.pickingMoments)
                let (reply, replies) = try await sendMoments(prepared, lane: all[0], model: model, catalog: resources.catalog)
                selection = replies
                (moments, repairs) = ClipAutopilotValidator.moments(reply.object, context: prepared.context)
                progress?(.picked(moments))
            }
            guard !moments.isEmpty else {
                return result(ClipAutopilotSeries(plans: [], repairs: repairs), replies: selection, model: selection.first?.model ?? model)
            }
            guard moments.count <= resources.prompt.limits.maxClips else { throw VoiceLabError.invalidInput }
            let items = try Self.briefs(moments).map {
                try Self.prepare(input.clip($0.moment.startWord...$0.moment.endWord), resources: resources, connector: connector.id, moment: $0)
            }
            items.forEach(report)
            let outcome = try await Self.planAll(items, lanes: all, model: model, resources: resources, frames: frames, progress: progress, report: report)
            let series = ClipAutopilotValidator.series(outcome.plans, moments: moments, failures: outcome.failures, repairs: repairs,
                                                       oneLook: resources.prompt.library, dimFaces: outcome.dimFaces)
            return result(series, replies: selection + outcome.replies, model: outcome.replies.first?.model ?? selection.first?.model ?? model)
        }
    }

    // MARK: Sending

    struct Lane: Sendable {
        let runner: LLMRunner
        let connector: any LLMConnector
    }

    struct Prepared: Sendable {
        var request: LLMRequest
        let context: ClipAutopilotContext
        /// What it was prepared from, so the clip's frames can be added when they arrive.
        let input: ClipAutopilotRequest
        let connector: ConnectorID
        let moment: ClipAutopilotMomentBrief?
        let discoveryTaste: String
        let skillNotices: [SkillLibrary.FallbackNotice]

        /// The same send with the clip's frames from `source`: the summary and candidates in the instruction, the images on
        /// the request. Unchanged without a source, for a series' moments stage, or when the source has none.
        func showing(_ source: ClipAutopilotFrameSource?, clip: Int, resources: Resources) async throws -> Prepared {
            guard let source, !input.isSeries else { return self }
            try Task.checkCancellation()
            guard let frames = await source(clip, context.scope) else { return self }
            try Task.checkCancellation()
            return try ClipAutopilotService.prepare(input, resources: resources, connector: connector, moment: moment, frames: frames)
        }
    }

    /// Every shared file a plan reads, read once per call.
    struct Resources {
        let prompt: ClipAutopilotPrompt
        let listenThrough: ClipListenThrough?
        let styles: [CaptionStyle]
        let fonts: [ClipAutopilotPlan.Font: String]
        let catalog: LLMCatalog
        let skills: SkillLibrary
        var modelContext: Int?
        init(shared: SharedResources, skills: SkillLibrary?) throws {
            prompt = try ClipAutopilotPrompt(shared: shared)
            listenThrough = ClipListenThrough.load(shared)
            styles = try CaptionStyleLibrary(shared: shared).styles
            fonts = try ClipAutopilotFonts.load(shared: shared)
            catalog = try LLMCatalog(shared: shared)
            self.skills = skills ?? SkillLibrary.forRequests(shared: shared.root)
        }
    }

    /// One send through `lane`, after the model's context check (§12.8).
    private struct OutlinePrompt: Decodable {
        let promptVersion: Int
        let schemaName: String
        let maxOutputTokens: Int
        let system: String
        let instruction: String
        let momentsPrefix: String
        let momentsSuffix: String
        let schema: JSONValue
    }

    private func sendMoments(_ prepared: Prepared, lane: Lane, model: String, catalog: LLMCatalog) async throws -> (LLMResult, [LLMResult]) {
        let context = prepared.context
        let promptURL = shared.root.appendingPathComponent("prompts/clip-autopilot-outline.json")
        let seconds = switch prepared.input.mode {
        case .series(nil): prepared.input.transcript.durationSeconds
        default: context.words[context.scope.upperBound].end - context.words[context.scope.lowerBound].start
        }
        let count = context.scope.lazy.filter(context.isListedWord).count
        guard seconds > context.prompt.outlineSeconds || count > context.prompt.outlineWords,
              let promptData = try? Data(contentsOf: promptURL),
              let prompt = try? JSONDecoder().decode(OutlinePrompt.self, from: promptData),
              prompt.promptVersion > 0, prompt.maxOutputTokens > 0,
              CanonicalResponseParser.validateSchemaSubset(prompt.schema) else {
            let reply = try await Self.send(prepared, lane: lane, model: model, catalog: catalog)
            return (reply, [reply])
        }

        let block = try ClipAutopilotRequestBuilder.transcript(words: context.words, listed: context.scope.filter(context.isListed),
            corrections: context.corrections, pauses: context.pauses.filter { !context.cutPauseIDs.contains($0.id) }, prompt: context.prompt)
            + prepared.input.notesBlock(in: context.scope) + prepared.discoveryTaste
        let language = prepared.request.language ?? ""
        let promptHash = AIHash.sha256(String(decoding: promptData, as: UTF8.self))
        let key = AIHash.sha256("\(prompt.promptVersion)\n\(promptHash)\n\(language)\n\(block)")
        let cacheRoot = outlineCacheRoot ?? (TestProcess.isRunning && ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"]?.isEmpty != false
            ? TestProcess.logs.deletingLastPathComponent() : DataLocations().cache)
        let cache = cacheRoot.appendingPathComponent("AutopilotOutlines", isDirectory: true)
        let file = cache.appendingPathComponent(key + ".json")
        var outline: JSONValue?
        var replies: [LLMResult] = []
        let rejected = Mutex<[LLMUsage]>([])
        if let data = try? Data(contentsOf: file), let value = try? JSONDecoder().decode(JSONValue.self, from: data),
           let cached = try? CanonicalResponseParser.validate(RawCompletion(object: value, model: model, stop: .complete), schema: prompt.schema) {
            outline = cached.object
        } else {
            let cap = catalog.connector(lane.connector.id)[ai: "maxOutputTokensCap"].aiInt ?? prompt.maxOutputTokens
            var first = prepared
            first.request.system = prompt.system
            first.request.cachedBlock = block
            first.request.instruction = prompt.instruction
            first.request.schemaName = prompt.schemaName
            first.request.schema = prompt.schema
            first.request.maxOutputTokens = min(prompt.maxOutputTokens, cap)
            first.request.tag = "clip-autopilot-outline"
            do {
                let reply = try await Self.send(first, lane: lane, model: model, catalog: catalog, rejectedUsage: { usage in
                    rejected.withLock { $0.append(usage) }
                })
                replies.append(reply)
                outline = reply.object
                try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
                try? JSONEncoder().encode(reply.object).write(to: file, options: .atomic)
            } catch LLMError.invalidOutput, LLMError.truncated, LLMError.refused, LLMError.timeout, LLMError.rateLimited, LLMError.contextTooLong {
                try Task.checkCancellation()
            }
        }

        var outlinedRequest: LLMRequest?
        if let outline {
            var request = prepared.request
            let data = try outline.aiCompact().replacingOccurrences(of: "<", with: "\\u003C").replacingOccurrences(of: ">", with: "\\u003E")
            request.instruction += "\n\n" + prompt.momentsPrefix + data + prompt.momentsSuffix
            outlinedRequest = request
        }
        var reply = try await Self.send(prepared, lane: lane, model: model, catalog: catalog, withOutline: outlinedRequest)
        reply.usage = Self.sumUsage(rejected.withLock { $0 } + [reply.usage].compactMap { $0 })
        return (reply, replies + [reply])
    }

    static func send(_ prepared: Prepared, lane: Lane, model: String, catalog: LLMCatalog, withOutline: LLMRequest? = nil,
                     rejectedUsage: (@Sendable (LLMUsage) -> Void)? = nil) async throws -> LLMResult {
        func text(_ request: LLMRequest) -> String { request.system + (request.cachedBlock ?? "") + request.instruction }
        guard text(prepared.request).utf8.count <= 400_000 else { throw LLMError.contextTooLong }
        let policy = AITokenPolicy(catalog.document[ai: "policy"])
        let context = try await catalog.resolvedContextTokens(connector: lane.connector, model: model)
        // The frames count too: Anthropic's estimate per image, which only a connector that takes images is sent.
        let images = await lane.connector.supportsImages() ? prepared.request.images.map { FrameSheet.imageTokens(width: $0.width, height: $0.height) }.reduce(0, +) : 0
        func fits(_ request: LLMRequest) throws -> Bool {
            let required = VoiceLabLLMChecks.requiredTokens(policy, text: text(request), schema: try request.schema.aiCompact(),
                maxOutputTokens: request.maxOutputTokens) + images
            return VoiceLabLLMChecks.contextFits(context: context, required: required, safetyFactor: policy.safetyFactor)
        }
        func run(_ request: LLMRequest) async throws -> LLMResult {
            try Task.checkCancellation()
            let reply = try await lane.runner.run(request, on: lane.connector, model: model, rejectedUsage: rejectedUsage)
            try Task.checkCancellation()
            return reply
        }
        if let withOutline, text(withOutline).utf8.count <= 400_000, try fits(withOutline) {
            do { return try await run(withOutline) }
            catch LLMError.contextTooLong { try Task.checkCancellation() }
        }
        // The estimate only decides whether the outline rides along; Apple's on-device session checks its own context.
        if lane.connector.id != .appleFoundation { guard try fits(prepared.request) else { throw LLMError.contextTooLong } }
        return try await run(prepared.request)
    }

    /// The clip plans of `items`, each lane sending one at a time, in item order as lanes free up. A failed plan is nil and
    /// its reason is in `failures`; when every plan fails the first error is thrown. Cancellation always throws.
    static func planAll(_ items: [Prepared], lanes: [Lane], model: String, resources: Resources, frames: ClipAutopilotFrameSource?,
                        progress: (@Sendable (ClipAutopilotProgress) -> Void)?, report: @escaping @Sendable (Prepared) -> Void) async throws
        -> (plans: [ClipAutopilotPlan?], replies: [LLMResult], failures: [Int: String], dimFaces: Set<Int>) {
        typealias Finished = (lane: Int, item: Int, outcome: Result<(LLMResult, ClipAutopilotPlan?, String?, Bool), any Error>)
        var plans = [ClipAutopilotPlan?](repeating: nil, count: items.count)
        var replies: [LLMResult?] = Array(repeating: nil, count: items.count)
        var failures: [Int: String] = [:]
        var dimFaces: Set<Int> = []
        var firstError: (any Error)?
        try await withThrowingTaskGroup(of: Finished.self) { group in
            var next = 0
            func start(_ lane: Int) {
                let item = next, prepared = items[item], chosen = lanes[lane]
                next += 1
                progress?(.planning(clip: item, of: items.count))
                group.addTask {
                    do {
                        let shown = try await prepared.showing(frames, clip: item, resources: resources)
                        let reply = try await sendSeriesPlan(shown, lane: chosen, model: model, catalog: resources.catalog,
                                                             clip: item, total: items.count, progress: progress)
                        progress?(.checking(clip: item))
                        let checked = ClipAutopilotValidator.checkedPlan(reply.object, context: shown.context)
                        let plan: ClipAutopilotPlan?
                        if let initial = checked.plan {
                            plan = try await listenThrough(initial, prepared: shown, lane: chosen, model: model, resources: resources, report: report)
                        } else { plan = nil }
                        return (lane, item, .success((reply, plan, checked.failure,
                                                      ClipAutopilotValidator.dimFace(shown.context))))
                    } catch {
                        return (lane, item, .failure(error))
                    }
                }
            }
            for lane in lanes.indices where next < items.count { start(lane) }
            while let finished = try await group.next() {
                switch finished.outcome {
                case .success(let (reply, checked, failure, dimFace)):
                    var plan = checked
                    plan?.hasDimFace = dimFace
                    replies[finished.item] = reply
                    plans[finished.item] = plan
                    if dimFace { dimFaces.insert(finished.item) }
                    if plan == nil { failures[finished.item] = failure ?? "the plan has no words of the clip" }
                    if let plan { progress?(.ready(clip: finished.item, of: items.count, plan)) }
                    progress?(plan == nil ? .failed(clip: finished.item, of: items.count) : .planned(clip: finished.item, of: items.count))
                case .failure(let error):
                    if Task.isCancelled || error is CancellationError || (error as? LLMError) == .cancelled {
                        group.cancelAll()
                        throw LLMError.cancelled
                    }
                    failures[finished.item] = "the plan failed: \((error as? LLMError)?.caseName ?? "error")"
                    firstError = firstError ?? error
                    progress?(.failed(clip: finished.item, of: items.count))
                }
                if next < items.count { start(finished.lane) }
            }
        }
        if plans.allSatisfy({ $0 == nil }), let firstError { throw firstError }
        return (plans, replies.compactMap { $0 }, failures, dimFaces)
    }

    static func listenThrough(_ initial: ClipAutopilotPlan, prepared: Prepared, lane: Lane, model: String, resources: Resources,
                              report: @Sendable (Prepared) -> Void) async throws -> ClipAutopilotPlan {
        var plan = initial
        guard let check = resources.listenThrough else { plan.listenThrough = .init(notChecked: .unavailable); return plan }
        func heard(_ candidate: ClipAutopilotPlan, in source: Prepared) -> [String] {
            let context = source.context.correcting(candidate.corrections)
            return ClipListenThrough.heardParts(candidate.parts.map { $0.startWord...$0.endWord }, words: context.words,
                excluded: { index in !context.isListed(index) || (!context.words[index].isUnclearSpeech &&
                    candidate.cuts.contains { $0.startWord...$0.endWord ~= index }) }, text: context.text,
                voiceSegments: source.input.voiceSegments)
        }
        func verdict(_ parts: [String], for candidate: ClipAutopilotPlan, in source: Prepared) async throws -> ClipListenThroughVerdict? {
            try await check.check(parts, feature: .clipAutopilot, runner: lane.runner, connector: lane.connector,
                                  model: model, timeout: prepared.request.timeout, language: prepared.request.language,
                                  notesBlock: source.input.notesBlock(in: candidate.startWord...candidate.endWord))
        }
        let playback = heard(plan, in: prepared)
        plan.listenThrough = try await verdict(playback, for: plan, in: prepared)
        guard let failure = plan.listenThrough, failure.hasProblems, await ClipListenThrough.skipped(on: lane.connector) == nil else { return plan }
        do {
            var input = prepared.input
            let scope = prepared.context.scope
            let edge = check.repairContextWords
            input.mode = .clip(max(0, scope.lowerBound - edge)...min(prepared.context.words.count - 1, scope.upperBound + edge))
            input.selectedParts = nil
            input.creativeShapes = true
            let repair = try prepare(input, resources: resources, connector: lane.connector.id, frames: prepared.context.frames)
            report(repair)
            var request = repair.request
            request.instruction += try check.feedback(heard: playback, verdict: failure)
            let reply = try await lane.runner.run(request, on: lane.connector, model: model)
            guard var revised = ClipAutopilotValidator.checkedPlan(reply.object, context: repair.context).plan,
                   let result = try await verdict(heard(revised, in: repair), for: revised, in: repair), result.notChecked == nil else { return plan }
            revised.listenThrough = result
            return revised
        } catch LLMError.cancelled {
            throw LLMError.cancelled
        } catch {
            try Task.checkCancellation()
            return plan
        }
    }

    static func sendSeriesPlan(_ prepared: Prepared, lane: Lane, model: String, catalog: LLMCatalog, clip: Int, total: Int,
                               progress: (@Sendable (ClipAutopilotProgress) -> Void)?) async throws -> LLMResult {
        if lane.connector.id == .claudeCode || lane.connector.id == .codex {
            for seconds in connectorRetrySeconds {
                do { return try await send(prepared, lane: lane, model: model, catalog: catalog) }
                catch LLMError.rateLimited, LLMError.overloaded {
                    progress?(.waitingForRateLimit(clip: clip, retryInSeconds: seconds))
                    try await Task.sleep(for: .seconds(seconds))
                    progress?(.planning(clip: clip, of: total))
                }
            }
        }
        return try await send(prepared, lane: lane, model: model, catalog: catalog)
    }

    private static func sumUsage(_ usages: [LLMUsage]) -> LLMUsage? {
        guard !usages.isEmpty else { return nil }
        func sum(_ part: (LLMUsage) -> Int?) -> Int? {
            let values = usages.compactMap(part)
            return values.isEmpty ? nil : values.reduce(0, +)
        }
        return LLMUsage(input: sum(\.input), output: sum(\.output), cacheRead: sum(\.cacheRead), cacheWrite: sum(\.cacheWrite))
    }

    static func result(_ series: ClipAutopilotSeries, replies: [LLMResult], model: String, resources: Resources,
                       notices: [String: String]) -> ClipAutopilotResult {
        let usage = sumUsage(replies.compactMap(\.usage))
        return ClipAutopilotResult(series: series, model: model, usedFallback: replies.contains(where: \.usedFallback),
                                   droppedItems: replies.reduce(0) { $0 + $1.droppedItems }, usage: usage,
                                   promptVersion: resources.prompt.promptVersion, promptSHA256: resources.prompt.sha256, skillNotices: notices)
    }

    // MARK: Requests

    /// The second stage's briefs: each moment's rank and the caption styles of the others.
    static func briefs(_ moments: [ClipAutopilotMoment]) -> [ClipAutopilotMomentBrief] {
        moments.enumerated().map { index, moment in
            let others = moments.enumerated().filter { $0.offset != index }.map(\.element)
            return ClipAutopilotMomentBrief(rank: index + 1, count: moments.count, moment: moment,
                                            otherStyles: others.map(\.captionStyle).filter { !$0.isEmpty }, others: others)
        }
    }

    /// The request and checking context of a clip or series request; a series request is its first stage.
    static func prepare(_ input: ClipAutopilotRequest, resources: Resources, connector: ConnectorID,
                        moment: ClipAutopilotMomentBrief? = nil, frames: ClipAutopilotFrames? = nil) throws -> Prepared {
        let prompt = resources.prompt
        let state = try EditState(transcript: input.transcript, edits: input.edits)
        let shown = input.isSeries ? nil : frames
        let rendered = try ClipAutopilotRequestBuilder.render(input, prompt: prompt, styles: resources.styles, fonts: resources.fonts,
                                                              pauses: state.pauses, moment: moment, frames: shown)
        let moments = input.isSeries
        let offered = moments ? [] : Array(input.footageSources.filter { $0.video != nil }.prefix(32))
        let sources = Dictionary(offered.map { ($0.footageKey, $0.durationSeconds) }, uniquingKeysWith: { first, _ in first })
        let takes = moments && input.recordings?.canCompare == true && !prompt.takesSystem.isEmpty
        let system = moments ? prompt.momentsSystem + (takes ? "\n\n" + prompt.takesSystem : "") : prompt.system
        var runs: [SkillLibrary.Run] = switch moment?.moment.kind ?? input.selectedKind {
        case .story: [input.discoveryRun]
        case .showreel: [.showreelShape]
        case .stretch: [.singleStretchShape]
        case nil: moments || input.creativeShapes || input.revision != nil ? [input.discoveryRun, .singleStretchShape, .showreelShape] : [.singleStretchShape]
        }
        if input.discoveryRun == .claudeMode && !runs.contains(.claudeMode) { runs.append(.claudeMode) }
        if !moments { runs += [.makeItPostable, .lookChoices] + (offered.isEmpty ? [] : [.bRollChoices]) }
        let policy = AITokenPolicy(resources.catalog.document[ai: "policy"])
        let bindings = runs.compactMap { run in
            let preferred = run == input.discoveryRun ? input.discoverySkill : run == .makeItPostable ? input.postSkill : nil
            return resources.skills.binding(for: run, preferred: preferred, contextTokens: resources.modelContext, tokenPolicy: policy).map { (run, $0) }
        }
        let discovery = bindings.first { $0.0 == input.discoveryRun }?.1.skill
        let skillNotices = bindings.compactMap { $0.1.fallbackNotice }
        var seen = Set<String>()
        let taste = bindings.map { $0.1.skill }.filter { seen.insert($0.name).inserted }.map { "\n\n" + $0.tasteBlock() }.joined()
        let block = rendered.cachedBlock + (takes ? "\n\n" + (input.recordings?.block(unit: "words", scope: rendered.scope) { $0 } ?? "") : "") + input.notesBlock(in: rendered.scope) + taste
        let inventory: JSONValue = .array(offered.map { source in
            var label = URL(fileURLWithPath: source.absolutePath, isDirectory: false).deletingPathExtension().lastPathComponent
            if let hash = source.recordingHash, label.hasSuffix("--" + hash) { label = String(label.dropLast(hash.count + 2)) }
            return .object(["sourceKey": .string(source.footageKey), "label": .string(String(label.prefix(150))), "seconds": .number(source.durationSeconds),
                            "description": .string(String((input.footageDescriptions[source.footageKey] ?? "").prefix(500)))])
        })
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let tracks = moments ? [:] : Dictionary(uniqueKeysWithValues: input.musicTracks.sorted { $0.key < $1.key }.prefix(32).map { ($0.key, String($0.value.prefix(150))) })
        let instruction = rendered.instruction
            + (offered.isEmpty ? "" : "\n\nOffered recordings (metadata only):\n" + String(decoding: try encoder.encode(inventory), as: UTF8.self))
            + (tracks.isEmpty ? "" : "\n\nSaved music tracks by id:\n" + String(decoding: try encoder.encode(tracks), as: UTF8.self))
        guard (system + block + instruction).utf8.count <= 400_000 else { throw LLMError.contextTooLong }
        let promptCap = moments ? prompt.momentsOutputTokens : prompt.clipOutputTokens
        let output = min(promptCap, resources.catalog.connector(connector)[ai: "maxOutputTokensCap"].aiInt ?? promptCap)
        // Extra high replies take minutes: a plan waits at least the prompt file's minimum, more when the catalog allows it.
        let timeout = max(resources.catalog.timeout(for: connector, feature: .clipAutopilot), prompt.minimumTimeout)
        var schema = moments ? prompt.momentsSchema : prompt.schema
        if takes { schema = RecordingProposalContext.momentsSchema(schema, reason: prompt.takesReason) }
        if !moments, input.creativeShapes || input.revision != nil, var form = schema.aiObject, var properties = form["properties"]?.aiObject {
            properties["kind"] = prompt.momentsSchema[ai: "properties"][ai: "clips"][ai: "items"][ai: "properties"][ai: "kind"]
            form["properties"] = .object(properties)
            form["required"] = .array((form["required"]?.aiArray ?? []) + [.string("kind")])
            schema = .object(form)
        }
        var request = LLMRequest(feature: .clipAutopilot, system: system, cachedBlock: block, instruction: instruction,
            schemaName: moments ? prompt.momentsSchemaName : prompt.schemaName, schema: schema,
            maxOutputTokens: output, effort: moments ? Self.momentsEffort : Self.effort, timeout: timeout,
            language: input.language ?? input.transcript.language,
            tag: moments ? "clip-autopilot-moments" : moment == nil ? "clip-autopilot" : "clip-autopilot-series-clip",
            images: shown?.images ?? [])
        request.transcriptLanguageSample = request.language == nil ? rendered.transcriptBlock : nil
        var context = ClipAutopilotContext(words: input.transcript.words, corrections: input.edits.corrections,
            cutWordIDs: Set(input.edits.cutWordIds), pauses: state.pauses, cutPauseIDs: Set(input.edits.cutPauseIds),
            pauseKeepSeconds: input.edits.pauseKeepSeconds, scope: rendered.scope, styleIDs: Set(resources.styles.map(\.id)),
            fonts: resources.fonts, preference: input.captionPreference, prompt: prompt, tone: moments ? nil : input.tone, frames: shown, footageSources: sources)
        context.recordings = input.recordings
        context.pacingKeepIDs = input.pacingKeepIDs
        if !moments {
            context.offeredParts = moment?.moment.parts ?? input.selectedParts ?? [.init(startWord: rendered.scope.lowerBound, endWord: rendered.scope.upperBound)]
            context.kind = moment?.moment.kind ?? input.selectedKind
            context.mayChooseShape = input.creativeShapes || input.revision != nil
            context.keepsOfferedShape = moment?.moment.orderedParts == nil
            context.missingFromTake = moment?.moment.missingFromTake
            context.musicTrackIDs = Set(tracks.keys)
        }
        return Prepared(request: request, context: context, input: input, connector: connector, moment: moment,
                        discoveryTaste: discovery.map { "\n\n" + $0.tasteBlock() } ?? "", skillNotices: skillNotices)
    }
}

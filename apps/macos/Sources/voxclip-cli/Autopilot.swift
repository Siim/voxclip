import Foundation
import ArgumentParser
import Synchronization
import VoxClipCore
import VoxClipMedia

/// ✦ Claude does it all, headless (design.md §6.7, ai.md §16.12): probe, transcribe, Find Clips, then plan the top clips at
/// once (at most three in flight) and apply and export each one as soon as its plan is ready. Paid steps never run here:
/// rewrites and music without a matching saved track are left for the app. The whole video's sentence-frame
/// pass (ADR-R48 part 2) runs beside Find Clips, and each plan request carries its clip's frames: small images to an AI on
/// your plan that takes them, a text summary otherwise (the CLI has no spend cap, so an API key gets the summary). Each
/// clip then gets the picture decisions Make it postable applies (`ClipPicture`): the opening, the face-follow crop for
/// 9:16 and 1:1, the screens Claude chose to blur and the cover, which every export writes beside itself and embeds. Each
/// exported clip is then checked (ADR-R49) beside the next clips' work, and its JSON gets a `check`; `--no-check` skips it.
struct Autopilot: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Make the top clips of a video postable, as Claude mode does, and time each stage.",
        discussion: "Find Clips and the plans run at extra high effort through the chosen connector. Reuse matching saved music; otherwise report it as pending.")
    @Option(name: .customLong("open"), help: "Source media, or a project with a transcript.") var input: String
    @Option(help: "Connector ID.") var connector: String
    @Option(help: "LLM model ID.") var model: String?
    @Option(help: "How many top clips to make (1–12).") var count = 3
    @Option(help: "Shape planner note: hooks, topics or quotes; best (default) adds no note.") var preset = "best"
    @Option(help: "Fixture words JSON instead of transcription.") var transcript: String?
    @Option(help: "whisper, apple or elevenlabs.") var engine: String?
    @Option(name: .customLong("transcription-model"), help: "Transcription catalog model ID.") var transcriptionModel: String?
    @Option(help: "auto or BCP 47 language.") var language: String?
    @Option(name: .customLong("out-dir"), help: "Folder for each clip's MP4 and the project; nothing is exported without it.") var outDir: String?
    @Option(help: "16:9, 9:16 or 1:1.") var aspect = "9:16"
    @Flag(help: "Print each stage's wall time as JSON (in the --json result, else on stdout).") var timings = false
    @Flag(name: .customLong("no-check"), help: "Don't check each exported clip (words, sync, loudness and captions).") var noCheck = false
    @Flag(help: "Print one final JSON object on stdout.") var json = false
    @Flag(help: "Suppress human-readable progress on stderr.") var quiet = false

    mutating func validate() throws {
        _ = try CLIExecution.connector(connector)
        guard let id = ClipPresetID(rawValue: preset), id != .custom else { throw ValidationError("--preset must be best, hooks, topics or quotes") }
        guard (1...12).contains(count) else { throw ValidationError("--count must be 1 to 12") }
        guard let ratio = AspectRatio(rawValue: aspect), ratio != .source else { throw ValidationError("--aspect must be 16:9, 9:16 or 1:1") }
        if let engine { _ = try CLIExecution.engine(engine) }
    }

    mutating func run() async throws {
        let options = self
        try await CLIExecution.run(command: "autopilot", json: json) {
            let value = try await CLIWorkflow.autopilot(options)
            if options.timings, !options.json, case .object(let fields) = value, let timings = fields["timings"] {
                try CLIExecution.printJSON(timings)
            }
            return value
        }
    }
}

extension CLIWorkflow {
    /// The connector the CLI sends through, by id.
    static func connector(_ id: ConnectorID, catalog: LLMCatalog) -> any LLMConnector {
        let logger = RedactingLogger(homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path)
        if id == .appleFoundation { return FoundationModelsConnector(log: logger) }
        return StubLLMConnector(id: id, keys: LLMEnvironmentKeyProvider(catalog: catalog), catalog: catalog, log: logger)
    }

    static func autopilot(_ options: Autopilot) async throws -> JSONValue {
        let clock = ClaudeModeClock()
        let inputURL = URL(fileURLWithPath: options.input).standardizedFileURL
        let outDir = options.outDir.map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
        if let outDir {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: outDir.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw ValidationError("--out-dir must be an existing folder")
            }
        }
        var project: Project
        var source = inputURL
        if inputURL.pathExtension.lowercased() == "voxclip" {
            if options.transcript != nil { throw ValidationError("--transcript only applies when --open is a media file.") }
            let store = JSONProjectStore()
            project = try await store.load(from: inputURL)
            source = try await store.resolveSource(for: project, projectURL: inputURL)
            if project.transcript == nil {
                let probe = try await clock.timed(.probe) { try await AVMediaProbe().probe(source) }
                project.transcript = try await transcribed(source: source, probe: probe, engine: options.engine, model: options.transcriptionModel,
                                                           language: options.language, clock: clock)
            }
        } else {
            let probe = try await clock.timed(.probe) { try await AVMediaProbe().probe(inputURL) }
            let words: Transcript
            if let path = options.transcript {
                do { words = try ProjectJSON.decoder().decode(Transcript.self, from: Data(contentsOf: URL(fileURLWithPath: path))) }
                catch { throw VoxClipError.projectUnreadable("The transcript could not be read") }
            } else {
                words = try await transcribed(source: inputURL, probe: probe, engine: options.engine, model: options.transcriptionModel,
                                              language: options.language, clock: clock)
            }
            project = try imported(inputURL, probe: probe, transcript: words)
        }
        let shared = try SharedResources.locate()
        let catalog = try LLMCatalog(shared: shared)
        let id = try CLIExecution.connector(options.connector)
        let model = options.model ?? catalog.curatedModels(for: id).first?.id ?? ""
        let lanes: [any LLMConnector] = id == .claudeCode || id == .codex ? [connector(id, catalog: catalog), connector(id, catalog: catalog)] : []
        let report = AutopilotReport(quiet: options.quiet)
        let main = connector(id, catalog: catalog)
        let frames = framePass(project: project, source: source, report: report, light: (try? ClipLookLibrary.load(shared: shared))?.measure)
        let images = (id == .claudeCode || id == .codex || id == .appleFoundation || id == .ollama || id == .lmstudio) ? await main.supportsImages() : false
        guard let preset = ClipPresetID(rawValue: options.preset), let aspect = AspectRatio(rawValue: options.aspect) else {
            throw ValidationError("Unknown clip preset or aspect")
        }
        let checks = outDir != nil && !options.noCheck ? ClipChecks(transcript: project.transcript, clock: clock) : nil
        let made = try await autopilot(project: project, connector: main, lanes: lanes, model: model,
                                       preset: preset, count: options.count, shared: shared, catalog: catalog, clock: clock,
                                       report: report, frames: frames, images: images, shapes: [aspect], checks: checks) { project, clip, rank in
            guard let outDir else { return [] }
            return try await exportClip(project, clip: clip, rank: rank, outDir: outDir, aspect: options.aspect, quiet: options.quiet, clock: clock,
                                        checks: checks)
        }
        var fields: [String: JSONValue] = ["clips": .array(made.clips), "found": .number(Double(made.found)), "model": .string(made.model)]
        if let outDir {
            let saved = outDir.appendingPathComponent("autopilot.voxclip")
            try await JSONProjectStore().save(made.project, to: saved)
            fields["project"] = .string(saved.path)
        }
        if options.timings { fields["timings"] = clock.json() }
        return success("autopilot", fields: fields)
    }

    /// The whole video's frame pass on this Mac (Apple Vision, cached under the content key, each sentence frame's light
    /// measured with `light`'s thresholds); nil for audio only.
    static func framePass(project: Project, source: URL, report: AutopilotReport, light: ClipColorMeasure?) -> VideoFramePass? {
        guard project.media.source.video != nil, let words = project.transcript?.words, words.contains(where: { $0.kind == .word }) else { return nil }
        return VideoFramePass(analyzer: FrameAnalyzer(cache: FrameAnalysisCache(locations: DataLocations()), light: light), source: source,
                              contentKey: project.media.source.contentKey, words: words) { line in report.line(line) }
    }

    /// Find Clips, then the top `count` clips planned at once on `connector` and `lanes`. Each clip's edits are applied
    /// as they are ready; `export` waits for the assembled series look. `frames` starts as Find Clips
    /// does and never waits for it; each clip's request takes its frames from the pass (`images` sends them as pictures,
    /// else as a text summary) and starts its opening scan beside the request. A clip whose request carried frames gets
    /// the picture decisions for `shapes` (`ClipPicture.apply`) after the plan's own edits, and its JSON a `picture`. With
    /// `checks`, each clip's JSON gets the `check` its export started (`exportClip`), awaited once every clip is made.
    static func autopilot(project start: Project, connector: any LLMConnector, lanes: [any LLMConnector], model: String, preset: ClipPresetID,
                          count: Int, shared: SharedResources, catalog: LLMCatalog, clock: ClaudeModeClock, report: AutopilotReport,
                          frames: VideoFramePass? = nil, images: Bool = false, shapes: [AspectRatio] = [.portrait], checks: ClipChecks? = nil,
                          dataRoot: URL = DataLocations().root,
                          export: (_ project: Project, _ clipID: String, _ rank: Int) async throws -> [String]) async throws
        -> (clips: [JSONValue], found: Int, model: String, project: Project) {
        guard let transcript = start.transcript else { throw VoxClipError.noSpeech }
        var project = start
        await frames?.start(clock: clock)
        defer { if let frames { Task { await frames.cancel() } } }
        let logger = RedactingLogger(homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path)
        let runner = LLMRunner(keys: LLMEnvironmentKeyProvider(catalog: catalog), catalog: catalog, log: logger)
        var request = ClipAutopilotRequest(transcript: transcript, edits: project.edits, mode: .series(nil))
        request.recordingNotes = RecordingNotes.RequestContext(project)
        if preset != .best {
            let prompt = try ClipPromptDocument(data: Data(contentsOf: shared.root.appendingPathComponent("prompts/clip-finder.json")))
            guard let note = prompt.autopilotNote(for: preset) else { throw ValidationError("Unknown clip preset") }
            request.note = note
        }
        report.line("Finding clips…")
        let findStart = clock.elapsed
        let service = ClipAutopilotService(runner: runner, shared: shared)
        let found: (moments: [ClipAutopilotMoment], model: String)
        do {
            let (selection, _) = try await service.pickMoments(request, connector: connector, model: model)
            found = (selection.series.moments, selection.model)
        } catch ClipAutopilotRequestBuilder.StorySelectionError.transcriptTooLong {
            report.line("Long take: finding clips in parts")
            found = try await findInWindows(request, finder: ClipFinder(runner: runner, shared: shared), connector: connector, model: model)
        }
        clock.record(.find, since: findStart)
        let foundCount = found.moments.count
        let ranked = Array(found.moments.sorted { $0.score > $1.score }.prefix(count))
        guard !ranked.isEmpty else { return ([], foundCount, found.model, project) }
        report.line("Found \(foundCount) clips. Planning the top \(ranked.count)…")
        request.moments = ranked
        let fonts = try ClipAutopilotFonts.load(shared: shared)
        let looks = try ClipLookLibrary.load(shared: shared)
        let (ready, plans) = AsyncStream.makeStream(of: (Int, ClipAutopilotPlan).self)
        let progress: @Sendable (ClipAutopilotProgress) -> Void = { event in
            switch event {
            case .planning(let clip, _): clock.begin(.plan, clip: clip + 1)
            case .ready(let clip, _, let plan): clock.end(.plan, clip: clip + 1); plans.yield((clip, plan))
            case .failed(let clip, _): clock.end(.plan, clip: clip + 1)
            default: break
            }
        }
        let sent = ClipFramesSent()
        let source = frames.map { pass in Self.frameSource(pass, words: transcript.words, cutWordIds: Set(start.edits.cutWordIds),
                                                           images: images, clock: clock, sent: sent) }
        let planning = Task { () -> Result<ClipAutopilotResult, any Error> in
            defer { plans.finish() }
            do { return .success(try await service.plan(request, connector: connector, model: model, lanes: lanes, frames: source, progress: progress)) }
            catch { return .failure(error) }
        }
        var clips: [Int: JSONValue] = [:]
        var exportOrder: [(index: Int, clipID: String)] = []
        try await withTaskCancellationHandler {
            for await (index, plan) in ready where clips[index] == nil {
                try Task.checkCancellation()
                // The clip's opening scan ran beside its request; it is in hand before the clip is applied.
                await sent.opening(index)?.value
                let clipID = UUID().uuidString.lowercased()
                let applyStart = clock.elapsed
                let stickers = try AskClaudePrompt.load(shared: shared).stickers
                let operations = try ClipAutopilotMapping.operations(for: plan, clipID: clipID, project: project, fonts: fonts, stickers: stickers)
                let applied = try ClipAutopilotMapping.apply(operations.filter { $0.decision != .look }, to: project)
                project = applied.project
                let music = CLIMusic.autopilotTrack(for: plan, clipID: clipID, in: project, saved: start.music, dataRoot: dataRoot)
                if let music { project = try MusicProject.setting(music, clipId: clipID, in: project) }
                // What the picture showed (ADR-R48): the same four decisions as Make it postable's rows.
                var picture: ClipPicture.Decisions?
                if let frames, let shown = sent.record(index) {
                    var scan: [FrameObservation]?
                    if let clip = ClipPicture.openingClip(project, clipID: clipID) { scan = await frames.opening(for: clip) }
                    let inputs = ClipPicture.Inputs(frames: shown.frames, sentences: shown.sentences, opening: scan, shapes: shapes,
                                                    pitchBaseline: await frames.pitchBaseline())
                    let decided = ClipPicture.apply(plan, clipID: clipID, to: project, inputs: inputs)
                    project = decided.project
                    picture = decided.decisions
                }
                clock.record(.apply, clip: index + 1, since: applyStart)
                report.line("Clip \(index + 1) ready: score \(plan.score)/10.")
                exportOrder.append((index, clipID))
                let pending = applied.pending.filter { music == nil || $0.decision != .music }
                var fields: [String: JSONValue] = ["rank": .number(Double(index + 1)), "clipId": .string(clipID), "title": .string(plan.title),
                    "score": .number(Double(plan.score)), "verdict": .string(plan.verdict.rawValue),
                    "startWordId": .string(transcript.words[plan.startWord].id), "endWordId": .string(transcript.words[plan.endWord].id),
                    "music": music.map { CLIMusic.json($0) } ?? .string("pending"),
                    "pending": .array(pending.map { .string($0.decision.rawValue) })]
                if let shown = sent.record(index) {
                    fields["frames"] = Self.framesJSON(shown.frames, plan: plan)
                    if let picture { fields["picture"] = Self.pictureJSON(picture, sentences: shown.sentences, shapes: shapes) }
                }
                clips[index] = .object(fields)
            }
        } onCancel: { planning.cancel() }
        let outcome = try await planning.value.get()
        try Task.checkCancellation()
        for (index, clipID) in exportOrder {
            guard let plan = outcome.series.plan(atInputIndex: index) else {
                throw LLMError.invalidOutput(reason: "A streamed clip is missing from its series.")
            }
            let fix = plan.look.fix ? sent.record(index).flatMap { FrameLightSampling.fix($0.frames.frames, measure: looks.measure) } : nil
            project = try ClipControlsProject.settingLookPreset(id: plan.look.id.rawValue, amount: plan.look.amount, fix: fix,
                                                                 clipId: clipID, in: project, looks: looks)
        }
        for (index, clipID) in exportOrder {
            try Task.checkCancellation()
            guard case .object(var fields)? = clips[index] else { continue }
            let outputs = try await export(project, clipID, index + 1)
            fields["outputs"] = .array(outputs.map(JSONValue.string))
            clips[index] = .object(fields)
        }
        // A clip whose plan failed is listed with the reason; the others went on.
        for index in ranked.indices where clips[index] == nil {
            clips[index] = .object(["rank": .number(Double(index + 1)), "error": .string("planFailed")])
        }
        // Each exported clip's self-check, which ran beside the other clips' work.
        if let checks {
            for index in clips.keys.sorted() {
                guard case .object(var fields)? = clips[index], let check = await checks.result(rank: index + 1) else { continue }
                fields["check"] = check
                clips[index] = .object(fields)
            }
        }
        return (clips.keys.sorted().compactMap { clips[$0] }, foundCount, outcome.model, project)
    }

    private static func findInWindows(_ request: ClipAutopilotRequest, finder: ClipFinder, connector: any LLMConnector, model: String) async throws
        -> (moments: [ClipAutopilotMoment], model: String) {
        let presetID: ClipPresetID = request.note == nil ? .best : .custom
        guard let preset = try await finder.presets().first(where: { $0.id == presetID }) else { throw ValidationError("Unknown clip preset") }
        let transcript = request.transcript
        let found = try await finder.find(ClipFinderRequest(transcript: transcript, corrections: request.edits.corrections,
            cutWordIds: Set(request.edits.cutWordIds), preset: preset, instruction: request.note,
            recordingNotesBlock: request.recordingNotesBlock, recordingNotes: request.recordingNotes), connector: connector, model: model)
        let indices = Dictionary(transcript.words.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        let moments = found.clips.compactMap { clip -> ClipAutopilotMoment? in
            guard let start = indices[clip.startWordId], let end = indices[clip.endWordId], start <= end else { return nil }
            var moment = ClipAutopilotMoment.found(start...end, title: clip.title, reason: clip.reason, score: clip.score)
            if let parts = clip.parts {
                let ordered = parts.compactMap { part -> ClipProposal.Part? in
                    guard let first = indices[part.startWordId], let last = indices[part.endWordId], first <= last else { return nil }
                    return .init(startWord: first, endWord: last)
                }
                guard ordered.count == parts.count else { return nil }
                moment.orderedParts = ordered
            }
            moment.missingFromTake = clip.notInTake
            return moment
        }
        return (moments, found.model)
    }

    /// Each clip's frames as its request is sent: from the pass (waiting for it while it runs), the opening scan started
    /// beside the request and timed as `opening` for that clip.
    static func frameSource(_ pass: VideoFramePass, words: [TimedWord], cutWordIds: Set<String>, images: Bool, clock: ClaudeModeClock,
                            sent: ClipFramesSent) -> ClipAutopilotFrameSource {
        { index, span in
            guard let clip = FrameClip(words: words, first: span.lowerBound, last: span.upperBound, cutWordIds: cutWordIds),
                  let found = await pass.frames(for: clip) else { return nil }
            clock.begin(.opening, clip: index + 1)
            let opening = Task.detached {
                _ = await pass.opening(for: clip)
                clock.end(.opening, clip: index + 1)
            }
            let frames = ClipAutopilotFrames(sheet: found.sheet, clipStart: clip.start, clipEnd: clip.end, images: images,
                                             pitchBaseline: await pass.pitchBaseline(), light: pass.light?.light)
            sent.record(index, ClipFramesSent.Record(frames: frames, sentences: found.sentences, opening: opening))
            return frames
        }
    }

    /// What the clip's request carried and what the plan chose from it.
    static func framesJSON(_ frames: ClipAutopilotFrames, plan: ClipAutopilotPlan) -> JSONValue {
        let blurred = plan.frames?.blur.filter(\.blur).compactMap { choice in frames.blurCandidate(choice.id) }.map { candidate -> JSONValue in
            .object(["id": .string(candidate.id), "start": .number(candidate.start), "end": .number(candidate.end)])
        } ?? []
        let cover = plan.frames?.cover.flatMap { frames.coverCandidate($0.id) } ?? frames.cover.first
        return .object(["sent": .number(Double(frames.frames.count)), "images": .bool(frames.sendsImages),
                        "imageTokens": .number(Double(frames.sendsImages ? frames.estimatedImageTokens : 0)),
                        "blur": .array(blurred), "cover": cover.map { .number($0.time) } ?? .null])
    }

    /// What the picture decisions came to, with Claude's reasons from the reply (about the creator's own footage; they stay
    /// on this Mac): the opening's shift and why, the crop's centre and whether a face was measured, each screen's span and
    /// whether it is blurred, and the cover's time. Reasons are null where the reply gave none (or the cover fell back).
    static func pictureJSON(_ picture: ClipPicture.Decisions, sentences: [FrameObservation], shapes: [AspectRatio]) -> JSONValue {
        func reason(_ text: String?) -> JSONValue { text.map(JSONValue.string) ?? .null }
        let opening: JSONValue = picture.opening.map { opening in
            .object(["shift": .number(-opening.earlier), "leadIn": .number(opening.leadIn), "start": .number(opening.start),
                     "frame": .number(opening.chosen), "reason": .string(opening.reason)])
        } ?? .object(["shift": .number(0), "reason": .null])
        let crop: JSONValue
        if let shape = shapes.first(where: { $0 == .portrait || $0 == .square }) {
            let center: JSONValue = picture.crop.map { .object(["x": .number($0.centerX), "y": .number($0.centerY)]) } ?? .null
            crop = .object(["aspect": .string(shape.rawValue), "faceFound": .bool(sentences.contains { $0.face != nil }), "center": center])
        } else {
            crop = .null
        }
        let blur: [JSONValue] = picture.blurs.map { screen in
            .object(["id": .string(screen.candidate.id), "start": .number(screen.candidate.start), "end": .number(screen.candidate.end),
                     "blurred": .bool(screen.blurred), "reason": reason(screen.reason)])
        }
        let cover: JSONValue = picture.cover.map { cover in
            .object(["id": .string(cover.candidate.id), "time": .number(cover.candidate.time), "fallback": .bool(!cover.named),
                     "reason": reason(cover.reason)])
        } ?? .null
        return .object(["opening": opening, "crop": crop, "blur": .array(blur), "cover": cover])
    }

    /// One clip in the clip style's caption look, through the export command's own path. With `checks`, its self-check
    /// (ADR-R49) starts as soon as it is written and runs beside the next clips' work.
    static func exportClip(_ project: Project, clip: String, rank: Int, outDir: URL, aspect: String, quiet: Bool, clock: ClaudeModeClock,
                           checks: ClipChecks? = nil) async throws -> [String] {
        let projectURL = outDir.appendingPathComponent("autopilot-\(clip).voxclip")
        try await JSONProjectStore().save(project, to: projectURL)
        defer { try? FileManager.default.removeItem(at: projectURL) }
        let output = outDir.appendingPathComponent("clip-\(rank)-\(aspect.replacingOccurrences(of: ":", with: "x")).mp4")
        let options = try Export.parse(["--open", projectURL.path, "--export", output.path, "--clip", clip, "--aspect", aspect] + (quiet ? ["--quiet"] : []))
        let start = clock.elapsed
        let prepared = try await prepare(options, input: projectURL.path)
        _ = try await export(options, prepared: prepared)
        clock.record(.export, clip: rank, since: start)
        checks?.start(rank: rank, export: output, prepared: prepared, loudness: options.loudness.flatMap(ExportLoudness.init(rawValue:)) ?? .social)
        return [output.path]
    }
}

/// The frames each clip's request carried, by clip index.
final class ClipFramesSent: Sendable {
    struct Record: Sendable {
        /// As sent: with images, or the text summary only.
        var frames: ClipAutopilotFrames
        /// The clip's sentence frames (the faces the crop follows).
        var sentences: [FrameObservation]
        /// The opening scan started beside the request.
        var opening: Task<Void, Never>
    }
    private let sent = Mutex<[Int: Record]>([:])
    func record(_ index: Int, _ record: Record) { sent.withLock { $0[index] = record } }
    func record(_ index: Int) -> Record? { sent.withLock { $0[index] } }
    func opening(_ index: Int) -> Task<Void, Never>? { sent.withLock { $0[index]?.opening } }
}

/// Progress lines on stderr.
struct AutopilotReport: Sendable {
    let quiet: Bool
    func line(_ text: String) { if !quiet { FileHandle.standardError.write(Data((text + "\n").utf8)) } }
}

extension ClaudeModeClock {
    /// Times an async `body` as `stage`.
    func timed<T>(_ stage: ClaudeModeStage, clip: Int? = nil, _ body: () async throws -> T) async rethrows -> T {
        let start = elapsed
        defer { record(stage, clip: clip, since: start) }
        return try await body()
    }
}

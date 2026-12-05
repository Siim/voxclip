import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import VoxClipCore
@testable import VoxClipMedia
@testable import voxclip_cli

/// Virtual time for the stub connectors: a send waits until the driver reaches its finish time, so no real time passes and
/// nothing sleeps. The driver releases one send at a time, earliest finish first.
private actor Timeline {
    private(set) var now = 0.0
    private var pending: [(finish: Double, tag: String, wake: CheckedContinuation<Void, Never>)] = []
    private var waiters: [(count: Int, wake: CheckedContinuation<Void, Never>)] = []
    private(set) var mostPlansAtOnce = 0
    /// Each send's tag and finish time, in the order they finished.
    private(set) var finished: [(tag: String, at: Double)] = []
    /// The virtual time at which the pipeline handed each clip to export, in that order.
    private(set) var taken: [Double] = []
    private(set) var exportedGrades: [ClipColorGrade?] = []

    func sleep(_ seconds: Double, tag: String) async {
        await withCheckedContinuation { continuation in
            pending.append((now + seconds, tag, continuation))
            mostPlansAtOnce = max(mostPlansAtOnce, pending.filter { $0.tag.hasPrefix("plan") }.count)
            wake()
        }
    }
    func take(_ grade: ClipColorGrade?) { taken.append(now); exportedGrades.append(grade) }
    /// Returns once `count` sends wait.
    func waitForSends(_ count: Int) async {
        guard pending.count < count else { return }
        await withCheckedContinuation { waiters.append((count, $0)) }
    }
    /// Moves to the earliest finish and lets that send return.
    func advance() {
        guard let index = pending.indices.min(by: { pending[$0].finish < pending[$1].finish }) else { return }
        let next = pending.remove(at: index)
        now = next.finish
        finished.append((next.tag, now))
        next.wake.resume()
    }
    private func wake() {
        let sends = waiters.filter { pending.count >= $0.count }
        waiters.removeAll { pending.count >= $0.count }
        for waiter in sends { waiter.wake.resume() }
    }
}

/// Claude Code's measured latency shape (doc/agent-clipping-benchmark.md): about 4.6 s to start a call, then time in
/// proportion to the output tokens (thinking included). A plan of 8,000 tokens takes the measured median of 74 s.
private struct LatencyShape: Sendable {
    static let measuredPlan: Double = 74, measuredFind: Double = 77, measuredStartup: Double = 4.6, planOutput: Double = 8000
    var startup = Self.measuredStartup
    var secondsPerToken: Double = (Self.measuredPlan - Self.measuredStartup) / Self.planOutput
    /// Find Clips' output at extra high effort, sized so the call takes the measured 77 s.
    var findTokens: Int = {
        let thinking: Double = Self.measuredFind - Self.measuredStartup
        let perToken: Double = (Self.measuredPlan - Self.measuredStartup) / Self.planOutput
        let tokens: Double = (thinking / perToken).rounded()
        return Int(tokens)
    }()
    /// Each plan's output by rank: the best clip a median plan, the second slower and the third quicker.
    var planTokens = [8000, 10000, 6500]
    func seconds(_ tokens: Int) -> Double { startup + Double(tokens) * secondsPerToken }
}

private actor LatencyStub: LLMConnector {
    nonisolated let id = ConnectorID.ollama
    let timeline: Timeline
    let shape: LatencyShape
    var simulateSelectionLatency = true
    let findReply: String
    /// Each plan's request by rank: how many images it carried and whether it named its frames.
    private(set) var shown: [Int: (images: Int, frames: Bool)] = [:]
    private(set) var findImages = 0
    private(set) var selectionRequest: LLMRequest?
    private(set) var windowRequests: [LLMRequest] = []
    private(set) var checkRequests: [LLMFeature: Int] = [:]
    let contextSize: Int
    init(timeline: Timeline, shape: LatencyShape, findReply: String, contextSize: Int = 200_000) {
        self.timeline = timeline
        self.shape = shape
        self.findReply = findReply
        self.contextSize = contextSize
    }
    func status() -> ConnectorStatus { .ready }
    func skipSelectionLatency() { simulateSelectionLatency = false }
    func supportsImages() -> Bool { true }
    func models(refresh: Bool) -> [LLMModel] { [.init(id: "fixture", name: "Fixture", contextTokens: 200_000, source: .curated)] }
    func contextTokens(model: String) -> Int? { contextSize }
    func send(_ request: LLMRequest, model: String) async throws -> RawCompletion {
        if request.schemaName == "clips" {
            windowRequests.append(request)
            return RawCompletion(text: findReply, model: model, stop: .complete)
        }
        if request.schemaName == "clip_listen_through" {
            checkRequests[request.feature, default: 0] += 1
            return RawCompletion(text: #"{"problems":[]}"#, model: model, stop: .complete)
        }
        if request.schemaName == "clip_autopilot_outline" {
            return RawCompletion(text: #"{"throughLines":[],"beats":[]}"#, model: model, stop: .complete)
        }
        if request.schemaName == "clip_autopilot_moments" {
            selectionRequest = request
            findImages += request.images.count
            if simulateSelectionLatency { await timeline.sleep(shape.seconds(shape.findTokens), tag: "find") }
            return RawCompletion(text: findReply, model: model, stop: .complete)
        }
        guard let span = request.instruction.firstMatch(of: #/Plan the clip from word (\d+) to word (\d+)/#), let start = Int(span.1), let end = Int(span.2),
              let moment = request.instruction.firstMatch(of: #/moment (\d+) of (\d+)/#), let rank = Int(moment.1) else {
            throw LLMError.invalidOutput(reason: "not a Claude mode clip plan")
        }
        shown[rank] = (request.images.count, request.instruction.contains("Cover candidates:"))
        await timeline.sleep(shape.seconds(shape.planTokens[(rank - 1) % shape.planTokens.count]), tag: "plan\(rank)")
        if Task.isCancelled { throw LLMError.cancelled }
        // A plan with nothing to cut, built in typed parts so it type-checks quickly.
        var reply: [String: Any] = [:]
        let numbers: [String: Int] = ["captionWeight": 900, "wordsPerCaption": 3, "speed": 1, "musicPick": 0, "score": 9 - rank]
        let texts: [String: String] = ["title": "Clip \(rank)", "hook": "Hook \(rank)", "lengthReason": "", "captionStyle": "vox-bold", "captionReason": "punchy",
                                       "captionFont": "Roboto", "captionCase": "upper", "look": "original", "lookReason": "", "speedReason": "",
                                       "postText": "Post \(rank).", "verdict": "post", "scoreReason": "Clear.", "tone": "none", "toneSummary": ""]
        let lists = ["corrections", "cuts", "pauseCuts", "rewrites", "zooms", "music", "questions"]
        for (key, value) in numbers { reply[key] = value }
        reply["lookFix"] = false; reply["lookAlternatives"] = [String]()
        reply["parts"] = [["startWord": start, "endWord": end]]
        reply["not_in_take"] = ""; reply["musicTrackId"] = ""
        for (key, value) in texts { reply[key] = value }
        reply["look"] = rank == 2 ? "warmPrint" : "goldenHour"
        reply["lookAmount"] = rank == 2 ? 85 : 80
        for key in lists { reply[key] = [Any]() }
        reply["music"] = [["title": "Pulse", "mood": "driven", "prompt": "Instrumental, 120 BPM", "reason": "pace", "underVoiceDb": 18]]
        reply["frames"] = ["blur": [Any](), "cover": ["id": "", "reason": ""]]
        return RawCompletion(text: String(decoding: try JSONSerialization.data(withJSONObject: reply), as: UTF8.self), model: model, stop: .complete)
    }
}

/// The frame pass's stand-in decoder on virtual time: the whole-video sentence pass takes `passSeconds` (its first read
/// waits that long on the timeline, the rest return at once); opening scans and later reads take no time. Grey frames.
private final class PassDecoder: FrameDecoding {
    static let passSeconds = 30.0
    let timeline: Timeline
    let first = Mutex(true)
    init(timeline: Timeline) { self.timeline = timeline }
    func reader(source: URL, maximumEdge: Int, tolerance: Double) -> any FrameReading { PassReader(decoder: self, tolerance: tolerance) }
}

private struct PassReader: FrameReading {
    let decoder: PassDecoder
    let tolerance: Double
    func image(at time: Double) async throws -> (image: CGImage, time: Double) {
        if tolerance == FrameAnalyzer.sentenceTolerance, decoder.first.withLock({ first in defer { first = false }; return first }) {
            await decoder.timeline.sleep(PassDecoder.passSeconds, tag: "frames")
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw VoxClipError.decodeFailed("context") }
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 360))
        guard let image = context.makeImage() else { throw VoxClipError.decodeFailed("image") }
        return (image, time)
    }
}

private struct BlankVision: FrameObserving {
    func observe(_ image: CGImage, time: Double) throws -> FrameObservation { FrameObservation(time: time) }
}

/// The 29-minute benchmark's shape, synthetic: 2,900 words of short sentences over 1,740 s, a pause every few sentences.
private func benchmarkTranscript() -> Transcript {
    var seed: UInt64 = 20261107
    func next() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 11) / Double(1 << 53) }
    let vocabulary = "the so and we it that this is was to of in for on with but what like just really think know people software deals business clone because actually going right thing quality quantity build make every somebody nobody would could never always about there here time work product market users money".split(separator: " ").map(String.init)
    var words: [TimedWord] = []
    var time = 0.0
    while words.count < 2900 {
        let length = 6 + Int(next() * 17)
        for position in 0..<length where words.count < 2900 {
            var text = vocabulary[Int(next() * Double(vocabulary.count))]
            if position == length - 1 { text += "." }
            let spoken = 0.18 + next() * 0.3
            words.append(TimedWord(id: "w\(words.count)", text: text, start: time, end: time + spoken))
            time += spoken + 0.05 + next() * 0.1
        }
        time += next() < 0.2 ? 1.6 + next() * 1.5 : 0.3 + next() * 0.5
    }
    let scale = 1740 / (words.last?.end ?? 1)
    words = words.map { TimedWord(id: $0.id, text: $0.text, start: $0.start * scale, end: $0.end * scale) }
    return Transcript(words: words, language: "en", durationSeconds: 1740, engine: EngineRef(id: .whispercpp, engineVersion: "fixture"),
                      rawKey: String(repeating: "0", count: 64), createdAt: Date(timeIntervalSince1970: 0))
}

/// Find Clips' reply: five clips of about 35 s at five places, scored 9…5, as the lines that hold them.
private func findReply(_ transcript: Transcript) throws -> String {
    let words = transcript.words
    let clips: [[String: Any]] = (0..<5).map { index in
        let first = words.firstIndex { $0.start >= Double(index) * 330 + 30 } ?? 0
        let last = words.lastIndex { $0.end <= words[first].start + 35 } ?? first
        return ["title": "Moment \(index + 1)", "idea": "Idea \(index + 1).", "score": 9 - index,
                "kind": "stretch", "parts": [["startWord": first, "endWord": last]], "not_in_take": "",
                "captionStyle": "karaoke", "captionReason": "", "verdict": "post", "scoreReason": ""]
    }
    return String(decoding: try JSONSerialization.data(withJSONObject: ["clips": clips]), as: UTF8.self)
}

private func benchmarkProject(_ transcript: Transcript) throws -> Project {
    let shared = try FixtureLoader.sharedRoot(environment: [:])
    var project = try ProjectJSON.decode(Data(contentsOf: shared.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
    project.transcript = transcript
    project.media.source.durationSeconds = transcript.durationSeconds
    project.edits = ProjectEdits()
    return project
}

@Suite("Claude mode, headless: the CLI autopilot and its stub benchmark", .offlineFixtures)
struct CLIAutopilotTests {
    struct Run {
        let find: Double
        /// When each plan finished, by rank.
        let plans: [Double]
        /// When the pipeline took each clip, in the order it did.
        let taken: [Double]
        let mostPlansAtOnce: Int
        let timings: JSONValue
        let clips: [JSONValue]
        let music: [ProjectMusic]
        let exportedGrades: [ClipColorGrade?]
        /// When the frame pass finished, or -1 without one.
        var frames = -1.0
        var frameCount = 0
        var shown: [Int: (images: Int, frames: Bool)] = [:]
        var findImages = 0
    }

    /// The stub benchmark scene: the CLI's own pipeline (Find Clips, the top three planned at once, each applied as it is
    /// ready) over three latency stubs on virtual time.
    private func benchmark(shape: LatencyShape = LatencyShape(), frames: Bool = false, savedMusic: Bool = false) async throws -> Run {
        let transcript = benchmarkTranscript()
        let timeline = Timeline()
        let reply = try findReply(transcript)
        let main = LatencyStub(timeline: timeline, shape: shape, findReply: reply)
        let lanes = [LatencyStub(timeline: timeline, shape: shape, findReply: reply), LatencyStub(timeline: timeline, shape: shape, findReply: reply)]
        let shared = try SharedResources.locate()
        let catalog = try LLMCatalog(shared: shared)
        let clock = ClaudeModeClock()
        var project = try benchmarkProject(transcript)
        let dataRoot = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: dataRoot) }
        if savedMusic {
            let fixture = try ProjectJSON.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/music/music-project.voxclip")))
            var entry = try #require(fixture.music.last)
            entry.asset.file = project.id + "/music-pulse.wav"
            entry.title = "Pulse"
            let asset = MusicRenderInput.url(for: entry.asset, dataRoot: dataRoot)
            try FileManager.default.createDirectory(at: asset.deletingLastPathComponent(), withIntermediateDirectories: true)
            let wave = try PCMFile(url: asset, rate: 48_000, channels: 1, float: true)
            try wave.finish(expectedFrames: 384_000)
            project = try MusicProject.setting(entry, clipId: nil, in: project)
        }
        let start = project
        let pass = frames ? VideoFramePass(analyzer: FrameAnalyzer(vision: BlankVision(), decoder: PassDecoder(timeline: timeline), cache: nil),
                                           source: URL(fileURLWithPath: project.media.source.absolutePath),
                                           contentKey: project.media.source.contentKey, words: transcript.words) : nil
        let run = Task {
            try await CLIWorkflow.autopilot(project: start, connector: main, lanes: lanes, model: "fixture", preset: .best, count: 3,
                                            shared: shared, catalog: catalog, clock: clock, report: AutopilotReport(quiet: true),
                                            frames: pass, images: true, dataRoot: dataRoot) { project, clipID, _ in
                await timeline.take(ClipControlsProject.controls(for: clipID, in: project)?.colorGrade)
                return []
            }
        }
        if frames {
            // Find Clips and the frame pass wait together; the pass is the quicker.
            await timeline.waitForSends(2)
            await timeline.advance()
        }
        await timeline.waitForSends(1)
        await timeline.advance()
        // The three plans start together; the export waits for them all.
        for done in 0..<3 {
            await timeline.waitForSends(3 - done)
            await timeline.advance()
        }
        let made = try await run.value
        let finished = await timeline.finished
        var checks: [LLMFeature: Int] = [:]
        for stub in [main] + lanes { checks.merge(await stub.checkRequests, uniquingKeysWith: +) }
        #expect(finished.filter { $0.tag.hasPrefix("plan") }.count == 3 && checks == [.clipAutopilot: 3])
        let plans = (1...3).map { rank in finished.first { $0.tag == "plan\(rank)" }?.at ?? -1 }
        var shown: [Int: (images: Int, frames: Bool)] = [:]
        for stub in [main] + lanes { for (rank, value) in await stub.shown { shown[rank] = value } }
        var findImages = 0
        for stub in [main] + lanes { findImages += await stub.findImages }
        return Run(find: finished.first { $0.tag == "find" }?.at ?? -1, plans: plans, taken: await timeline.taken,
                   mostPlansAtOnce: await timeline.mostPlansAtOnce, timings: clock.json(), clips: made.clips, music: made.project.music,
                   exportedGrades: await timeline.exportedGrades,
                   frames: finished.first { $0.tag == "frames" }?.at ?? -1, frameCount: pass?.frameCount ?? 0, shown: shown, findImages: findImages)
    }

    @Test(.timeLimit(.minutes(1)))
    func legacyPresetBecomesAShapePlannerNote() async throws {
        let project = try benchmarkProject(benchmarkTranscript())
        let shared = try SharedResources.locate()
        let dataRoot = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: dataRoot) }
        let stub = LatencyStub(timeline: Timeline(), shape: LatencyShape(), findReply: #"{"clips":[]}"#)
        await stub.skipSelectionLatency()
        _ = try await CLIWorkflow.autopilot(project: project, connector: stub, lanes: [], model: "fixture", preset: .hooks, count: 3,
                                            shared: shared, catalog: LLMCatalog(shared: shared), clock: ClaudeModeClock(),
                                            report: AutopilotReport(quiet: true), dataRoot: dataRoot) { _, _, _ in [] }
        let request = try #require(await stub.selectionRequest)
        #expect(request.schemaName == "clip_autopilot_moments" && request.instruction.contains("first sentence is a hook"))
    }

    @Test(.timeLimit(.minutes(1)))
    func exportsEveryClipWithTheSeriesLookAndAmount() async throws {
        let run = try await benchmark()
        #expect(run.exportedGrades.count == 3)
        for grade in run.exportedGrades {
            #expect(grade?.preset == "goldenHour" && grade?.amount == 80)
        }
    }

    /// The whole video's frame pass starts with Find Clips and does not delay it (ADR-R48 part 2): on virtual time it runs
    /// from 0 beside Find Clips' 77 s, Find Clips still finishes at 77 s and the plans start then, and each plan request
    /// carries its clip's frames. `--timings` gains `frames` and each clip's `opening`.
    @Test(.timeLimit(.minutes(1)))
    func musicWithoutAMatchingLocalTrackStaysPending() async throws {
        let run = try await benchmark()
        #expect(run.clips.count == 3)
        for clip in run.clips {
            #expect(clip[ai: "music"] == .string("pending"))
            #expect(clip[ai: "pending"].aiArray.contains(.string("music")))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func matchingLocalTrackIsAttachedWithoutChangingTheOriginal() async throws {
        let run = try await benchmark(savedMusic: true)
        #expect(run.clips.count == 3 && run.music.count == 4)
        for clip in run.clips {
            let entry = try #require(run.music.first { $0.clipId == clip[ai: "clipId"].aiString })
            let report = clip[ai: "music"]
            #expect(report[ai: "trackId"] == .string(entry.id))
            #expect(report[ai: "gainDb"] == .number(-24.5) && report[ai: "ducking"] == .bool(false))
            #expect(!clip[ai: "pending"].aiArray.contains(.string("music")))
        }
        #expect(run.music.first?.id == "music-full" && run.music.first?.clipId == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func theFramePassRunsBesideFindClipsAndEachPlanCarriesItsFrames() async throws {
        let shape = LatencyShape()
        let plain = try await benchmark(shape: shape)
        let run = try await benchmark(shape: shape, frames: true)
        #expect(abs(run.frames - PassDecoder.passSeconds) < 1e-9, "the pass started at 0, beside Find Clips")
        #expect(run.find == plain.find && abs(run.find - 77) < 0.01, "Find Clips is not delayed")
        #expect(run.plans == plain.plans && run.taken == plain.taken, "\(run.plans) vs \(plain.plans)")
        // About one frame per sentence of the whole recording; a clip takes at most 24 of them.
        #expect(run.frameCount > 100, "\(run.frameCount) sentence frames")
        #expect(run.findImages == 0)
        #expect((1...3).allSatisfy { rank in
            guard let shown = run.shown[rank] else { return false }
            return shown.frames && shown.images > 0 && shown.images <= FrameSampling.maximumSentences
        }, "\(run.shown)")
        #expect(plain.shown.values.allSatisfy { $0.images == 0 && !$0.frames })
        for clip in run.clips {
            #expect(clip[ai: "frames"][ai: "images"] == .bool(true))
            #expect((clip[ai: "frames"][ai: "sent"].aiDouble ?? 0) > 0)
        }
        let stages = run.timings[ai: "stages"].aiArray.compactMap { $0[ai: "stage"].aiString }
        #expect(stages.filter { $0 == "frames" }.count == 1 && stages.filter { $0 == "opening" }.count == 3, "\(stages)")
        #expect(!plain.timings[ai: "stages"].aiArray.contains { $0[ai: "stage"].aiString == "frames" })
    }

    @Test(.timeLimit(.minutes(1)))
    func thePlansOverlapButExportWaitsForTheSeries() async throws {
        let shape = LatencyShape()
        let run = try await benchmark(shape: shape)
        #expect(run.mostPlansAtOnce == 3, "the top three plan at once")
        let slowest = try #require(run.plans.max())
        #expect(run.taken == Array(repeating: slowest, count: 3), "\(run.taken) vs \(run.plans)")
        #expect(abs(run.find - shape.seconds(shape.findTokens)) < 1e-9 && abs(run.find - 77) < 0.01)
        #expect(run.clips.count == 3 && run.clips.allSatisfy { $0[ai: "error"] == .null })
        // The numbers. Before (until 2026-11-07) every clip waited for the slowest plan and then applied one after another;
        // now each applies at its own plan's finish. `plans` are finish times from the start; apply is about a second.
        let apply = 1.0, transcription = 53.0
        let quickest = run.plans.min() ?? 0
        let before = (first: slowest + apply, all: slowest + 3 * apply)
        let after = (first: quickest + apply, best: run.plans[0] + apply, all: slowest + apply)
        let warm = LatencyShape(startup: 0.5)
        let warmFirst = warm.seconds(warm.findTokens) + (warm.planTokens.map(warm.seconds).min() ?? 0) + apply
        let durations = run.plans.map { $0 - run.find }
        print(String(format: "claude-mode stub benchmark: find %.1f s; plans by rank %.1f / %.1f / %.1f s, three at once; first clip before %.1f s, after %.1f s (the best clip %.1f s); all three before %.1f s, after %.1f s; from the video (+%.0f s local transcription) first clip before %.1f s, after %.1f s; with a 0.5 s warm start %.1f s",
                     run.find, durations[0], durations[1], durations[2], before.first, after.first, after.best, before.all, after.all,
                     transcription, before.first + transcription, after.first + transcription, warmFirst + transcription))
        #expect(after.first < before.first && before.first - after.first > 25, "streaming takes the first clip at the quickest plan")
        // The CLI's timings name each stage it ran, numbers only.
        let stages = run.timings[ai: "stages"].aiArray.compactMap { $0[ai: "stage"].aiString }
        #expect(stages.filter { $0 == "find" }.count == 1 && stages.filter { $0 == "plan" }.count == 3 && stages.filter { $0 == "apply" }.count == 3)
        #expect(run.timings[ai: "firstClipSeconds"] != .null && run.timings[ai: "totalSeconds"].aiDouble != nil)
    }

    @Test func longTakeUsesFindClipsWindowsThroughTheEnd() async throws {
        var transcript = benchmarkTranscript()
        transcript.words = (0..<9_000).map { index in
            TimedWord(id: "long-\(index)", text: "Marker\(index).", start: Double(index), end: Double(index) + 0.6)
        }
        transcript.durationSeconds = 9_000
        let project = try benchmarkProject(transcript)
        let shared = try SharedResources.locate()
        let connector = LatencyStub(timeline: Timeline(), shape: LatencyShape(), findReply: #"{"clips":[]}"#, contextSize: 8_192)
        let dataRoot = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: dataRoot) }
        let made = try await CLIWorkflow.autopilot(project: project, connector: connector, lanes: [], model: "fixture", preset: .best,
                                                   count: 1, shared: shared, catalog: LLMCatalog(shared: shared), clock: ClaudeModeClock(),
                                                   report: AutopilotReport(quiet: true), dataRoot: dataRoot, export: { _, _, _ in [] })
        let windows = await connector.windowRequests
        #expect(made.found == 0)
        #expect(windows.count > 1)
        #expect(windows.first?.cachedBlock?.contains("Marker0.") == true)
        #expect(windows.last?.cachedBlock?.contains("Marker8999.") == true)
    }

    @Test func quotesNoteMatchesThePlannerMinimum() async throws {
        let project = try benchmarkProject(benchmarkTranscript())
        let shared = try SharedResources.locate()
        let connector = LatencyStub(timeline: Timeline(), shape: LatencyShape(), findReply: #"{"clips":[]}"#)
        await connector.skipSelectionLatency()
        let dataRoot = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: dataRoot) }
        _ = try await CLIWorkflow.autopilot(project: project, connector: connector, lanes: [], model: "fixture", preset: .quotes,
                                            count: 1, shared: shared, catalog: LLMCatalog(shared: shared), clock: ClaudeModeClock(),
                                            report: AutopilotReport(quiet: true), dataRoot: dataRoot, export: { _, _, _ in [] })
        let request = try #require(await connector.selectionRequest)
        #expect(request.instruction.contains("quotable lines of 6 to 15 seconds"))
        #expect(request.instruction.contains("\n<outline>\n"))
    }

    @Test func theCommandValidatesItsOptions() throws {
        #expect(throws: (any Error).self) { try Autopilot.parse(["--open", "/tmp/x.mov", "--connector", "nope"]) }
        #expect(throws: (any Error).self) { try Autopilot.parse(["--open", "/tmp/x.mov", "--connector", "claude-code", "--count", "0"]) }
        #expect(throws: (any Error).self) { try Autopilot.parse(["--open", "/tmp/x.mov", "--connector", "claude-code", "--preset", "custom"]) }
        #expect(throws: (any Error).self) { try Autopilot.parse(["--open", "/tmp/x.mov", "--connector", "claude-code", "--aspect", "source"]) }
        let options = try Autopilot.parse(["--open", "/tmp/x.mov", "--connector", "claude-code", "--timings", "--json"])
        #expect(options.count == 3 && options.aspect == "9:16" && options.timings && options.preset == "best")
    }
}

#if DEBUG
import AppKit
import AVFoundation
import SwiftUI
import VoxClipCore
@_spi(Testing) import VoxClipMedia

// `-rewriteSmoke <dir>`: the Rewrite flow driven through realistic stuck states before a build is handed over
// (doc/release.md). Each scenario opens the real `RewriteSession` on a small fixture with scripted stand-ins
// (DebugRewriteSmokeStubs.swift), clicks only what a user could click, and after every step reads the panel as it is
// drawn: its task model and, offscreen in a window that is never shown, its view and accessibility tree. The invariants
// I1–I7 and I10 are checked at every step (I8–I9 at the end of S10–S12 and S14–S15) and written to rewrite-smoke.json and summary.txt.

@MainActor enum DebugRewriteSmoke {
    // MARK: Report

    struct Control: Encodable, Equatable {
        let id: String
        let title: String
        let enabled: Bool
        /// "model" (the task's actions), "evidence" (layout markers) or "ax" (the accessibility tree).
        let source: String
        let role: String
        /// It moves the Rewrite on: a primary, link, chip, Stop, confirm or an enabled row button.
        let acts: Bool
    }
    struct Snapshot: Encodable {
        var state = "closed"
        var headline = ""
        var sub: String?
        var cards: [String] = []
        var texts: [String] = []
        var controls: [Control] = []
        var disabledReasons: [String: String] = [:]
        var textFields = 0
        var footer: String?
        var resolverRunning = false
        var paidTakes = 0
        var quotes: [String] = []
        /// The phrase quotes as the panel drew them (`voice.quote.{n}` evidence).
        var drawnQuotes: [String] = []
        /// Each take: "phrase 2 take 1: 1.4 s, passed" or its failure reason.
        var takes: [String] = []
        /// Each voice change's pre-pay timing: "2: estimate 0.9 s, slot 1.1 s, fits".
        var timings: [String] = []
    }
    struct Check: Encodable {
        let invariant: String
        let passed: Bool
        let detail: String
        /// A failure the stucktakes track has not fixed yet: reported, not counted.
        var knownFailing = false
    }
    struct Step: Encodable {
        let index: Int
        let action: String
        let snapshot: Snapshot
        let checks: [Check]
        var capture: String?
        /// Wall time since the previous step ended: the action, settling and this observation.
        var seconds = 0.0
        /// What kept the session busy while the step settled, in seconds by reason ("takes", "lipsync", …).
        var waits: [String: Double] = [:]
    }
    struct Scenario: Encodable {
        let id: String
        let title: String
        var steps: [Step] = []
        var completed = false
        var requests: [RewriteSmokeRequestRecord] = []
        var syntheses = 0
        var seconds = 0.0
        /// Opening the fixture: its recording (once per script and run), project, editor, session and consent record.
        var setupSeconds = 0.0
        /// Every step's waits added up, by reason.
        var waits: [String: Double] = [:]
        var error: String?
        /// Where the driver found nothing a user could click on.
        var stuck: String?
        var passed: Bool { error == nil && steps.allSatisfy { $0.checks.allSatisfy { $0.passed || $0.knownFailing } } }
    }
    struct Report: Encodable {
        let schema = "voxclip-rewrite-smoke/1"
        let build: String
        var scenarios: [Scenario] = []
        var allowedDisabled: [String: String] = DebugRewriteSmoke.allowedDisabled
        var knownFailing: [String: String] = DebugRewriteSmoke.knownFailing
        var seconds = 0.0
        /// Making each synthetic recording, by part ("movie", "content key", "envelope"), in seconds.
        var recordingSeconds: [String: Double] = [:]
        var passed: Bool { scenarios.allSatisfy(\.passed) }
    }
    /// Invariants reported as known failures (`-rewriteSmokeKnownFailing I2,I7`): still printed, not counted in the exit code.
    nonisolated static let knownFailing: [String: String] = {
        guard let index = CommandLine.arguments.firstIndex(of: "-rewriteSmokeKnownFailing"), index + 1 < CommandLine.arguments.count else { return [:] }
        return Dictionary(uniqueKeysWithValues: CommandLine.arguments[index + 1].split(separator: ",").map { (String($0), "not fixed on this build yet") })
    }()
    /// `-rewriteSmokeLengths realistic|exact|both` (default both): the take-length passes, false for realistic lengths.
    nonisolated static let lengthPasses: [Bool] = {
        guard let index = CommandLine.arguments.firstIndex(of: "-rewriteSmokeLengths"), index + 1 < CommandLine.arguments.count else { return [false, true] }
        switch CommandLine.arguments[index + 1] {
        case "realistic": return [false]
        case "exact": return [true]
        default: return [false, true]
        }
    }()
    /// I2's explicit exceptions: a disabled control allowed to show, with why. Empty: every disabled control fails.
    nonisolated static let allowedDisabled: [String: String] = [:]

    // MARK: Entry

    static func run(app: AppModel, directory: URL) async -> Bool {
        let started = ProcessInfo.processInfo.systemUptime
        var report = Report(build: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "debug")
        let previous = app.settings
        defer { app.settings = previous }
        app.settings.values["voiceLab.enabled"] = .bool(true)
        app.settings.values["voiceLab.betaNoticeAccepted"] = .bool(true)
        app.settings.values["voiceLab.providerConsent.elevenlabs"] = .bool(true)
        let only = CommandLine.arguments.firstIndex(of: "-rewriteSmokeOnly").flatMap { index in
            index + 1 < CommandLine.arguments.count ? Set(CommandLine.arguments[index + 1].split(separator: ",").map(String.init)) : nil
        }
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) } catch {}
        // Realistic take lengths first, then every scenario again with takes that fill their slots exactly ("S4-exact").
        let runs = lengthPasses.flatMap { exact in
            scenarios.filter { (only?.contains($0.id) ?? true) && !(exact && $0.fixture.voice.exactFit) }.map { (exact, $0) }
        }
        for (exact, definition) in runs {
            let begun = ProcessInfo.processInfo.systemUptime
            let id = exact ? definition.id + "-exact" : definition.id
            var scenario = Scenario(id: id, title: definition.title + (exact ? " (takes fill their slots exactly)" : ""))
            let harness = Harness(app: app, directory: directory, scenario: id)
            let keys = app.providerKeyStoreOverride
            defer { app.providerKeyStoreOverride = keys }
            var fixture = definition.fixture
            if exact { fixture.voice.exactFit = true }
            do {
                try await harness.open(fixture)
                scenario.setupSeconds = ProcessInfo.processInfo.systemUptime - begun
                progress("\(id) opened in \(seconds(scenario.setupSeconds))")
                try await definition.drive(harness)
            } catch Failure.missing(let control, let shown) {
                // A dead end: I1 and I5 report it; the scenario stops where a user would.
                harness.stuck = "no control \(control): \(shown)"
            } catch { harness.error = String(describing: error) }
            scenario.steps = harness.steps
            scenario.completed = harness.completed || (definition.mayEndUnchanged && harness.ended)
            scenario.error = harness.error
            scenario.stuck = harness.stuck
            scenario.requests = await harness.connector?.records ?? []
            scenario.syntheses = RewriteSmokeHTTP.script.withLock { $0.syntheses }
            if definition.requiresCompletion {
                let applied = harness.completed
                // S9 stops the fix that would have shortened its only change: Done with the words as recorded completes it.
                let ended = !applied && definition.mayEndUnchanged && harness.ended
                let check = Check(invariant: "I5", passed: applied || ended,
                    detail: applied ? "Rewrite applied" : ended ? "Rewrite ended with Done, the original words kept"
                        : "Rewrite not applied: " + (harness.steps.last.map { summary($0.snapshot) } ?? "no steps"))
                var checks = [check]
                // Takes that fill their slots keep the source video whatever length the scenario's realistic takes have.
                if let mode = exact && definition.video != nil ? .source : definition.video {
                    let modes = harness.appliedVideoModes
                    checks.append(Check(invariant: "I8", passed: modes.contains(mode),
                        detail: "applied video: " + (modes.isEmpty ? "none" : modes.map(\.rawValue).joined(separator: ", ")) + ", expected \(mode.rawValue)"))
                }
                if let voiced = definition.voiced {
                    let count = harness.appliedVideoModes.count
                    checks.append(Check(invariant: "I9", passed: count == voiced,
                        detail: "\(count) of \(voiced) voice change\(voiced == 1 ? "" : "s") applied in your voice"))
                }
                if var last = scenario.steps.popLast() {
                    var completed = Step(index: last.index, action: last.action, snapshot: last.snapshot, checks: last.checks + checks, capture: last.capture)
                    completed.seconds = last.seconds; completed.waits = last.waits
                    scenario.steps.append(completed)
                }
            }
            harness.close()
            scenario.seconds = ProcessInfo.processInfo.systemUptime - begun
            scenario.waits = scenario.steps.reduce(into: [:]) { total, step in total.merge(step.waits, uniquingKeysWith: +) }
            progress("\(id) \(scenario.passed ? "ok" : "FAILED") in \(seconds(scenario.seconds)) · \(timingLine(scenario))")
            report.scenarios.append(scenario)
            // The partial report after every scenario: a pass stopped at its deadline still shows what finished.
            report.recordingSeconds = recordingSeconds
            report.seconds = ProcessInfo.processInfo.systemUptime - started
            write(report, to: directory)
        }
        report.recordingSeconds = recordingSeconds
        report.seconds = ProcessInfo.processInfo.systemUptime - started
        write(report, to: directory)
        let renders = VideoDurationRenderReadiness.debugPreparations
        progress("finished in \(seconds(report.seconds)) · recordings: " + recordingSeconds.sorted { $0.key < $1.key }
            .map { "\($0.key) \(seconds($0.value))" }.joined(separator: ", ")
            + " · \(renders.count) duration renders prepared in \(seconds(renders.seconds)) (audio staging \(seconds(renders.build)))")
        return report.passed
    }

    private static func write(_ report: Report, to directory: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(report) { try? data.write(to: directory.appendingPathComponent("rewrite-smoke.json"), options: .atomic) }
        // One result per check, as the UI process tests read them: "S3 step 4 I1: …".
        struct Result: Encodable { let name: String; let passed: Bool }
        let results = report.scenarios.flatMap { scenario in
            (scenario.error.map { [Result(name: "\(scenario.id) harness error: \($0)", passed: false)] } ?? [])
                + scenario.steps.flatMap { step in
                    step.checks.map { Result(name: "\(scenario.id) step \(step.index) \($0.invariant): \($0.detail)", passed: $0.passed) }
                }
        }
        if let data = try? encoder.encode(results) { try? data.write(to: directory.appendingPathComponent("results.json"), options: .atomic) }
        var lines = ["Rewrite smoke: \(report.passed ? "PASSED" : "FAILED") · \(report.scenarios.count) scenarios · \(String(format: "%.1f", report.seconds)) s"]
        for scenario in report.scenarios {
            let failures = scenario.steps.flatMap { step in step.checks.filter { !$0.passed }.map { (step, $0) } }
            let state = scenario.passed ? "ok" : "FAILED"
            lines.append("\(scenario.id) \(state) · \(scenario.title) · \(scenario.steps.count) steps · \(scenario.completed ? "applied" : "not applied") · \(String(format: "%.1f", scenario.seconds)) s")
            lines.append("  \(scenario.id) timing: \(timingLine(scenario))")
            if let error = scenario.error { lines.append("  \(scenario.id): harness error: \(error)") }
            if let stuck = scenario.stuck { lines.append("  \(scenario.id): stopped, \(stuck)") }
            for (step, check) in failures {
                lines.append("  \(scenario.id) step \(step.index) (\(step.action)): \(check.invariant) \(check.knownFailing ? "FAILED (known)" : "FAILED"), \(check.detail)")
            }
        }
        let text = lines.joined(separator: "\n") + "\n"
        try? Data(text.utf8).write(to: directory.appendingPathComponent("summary.txt"), options: .atomic)
    }

    // MARK: Timing

    /// A progress line on stdout as it happens ("rewrite-smoke: S3 ok in 12.4 s · …"); the UI process tests relay these.
    static func progress(_ line: String) {
        FileHandle.standardOutput.write(Data(("rewrite-smoke: " + line + "\n").utf8))
    }
    static func seconds(_ value: Double) -> String { String(format: "%.1f s", value) }
    /// A scenario's setup, its slowest steps and what it waited on most.
    static func timingLine(_ scenario: Scenario) -> String {
        let slowest = scenario.steps.sorted { $0.seconds > $1.seconds }.prefix(3)
            .map { "step \($0.index) \(seconds($0.seconds)) (\($0.action.prefix(48)))" }
        let waits = scenario.waits.sorted { $0.value > $1.value }.prefix(4).map { "\($0.key) \(seconds($0.value))" }
        return "setup \(seconds(scenario.setupSeconds)); slowest " + (slowest.isEmpty ? "none" : slowest.joined(separator: ", "))
            + "; waits " + (waits.isEmpty ? "none" : waits.joined(separator: ", "))
    }
    /// Seconds spent making recordings this run, by part.
    private static var recordingSeconds: [String: Double] = [:]
    private static func timed<T>(_ part: String, _ work: () async throws -> T) async rethrows -> T {
        let start = ProcessInfo.processInfo.systemUptime
        defer { recordingSeconds[part, default: 0] += ProcessInfo.processInfo.systemUptime - start }
        return try await work()
    }

    /// One line of what the panel shows: its headline, footer and the controls that act.
    static func summary(_ snapshot: Snapshot) -> String {
        guard snapshot.state != "closed" else { return "Rewrite closed" }
        let acting = snapshot.controls.filter { $0.acts && $0.enabled }.map { "[\($0.title)]" }
        let lines = snapshot.texts.filter { !$0.isEmpty }.prefix(3).map { "'\($0)'" }
        return "panel shows \(snapshot.headline.isEmpty ? "no headline" : "'\(snapshot.headline)'")"
            + (lines.isEmpty ? "" : ", " + lines.joined(separator: ", "))
            + (acting.isEmpty ? ", no control that acts" : ", controls " + acting.joined(separator: " "))
    }

    // MARK: Fixture

    /// A small take: words with natural gaps and sentence pauses, and 24 kHz source audio that has speech under each word.
    struct Fixture {
        var script = DebugRewriteSmoke.baseScript
        /// The first word of the Rewrite's selection (a clip-start fragment starts mid-sentence).
        var firstWord = 0
        var lastWord: Int? = nil
        var rewrites: [RewriteSmokeReply]
        var fits: [RewriteSmokeFit] = []
        /// The Rewrite thread's scripted replies, JSON objects in order (DebugRewriteSmokeThread.swift).
        var followups: [String] = []
        var voice = RewriteSmokeVoiceScript()
        /// The sentence (0-based) a guest speaks, in a 200 Hz voice the scripted voice check hears as someone else; the
        /// transcript then labels every word's speaker.
        var guestSentence: Int? = nil
        /// Broadband noise between the words, as a car's road noise, quiet enough that the gaps still read as pauses: the
        /// voice check hears it as someone else.
        var roadNoise = false
        /// The owner's pitch per sentence (0-based), as recordings on other microphones: the scripted voice check hears
        /// 120 Hz (the default) as the consent statement's own voice, 135 Hz at 35° from it (passes) and 150 Hz at 70°
        /// (blocked on its own, but within 35° of a 135 Hz reference).
        var ownerPitches: [Int: Double] = [:]
        /// One clip from `firstWord` to the last sentence but one, active, so the Rewrite is inside it (the whole-clip revoice's
        /// scenes).
        var wholeClip = false
        /// Every "um" in the script is cut, as Make it postable tightens fillers.
        var cutFillers = false
        /// The word (0-based) whose end touches the next word's start with no silence, as Whisper's back-to-back word ends
        /// do (transcription.md §5.5).
        var touchingAfter: Int? = nil
        /// Words (0-based) the user cut before the Rewrite, as the user's own tightening (S-seam-cut).
        var cutWords: [Int] = []
        /// Every sentence pause in the clip is tightened (a 0.5 s threshold, 0.15 s kept), so the clip as edited is shorter
        /// than its source span (the whole-clip revoice's S-revoice-whole-tightened).
        var tightenPauses = false
    }
    nonisolated static let baseScript = "Today I want to show you how cloud tools edit video. First we record a short clip in one take. "
        + "Then we fix the words we got wrong. We keep the pauses that sound natural and remove the ones that drag. "
        + "The captions follow the words as they change, so nobody has to retype them. Every change is checked before anything is sent "
        + "to a voice service. Finally we export the clip and share it with our friends. That is the whole idea, and it only takes "
        + "a few minutes from start to finish."

    static func project(_ fixture: Fixture, root: URL, shared: SharedResources) async throws -> (Project, AudioEnvelope) {
        var project = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/voice-lab/passage-render-v3.voxclip")))
        project.id = UUID().uuidString.lowercased()
        project.voiceLab.segments = []; project.voiceLab.assets = []
        project.edits = ProjectEdits()
        let recording = try await recording(script: fixture.script, root: root, guestSentence: fixture.guestSentence, roadNoise: fixture.roadNoise,
                                            ownerPitches: fixture.ownerPitches, touchingAfter: fixture.touchingAfter)
        project.media.source.absolutePath = recording.movie.path
        project.media.source.relativePath = recording.movie.lastPathComponent
        project.media.source.sizeBytes = recording.sizeBytes
        project.media.source.contentKey = recording.contentKey
        project.media.source.video = MediaVideo(width: sourceVideoSize.width, height: sourceVideoSize.height, frameRate: 30, rotationDegrees: 0)
        project.media.source.durationSeconds = recording.duration
        project.media.source.audio?.sampleRate = recording.rate
        var words = recording.words
        // A transcript's times are decimals on the source grid; the fixture's are sums of floats. A cut word that touches the
        // next one has their shared boundary put on the grid, as the user's Whisper times are (S-seam-cut).
        for index in fixture.cutWords where index == fixture.touchingAfter && words.indices.contains(index + 1) {
            let rate = Double(recording.rate)
            let boundary: Double = EditingPrimitives.jsRound(words[index].end * rate) / rate
            words[index].end = boundary; words[index + 1].start = boundary
        }
        project.transcript?.words = words
        project.transcript?.durationSeconds = recording.duration
        project.transcript?.language = "en"
        // The clip ends a sentence before the recording does: the voice is levelled against the speech beside it.
        let ends = recording.words.indices.filter { recording.words[$0].text.hasSuffix(".") }
        if fixture.wholeClip, recording.words.indices.contains(fixture.firstWord), let end = ends.dropLast().last {
            let first = recording.words[fixture.firstWord]
            let last = recording.words[end]
            project.edits.clips = [ClipRange(id: "clip-whole", startWordId: first.id, endWordId: last.id, title: "Whole")]
            project.edits.activeClipId = "clip-whole"
        }
        if fixture.cutFillers { project.edits.cutWordIds = recording.words.filter { $0.text == "um" }.map(\.id) }
        project.edits.cutWordIds += fixture.cutWords.filter(recording.words.indices.contains).map { recording.words[$0].id }
        if fixture.tightenPauses {
            project.edits.pauseThresholdSeconds = 0.5
            project.edits.cutPauseIds = try detectPauses(recording.words, thresholdSeconds: 0.5).map(\.id)
        }
        return (project, recording.envelope)
    }

    /// One script's synthetic recording: its words, audio envelope and source movie with the movie's content key.
    struct Recording {
        let words: [TimedWord]
        let duration: Double
        let rate: Int
        let movie: URL
        let sizeBytes: Int64
        let contentKey: String
        let envelope: AudioEnvelope
    }
    /// Recordings made this run, by data folder and script: every scenario and length pass on the same script opens the
    /// same movie instead of synthesizing, hashing and keying it again.
    private static var recordings: [String: Recording] = [:]

    static func recording(script: String, root: URL, guestSentence: Int? = nil, roadNoise: Bool = false,
                          ownerPitches: [Int: Double] = [:], touchingAfter: Int? = nil) async throws -> Recording {
        let pitchKey = ownerPitches.keys.sorted().map { "\($0):\(ownerPitches[$0] ?? 0)" }.joined(separator: ",")
        let cacheKey = root.standardizedFileURL.path + "\n" + script + "\n\(guestSentence ?? -1)\n\(roadNoise)\n" + pitchKey
            + "\n\(touchingAfter ?? -1)"
        if let cached = recordings[cacheKey], FileManager.default.fileExists(atPath: cached.movie.path) { return cached }
        var words: [TimedWord] = []
        var guestWords: Set<String> = []
        var pitches: [String: Double] = [:]
        var time = 0.6
        var sentence = 0
        for (index, text) in script.split(separator: " ").enumerated() {
            let length: Double = 0.1 + 0.045 * Double(text.count)
            let guest = guestSentence == sentence
            let speaker: String? = guestSentence == nil ? nil : guest ? "guest" : "owner"
            words.append(TimedWord(id: "s\(index)", text: String(text), start: time, end: time + length, speaker: speaker))
            if guest { guestWords.insert("s\(index)") }
            if let pitch = ownerPitches[sentence] { pitches["s\(index)"] = pitch }
            time += length + (index == touchingAfter ? 0 : text.hasSuffix(".") ? 0.6 : text.hasSuffix(",") ? 0.25 : 0.07)
            if text.hasSuffix(".") { sentence += 1 }
        }
        let duration = (time + 1.0).rounded(.up)
        let rate = 24_000
        var pcm = [Float](repeating: 0, count: Int(duration) * rate)
        for index in pcm.indices {
            let seconds: Double = Double(index) / Double(rate)
            pcm[index] = Float(0.001 * sin(2 * Double.pi * 60 * seconds))
        }
        if roadNoise {
            var state: UInt32 = 0x9E37_79B9
            for index in pcm.indices {
                state = state &* 1_664_525 &+ 1_013_904_223
                pcm[index] = Float(Int(state >> 16) % 2_001 - 1_000) / 1_000 * 0.004
            }
        }
        for word in words {
            let first = Int(word.start * Double(rate)), last = min(pcm.count, Int(word.end * Double(rate)))
            let pitch: Double = guestWords.contains(word.id) ? 200 : pitches[word.id] ?? 120
            for index in first..<last {
                let seconds: Double = Double(index) / Double(rate)
                pcm[index] = Float(0.1 * sin(2 * Double.pi * pitch * seconds))
            }
        }
        // The source is a movie, as a recording is: Cut and Match video prepare their render offscreen from its frames.
        let movie = try await timed("movie") { try await sourceMovie(pcm, rate: rate, seconds: Int(duration), root: root) }
        let contentKey = try await timed("content key") { try JSONProjectStore.contentKey(for: movie) }
        let envelope = await timed("envelope") { VoiceLabTakeProcessing.envelope(pcm, sampleRate: rate) }
        let recording = Recording(words: words, duration: duration, rate: rate, movie: movie,
            sizeBytes: Int64((try? FileManager.default.attributesOfItem(atPath: movie.path)[.size] as? Int) ?? 0),
            contentKey: contentKey, envelope: envelope)
        recordings[cacheKey] = recording
        return recording
    }

    nonisolated static let sourceVideoSize = (width: 160, height: 90)

    /// A small synthetic recording: `seconds` of 160×90 H.264 at 30 fps (a grey frame with a bar that moves each second),
    /// interleaved with the fixture's PCM as 24 kHz LPCM. Written at run time into `root` (the smoke's temporary data
    /// folder), once per audio; nothing is read from or kept in the source tree.
    static func sourceMovie(_ pcm: [Float], rate: Int, seconds: Int, root: URL) async throws -> URL {
        // Keyed by the raw samples: a training WAV refuses a take as long as S16's.
        let key = VoiceLabFingerprint.bytes(pcm.withUnsafeBufferPointer { Data(buffer: $0) } + Data("\(rate)".utf8)).prefix(16)
        let destination = root.appendingPathComponent("smoke-source-\(key).mov")
        if FileManager.default.fileExists(atPath: destination.path) { return destination }
        // Written under a private name and moved into place when complete: the writer creates its file as soon as it
        // starts, so a caller asking for the same samples meanwhile would otherwise get a half-written movie.
        let staging = root.appendingPathComponent("smoke-source-\(key)-\(UUID().uuidString).writing.mov")
        let (width, height) = sourceVideoSize
        let writer = try AVAssetWriter(outputURL: staging, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 40_000, AVVideoMaxKeyFrameIntervalKey: 30, AVVideoExpectedSourceFrameRateKey: 30]])
        video.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(rate), channels: 1, interleaved: true) else {
            throw Failure.setup("no 16-bit PCM format")
        }
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: format.formatDescription)
        audio.expectsMediaDataInRealTime = false
        writer.add(video); writer.add(audio)
        var frames: [CVPixelBuffer] = []
        for second in 0..<10 {
            var buffer: CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess,
                  let buffer else { throw Failure.setup("no pixel buffer") }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                let row = CVPixelBufferGetBytesPerRow(buffer)
                let pixels = base.assumingMemoryBound(to: UInt8.self)
                for y in 0..<height {
                    for x in 0..<width {
                        let value: UInt8 = x / 16 == second ? 200 : 90
                        let offset = y * row + x * 4
                        pixels[offset] = value; pixels[offset + 1] = value; pixels[offset + 2] = value; pixels[offset + 3] = 255
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            frames.append(buffer)
        }
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        // Each input is fed on its own queue as the writer asks for it, and finished as soon as its data runs out. A
        // single loop polling both inputs could wait forever when a slow encoder (hosted runners) left neither ready.
        let feed = MovieFeed(pcm: Array(pcm.prefix(seconds * rate)), rate: rate, format: format, frames: frames, total: seconds * 30,
            audio: audio, video: video, adaptor: adaptor)
        let fed = await feed.run()
        writer.endSession(atSourceTime: CMTime(value: Int64(seconds), timescale: 1))
        if fed { await writer.finishWriting() } else { writer.cancelWriting() }
        guard fed, writer.status == .completed else {
            try? FileManager.default.removeItem(at: staging)
            throw writer.error ?? CocoaError(.fileWriteUnknown)
        }
        do { try FileManager.default.moveItem(at: staging, to: destination) } catch {
            // Another caller finished the same movie first: keep theirs.
            try? FileManager.default.removeItem(at: staging)
            guard FileManager.default.fileExists(atPath: destination.path) else { throw error }
        }
        return destination
    }

    /// `count` samples of `pcm` from `start` as one 16-bit LPCM sample buffer.
    nonisolated static func lpcm(_ pcm: [Float], from start: Int, count: Int, rate: Int, format: AVAudioFormat) throws -> CMSampleBuffer {
        var bytes = Data(count: count * 2)
        bytes.withUnsafeMutableBytes { raw in
            for index in 0..<count {
                let value: Float = max(-1, min(1, pcm[start + index])) * 32_767
                raw.storeBytes(of: Int16(value).littleEndian, toByteOffset: index * 2, as: Int16.self)
            }
        }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes.count,
                  blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: bytes.count,
                  flags: 0, blockBufferOut: &block) == noErr, let block,
              bytes.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0,
                  dataLength: $0.count) }) == noErr else { throw Failure.setup("no audio block") }
        let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(rate)),
            presentationTimeStamp: CMTime(value: Int64(start), timescale: CMTimeScale(rate)), decodeTimeStamp: .invalid)
        return try CMSampleBuffer(dataBuffer: block, formatDescription: format.formatDescription, numSamples: count,
            sampleTimings: [timing], sampleSizes: [2])
    }

    /// Feeds the synthetic movie's two writer inputs, each on its own queue, until both are finished.
    nonisolated final class MovieFeed: @unchecked Sendable {
        private let pcm: [Float]
        private let rate: Int
        private let format: AVAudioFormat
        private let frames: [CVPixelBuffer]
        private let total: Int
        private let audio: AVAssetWriterInput
        private let video: AVAssetWriterInput
        private let adaptor: AVAssetWriterInputPixelBufferAdaptor
        private let audioQueue = DispatchQueue(label: "voxclip.smoke.movie.audio")
        private let videoQueue = DispatchQueue(label: "voxclip.smoke.movie.video")
        /// Touched only on `audioQueue` and `videoQueue` respectively.
        private var written = 0, frame = 0

        init(pcm: [Float], rate: Int, format: AVAudioFormat, frames: [CVPixelBuffer], total: Int, audio: AVAssetWriterInput,
             video: AVAssetWriterInput, adaptor: AVAssetWriterInputPixelBufferAdaptor) {
            self.pcm = pcm; self.rate = rate; self.format = format; self.frames = frames; self.total = total
            self.audio = audio; self.video = video; self.adaptor = adaptor
        }

        /// True when every sample and frame was appended.
        func run() async -> Bool {
            async let sound = feedAudio()
            async let picture = feedVideo()
            let (audioFed, videoFed) = await (sound, picture)
            return audioFed && videoFed
        }

        private func feedAudio() async -> Bool {
            await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                audio.requestMediaDataWhenReady(on: audioQueue) { [self] in
                    while audio.isReadyForMoreMediaData {
                        guard written < pcm.count else { audio.markAsFinished(); done.resume(returning: true); return }
                        let count = min(1_600, pcm.count - written)
                        guard let buffer = try? DebugRewriteSmoke.lpcm(pcm, from: written, count: count, rate: rate, format: format),
                              audio.append(buffer) else {
                            audio.markAsFinished(); done.resume(returning: false); return
                        }
                        written += count
                    }
                }
            }
        }

        private func feedVideo() async -> Bool {
            await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                video.requestMediaDataWhenReady(on: videoQueue) { [self] in
                    while video.isReadyForMoreMediaData {
                        guard frame < total else { video.markAsFinished(); done.resume(returning: true); return }
                        guard adaptor.append(frames[(frame / 30) % frames.count], withPresentationTime: CMTime(value: Int64(frame), timescale: 30)) else {
                            video.markAsFinished(); done.resume(returning: false); return
                        }
                        frame += 1
                    }
                }
            }
        }
    }

    // MARK: Harness

    enum Failure: Error, CustomStringConvertible {
        case missing(String, String)
        case setup(String)
        var description: String {
            switch self {
            case .missing(let control, let shown): "no control \(control): \(shown)"
            case .setup(let reason): reason
            }
        }
    }

    @MainActor final class Harness {
        let app: AppModel
        let directory: URL
        let scenario: String
        var editor: EditorModel?
        var session: RewriteSession?
        var connector: RewriteSmokeConnector?
        var original: Project?
        var steps: [Step] = []
        var error: String?
        var stuck: String?
        var completed = false
        /// The driver closed Rewrite from the panel's own control (Use, Apply or Done).
        var ended = false
        private var paid: Set<UUID> = []
        private(set) var store: VoiceConsentStore?
        private(set) var lastPlanInputs: [VoiceLabTakeInput] = []
        private(set) var lastPlanVoiced: [Bool] = []
        private var prices: VoiceLabPriceCatalog?
        /// Why the scripted voice could not be found, once.
        private var voiceProblem: String?
        private var window: NSWindow?
        private var host: NSHostingView<AnyView>?

        init(app: AppModel, directory: URL, scenario: String) { self.app = app; self.directory = directory; self.scenario = scenario }

        var recoveryPhase: String? {
            guard scenario == "S-revoice-whole-fal-short", let index = CommandLine.arguments.firstIndex(of: "-rewriteSmokeRecovery"),
                  CommandLine.arguments.indices.contains(index + 1) else { return nil }
            return CommandLine.arguments[index + 1]
        }

        func open(_ fixture: Fixture) async throws {
            guard let shared = app.shared else { throw Failure.setup("shared resources missing") }
            RewriteSmokeHTTP.script.withLock { $0 = fixture.voice }
            // Every scenario is a new project with the same fixture voice: it starts with that voice uncalibrated, so
            // one scenario's deliberately long or short takes don't teach the next one's estimates (ADR-R43).
            app.forgetRateCalibrationsForSmoke()
            let root = app.locations.root
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            if let phase = recoveryPhase {
                RewriteSmokeHTTP.script.withLock { $0.wordCheckCache = root; $0.replayChecks = phase == "reopen" }
            }
            let (generated, envelope) = try await DebugRewriteSmoke.project(fixture, root: root, shared: shared)
            let saved = root.appendingPathComponent("before-rewrite.voxclip")
            let project = recoveryPhase == "reopen" ? try JSONProjectStore.decode(Data(contentsOf: saved)) : generated
            if recoveryPhase == "interrupt" { try JSONProjectStore.encode(project).write(to: saved, options: .atomic) }
            original = project
            let editor = EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: DemoPreviewEngine())
            editor.mediaResolved = true; editor.refresh()
            editor.waveform = WaveformData(fine: envelope.levels)
            self.editor = editor
            let connector = RewriteSmokeConnector(rewrites: fixture.rewrites, fits: fixture.fits, followups: fixture.followups)
            self.connector = connector
            let prices = try VoiceLabPriceCatalog(data: Data(contentsOf: shared.root.appendingPathComponent("catalog/voice-lab.json")))
            let last = fixture.lastWord ?? (project.transcript?.words.count ?? 1) - 1
            let session = RewriteSession(editor: editor, scope: .selection(fixture.firstWord...last), envelope: envelope,
                connector: RewriteConnector(connector: connector, model: "smoke", name: "Smoke AI", group: "local", plan: ""),
                prices: prices, consent: { true })
            editor.rewrite = session
            self.session = session
            // The consented voice ElevenLabs lists, as Make Your Voice leaves it.
            let store = VoiceConsentStore(locations: app.locations)
            let wav = try VoiceTrainingAudio.wav([Float](repeating: 0.1, count: 80_000), rate: 16_000)
            var object = try JSONSerialization.jsonObject(with: Data(contentsOf: shared.root.appendingPathComponent("fixtures/voice-lab/consent-record.json"))) as? [String: Any] ?? [:]
            var statement = object["statement"] as? [String: Any] ?? [:]; statement["audioSha256"] = VoiceLabFingerprint.bytes(wav); object["statement"] = statement
            var speaker = object["speaker"] as? [String: Any] ?? [:]; speaker["threshold"] = 0.45; object["speaker"] = speaker
            let record = try JSONDecoder().decode(VoiceConsentRecord.self, from: JSONSerialization.data(withJSONObject: object))
            try await store.saveStatement(wav, recordID: record.id); try await store.save(record)
            self.store = store; self.prices = prices
            makeHost()
            stepStarted = ProcessInfo.processInfo.systemUptime
        }

        /// Make it postable's driver opened `session`: the harness follows it, gives it the scripted voice and draws it.
        func adopt(_ session: RewriteSession) async {
            if let previous = self.session, previous !== session { previous.close() }
            self.session = session
            makeHost()
            await ensureGeneration()
        }

        func close() {
            session?.close()
            editor?.close()
            window?.contentView = nil
            window = nil; host = nil
        }

        // MARK: Rendering

        func makeHost() {
            guard let session, let editor else { return }
            let view = AnyView(DirectorPanel(task: session.task, model: editor).frame(width: 360).sceneAccent())
            let host = NSHostingView(rootView: view)
            host.frame = CGRect(x: 0, y: 0, width: 360, height: 1_600)
            // Never ordered in: the panel lays out and its accessibility tree builds without a window on screen.
            let window = NSWindow(contentRect: CGRect(x: -20_000, y: -20_000, width: 360, height: 1_600), styleMask: [.borderless],
                                  backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = host
            self.window = window; self.host = host
        }

        private func layout() async {
            guard let host else { return }
            host.layoutSubtreeIfNeeded()
            await Task.yield()
            host.layoutSubtreeIfNeeded()
        }

        // MARK: Waiting

        /// Waits until the session has nothing in flight but a scripted reply the scenario holds. The limit only stops a
        /// session that never settles; a slow runner (hosted CI) can take 20 s and more for one automatic fix.
        ///
        /// Finding the voices once a proposal shows (`ensureGeneration`) chooses one, and a chosen voice asks for a price at
        /// once (`RewriteGenerationSession.requestQuote`, then `prepareTakes`): that is the session's own work too, so the
        /// step settles again for it. Without that, a step could read the panel halfway through the price, with only Stop
        /// (CI 42788989271, S8-exact after Rewrite Again). The price is free and bounded like any other preparation, so
        /// waiting for it never waits on the user; a held scripted reply still ends the wait (`busyReason`).
        func settle(timeout: Double = 90) async {
            var settled = await waitUntilCalm(timeout: timeout)
            for _ in 0..<3 {
                let discovering = ProcessInfo.processInfo.systemUptime
                await ensureGeneration()
                waits["voices", default: 0] += ProcessInfo.processInfo.systemUptime - discovering
                unsettled = await busyReason()
                guard settled, unsettled != nil else { break }
                settled = await waitUntilCalm(timeout: timeout)
            }
            recordFitting()
        }
        /// One wait for five calm polls in a row: false when `timeout` (300 s more while takes generate) ran out first.
        private func waitUntilCalm(timeout: Double) async -> Bool {
            let start = ProcessInfo.processInfo.systemUptime
            var calm = 0
            var last = start
            var settled = false
            // Generating takes is progress, not a hang: under load a long run's second round outlasted 90 s and S16 stopped
            // with its takes still coming (lead verify cb7a7495). Generation may run to 300 s; anything else keeps `timeout`.
            // The other phases (preparing the video, publishing) get `timeout` of their own after generation ends.
            let generatingLimit = max(timeout, 300)
            var phaseStart = start
            while true {
                try? await Task.sleep(for: .milliseconds(15))
                let reason = await busyReason()
                let now = ProcessInfo.processInfo.systemUptime
                waits[reason ?? "settling", default: 0] += now - last
                last = now
                if reason != nil { calm = 0 } else { calm += 1; if calm >= 5 { settled = true; break } }
                let generating = reason?.contains("generating") == true
                if generating { phaseStart = now }
                if now - start >= generatingLimit + timeout || (!generating && now - phaseStart >= timeout) { break }
            }
            if !settled { DebugRewriteSmoke.progress("\(scenario) stopped settling after \(DebugRewriteSmoke.seconds(ProcessInfo.processInfo.systemUptime - start)), still busy") }
            return settled
        }
        /// What was still in flight when the last settle returned; the next observation checks it (I11) and clears it.
        private var unsettled: String?
        /// Waits since the last observed step, by reason; `observe` moves them onto its step.
        private var waits: [String: Double] = [:]
        /// When the last step ended (or the fixture opened).
        private var stepStarted = ProcessInfo.processInfo.systemUptime
        /// Each run drops the session's takes generation (`RewriteSession.invalidate`); Make Takes would find the voices
        /// again with the live client (`discoverVoices`). The scripted one stands in for it once a proposal shows.
        func ensureGeneration() async {
            guard let session, session.isOpen, session.ownProposal != nil || session.voicePanelAsEdited,
                  !session.isProposing, let store, let prices,
                  session.generationIsCurrent(region: .default) else { return }
            if session.generation == nil {
                session.configureGeneration(client: .rewriteSmoke(prices: prices, spend: VoiceLabSpendLedger(locations: app.locations)),
                    store: store, speaker: .rewriteSmoke)
            } else if session.generation?.voices.isEmpty == false { return }
            await session.generation?.discover(language: "en")
            if let generation = session.generation, generation.voices.isEmpty || generation.selectedModelID == nil, voiceProblem == nil {
                voiceProblem = "the scripted ElevenLabs offered no voice or model: \(generation.problem)"
                error = voiceProblem
            }
            session.showProposal()
        }
        /// What the session still has in flight ("takes+lipsync"), or nil when only a held scripted reply is left.
        private func busyReason() async -> String? {
            guard let session, session.isOpen else { return nil }
            if await connector?.holding == true { return nil }
            var reasons: [String] = []
            if case .running = session.task.state { reasons.append("running") }
            if session.isProposing { reasons.append("proposing") }
            if let plan = session.takePlan {
                if plan.preparing { reasons.append("takes: preparing") }
                if plan.generating { reasons.append("takes: generating") }
                if plan.publishing { reasons.append("takes: publishing") }
                if plan.preparingVideo { reasons.append("takes: video") }
            }
            if session.isReasking { reasons.append("reask") }
            // A chosen voice, model or input asks for a price at once, before any plan marks itself preparing.
            if (session.generation?.quotePreparationsRunning ?? 0) > 0 { reasons.append("price") }
            if session.wordingFit.running { reasons.append("wording fit") }
            if session.wordingFit.measured?.preparing == true { reasons.append("measuring") }
            if session.takePlan?.lipsync.usingTakes == true { reasons.append("lipsync") }
            if session.autoFix.work != nil { reasons.append("auto fix") }
            if app.voiceLabSession.videoVoices.values.contains(where: { $0.task != nil }) { reasons.append("video voice") }
            // The panel offers Stop only while something it started runs (ChangeList.swift, RewriteSession+Task.swift).
            // A gap between two of the flags above still shows it, and a step must not act there: S11-exact settled in
            // 0.1 s on a loaded Mac with [Stop] up and its take unused (lead 2026-11-07). A Stop nothing ends is a stuck
            // panel, which `settle` reports at its limit.
            if reasons.isEmpty, session.task.headline.stop != nil { reasons.append("stop shown") }
            return reasons.isEmpty ? nil : reasons.joined(separator: "+")
        }
        /// Tells the scripted ElevenLabs each prepared phrase's fitting length (the plan's windows are known now).
        private func recordFitting() {
            guard let plan = session?.takePlan else { return }
            recordFitting(plan)
        }
        /// The same for `plan` (a whole-clip revoice's, DebugRewriteSmokeWholeClip.swift). `edited` is a whole clip's: each
        /// take fills its window as edited (ADR-R46), the window without the clip's own cuts.
        func recordFitting(_ plan: ClipTakePlan, edited: VoiceLabOutputPlan? = nil) {
            var fitting: [String: Double] = [:]
            for phrase in plan.phrases {
                let window = phrase.window
                let duration: Double = edited.map { edited in
                    WholeClipRevoice.editedSeconds(WholeClipRevoice.editedCuts(edited, startSample: window.startSample, endSample: window.endSample),
                                                   startSample: window.startSample, endSample: window.endSample, sampleRate: edited.sampleRate)
                } ?? window.end - window.start
                let reserve: Double = VoiceLabHardJoin.pauseSeconds(windowDuration: duration)
                let hard: Double = Double([window.leftSeam.kind, window.rightSeam.kind].filter { $0 == .hard }.count)
                let lead: Double = window.leftSeam.kind == .hard ? 0 : max(0, 0.05 - VoiceLabPatchConstants.TTS_TRIM_LEAD)
                // The stub's 50 ms quiet margins are trimmed as a take's lead and tail; a soft seam gives them back.
                let margins: Double = 0.05 * (2 - hard)
                fitting[RewriteSmokeHTTP.words(phrase.text)] = duration - hard * reserve + lead + margins
            }
            RewriteSmokeHTTP.script.withLock { $0.fitting.merge(fitting) { _, new in new } }
        }

        // MARK: Clicking

        /// Every control the task model offers now, with whether it moves the Rewrite on.
        func modelActions() -> [(PanelAction, String, Bool)] {
            guard let session, session.isOpen else { return [] }
            let task = session.task
            var actions: [(PanelAction, String, Bool)] = []
            if let stop = task.headline.stop { actions.append((stop, "stop", true)) }
            if let confirm = task.confirm {
                actions.append((confirm.confirm, "confirm", true)); actions.append((confirm.cancel, "confirm", true))
            } else {
                if let primary = task.footer.primary { actions.append((primary, "primary", true)) }
                if let link = task.footer.link { actions.append((link, "link", true)) }
            }
            for card in task.cards {
                if case .nextSteps(let steps) = card { actions += steps.chips.map { ($0.action, "chip", true) } }
            }
            if let context = task.contextAction { actions.append((context, "context", false)) }
            return actions
        }

        /// Clicks the first offered control whose id starts with one of `ids`, in that order of preference.
        @discardableResult func click(_ ids: [String], step: String? = nil) async throws -> String {
            let actions = modelActions()
            for id in ids {
                // The context row's Ask again starts the whole Rewrite over; it is never a way forward.
                if let (action, _, _) = actions.first(where: { $0.2 && $0.0.id.hasPrefix(id) }) {
                    let name = step ?? "click [\(action.title)]"
                    let paidBefore = paid
                    action.perform()
                    await settle()
                    try await observe(name, clicked: action.id, paidBefore: paidBefore)
                    return action.id
                }
            }
            let shown = steps.last.map { DebugRewriteSmoke.summary($0.snapshot) } ?? "nothing shown"
            throw Failure.missing(ids.joined(separator: " or "), shown)
        }

        /// [Get Price] as a user clicks it, unless the session priced the takes by itself: the scripted voices found once a
        /// proposal shows choose a voice, which asks for a price at once (`settle`), so the priced Make Takes may already be up.
        func getPrice() async throws {
            if session?.takePlan?.approvalID != nil, modelActions().contains(where: { $0.0.id.hasPrefix("takeQuote-") }) { return }
            try await click(["prepareTakes", "makeTakes"])
        }

        /// A step the scenario takes itself (an edit, choosing a take's duration), then the observation.
        func act(_ name: String, clicked: String = "", _ perform: () async -> Void) async throws {
            let paidBefore = paid
            await perform()
            await settle()
            try await observe(name, clicked: clicked, paidBefore: paidBefore)
        }

        /// What a user does next to finish: confirm a paid step, choose a video duration, then the furthest-reaching
        /// control the panel offers. Stops when Rewrite closes or nothing can act.
        func finish(maximumSteps: Int = 12) async throws {
            for _ in 0..<maximumSteps {
                guard let session, session.isOpen else { completed = applied; ended = true; return }
                if await chooseOfferedTakeIfNeeded() { continue }
                if await chooseDurationIfNeeded() { continue }
                var order = ["approveTakeQuote", "discardChanges", "useTakes", "chooseTake", "takeQuote-", "prepareTakes", "makeTakes", "rewriteAgain",
                             "keepFixing", "withinSentence", "revoiceAll", "keepOriginal", "mergePhrases", "suggestion.", "tryAnother", "freshPrice",
                             "askAgain", "reviewTakes", "showTakes", "apply", "keepAll", "keepTextFixes", "tryAgain", "useTake"]
                // The resolver's [Choose yourself…] opens the chips once; [Done] ends the Rewrite as it stands.
                if !clicked.contains("chooseYourself") { order.append("chooseYourself") }
                order.append("closeRewrite")
                do { clicked.insert(try await click(order)) } catch {
                    if await rowActionIfOffered() { continue }
                    completed = applied; if !completed { throw error }; return
                }
            }
            completed = applied
        }

        /// The project took the Rewrite: Rewrite closed and the project's words or voice changed.
        var applied: Bool {
            guard let editor, let original else { return false }
            return session?.isOpen != true && (editor.project.voiceLab.segments.count > original.voiceLab.segments.count
                || editor.project.edits != original.edits || editor.project.transcript != original.transcript)
        }

        /// The video mode of each voice segment the Rewrite added.
        var appliedVideoModes: [VoiceLabVideoMode] {
            guard let editor, let original else { return [] }
            let before = Set(original.voiceLab.segments.map(\.id))
            return editor.project.voiceLab.segments.filter { !before.contains($0.id) }.compactMap { segment in
                segment.candidates.indices.contains(segment.selectedCandidateIndex) ? segment.candidates[segment.selectedCandidateIndex].recipe?.video.mode : nil
            }
        }

        /// The evidence controls the panel drew last.
        private var drawn: [Control] { steps.last?.snapshot.controls.filter { $0.source == "evidence" && $0.enabled } ?? [] }
        func keepOlderTakes() async throws {
            try await start()
            try await getPrice()
            try await click(["takeQuote-"])
            guard let session, let plan = session.takePlan else { throw Failure.setup("No takes plan") }
            if session.task.confirm != nil { try await click(["approveTakeQuote"]) }
            _ = await chooseOfferedTakeIfNeeded()
            guard let first = plan.phrases.first?.takes.first,
                  drawn.contains(where: { $0.id == "priceAnother.0" }) else {
                throw Failure.setup("The first take has no Try Another control")
            }
            try await act("price another take for phrase 1", clicked: "priceAnother.0") { session.priceAnotherTake(phrase: 0) }
            guard let action = session.pricedTakeAction(phrase: 0), drawn.contains(where: { $0.id == action.id }) else {
                throw Failure.setup("The second take has no priced control")
            }
            try await act("click [\(action.title)]", clicked: action.id) { action.perform() }
            if session.task.confirm != nil { try await click(["approveTakeQuote"]) }

            let counts = RewriteSmokeHTTP.script.withLock { ($0.syntheses, $0.checks) }
            let takes = plan.phrases[0].takes
            guard counts.0 == 2, takes.count == 2, takes.first?.id == first.id, let second = takes.last,
                  let host else { throw Failure.setup("The two approved rounds did not leave both takes") }
            let markers = DebugRightColumn.markers(in: host)
            guard let newer = markers["director.button.pickTake.0.2"], let older = markers["director.button.pickTake.0.1"],
                  host.isFlipped ? newer.midY < older.midY : newer.midY > older.midY else {
                throw Failure.setup("Takes are not drawn newest first")
            }
            for take in [second, first] {
                let play = "playTake.0.\(take.number)"
                let pick = "pickTake.0.\(take.number)"
                guard drawn.contains(where: { $0.id == play }), drawn.contains(where: { $0.id == pick }) else {
                    throw Failure.setup("Take \(take.number) is missing Play or Pick")
                }
                var played = false
                try await act("play take \(take.number)", clicked: play) {
                    await session.playTake(take.id, phrase: 0)
                    played = plan.audition.isPlaying && plan.audition.takeId == take.id
                }
                guard played else { throw Failure.setup("Take \(take.number) did not play") }
                try await act("pick take \(take.number)", clicked: pick) { session.pickTake(take.id, phrase: 0) }
                guard plan.phrases[0].selectedID == take.id else { throw Failure.setup("Take \(take.number) was not picked") }
            }
            guard RewriteSmokeHTTP.script.withLock({ ($0.syntheses, $0.checks) == counts }) else {
                throw Failure.setup("Playing or picking a take sent a paid request")
            }
            try await finish()
        }
        /// A passing take the automatic choice may not pick (its voice couldn't be measured, ADR-R37) waits for the user's click
        /// on its number in the phrase card; a join advisory never does (ADR-R39).
        private func chooseOfferedTakeIfNeeded() async -> Bool {
            guard let session, let plan = session.takePlan, !session.takesBusy,
                  let phrase = plan.phrases.first(where: { plan.offeredTake(phrase: $0.id) != nil }),
                  let take = plan.offeredTake(phrase: phrase.id) else { return false }
            try? await act("click take \(take.number) on phrase \(phrase.id + 1)", clicked: "takeNumber") {
                session.pickTake(take.id, phrase: phrase.id)
            }
            return true
        }
        /// A row's own control when no footer or chip offers a way on, as a user reaches for it: a phrase row's priced
        /// [Try another · $] or [Try another…] (DirectorTakeRows), then a row's [Keep original words] (PhraseTimingRecovery).
        private func rowActionIfOffered() async -> Bool {
            guard let session, !session.takesBusy, rowActions < 4 else { return false }
            rowActions += 1
            if let plan = session.takePlan {
                for phrase in plan.phrases {
                    if let action = session.pricedTakeAction(phrase: phrase.id), drawn.contains(where: { $0.id == action.id }) {
                        try? await act("click [\(action.title)] on phrase \(phrase.id + 1)", clicked: action.id) { action.perform() }
                        if session.task.confirm != nil { try? await click(["approveTakeQuote"]) }
                        return true
                    }
                }
                if let control = drawn.first(where: { $0.id.hasPrefix("priceAnother.") }), let phrase = Int(control.id.dropFirst(13)) {
                    try? await act("click [\(control.title)] on phrase \(phrase + 1)", clicked: "priceAnother") { session.priceAnotherTake(phrase: phrase) }
                    return true
                }
                if drawn.contains(where: { $0.id == "timing.original" }),
                   let phrase = plan.phrases.first(where: { session.takeNeedsWordingRecovery($0, plan: plan) }) {
                    let ordinals = session.takePhraseOrdinals(phrase)
                    try? await act("click [Keep original words] on phrase \(phrase.id + 1)", clicked: "timing.original") {
                        session.phraseTimingAction(.original, ordinals: ordinals)
                    }
                    return true
                }
            }
            if drawn.contains(where: { $0.id == "timing.original" }), let ordinal = session.blockedVoiceOrdinals.first {
                try? await act("click [Keep original words] on change \(ordinal)", clicked: "timing.original") {
                    session.task.phraseTimingAction?(ordinal, .original)
                }
                return true
            }
            return false
        }
        private var rowActions = 0
        private var clicked: Set<String> = []

        /// Chooses a duration for a phrase whose selected take passed but has none, as its radio would.
        private func chooseDurationIfNeeded() async -> Bool {
            guard let session, let plan = session.takePlan, !session.takesBusy else { return false }
            for phrase in plan.phrases where phrase.selected?.row.selectable == true && phrase.videoChoice == nil {
                let availability = plan.videoAvailability(phrase: phrase.id)
                guard let choice = [VoiceLabVideoMode.source, .cut, .retimed].first(where: availability.allows) else { continue }
                let title = choice == .source ? "Keep source video duration" : choice == .cut ? "Cut the video to this take" : "Match video to this take's duration"
                try? await act("choose '\(title)' for phrase \(phrase.id + 1)", clicked: "duration") {
                    // What the radio's action does (VideoDurationChoiceView in DirectorTakeRows).
                    session.mutateLipsync(phrase: phrase.id) {
                        guard plan.chooseVideo(choice, phrase: phrase.id) else { return }
                        Task { await plan.prepareVideoChoices(); await plan.lipsync.refresh() }
                    }
                }
                return true
            }
            return false
        }

        // MARK: Observing

        func observe(_ action: String, clicked: String = "", paidBefore: Set<UUID>? = nil, tag: (phrase: Int, tag: String)? = nil) async throws {
            await layout()
            var snapshot = Snapshot()
            let session = self.session
            if let session, session.isOpen {
                let task = session.task
                snapshot.state = switch task.state {
                case .choosingAI: "choosingAI"
                case .running: "running"
                case .proposal: "proposal"
                case .error: "error"
                case .changed: "changed"
                }
                snapshot.headline = task.headline.text
                snapshot.sub = task.headline.sub
                snapshot.cards = task.cards.map(\.id)
                var texts: [String] = [task.headline.text] + [task.headline.sub].compactMap { $0 }
                var asks = 0
                for card in task.cards {
                    switch card {
                    case .text(let text), .secondaryText(let text), .callout(let text): texts.append(text)
                    case .nextSteps(let steps):
                        if let line = steps.line { texts.append(line) }
                        if steps.ask != nil { asks += 1 }
                    case .ask: asks += 1
                    case .keyField: asks += 1
                    default: break
                    }
                }
                if let confirm = task.confirm { texts.append(confirm.question) }
                // Lines the takes card draws as plain text (DirectorTakeRows, RewriteSpeechContextReviewView).
                if task.cards.contains(.takes) {
                    texts += [session.generation?.problem, session.takePlan?.problem, session.speechContextProblem].compactMap { $0 }
                    if session.speechContextReview != nil { texts.append("Surrounding sentence review is open") }
                }
                snapshot.footer = task.footer.note
                if let note = task.footer.note { texts.append(note) }
                snapshot.controls = modelActions().map { action, role, acts in
                    Control(id: action.id, title: action.title, enabled: true, source: "model", role: role, acts: acts)
                }
                snapshot.timings = (session.ownProposal?.changes ?? []).filter { $0.kind == .voice }.map { change in
                    guard let timing = session.voiceReview(change.ordinal)?.timing else { return "\(change.ordinal): no timing" }
                    return "\(change.ordinal): estimate \(toFixed1(timing.estimateSeconds)) s, slot \(toFixed1(timing.slotSeconds)) s"
                        + " (\(toFixed1(timing.minimumSeconds ?? 0))–\(toFixed1(timing.maximumSeconds ?? 0))), \(timing.fits ? "fits" : "blocked")"
                }
                snapshot.takes = (session.takePlan?.phrases ?? []).flatMap { phrase in
                    phrase.takes.map { take in
                        let length = take.length.map { String(format: "%.2f s", $0) } ?? "no length"
                        let flags = "\(take.id == phrase.selectedID ? "selected" : "not selected"), words \(take.row.qa?.values.transcriptMatch.map { String(format: "%.2f", $0) } ?? "unchecked"), score \(take.row.qa?.values.speakerScore.map { String(format: "%.2f", $0) } ?? "none")"
                            + (take.row.hasJoinAdvisory ? ", join advisory: " + (TakeFailurePresentation.joinAdvisory(take.row, number: take.number) ?? "") + " jump \(take.row.qa?.values.lufsJumpLu ?? -1) seams \(take.row.qa?.joinSeams.map { "\($0.side) \($0.excessLu)" } ?? [])" : "")
                        let state = flags + ", " + (take.row.selectable ? (take.fits ? "passed, fits" : "passed, changes the duration")
                            : TakeFailurePresentation.reason(for: take.row) ?? "left out")
                        return "phrase \(phrase.id + 1) take \(take.number): \(length) of \(String(format: "%.2f s", phrase.originalLength)), \(state)"
                    } + [{
                        let availability = session.takePlan?.videoAvailability(phrase: phrase.id)
                        return "phrase \(phrase.id + 1) duration: \(phrase.videoChoice?.rawValue ?? "none chosen"); keep source: "
                            + (availability?.unchangedReason ?? "allowed") + "; match: " + (availability?.changedReason ?? "allowed")
                    }()]
                }
                snapshot.resolverRunning = task.headline.stop != nil
                    && (session.wordingFit.running || session.isReasking || session.wordingFit.measured?.preparing == true)
                    || session.autoFix.work != nil
                if let plan = session.takePlan {
                    snapshot.quotes = plan.phrases.map { phrase in
                        let words = EditingPrimitives.splitWords(phrase.text)
                        var quoted: [String] = []
                        for boundary in 0...words.count {
                            quoted += phrase.audioTags.filter { $0.beforeToken == boundary }.map { "[\($0.tag)]" }
                            if boundary < words.count { quoted.append(words[boundary]) }
                        }
                        return "Phrase \(phrase.id + 1): “" + quoted.joined(separator: " ") + "”"
                    }
                }
                // The view as drawn: layout evidence, editable fields and the accessibility tree.
                if let host {
                    for (name, text) in DebugRightColumn.texts(in: host).sorted(by: { $0.key < $1.key }) {
                        let disabled = text.hasPrefix(DirectorPanel.disabledPrefix)
                        let title = disabled ? String(text.dropFirst(DirectorPanel.disabledPrefix.count)) : text
                        if name.hasPrefix("director.button.") {
                            let id = String(name.dropFirst(16))
                            // The context row's Ask again and Close end or restart the Rewrite rather than move it on.
                            let passive = id == "close" || id == task.close.id || id == task.contextAction?.id || !Self.acts(id)
                            snapshot.controls.append(Control(id: id, title: title, enabled: !disabled,
                                source: "evidence", role: "button", acts: !passive))
                        } else if name.hasPrefix("voice.quote.") {
                            snapshot.drawnQuotes.append(text)
                        } else if name.hasPrefix("voice.action.reason."), !text.isEmpty {
                            snapshot.disabledReasons[String(name.dropFirst("voice.action.reason.".count))] = text
                        } else if name.hasPrefix("voice.phrase.") || name.hasSuffix(".line") {
                            texts.append(text)
                        }
                    }
                    // SwiftUI builds no accessibility tree without an assistive client, so the layout evidence stands in for it;
                    // a TextField is an editable NSTextField in the view tree.
                    let fields = Self.editableFields(in: host)
                    snapshot.textFields = max(asks, fields)
                } else { snapshot.textFields = asks }
                var seen: Set<String> = []
                snapshot.texts = texts.filter { !$0.isEmpty && seen.insert($0).inserted }
            }
            let current = paidTakes()
            snapshot.paidTakes = current.count
            // The last plan's inputs and whether each phrase was voiced, for checks after Use closes the plan (G5).
            if let plan = session?.takePlan, !plan.inputs.isEmpty {
                lastPlanInputs = plan.inputs
                lastPlanVoiced = plan.phrases.map { !$0.takes.isEmpty && $0.blocked == nil }
            }
            var capture: String?
            // I11: the step reads the panel once the session's own work is done, not halfway through it (CI 42788989271:
            // S8-exact read a price being prepared, with only Stop, as a dead end).
            let settledCheck = Check(invariant: "I11", passed: unsettled == nil,
                detail: unsettled.map { "observed while \($0) still ran" } ?? "settled")
            unsettled = nil
            let checks = (invariants(snapshot, clicked: clicked, paidBefore: paidBefore ?? paid, current: current, tag: tag) + [settledCheck]).map { check in
                var check = check
                check.knownFailing = !check.passed && DebugRewriteSmoke.knownFailing[check.invariant] != nil
                return check
            }
            if checks.contains(where: { !$0.passed }) { capture = savePNG(step: steps.count + 1) }
            paid = current
            var step = Step(index: steps.count + 1, action: action, snapshot: snapshot, checks: checks, capture: capture)
            let now = ProcessInfo.processInfo.systemUptime
            step.seconds = now - stepStarted
            step.waits = waits
            waits = [:]; stepStarted = now
            let busiest = step.waits.filter { $0.key != "settling" }.sorted { $0.value > $1.value }.prefix(3)
                .map { "\($0.key) \(DebugRewriteSmoke.seconds($0.value))" }
            DebugRewriteSmoke.progress("\(scenario) step \(step.index) \(DebugRewriteSmoke.seconds(step.seconds)) · \(action.prefix(60))"
                + (busiest.isEmpty ? "" : " · " + busiest.joined(separator: ", ")))
            steps.append(step)
        }

        /// Row buttons that only listen, navigate or show more do not move the Rewrite on.
        /// Evidence controls that only choose a voice or open the expression chooser do not move the Rewrite on.
        static func acts(_ id: String) -> Bool {
            !["expression.", "voicePicker", "playTake.", "pickTake."].contains { id.hasPrefix($0) }
        }
        static func editableFields(in view: NSView) -> Int {
            guard !view.isHidden else { return 0 }
            let own = (view as? NSTextField).map { $0.isEditable ? 1 : 0 } ?? 0
            return own + view.subviews.reduce(0) { $0 + editableFields(in: $1) }
        }

        private func paidTakes() -> Set<UUID> {
            guard let plan = session?.takePlan, session?.isOpen == true else { return [] }
            return Set(plan.phrases.flatMap(\.takes).filter { $0.row.receipt != nil || !$0.row.acceptedRequestIDs.isEmpty }.map(\.id))
        }

        // MARK: Invariants

        private func invariants(_ snapshot: Snapshot, clicked: String, paidBefore: Set<UUID>, current: Set<UUID>,
                                tag: (phrase: Int, tag: String)?) -> [Check] {
            var checks: [Check] = []
            let open = snapshot.state != "closed"
            if open {
                let acting = snapshot.controls.filter { $0.acts && $0.enabled }
                let explainsUnavailable = session?.voicePanelAsEdited == true && session?.changedPhrasesUnavailable != nil
                    && session?.wholeClipUnavailable.map(snapshot.texts.contains) == true
                checks.append(Check(invariant: "I1", passed: !acting.isEmpty || snapshot.resolverRunning || explainsUnavailable,
                    detail: acting.isEmpty ? (snapshot.resolverRunning ? "resolver running" : DebugRewriteSmoke.summary(snapshot))
                        : "acts: " + acting.map(\.title).prefix(4).joined(separator: ", ")))
                let disabled = snapshot.controls.filter {
                    !$0.enabled && snapshot.disabledReasons[$0.id] == nil && DebugRewriteSmoke.allowedDisabled[$0.title] == nil
                }
                checks.append(Check(invariant: "I2", passed: disabled.isEmpty,
                    detail: disabled.isEmpty ? "no disabled control without a reason" : "disabled: " + disabled.map { "'\($0.title)'" }.joined(separator: ", ")
                        + (snapshot.texts.first(where: { $0.contains("first.") || $0.contains("Choose a take") }).map { " beside '\($0)'" } ?? "")))
                checks.append(Check(invariant: "I3", passed: snapshot.textFields <= 1,
                    detail: "\(snapshot.textFields) free-text field\(snapshot.textFields == 1 ? "" : "s")"))
                checks.append(footerCheck(snapshot))
                checks.append(forwardCheck(snapshot))
            }
            let lost = paidBefore.subtracting(current)
            let confirmed = clicked == "discardChanges" || (!open && completedByUse)
            checks.append(Check(invariant: "I6", passed: lost.isEmpty || confirmed,
                detail: lost.isEmpty ? "\(current.count) paid takes kept" : "\(lost.count) paid take\(lost.count == 1 ? "" : "s") dropped"
                    + (confirmed ? " after an explicit confirm" : " without a confirm step")))
            if let tag {
                let shown = snapshot.quotes.indices.contains(tag.phrase) && snapshot.quotes[tag.phrase].contains("[\(tag.tag)]")
                let drawn = snapshot.drawnQuotes.contains { $0.hasPrefix("Phrase \(tag.phrase + 1):") && $0.contains("[\(tag.tag)]") }
                checks.append(Check(invariant: "I7", passed: shown && drawn,
                    detail: shown ? (drawn ? "[\(tag.tag)] in phrase \(tag.phrase + 1)'s quote" : "[\(tag.tag)] in the plan but not drawn in the quote")
                        : "phrase \(tag.phrase + 1)'s quote reads " + (snapshot.quotes.indices.contains(tag.phrase) ? snapshot.quotes[tag.phrase] : "nothing")))
            }
            return checks
        }
        private var completedByUse: Bool { applied }

        /// I4: the footer never prices or says phrases fit while the plan refused, and names nothing the panel doesn't.
        private func footerCheck(_ snapshot: Snapshot) -> Check {
            guard let session else { return Check(invariant: "I4", passed: true, detail: "closed") }
            let note = snapshot.footer ?? ""
            let refused = session.takePlanFailure != nil
            let priced = snapshot.controls.contains { $0.source == "model" && $0.role == "primary" && $0.title.contains("$") }
            let fits = note.range(of: #"\d+ phrases? fits?"#, options: .regularExpression) != nil
            if refused, priced || fits {
                return Check(invariant: "I4", passed: false, detail: "footer '\(note)'\(priced ? " with a price" : "") while the plan refused: "
                    + ClipTakePlan.copy(session.takePlanFailure!))
            }
            if fits, !session.blockedVoiceOrdinals.isEmpty || snapshot.texts.contains(where: { $0.contains("Too close") || $0.contains("too close") }) {
                return Check(invariant: "I4", passed: false, detail: "footer '\(note)' while a phrase is still blocked")
            }
            if let match = note.firstMatch(of: #/(\d+) phrases? fits?/#), let fitting = Int(match.1) {
                if fitting == 0 { return Check(invariant: "I4", passed: false, detail: "footer '\(note)' reports that nothing fits as a status") }
                if let shown = snapshot.headline.firstMatch(of: #/^(\d+) phrases? in your voice/#), let voiced = Int(shown.1), voiced != fitting {
                    return Check(invariant: "I4", passed: false, detail: "footer '\(note)' beside the headline '\(snapshot.headline)'")
                }
                if snapshot.cards.contains(where: { $0.hasPrefix("callout:") }) {
                    return Check(invariant: "I4", passed: false, detail: "footer '\(note)' beside the callout '\(snapshot.cards.first { $0.hasPrefix("callout:") }!.dropFirst(8))'")
                }
            }
            if let match = note.firstMatch(of: #/Phrase (\d+)/#) {
                let named = "hrase \(match.1)"
                let elsewhere = snapshot.texts.contains { $0 != note && $0.contains(named) } || snapshot.quotes.contains { $0.contains("Phrase \(match.1)") }
                if !elsewhere { return Check(invariant: "I4", passed: false, detail: "footer '\(note)' names a phrase the panel doesn't show") }
            }
            return Check(invariant: "I4", passed: true, detail: note.isEmpty ? "no footer note" : "footer '\(note)'")
        }

        /// I10: whenever Rewrite waits on nothing, its footer has a primary that moves forward (design.md R2; MVP32 Clip 7
        /// showed "Changes 3, 5 and 6 need a shorter wording before takes. Fix the problem above to go on." with only Keep
        /// All beside it, which I1 passed because chips above still acted).
        /// Once the whole clip runs, its card owns the actions and the footer is empty (design.md R2 "How should it sound?":
        /// Running's Cancel, Review's primary Use Whole Clip, Stopped's chips), so the step forward is the card's.
        private func forwardCheck(_ snapshot: Snapshot) -> Check {
            guard let session, session.isOpen, case .proposal = session.task.state else { return Check(invariant: "I10", passed: true, detail: "not a proposal") }
            if let whole = session.wholeClip {
                switch whole.phase {
                case .running: return Check(invariant: "I10", passed: true, detail: "waiting on the whole clip")
                case .review:
                    let use = snapshot.controls.first { $0.id == "wholeClipUse" && $0.enabled && $0.acts }
                    return Check(invariant: "I10", passed: use != nil, detail: use.map { "card [\($0.title)]" } ?? "no Use Whole Clip on Review")
                case .stopped:
                    let first = session.wholeClipStoppedActions().first
                    return Check(invariant: "I10", passed: first != nil, detail: first.map { "card [\($0.title)]" } ?? "no step forward on the stopped card")
                case .choose, .used:
                    if snapshot.cards.contains("wholeClip"), let action = session.wholeClipPrimary(),
                       snapshot.controls.contains(where: { $0.id == action.id && $0.enabled && $0.acts }) {
                        return Check(invariant: "I10", passed: true, detail: "Voice card [\(action.title)]")
                    }
                    if session.voicePanelAsEdited, let reason = session.wholeClipUnavailable,
                       session.changedPhrasesUnavailable != nil, snapshot.texts.contains(where: { $0.contains(reason) }) {
                        return Check(invariant: "I10", passed: true, detail: reason)
                    }
                }
            }
            let plan = session.takePlan
            let waiting = plan?.phrases.contains { $0.takes.contains { $0.row.voiceCheck == .waiting } } == true
            let flags: [(String, Bool)] = [("takes", session.takesBusy), ("wording fit", session.wordingIsLocked), ("re-ask", session.isReasking),
                ("reply", session.isProposing), ("automatic fixes", session.autoFix.work != nil || snapshot.resolverRunning),
                ("video", plan?.preparingVideo == true), ("lip sync", plan?.lipsync.usingTakes == true), ("voice check", waiting)]
            if let running = flags.first(where: \.1) { return Check(invariant: "I10", passed: true, detail: "waiting on \(running.0)") }
            let primary = session.task.footer.primary
            return Check(invariant: "I10", passed: primary != nil,
                detail: primary.map { "footer [\($0.title)]" } ?? "no step forward: '\(snapshot.footer ?? "")'")
        }

        private func savePNG(step: Int) -> String? {
            guard let host, let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]) else { return nil }
            let name = "rewrite-smoke-\(scenario)-step\(step).png"
            do { try png.write(to: directory.appendingPathComponent(name)); return name } catch { return nil }
        }

        // MARK: Scenario steps

        /// Runs the Rewrite as opening it does, and records the proposal it shows.
        func start() async throws {
            guard let session else { return }
            session.actionTask = Task { _ = await session.run() }
            await settle()
            try await observe("open Rewrite and wait for the reply")
        }
    }

    // MARK: Scenarios

    struct Definition {
        let id: String
        let title: String
        var requiresCompletion = true
        /// I5 also passes when the Rewrite ends with Done and nothing changed (S9: Stop, then keep the words).
        var mayEndUnchanged = false
        /// I8: the applied take keeps, cuts or matches the video as this scenario's take length requires.
        var video: VoiceLabVideoMode? = nil
        /// I9: the Rewrite applied this many voice segments: no voice change was dropped on the way.
        var voiced: Int? = nil
        let fixture: Fixture
        let drive: @MainActor (Harness) async throws -> Void
    }

    static func replace(_ pairs: [(String, String)]) -> String {
        var text = baseScript
        for (old, new) in pairs { text = text.replacingOccurrences(of: old, with: new) }
        return text
    }

    /// Two voice changes a sentence apart, each about as long as the words it replaces.
    nonisolated static let twoChanges = [("record a short clip in one take", "film quick footage at once"),
                                         ("captions follow the words as they change", "subtitles track every line while it shifts")]

    /// A rewrite of most of the take: over the voice budget (voice-lab.md §8.2).
    nonisolated static let overBudget = "Today I want to walk you through how cloud tools change video. First we film a quick clip "
        + "in a single take. Then we correct each word we said wrong. We hold the breaks that feel right and cut the ones that drag. "
        + "The captions follow the words as they change, so nobody has to retype them. Every change is checked before anything is sent "
        + "to a voice service. Finally we export the clip and share it with our friends. That is the whole idea, and it only takes "
        + "a few minutes from start to finish."
    /// Every word but the last (words 0–92), S8's scope: its last word can be cut outside the Rewrite.
    static func allButLast(_ text: String) -> String { text.split(separator: " ").dropLast().joined(separator: " ") }

    static var scenarios: [Definition] {
        var all: [Definition] = [
        Definition(id: "S1", title: "happy path: 2 changes, takes pass, Use",
            fixture: Fixture(rewrites: [.passage(replace(twoChanges))], voice: RewriteSmokeVoiceScript(offset: -0.2))) { harness in
            try await harness.start()
            try await harness.finish()
        },
        Definition(id: "S-phrase-selected-voice", title: "a changed phrase uses the selected voice without a speaker gate",
            voiced: 1, fixture: Fixture(rewrites: [.passage(replace([twoChanges[1]]))],
                voice: RewriteSmokeVoiceScript(offset: -0.2, rejectedSpeakerRequests: [1]))) { harness in
            try await harness.start()
            try await harness.finish()
            let requests = RewriteSmokeHTTP.script.withLock { ($0.synthesisVoices, $0.checks) }
            let segment = harness.editor?.project.voiceLab.segments.last
            let qa = segment.flatMap { $0.candidates.indices.contains($0.selectedCandidateIndex) ? $0.candidates[$0.selectedCandidateIndex].recipe?.qa : nil }
            harness.makeItAppend([Check(invariant: "SV1",
                passed: requests.0 == ["fixtureOwnVoice"] && requests.1 == 1 && qa?.outputSpeakerCheckSkipped == true && qa?.shortSpeech == nil,
                detail: "\(requests.0.count) syntheses · \(requests.1) word checks · skipped speaker check: \(qa?.outputSpeakerCheckSkipped == true)")])
        },
        Definition(id: "S-older-takes", title: "two rounds keep both takes playable and selectable for free", voiced: 1,
            fixture: Fixture(rewrites: [.passage(replace([twoChanges[0]]))], voice: RewriteSmokeVoiceScript(offset: -0.2))) { harness in
            try await harness.keepOlderTakes()
        },
        Definition(id: "S2", title: "two changes close together",
            fixture: Fixture(rewrites: [.passage(replace([("keep the pauses", "preserve all breaks"), ("remove the ones", "cut every one")]))],
                voice: RewriteSmokeVoiceScript(offset: 0.1))) { harness in
            try await harness.start()
            try await harness.getPrice()
            // Placement merges nearby changes when it can; the user's refusal is a pair it could not merge. When this fixture's
            // pair merged, the plan refuses phrase 2 as the user saw it, as the layout audit's `rewrite-collision` variant does.
            if let session = harness.session, session.takePlanFailure == nil, session.changes.count >= 2 {
                try await harness.act("the takes plan refuses phrase 2 as too close to phrase 1 (scripted refusal)") {
                    session.takePlan?.invalidate(); session.takePlan = nil
                    session.takePlanOrdinals = session.changes.indices.map { $0 + 1 }
                    session.takePlanFailure = ClipTakePlan.Failure.placement(.collidesWithChange(0), index: session.changes.count - 1)
                    session.showProposal()
                }
            }
            try await harness.finish()
        },
        Definition(id: "S3", title: "the first takes too long for the slot, a shorter wording fits",
            fixture: Fixture(rewrites: [.passage(replace([twoChanges[0]]))], fits: [.fewerWords, .fewerWords, .fewerWords],
                voice: RewriteSmokeVoiceScript(lengthFactors: [1.6, 1.6]))) { harness in
            try await harness.start()
            try await harness.finish()
        },
        Definition(id: "S4", title: "word check hears a brand homophone ('Claude Code' as 'cloud code')",
            fixture: Fixture(rewrites: [.passage(replace([("cloud tools edit video", "Claude Code edits your whole video")]))],
                voice: RewriteSmokeVoiceScript(heard: ["claude code": "cloud code"]))) { harness in
            try await harness.start()
            try await harness.finish()
        },
        // The fragment's wording is far too long for its slot, so its estimate holds it back. With a take's onset counted
        // (ADR-R43) a short wording such as "bits." fits by a video cut, and nothing would offer the surrounding sentence.
        Definition(id: "S5", title: "surrounding sentence refused: a fragment at the clip start",
            fixture: Fixture(firstWord: 23, rewrites: [.passage(replace([("words we got wrong.",
                "every single one of the many little words that we somehow managed to get wrong."), twoChanges[1]])
                .split(separator: " ").dropFirst(23).joined(separator: " "))], fits: [.sameWords, .sameWords, .sameWords],
                voice: RewriteSmokeVoiceScript(offset: -0.1))) { harness in
            try await harness.start()
            // Once the automatic fit ends, a phrase still too long is priced as written rather than held back; its
            // estimate still doesn't fit, so the surrounding sentence is still offered for it.
            if let session = harness.session, let ordinal = session.blockedVoiceOrdinals.first
                ?? session.changes.indices.map({ $0 + 1 }).first(where: { session.voiceReview($0)?.timing.map { !$0.fits } == true }) {
                try await harness.act("click [Use surrounding sentence] on change \(ordinal)", clicked: "surrounding") {
                    session.task.phraseTimingAction?(ordinal, .surrounding)
                }
                // The sentence starts before the clip's first word, so the review must refuse it. When this fixture's
                // placement neither reviewed nor refused it, the session shows the refusal as `reviewTimingSpeechContext` does.
                if session.speechContextProblem.isEmpty, session.speechContextReview == nil {
                    try await harness.act("the surrounding sentence is refused: it starts before the clip (scripted refusal)") {
                        session.speechContextOffer = nil; session.speechContextReview = nil; session.surroundingSentenceOrdinal = nil
                        session.speechContextProblem = RewriteSpeechContextReview.copy(RewriteSpeechContextReview.Failure.unsupported)
                        session.speechContextRefusedOrdinals = [ordinal]
                        session.showProposal()
                    }
                }
            }
            try await harness.finish()
        },
        Definition(id: "S6", title: "over the voice budget",
            fixture: Fixture(rewrites: [.passage(replace(twoChanges + [("sent to a voice service", "passed to any speech provider"),
                ("it only takes a few minutes", "it barely needs any real time")]))], voice: RewriteSmokeVoiceScript(offset: 0.15))) { harness in
            try await harness.start()
            try await harness.finish()
        },
        Definition(id: "S7", title: "add an expression while another phrase has paid takes, then remove it",
            fixture: Fixture(rewrites: [.passage(replace(twoChanges))], voice: RewriteSmokeVoiceScript(offset: -0.15))) { harness in
            try await harness.start()
            try await harness.getPrice()
            try await harness.click(["takeQuote-"])
            if harness.session?.task.confirm != nil { try await harness.click(["approveTakeQuote"]) }
            guard let session = harness.session, let plan = session.takePlan, plan.phrases.count >= 2 else {
                throw Failure.setup("S7 needs two phrases with takes")
            }
            let phrase = plan.phrases[1]
            try await harness.act("click [+ Expression] on phrase 2, then [laughs]") {
                // The tag chooser's [laughs] calls the phrase card's `changed` with the tag added (AudioTagPhrase).
                let boundary = EditingPrimitives.splitWords(phrase.text).count
                session.updateAudioTags(phrase.audioTags + [VoiceLabAudioTag(beforeToken: boundary, tag: "laughs")], phrase: phrase)
            }
            try await harness.observe("read phrase 2's quote after adding [laughs]", tag: (1, "laughs"))
            if harness.session?.task.confirm != nil {
                try await harness.click(["discardChanges"], step: "answer the inline confirm with [Discard Changes]")
                try await harness.observe("read phrase 2's quote after the confirm", tag: (1, "laughs"))
            }
            try await harness.act("click [laughs ×] on phrase 2 to remove it") {
                guard let plan = session.takePlan, plan.phrases.count > 1 else { return }
                let current = plan.phrases[1]
                session.updateAudioTags(current.audioTags.filter { $0.tag != "laughs" }, phrase: current)
            }
            try await harness.finish()
        },
        Definition(id: "S8", title: "a Rewrite failure, then a reply made stale by an edit",
            fixture: Fixture(rewrites: [.failure, .held(.passage(replace([twoChanges[0]]))),
                .passage(replace([twoChanges[0]]).split(separator: " ").dropFirst().joined(separator: " "))],
                voice: RewriteSmokeVoiceScript(offset: 0.1))) { harness in
            try await harness.start()
            try await harness.click(["tryAgain"])
            guard let editor = harness.editor, let first = editor.project.transcript?.words.first else { throw Failure.setup("S8 has no words") }
            try await harness.act("cut the first word, inside the Rewrite, while the AI answers") {
                editor.apply(.cutSelection(ids: [first.id]), name: "Cut selection")
                await harness.connector?.release()
            }
            try await harness.finish()
        },
        Definition(id: "S9", title: "Stop in the middle of an automatic fix, then finish from the panel Stop leaves", mayEndUnchanged: true,
            fixture: Fixture(rewrites: [.passage(replace([("record a short clip in one take",
                "film an extraordinarily wonderful, unbelievably spectacular, astonishingly memorable documentary throughout one marathon session")]))],
                fits: [.held(.sameWords)])) { harness in
            try await harness.start()
            try await harness.click(["stopWordingFit", "stopReask", "stop"])
            await harness.connector?.release()
            await harness.settle()
            try await harness.observe("after Stop, the held reply arrives")
            try await harness.finish()
        },
        Definition(id: "S10", title: "a take shorter than its slot: the video is cut to it", video: .cut,
            fixture: Fixture(rewrites: [.passage(replace([twoChanges[1]]))], voice: RewriteSmokeVoiceScript(offset: -0.9))) { harness in
            try await harness.start()
            try await harness.finish()
        },
        // Match video is recorded as the zoom-cover recipe (VoiceLabRecipeBuilder).
        Definition(id: "S11", title: "a take longer than its slot: only matching the video fits it", video: .zoomCover,
            fixture: Fixture(rewrites: [.passage(replace([twoChanges[1]]))], voice: RewriteSmokeVoiceScript(offset: 0.7))) { harness in
            try await harness.start()
            try await harness.finish()
        },
        // ai.md §12.9: a change still long after its one free fit keeps the speaker's words; Get Price prices the other.
        Definition(id: "S12", title: "Get Price after one change too long for its slot keeps your words", voiced: 1,
            fixture: Fixture(rewrites: [.passage(replace([twoChanges[0], ("captions follow the words as they change",
                "subtitles carefully and patiently track every single spoken line, every little word and every tiny pause while all of them shift around")]))],
                fits: [.sameWords, .sameWords, .sameWords, .halfWords, .halfWords, .halfWords])) { harness in
            try await harness.start()
            try await harness.finish()
        },
        Definition(id: "S13", title: "happy path with takes that fill their slots exactly",
            fixture: Fixture(rewrites: [.passage(replace(twoChanges))], voice: RewriteSmokeVoiceScript(exactFit: true))) { harness in
            try await harness.start()
            try await harness.finish()
        },
        // MVP18: every v4 reply's timing differs from the typed text in a way a correct reply can. Phrase 1's trailing
        // newline is tolerated and phrase 2's other first word is timed from its own word check; both phrases are sent
        // and voiced, never stopped for timing or retried into the same failure.
        Definition(id: "S14", title: "Eleven v4 replies with quirky word timing are timed and used", voiced: 2,
            fixture: Fixture(rewrites: [.passage(replace(twoChanges))],
                voice: RewriteSmokeVoiceScript(offset: -0.2, quirks: [.curlyAndNewline, .otherWords, .normalizedOnly]))) { harness in
            try await harness.start()
            try await harness.finish()
        },
        // The measured round's first reply drops the words joining phrase 1 to the recording, so it can't be placed or
        // priced. The free re-ask in the same round names them, its shorter wording keeps them, and the phrase is voiced.
        Definition(id: "S15", title: "a reworded phrase that drops its bridge words is asked again and still voiced", voiced: 1,
            fixture: Fixture(rewrites: [.passage(replace([twoChanges[0]]))], fits: [.dropsBridgeWords, .fewerWords, .fewerWords, .fewerWords],
                voice: RewriteSmokeVoiceScript(lengthFactors: [3]))) { harness in
            try await harness.start()
            try await harness.finish()
            guard await (harness.connector?.droppedBridgeReplies ?? 0) > 0 else {
                throw Failure.setup("S15's measured round named no bridge words, so no reply dropped them")
            }
        },
        // MVP23: a 5:48 full take whose Rewrite changed 34 phrases showed "The operation could not finish." and could
        // not be priced. A long take is priced and approved once and voiced part by part; every phrase lands.
        Definition(id: "S16", title: "a long full take with 36 changes prices once, voices every phrase and lands", voiced: longTakeChanges,
            fixture: Fixture(script: longTakeScript, rewrites: [.passage(longTakeRewrite)], voice: RewriteSmokeVoiceScript(exactFit: true))) { harness in
            try await harness.start()
            // A take whose only issue is its join is chosen with it (ADR-R39): no phrase needs its own click.
            try await harness.finish()
        },
    ]
        // Built step by step: a long `+` chain of scenario lists strains hosted Xcode 26's type checker.
        let groups: [[Definition]] = [ownTakeScenarios, lipsyncScenarios, guardScenarios, fitScenarios, rebuildScenarios, makeItScenarios, framesScenarios,
                                      askClaudeScenarios, clipControlsScenarios, toneScenarios, claudeModeScenarios, videoVoiceScenarios,
                                      wholeClipScenarios, threadScenarios]
        for group in groups { all += group }
        return all
    }

    /// S16's take: the base script twelve times over, about nine minutes.
    nonisolated static let longTakeScript = Array(repeating: baseScript, count: longTakeRepeats).joined(separator: " ")
    nonisolated static let longTakeRepeats = 12
    /// One change in each of three sentences of the base script that are not next to each other, each about as long as the
    /// words it replaces, so no two changes are one hunk or one phrase.
    nonisolated static let longTakePairs = [twoChanges[0], twoChanges[1], ("share it with our friends", "send it to our people")]
    nonisolated static var longTakeRewrite: String {
        longTakePairs.reduce(longTakeScript) { text, pair in text.replacingOccurrences(of: pair.0, with: pair.1) }
    }
    nonisolated static var longTakeChanges: Int { longTakePairs.count * longTakeRepeats }
}
#endif

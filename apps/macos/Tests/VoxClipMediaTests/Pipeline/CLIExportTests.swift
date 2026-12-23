import AVFoundation
import Foundation
import Darwin
import Synchronization
import Testing
@testable import VoxClipCore
@testable import VoxClipMedia

struct CLIResult: Sendable {
    enum ReportError: Error, Equatable { case watchdogTimeout(status: Int32), emptyOutput(status: Int32) }
    let status: Int32
    let stdout: Data
    let stderr: String
    let interruptLatency: Double?
    let watchdogFired: Bool
    let interruptReadinessObserved: Bool
    var json: [String: Any] {
        get throws {
            guard !watchdogFired else { throw ReportError.watchdogTimeout(status: status) }
            guard !stdout.isEmpty else { throw ReportError.emptyOutput(status: status) }
            return try #require(JSONSerialization.jsonObject(with: stdout) as? [String: Any])
        }
    }

    struct InterruptTiming {
        let handler: UInt64
        let exportStart: UInt64
        let exit: UInt64
        let phases: [String: UInt64]

        private static let ownedIntervals = [
            ("handler_to_cancel", "handler", "cancelRequest"),
            ("cancel_to_pumps", "cancelRequest", "pumpsStopped"),
            ("cancel_to_teardown", "cancelRequest", "teardownStart"),
            ("reader_teardown", "teardownStart", "readersStopped"),
            ("writer_handoff", "readersStopped", "writerCancelStart"),
            ("partial_delete", "writerCancelEnd", "partialDeleted"),
            ("resource_release", "partialDeleted", "exportReturned"),
            ("return_to_exit", "exportReturned", "exit")
        ]

        private func seconds(_ start: String, _ end: String) -> Double? {
            guard let first = phases[start], let last = phases[end], first > 0, last >= first else { return nil }
            return Double(last - first) / 1e9
        }

        var ownedStopPathLatency: Double {
            get throws {
                try Self.ownedIntervals.reduce(0) { total, interval in
                    if interval.2 == "pumpsStopped", phases["pumpsStopped"] == 0 { return total }
                    return total + (try #require(seconds(interval.1, interval.2), "Missing or reversed stop interval \(interval.0): \(phases)"))
                }
            }
        }

        var writerTeardownLatency: Double {
            get throws { try #require(seconds("writerCancelStart", "writerCancelEnd"), "Writer teardown must complete") }
        }

        var breakdown: String {
            let intervals = Self.ownedIntervals + [
                ("video_reader_cancel", "videoReaderCancelStart", "videoReaderCancelEnd"),
                ("audio_reader_cancel", "audioReaderCancelStart", "audioReaderCancelEnd"),
                ("writer_teardown", "writerCancelStart", "writerCancelEnd")
            ]
            return intervals.map { (interval: (String, String, String)) -> String in
                let elapsed = seconds(interval.1, interval.2).map { String(format: "%.6f", $0) } ?? "notReached"
                return "\(interval.0)=\(elapsed)"
            }.joined(separator: " ")
        }
    }

    var internalInterruptTiming: InterruptTiming {
        get throws {
            let prefix = "VOXCLIP_TEST_INTERRUPT_TIMING "
            let lines = stderr.split(separator: "\n").filter { $0.hasPrefix(prefix) }
            let line = try #require(lines.count == 1 ? lines.first : nil, "Expected one CLI-owned interrupt timing record: \(stderr)")
            let fields = line.dropFirst(prefix.count).split(separator: " ")
            var phases: [String: UInt64] = [:]
            for field in fields {
                let pair = field.split(separator: "=", maxSplits: 1)
                try #require(pair.count == 2)
                let value = try #require(UInt64(pair[1]))
                try #require(phases.updateValue(value, forKey: String(pair[0])) == nil)
            }
            let handler = try #require(phases["handler"])
            let exportStart = try #require(phases["exportStart"])
            let exit = try #require(phases["exit"])
            try #require(handler > 0 && exit >= max(handler, exportStart))
            return InterruptTiming(handler: handler, exportStart: exportStart, exit: exit, phases: phases)
        }
    }

    var internalStopPathLatency: Double {
        get throws {
            let timing = try internalInterruptTiming
            try #require(timing.exportStart > 0 && timing.handler >= timing.exportStart,
                "The interrupt must arrive during the export")
            return Double(timing.exit - max(timing.handler, timing.exportStart)) / 1e9
        }
    }

}

@Test(arguments: [UInt64(100_000_000), 2_158_140_000], [UInt64(70_000_000), 2_070_000_000])
func cliInterruptTimingSeparatesWriterAndOwnedBudgets(_ writerNanoseconds: UInt64, _ resourceNanoseconds: UInt64) throws {
    let handler: UInt64 = 1_000_000_000
    let writerStart = handler + 130_000_000
    let writerEnd = writerStart + writerNanoseconds
    let returned = writerEnd + 60_000_000 + resourceNanoseconds
    let exit = returned + 80_000_000
    for pumpsStopped in [UInt64(0), handler + 30_000_000] {
        let timing = CLIResult.InterruptTiming(handler: handler, exportStart: handler - 1, exit: exit, phases: [
            "handler": handler, "cancelRequest": handler + 10_000_000,
            "pumpsStopped": pumpsStopped, "teardownStart": handler + 40_000_000,
            "readersStopped": handler + 80_000_000, "writerCancelStart": writerStart,
            "writerCancelEnd": writerEnd, "partialDeleted": writerEnd + 60_000_000,
            "exportReturned": returned, "exit": exit
        ])
        let owned = try timing.ownedStopPathLatency
        let expected = (pumpsStopped == 0 ? 0.27 : 0.29) + Double(resourceNanoseconds) / 1e9
        #expect(abs(owned - expected) < 1e-9)
        #expect((owned <= 2) == (resourceNanoseconds == 70_000_000))
        #expect(try timing.writerTeardownLatency == Double(writerNanoseconds) / 1e9)
        #expect(timing.breakdown.contains("writer_teardown="))
    }
}

private final class CLIProcessTiming: Sendable {
    private struct State {
        var interruptedAt: ContinuousClock.Instant?
        var watchdogFired = false
    }
    private let state = Mutex(State())
    func interrupted() { state.withLock { $0.interruptedAt = .now } }
    func watchdog() { state.withLock { $0.watchdogFired = true } }
    var watchdogFired: Bool { state.withLock { $0.watchdogFired } }
    func latency(to end: ContinuousClock.Instant) -> Double? {
        state.withLock { $0.interruptedAt }.map {
            let duration = $0.duration(to: end).components
            return Double(duration.seconds) + Double(duration.attoseconds) / 1e18
        }
    }
}

func runCLI(_ arguments: [String], directory: URL, interruptAfter: Double? = nil,
                    interruptTimeout: Double = 15, timeout: Double = 20, sharedRoot: URL? = nil,
                    recordInterruptTiming: Bool = true, interruptBeforeExport: Bool = false, input: Data? = nil) throws -> CLIResult {
    var package = URL(fileURLWithPath: #filePath)
    for _ in 0..<4 { package.deleteLastPathComponent() }
    let stdoutURL = directory.appendingPathComponent("stdout-\(UUID().uuidString)")
    let stderrURL = directory.appendingPathComponent("stderr-\(UUID().uuidString)")
    FileManager.default.createFile(atPath: stdoutURL.path, contents: nil)
    FileManager.default.createFile(atPath: stderrURL.path, contents: nil)
    let stdout = try FileHandle(forWritingTo: stdoutURL)
    let stderr = try FileHandle(forWritingTo: stderrURL)
    defer { try? stdout.close(); try? stderr.close() }
    let process = Process()
    let standardInput = try input.map { bytes in
        let url = directory.appendingPathComponent("stdin-\(UUID().uuidString)")
        try bytes.write(to: url)
        return try FileHandle(forReadingFrom: url)
    }
    defer { try? standardInput?.close() }
    process.standardInput = standardInput
    process.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["VOXCLIP_CLI"] ?? package.appendingPathComponent(".build/debug/voxclip-cli").path)
    process.arguments = arguments
    var environment = ProcessInfo.processInfo.environment
    for key in ["VOXCLIP_ELEVENLABS_API_KEY", "VOXCLIP_ANTHROPIC_API_KEY", "VOXCLIP_OPENAI_API_KEY", "VOXCLIP_XAI_API_KEY", "VOXCLIP_GEMINI_API_KEY"] {
        environment.removeValue(forKey: key)
    }
    environment["VOXCLIP_LIVE_TESTS"] = "0"
    environment["VOXCLIP_TEST_DOWNLOAD"] = "0"
    environment["VOXCLIP_NO_KEYCHAIN"] = "1"
    environment["VOXCLIP_TEST_INTERRUPT_TIMING"] = interruptAfter != nil && recordInterruptTiming ? "1" : nil
    environment["VOXCLIP_TEST_PRE_EXPORT_PAUSE"] = interruptBeforeExport ? "1" : nil
    environment["VOXCLIP_DATA_DIR"] = directory.appendingPathComponent("data").path
    environment["VOXCLIP_SHARED_DIR"] = try (sharedRoot ?? FixtureLoader.sharedRoot(environment: [:])).path
    // Each subprocess owns its renderer scratch; concurrent Media tests must not
    // observe its temporary snapshots as their own allocations.
    let scratch = directory.appendingPathComponent("tmp", isDirectory: true)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    environment["TMPDIR"] = scratch.path
    process.environment = environment
    process.standardOutput = stdout; process.standardError = stderr
    let exportParent: URL?
    if interruptAfter != nil && !interruptBeforeExport {
        let index = try #require(arguments.firstIndex(of: "--export"))
        try #require(index + 1 < arguments.count)
        exportParent = URL(fileURLWithPath: arguments[index + 1]).deletingLastPathComponent().resolvingSymlinksInPath()
    } else { exportParent = nil }
    try process.run()
    let timing = CLIProcessTiming()
    let watchdog = DispatchWorkItem {
        if process.isRunning {
            timing.watchdog()
            kill(process.processIdentifier, SIGKILL)
        }
    }
    let interrupt = DispatchWorkItem {
        if process.isRunning {
            timing.interrupted()
            process.interrupt()
            DispatchQueue.global().asyncAfter(deadline: .now() + interruptTimeout, execute: watchdog)
        }
    }
    var readinessObserved = false
    if let interruptAfter {
        // Preparation has its own hang guard. The 15 s stop guard begins only
        // when SIGINT is actually sent, after readiness and the seeded offset.
        let readinessDeadline = ContinuousClock.now + .seconds(60)
        while process.isRunning {
            if let exportParent {
                let directories = (try? FileManager.default.contentsOfDirectory(at: exportParent, includingPropertiesForKeys: nil)) ?? []
                readinessObserved = directories.contains { directory in
                    guard directory.lastPathComponent.hasPrefix(".voxclip-export-"),
                          let data = try? Data(contentsOf: directory.appendingPathComponent(".voxclip-owner.json")),
                          let lease = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let owner = lease["owner"] as? [String: Any],
                          (owner["pid"] as? NSNumber)?.int32Value == process.processIdentifier else { return false }
                    return FileManager.default.fileExists(atPath: directory.appendingPathComponent("video.mp4.partial").path)
                }
            } else {
                let data = try? Data(contentsOf: stderrURL)
                readinessObserved = data.map { String(decoding: $0, as: UTF8.self)
                    .contains("VOXCLIP_TEST_PRE_EXPORT_PAUSE ready\n") } ?? false
            }
            if readinessObserved { break }
            if ContinuousClock.now >= readinessDeadline {
                timing.watchdog()
                kill(process.processIdentifier, SIGKILL)
                break
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        if readinessObserved {
            DispatchQueue.global().asyncAfter(deadline: .now() + interruptAfter, execute: interrupt)
        }
    } else {
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
    }
    process.waitUntilExit()
    let exitedAt = ContinuousClock.now
    interrupt.cancel(); watchdog.cancel()
    return CLIResult(status: process.terminationReason == .uncaughtSignal ? 128 + process.terminationStatus : process.terminationStatus, stdout: try Data(contentsOf: stdoutURL),
        stderr: String(decoding: try Data(contentsOf: stderrURL), as: UTF8.self), interruptLatency: timing.latency(to: exitedAt),
        watchdogFired: timing.watchdogFired, interruptReadinessObserved: readinessObserved)
}

func cliDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

@Test(arguments: [
    (["--with-music"], "--with-music requires --audio-out."),
    (["--music", "bed", "--music-file", "bed.wav"], "Use either --music or --music-file, not both.")
])
func musicFlagsRejectInvalidCombinationsBeforeOpeningInput(flags: [String], message: String) throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let result = try runCLI(["export", "--open", "missing.mp4", "--export", "unused.mp4", "--json"] + flags, directory: directory)
    #expect(result.status == 2)
    #expect(try (result.json["error"] as? [String: Any])?["message"] as? String == message)
}

@Test(arguments: [
    ("story", "edits/clips/0: story clip needs schemaVersion 5"),
    ("assets", "voiceLab/assets: missing required field"),
    ("cleanAudio", "voiceLab/cleanAudio: missing required field"),
    ("voices", "voiceLab/voices: missing required field"),
    ("videoAssets", "voiceLab/videoAssets: missing required field"),
    ("aspect", "export/aspect: invalid value"),
    ("quality", "export/quality: invalid value"),
    ("assetDuration", "voiceLab/assets/0/durationSeconds: invalid value"),
    ("captionY", "captions/position/y: missing required field"),
    ("captionX", "captions/position/x: invalid value"),
    ("correctionKey", "edits/corrections: invalid value"),
    ("aiPart", "ai/results/0/clips/0/parts/0/endWordId: missing required field"),
    ("aiScore", "ai/results/0/clips/0/score: invalid value"),
    ("segmentPace", "voiceLab/segments/0/provenance/pace: invalid value"),
    ("captionPick", "clipStyle/captionPicks/clip-1/styleId: invalid value"),
    ("captionPickKey", "clipStyle/captionPicks: invalid value"),
])
func cliReportsSafeProjectFieldErrors(_ defect: String, _ problem: String) throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let fixture = defect == "segmentPace" ? "fixtures/voice-lab/passage-render-v3.voxclip" : "fixtures/story-clips/story-project.voxclip"
    let data = try FixtureLoader.data(fixture)
    var project = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    let privateContent = "project-private-content-marker"
    project["title"] = privateContent
    if defect == "story" { project["schemaVersion"] = 4 }
    else if defect == "correctionKey" {
        // A rejected key is reported at its map, never printed: a newline would split the one-line diagnostic.
        var edits = try #require(project["edits"] as? [String: Any])
        edits["corrections"] = ["bad\n\(privateContent)": "fixed"]
        project["edits"] = edits
    }
    else if defect == "captionPick" || defect == "captionPickKey" {
        // A key that is not a clip ID is never printed, even when it would fit a path segment.
        let key = defect == "captionPick" ? "clip-1" : "-" + privateContent
        project["clipStyle"] = ["preset": "auto", "captions": "auto", "music": "auto", "maxLengthSec": 60, "shapes": ["9:16"],
                                "rewording": "off", "captionPicks": [key: ["styleId": privateContent + " x", "reason": ""]]] as [String: Any]
    }
    else if defect == "aspect" || defect == "quality" {
        var settings = try #require(project["export"] as? [String: Any])
        settings[defect] = privateContent
        project["export"] = settings
    } else if defect == "captionY" || defect == "captionX" {
        var captions = try #require(project["captions"] as? [String: Any])
        captions["position"] = defect == "captionY" ? ["x": 0.5] : ["x": 2, "y": 0.5]
        project["captions"] = captions
    } else if defect == "aiPart" || defect == "aiScore" {
        let part = ["startWordId": "w1"]
        var clip: [String: Any] = ["title": privateContent, "reason": "", "score": defect == "aiScore" ? 999 : 8,
                                   "startWordId": "w1", "endWordId": "w2"]
        if defect == "aiPart" { clip["parts"] = [part] }
        let result: [String: Any] = ["id": "result-1", "createdAt": try #require(project["createdAt"]),
                                     "provider": "codex", "model": privateContent, "preset": "best",
                                     "instructions": NSNull(), "language": NSNull(),
                                     "inputSha256": String(repeating: "0", count: 64), "clips": [clip]]
        project["ai"] = ["results": [result]]
    } else {
        var voiceLab = try #require(project["voiceLab"] as? [String: Any])
        if defect == "assetDuration" {
            voiceLab["assets"] = [["id": "asset-1", "kind": "audio", "file": "asset.wav",
                                   "sha256": String(repeating: "0", count: 64), "durationSeconds": privateContent,
                                   "sampleRate": 48000, "createdAt": try #require(project["createdAt"])]] as [[String: Any]]
        } else if defect == "segmentPace" {
            var segments = try #require(voiceLab["segments"] as? [[String: Any]])
            var provenance = try #require(segments[0]["provenance"] as? [String: Any])
            provenance["pace"] = 999
            segments[0]["provenance"] = provenance
            voiceLab["segments"] = segments
        } else {
            voiceLab.removeValue(forKey: defect)
        }
        project["voiceLab"] = voiceLab
    }
    let input = directory.appendingPathComponent("invalid.voxclip")
    try JSONSerialization.data(withJSONObject: project).write(to: input)
    let arguments = ["plan", "--open", input.path]
    let human = try runCLI(arguments, directory: directory)
    #expect(human.status == 3)
    #expect(human.stderr.contains(problem))
    #expect(!(String(decoding: human.stdout, as: UTF8.self) + human.stderr).contains(privateContent))
    let machine = try runCLI(arguments + ["--json"], directory: directory)
    #expect(machine.status == 3)
    let error = try #require(try machine.json["error"] as? [String: String])
    #expect(error["code"] == "projectUnreadable")
    #expect(error["message"] == "projectUnreadable: \(problem). Your video and edits are unchanged.")
    #expect(!(String(decoding: machine.stdout, as: UTF8.self) + machine.stderr).contains(privateContent))
}

private func cliProject(source: URL, transcript: Transcript?, edits: ProjectEdits = ProjectEdits()) async throws -> Project {
    let probe = try await AVMediaProbe().probe(source)
    let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
    return Project(id: UUID().uuidString.lowercased(), createdAt: Date(), modifiedAt: Date(), savedBy: ProjectWriter(version: "9.8.7"),
        media: ProjectMedia(source: MediaReference(absolutePath: source.path,
            sizeBytes: try #require((attributes[.size] as? NSNumber)?.int64Value), durationSeconds: probe.durationSeconds,
            contentKey: try JSONProjectStore.contentKey(for: source), video: probe.video, audio: probe.audio)),
        transcript: transcript, edits: edits)
}

extension HeavyMediaTests {
@Test func recordingCheckSkipsCoveredFramesAndStillChecksVisibleFrames() async throws {
    let project = try await Self.recordingStoryProject()
    let input = URL(fileURLWithPath: project.media.source.absolutePath)
    let plan = try RenderCallerInputs.editPlan(project: project, clipID: "story")
    let request = RenderRequest(sourceURL: input, plan: plan,
        output: OutputSpec(size: PixelSize(width: 320, height: 180), fps: 30, videoBitrate: 1_000_000))
    var render = try RenderCallerInputs.prepare(request, project: project, clipID: "story", dataRoot: input.deletingLastPathComponent())
    var edit = try ExportCheckExpectation.edit(render: render, state: nil)
    let seam = try #require(edit.recordingBoundaries.first { $0.fromKey == project.media.source.contentKey })
    edit.recordingBoundaries = [seam]
    let spans = try CompositionVideoSpan.build(render)
    let span = try #require(spans.first { $0.recordingKey == seam.toKey && $0.output.start.seconds == seam.seam.at })
    let start = span.source.start.seconds
    var cover = ClipFootage(id: "cutaway", clipID: "story", kind: .bRoll, start: start, end: span.source.end.seconds,
                            footage: .init(sourceKey: project.media.source.contentKey, start: 0))
    render.footage = [.init(entry: cover, url: input)]
    let hidden = try await RecordingExportCheck.measure(export: input, render: render, edit: edit)
    #expect(hidden.count == 1 && hidden.first?.wrongPictureLabel == nil)

    cover.end = start + 0.4
    render.footage = [.init(entry: cover, url: input)]
    let visible = try await RecordingExportCheck.measure(export: input, render: render, edit: edit)
    #expect(visible.first?.wrongPictureLabel == seam.seam.from)
}

/// Pan and zoom (Make it postable adds zooms) is part of the exported picture, so the check zooms the candidate
/// frames the same way: a take shot like a closer view of the right one is not a wrong picture, and a wrong
/// recording under a zoom is still found.
@Test func recordingCheckZoomsCandidatesLikeTheExport() async throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let project = try await Self.recordingStoryProject()
    let primary = URL(fileURLWithPath: project.media.source.absolutePath), primaryKey = project.media.source.contentKey
    let output = OutputSpec(size: PixelSize(width: 320, height: 180), fps: 30, videoBitrate: 1_000_000)
    let plan = try RenderCallerInputs.editPlan(project: project, clipID: "story")
    let render = try RenderCallerInputs.prepare(RenderRequest(sourceURL: primary, plan: plan, output: output),
        project: project, clipID: "story", dataRoot: directory)
    let edit = try ExportCheckExpectation.edit(render: render, state: nil)
    let spans = try CompositionVideoSpan.build(render)
    let zoom = [MotionKeyframe(progress: 0, scale: MotionCue.maximumScale), MotionKeyframe(progress: 1, scale: MotionCue.maximumScale)]
    func zoomed(into seam: ExportCheckExpectation.RecordingBoundary) throws -> (RenderRequest, ExportCheckExpectation.Edit) {
        let span = try #require(spans.first { $0.recordingKey == seam.toKey && $0.output.start.seconds == seam.seam.at })
        var request = render, single = edit
        request.motionClipID = "story"
        request.motionCues = [MotionCue(id: "zoom", clipID: "story", sourceStart: span.source.start.seconds,
                                        sourceEnd: span.source.end.seconds, keyframes: zoom)]
        single.recordingBoundaries = [seam]
        return (request, single)
    }
    let exporter = AVExporter(cleanupRegistry: directory.appendingPathComponent("Scratch"))
    // The closer take: the primary recording zoomed the same way throughout.
    let closer = directory.appendingPathComponent("closer.mp4")
    var take = RenderRequest(sourceURL: primary, plan: EditPlan(sampleRate: 48_000, totalSamples: 288_000,
        kept: [MediaInterval(startSample: 0, endSample: 288_000)]), output: output)
    take.motionClipID = "take"
    take.motionCues = [MotionCue(id: "closer", clipID: "take", sourceStart: 0, sourceEnd: 6, keyframes: zoom)]
    _ = try await exporter.export(.init(render: take, outputURL: closer, loudness: .off)) { _ in }

    let intoPrimary = try #require(edit.recordingBoundaries.first { $0.toKey == primaryKey })
    let (zoomedStory, single) = try zoomed(into: intoPrimary)
    var story = zoomedStory
    let export = directory.appendingPathComponent("zoomed-story.mp4")
    _ = try await exporter.export(.init(render: story, outputURL: export, loudness: .off)) { _ in }
    let other = try #require(story.recordings.firstIndex { $0.key != primaryKey })
    story.recordings[other] = .init(region: story.recordings[other].region, url: closer)
    let similar = try await RecordingExportCheck.measure(export: export, render: story, edit: single)
    #expect(similar.count == 1 && similar.first?.wrongPictureLabel == nil)

    let intoOther = try #require(edit.recordingBoundaries.first { $0.toKey != primaryKey })
    let (wrong, wrongEdit) = try zoomed(into: intoOther)
    let found = try await RecordingExportCheck.measure(export: closer, render: wrong, edit: wrongEdit)
    #expect(found.first?.wrongPictureLabel == intoOther.seam.from)
}

@Test func cliProtectsAnUnusedSpokenRecordingFromExport() async throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    var project = try await Self.recordingStoryProject()
    let original = URL(fileURLWithPath: project.media.additionalSources[0].absolutePath)
    let companion = directory.appendingPathComponent("companion.mp4")
    try FileManager.default.copyItem(at: original, to: companion)
    project.media.additionalSources[0].absolutePath = companion.path
    project.edits.clips.append(.init(id: "primary-only", startWordId: "w1", endWordId: "w1"))
    let input = directory.appendingPathComponent("story.voxclip")
    try await JSONProjectStore().save(project, to: input)
    let result = try runCLI(["export", "--open", input.path, "--clip", "primary-only", "--style", "off", "--export", companion.path, "--json"], directory: directory)
    #expect(result.status != 0)
    #expect((try result.json["error"] as? [String: Any])?["message"] as? String == "Output paths must not overwrite inputs or each other")
    #expect(try JSONProjectStore.contentKey(for: companion) == project.media.additionalSources[0].contentKey)
}

@Test func cliExportsFivePartsAcrossRecordings() async throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let project = try await Self.recordingStoryProject()
    let input = directory.appendingPathComponent("story.voxclip")
    let output = directory.appendingPathComponent("story.mp4")
    try await JSONProjectStore().save(project, to: input)
    let result = try runCLI(["export", "--open", input.path, "--clip", "story", "--style", "off", "--export", output.path, "--json"], directory: directory, timeout: 100)
    try #require(result.status == 0, "CLI error: \(result.stderr.prefix(400)); watchdog: \(result.watchdogFired)")
    #expect(FileManager.default.fileExists(atPath: output.path))
}

@Test func cliCanExportWithoutTheUnusedPrimary() async throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    var project = try await Self.recordingStoryProject()
    project.media.source.absolutePath = directory.appendingPathComponent("missing.mp4").path
    project.edits.clips.append(.init(id: "companion-only", startWordId: "r2.w1", endWordId: "r2.w2"))
    let input = directory.appendingPathComponent("story.voxclip")
    let output = directory.appendingPathComponent("companion.mp4")
    try await JSONProjectStore().save(project, to: input)
    let options = ["--style", "off", "--aspect", "source", "--loudness", "off", "--json", "--clip"]
    let companion = try runCLI(["export", "--open", input.path, "--export", output.path] + options + ["companion-only"],
                               directory: directory)
    try #require(companion.status == 0)
    let check = ["check", output.path, "--project", input.path] + options
    let checked = try runCLI(check + ["companion-only"], directory: directory)
    #expect(checked.status == 0 || checked.status == 8)
    #expect(try checked.json["check"] != nil)
    let mixed = try runCLI(check + ["story"], directory: directory)
    #expect(mixed.status == 3)
}

@Test func cliWordRangeUsesTheProjectClock() async throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let project = try await Self.recordingStoryProject()
    let input = directory.appendingPathComponent("story.voxclip")
    try await JSONProjectStore().save(project, to: input)
    let options = ["export", "--open", input.path, "--style", "off", "--format", "fcpxml", "--export",
                   directory.appendingPathComponent("story.fcpxml").path, "--json", "--range"]
    let companion = try runCLI(options + ["3:4"], directory: directory)
    #expect(companion.status == 0)
    let mixed = try runCLI(options + ["2:3"], directory: directory)
    #expect(mixed.status == 2)
    #expect((try mixed.json["error"] as? [String: Any])?["message"] as? String == "A word range must come from one recording.")
}

static func recordingStoryProject() async throws -> Project {
    let media = try FixtureLoader.sharedRoot().appendingPathComponent("fixtures/media")
    let primary = media.appendingPathComponent("recording-0007.mp4")
    let other = media.appendingPathComponent("recording-0010.mp4")
    let base = try JSONProjectStore.decode(FixtureLoader.data("fixtures/recordings/two-recordings.voxclip"))
    var transcript = try #require(base.transcript)
    transcript.durationSeconds = 6
    transcript.words = (0..<3).map { index in
        TimedWord(id: "w\(index + 1)", text: "Beat", start: Double(index * 2) + 0.3, end: Double(index * 2) + 1.7)
    }
    var project = try await cliProject(source: primary, transcript: transcript)
    let second = try await cliProject(source: other, transcript: transcript)
    project.media.additionalSources = [second.media.source]
    project = try await RecordingLoudness.add(project: project, key: second.media.source.contentKey, label: "0010",
        transcript: transcript, primary: primary)
    let words = ["r2.w1", "w1", "w2", "r2.w2", "w3"]
    project.edits.clips = [.init(id: "story", startWordId: "w1", endWordId: "r2.w2",
        parts: words.enumerated().map { .init(id: "part-\($0.offset)", startWordId: $0.element, endWordId: $0.element) })]
    return project
}

@Test(.timeLimit(.minutes(2)), arguments: [false, true]) func cliExportsFourFiveAndChecksIt(_ explicit: Bool) async throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let fixture = try JSONProjectStore.decode(FixtureLoader.data("fixtures/story-clips/story-project.voxclip"))
    let source = try FixtureLoader.sharedRoot().appendingPathComponent("fixtures/media/fillers-chirp.mp4")
    var project = try await cliProject(source: source, transcript: fixture.transcript, edits: fixture.edits)
    let clip = try #require(project.edits.clips.first)
    project.export.aspect = .landscape
    project.clipControls = [.init(clipId: clip.id, shape: explicit ? .portrait : .portraitFourFive)]
    let input = directory.appendingPathComponent("frame.voxclip")
    let output = directory.appendingPathComponent("frame.mp4")
    try await JSONProjectStore().save(project, to: input)
    let invocation = try runCLI(["export", "--open", input.path, "--clip", clip.id, "--export", output.path,
        "--style", "off", "--loudness", "off", "--json", "--quiet"] + (explicit ? ["--aspect", "4:5"] : []), directory: directory)
    try #require(invocation.status == 0, "CLI exit \(invocation.status): \(invocation.stderr)")
    #expect(try invocation.json["aspect"] as? String == "4:5")
    let video = try await AVMediaProbe().probe(output).video
    #expect(video?.width == 1080 && video?.height == 1350)
    let checked = try runCLI(["check", "--project", input.path, "--clip", clip.id, output.path,
        "--aspect", "4:5", "--style", "off", "--loudness", "off", "--json"], directory: directory)
    #expect([0, 8].contains(checked.status))
    #expect(try checked.json["ok"] as? Bool == true)
}

@Test(.timeLimit(.minutes(1))) func cliExportsStoryClipCaptionsInPartOrder() async throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let fixture = try JSONProjectStore.decode(FixtureLoader.data("fixtures/story-clips/story-project.voxclip"))
    let source = try FixtureLoader.sharedRoot().appendingPathComponent("fixtures/media/fillers-chirp.mp4")
    var clip = try #require(fixture.edits.clips.first)
    clip.parts = clip.playParts + [.init(id: "third", startWordId: "w4", endWordId: "w5")]
    let project = try await cliProject(source: source, transcript: fixture.transcript, edits: .init(clips: [clip]))
    let input = directory.appendingPathComponent("story.voxclip")
    let output = directory.appendingPathComponent("story.mp4")
    let srt = directory.appendingPathComponent("story.srt")
    try await JSONProjectStore(appVersion: "9.8.7").save(project, to: input)
    let invocation = try runCLI(["export", "--open", input.path, "--clip", clip.id, "--export", output.path,
        "--srt", srt.path, "--style", "vox-bold", "--loudness", "off", "--json", "--quiet"], directory: directory)
    try #require(invocation.status == 0, "CLI exit \(invocation.status): \(invocation.stderr)")
    let cues = try String(contentsOf: srt, encoding: .utf8).components(separatedBy: "\n\n")
        .compactMap { cue -> String? in
            let lines = cue.split(separator: "\n")
            return lines.count >= 3 ? lines.dropFirst(2).joined(separator: " ") : nil
        }
    #expect(cues.joined(separator: " ") == "uh the So um, we ship")
    #expect(!cues.contains { $0.contains("the So") || $0.contains("um, we") })
}

@Test(.timeLimit(.minutes(1)), arguments: ["clip", "range", "stored", "media"])
func cliSelectsExportScopeBeforeCuttingFillers(_ scope: String) async throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = try await NativeMediaFixtures.shared.file()
    let transcript = Transcript(words: [
        TimedWord(id: "a-start", text: "First", start: 0.05, end: 0.2),
        TimedWord(id: "a-filler", text: "um", start: 0.3, end: 0.4),
        TimedWord(id: "a-end", text: "clip", start: 0.5, end: 0.65),
        TimedWord(id: "b-start", text: "Second", start: 1.05, end: 1.2),
        TimedWord(id: "b-filler", text: "uh", start: 1.3, end: 1.4),
        TimedWord(id: "b-end", text: "clip", start: 1.5, end: 1.65)],
        durationSeconds: 2, engine: EngineRef(id: .elevenlabs, engineVersion: "synthetic-fixture"),
        rawKey: String(repeating: "0", count: 64), createdAt: Date(timeIntervalSince1970: 0))
    let clips = [ClipRange(id: "a", startWordId: "a-start", endWordId: "a-end"),
                 ClipRange(id: "b", startWordId: "b-start", endWordId: "b-end")]
    let input = directory.appendingPathComponent(scope == "media" ? "transcript.json" : "take.voxclip")
    var arguments: [String]
    var expected = EditState(transcript: transcript)
    if scope == "media" {
        try ProjectJSON.encoder().encode(transcript).write(to: input)
        arguments = ["--open", source.path, "--transcript", input.path]
    } else {
        let project = try await cliProject(source: source, transcript: transcript,
            edits: ProjectEdits(clips: clips, activeClipId: "a"))
        try await JSONProjectStore(appVersion: "9.8.7").save(project, to: input)
        expected.clips = clips
        expected.activeClipId = scope == "stored" ? "a" : "b"
        arguments = ["--open", input.path]
        if scope == "clip" { arguments += ["--clip", "b"] }
        if scope == "range" { arguments += ["--range", "3:5"] }
    }
    let original = try Data(contentsOf: input)
    expected = EditReducer.reduce(expected, command: .cutFillers)
    #expect(expected.cutWordIds == (scope == "media" ? ["a-filler", "b-filler"] : scope == "stored" ? ["a-filler"] : ["b-filler"]))
    let plan = try EditPlan.build(transcript: transcript, editState: expected, activeClip: expected.activeClip,
        duration: 2, sampleRate: 48000)
    let output = directory.appendingPathComponent("out.mp4")
    let invocation = try runCLI(arguments + ["--cut-fillers", "--export", output.path, "--style", "off", "--json", "--quiet"], directory: directory)
    try #require(invocation.status == 0, "CLI exit \(invocation.status): \(invocation.stderr)")
    let result = try invocation.json
    #expect(result["audioSamples"] as? Int64 == plan.outputSamples)
    #expect(abs(try #require(result["durationSeconds"] as? Double) - Double(plan.outputSamples) / plan.sampleRate) < 1e-9)
    #expect(try Data(contentsOf: input) == original)
}

@Test(arguments: ["nosuch", "../x"], ["missing", "media", "all-cut", "project"])
func cliRejectsExplicitStylesBeforeOpeningInput(_ style: String, _ scenario: String) async throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input: URL
    var arguments: [String] = []
    if scenario == "missing" { input = directory.appendingPathComponent("missing.mov") }
    else if scenario == "project" {
        input = directory.appendingPathComponent("unreadable.voxclip")
        try Data("not a project".utf8).write(to: input)
    } else {
        input = try await NativeMediaFixtures.shared.file()
        if scenario == "all-cut" {
            let transcript = Transcript(words: [TimedWord(id: "um", text: "um", start: 0.2, end: 0.4)],
                durationSeconds: 2, engine: EngineRef(id: .elevenlabs, engineVersion: "synthetic-fixture"),
                rawKey: String(repeating: "0", count: 64), createdAt: Date(timeIntervalSince1970: 0))
            let transcriptURL = directory.appendingPathComponent("transcript.json")
            try ProjectJSON.encoder().encode(transcript).write(to: transcriptURL)
            arguments += ["--transcript", transcriptURL.path, "--cut-fillers"]
        }
    }
    let output = directory.appendingPathComponent("out.mp4")
    let invocation = try runCLI(arguments + ["--open", input.path, "--style", style, "--export", output.path, "--json", "--quiet"], directory: directory)
    #expect(invocation.status == 2)
    let error = try #require(invocation.json["error"] as? [String: Any])
    #expect(error["code"] as? String == "usageError")
    #expect(error["message"] as? String == (style == "nosuch" ? "Unknown caption style: nosuch" : "Invalid caption style ID"))
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("data").path))
    #expect(!FileManager.default.fileExists(atPath: output.path))
    #expect(try !FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.contains(".partial") || $0.contains(".rollback-") })
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func cliImportedPauseThresholdMatchesTranscriptRefinement(_ refined: Bool) async throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = try await NativeMediaFixtures.shared.file()
    let transcript = Transcript(words: [TimedWord(id: "first", text: "First", start: 0.1, end: 0.3),
                                        TimedWord(id: "second", text: "second", start: 1.2, end: 1.4)],
        durationSeconds: 2, engine: EngineRef(id: .whispercpp, engineVersion: "synthetic-fixture"), refined: refined,
        rawKey: String(repeating: "0", count: 64), createdAt: Date(timeIntervalSince1970: 0))
    let transcriptURL = directory.appendingPathComponent("transcript.json")
    try ProjectJSON.encoder().encode(transcript).write(to: transcriptURL)
    let invocation = try runCLI(["--open", source.path, "--transcript", transcriptURL.path, "--tighten-pauses",
        "--export", directory.appendingPathComponent("out.mp4").path, "--style", "off", "--json", "--quiet"], directory: directory)
    try #require(invocation.status == 0, "CLI exit \(invocation.status): \(invocation.stderr)")
    let result = try invocation.json
    #expect(result["audioSamples"] as? Int == (refined ? 67200 : 96000))
    #expect(abs(try #require(result["durationSeconds"] as? Double) - (refined ? 1.4 : 2)) < 1e-9)
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func cliExportDrainsBothTracksWithoutDeadlock(_ hasWords: Bool) async throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = Transcript(words: hasWords ? [TimedWord(id: "hello", text: "Hello!", start: 0.2, end: 0.8)] : [],
                                durationSeconds: 2, engine: EngineRef(id: .elevenlabs, engineVersion: "synthetic-fixture"),
                                rawKey: String(repeating: "0", count: 64), createdAt: Date(timeIntervalSince1970: 0))
    let transcriptURL = directory.appendingPathComponent("transcript.json")
    try ProjectJSON.encoder().encode(transcript).write(to: transcriptURL)
    let output = directory.appendingPathComponent("out.mp4")
    let source = try await NativeMediaFixtures.shared.file()
    let invocation = try runCLI(["export", "--open", source.path, "--transcript", transcriptURL.path,
        "--export", output.path, "--style", "off", "--json", "--quiet"], directory: directory)
    try #require(invocation.status == 0, "CLI exit \(invocation.status): \(invocation.stderr)")
    let result = try invocation.json
    #expect(result["frames"] as? Int == 60)
    #expect(result["audioSamples"] as? Int == 96000)
    #expect(result["ok"] as? Bool == true)
    #expect(try await AVMediaProbe().probe(output).isPlayable)
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func cliRefusesAllCutWordsEvenWhenGapsRemain(_ scoped: Bool) async throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = try await NativeMediaFixtures.shared.file()
    var words = [TimedWord(id: "um", text: "um", start: 0.2, end: 0.4),
                 TimedWord(id: "uh", text: "uh", start: 1, end: 1.2)]
    if scoped { words.append(TimedWord(id: "hello", text: "Hello", start: 1.6, end: 1.8)) }
    let transcript = Transcript(words: words, durationSeconds: 2,
        engine: EngineRef(id: .elevenlabs, engineVersion: "synthetic-fixture"),
        rawKey: String(repeating: "0", count: 64), createdAt: Date(timeIntervalSince1970: 0))
    var state = EditReducer.reduce(EditState(transcript: transcript), command: .cutFillers)
    if scoped {
        state.clips = [ClipRange(id: "fillers", startWordId: "um", endWordId: "uh")]
        state.activeClipId = "fillers"
    }
    let plan = try EditPlan.build(transcript: transcript, editState: state, activeClip: state.activeClip,
                                  duration: 2, sampleRate: 48000)
    #expect(plan.outputSamples > 0)
    #expect(!state.summary.canExport)
    let transcriptURL = directory.appendingPathComponent("fillers.json")
    try ProjectJSON.encoder().encode(transcript).write(to: transcriptURL)
    let output = directory.appendingPathComponent("out.mp4")
    try Data("original".utf8).write(to: output)
    let result = try runCLI(["export", "--open", source.path, "--transcript", transcriptURL.path,
        "--cut-fillers", "--export", output.path, "--style", "off", "--json", "--quiet"] +
        (scoped ? ["--range", "0:1"] : []), directory: directory)
    #expect(result.status == 5)
    #expect((try result.json["error"] as? [String: Any])?["code"] as? String == "everythingCut")
    #expect(try Data(contentsOf: output) == Data("original".utf8))
    #expect(!FileManager.default.fileExists(atPath: output.path + ".partial"))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_MEDIA_FFPROBE"] != nil), .timeLimit(.minutes(3)))
func cliSixtySecondPortraitExportMatchesFFprobe() async throws {
    let source = try await NativeMediaFixtures.shared.file("benchmark.mov")
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = Transcript(durationSeconds: 60, engine: EngineRef(id: .elevenlabs, engineVersion: "synthetic-fixture"),
        rawKey: String(repeating: "0", count: 64), createdAt: Date(timeIntervalSince1970: 0))
    let transcriptURL = directory.appendingPathComponent("transcript.json")
    try ProjectJSON.encoder().encode(transcript).write(to: transcriptURL)
    let output = directory.appendingPathComponent("portrait.mp4")
    let invocation = try runCLI(["export", "--open", source.path, "--transcript", transcriptURL.path,
        "--export", output.path, "--aspect", "9:16", "--style", "off", "--json", "--quiet"], directory: directory, timeout: 150)
    try #require(invocation.status == 0, "CLI exit \(invocation.status): \(invocation.stderr)")
    let result = try invocation.json
    #expect(result["frames"] as? Int == 1800)
    #expect(result["audioSamples"] as? Int == 2880000)
    let probe = Process()
    probe.executableURL = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["VOXCLIP_MEDIA_FFPROBE"]))
    probe.arguments = ["-v", "error", "-show_entries", "stream=codec_name,profile,width,height,pix_fmt,color_space,color_transfer,color_primaries,sample_rate,channels,nb_frames,duration,r_frame_rate", "-of", "json", output.path]
    let pipe = Pipe()
    probe.standardOutput = pipe
    try probe.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    probe.waitUntilExit()
    try #require(probe.terminationStatus == 0)
    print("CLI_FFPROBE=\(String(decoding: data, as: UTF8.self))")
    let streams = try #require((JSONSerialization.jsonObject(with: data) as? [String: Any])?["streams"] as? [[String: Any]])
    let video = try #require(streams.first { $0["codec_name"] as? String == "h264" })
    #expect(video["profile"] as? String == "High")
    #expect(video["width"] as? Int == 1080 && video["height"] as? Int == 1920)
    #expect(video["pix_fmt"] as? String == "yuv420p")
    #expect(video["nb_frames"] as? String == "1800")
    #expect(video["r_frame_rate"] as? String == "30/1")
    #expect(video["duration"] as? String == "60.000000")
    for key in ["color_space", "color_transfer", "color_primaries"] { #expect(video[key] as? String == "bt709") }
    let audio = try #require(streams.first { $0["codec_name"] as? String == "aac" })
    #expect(audio["profile"] as? String == "LC")
    #expect(audio["sample_rate"] as? String == "48000")
    #expect(audio["channels"] as? Int == 2)
    #expect(audio["duration"] as? String == "60.000000")
}

@Test(.timeLimit(.minutes(1))) func cliInputFailuresUseJSONAndExitThree() async throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    for (name, code) in [("tiny.webm", "unsupportedContainer"), ("absent.mov", "mediaMissing")] {
        let input = directory.appendingPathComponent(name)
        if name == "tiny.webm" { try Data([0x1A, 0x45, 0xDF, 0xA3]).write(to: input) }
        let invocation = try runCLI(["export", "--open", input.path, "--export", directory.appendingPathComponent("out.mp4").path,
            "--style", "off", "--json", "--quiet"], directory: directory)
        #expect(invocation.status == 3)
        let result = try invocation.json
        #expect(result["ok"] as? Bool == false)
        #expect((result["error"] as? [String: Any])?["code"] as? String == code)
        #expect(invocation.stderr.isEmpty)
    }
    let source = try await NativeMediaFixtures.shared.file()
    let invalid = directory.appendingPathComponent("invalid.json")
    try Data("{}".utf8).write(to: invalid)
    for transcript in [invalid, directory.appendingPathComponent("missing.json")] {
        let invocation = try runCLI(["export", "--open", source.path, "--export", directory.appendingPathComponent("out.mp4").path,
            "--transcript", transcript.path, "--style", "off", "--json", "--quiet"], directory: directory)
        #expect(invocation.status == 3)
        #expect(try invocation.json["ok"] as? Bool == false)
    }
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("out.mp4").path))
}

@Test(.timeLimit(.minutes(1))) func cliInvalidFlagsUseExitTwo() throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    for arguments in [["export", "--unknown"], ["export", "--aspect", "4:3"], ["export", "--fps", "0"]] {
        let result = try runCLI(arguments, directory: directory)
        #expect(result.status == 2)
        #expect(result.stdout.isEmpty)
        #expect(!result.stderr.isEmpty)
    }
    for fps in ["0", "61", "nan", "inf", "-inf", "-1", "bad-value"] {
        let result = try runCLI(["export", "--fps", fps, "--json", "--quiet"], directory: directory)
        #expect(result.status == 2)
        let error = try #require(result.json["error"] as? [String: Any])
        #expect(error["code"] as? String == "usageError")
        #expect(error["message"] as? String == "--fps must be greater than zero and at most 60")
        #expect(result.stderr.isEmpty)
    }
}

@Test(.timeLimit(.minutes(1)), arguments: [
    [String](),
    ["--case", "case.json", "--tiles", "tiles.json"],
    ["--case", "case.json", "--sample", "-1"],
    ["--tiles", "tiles.json", "--sample", "0"],
    ["--case", "case.json", "--style", "vox-highlight"],
    ["--case", "case.json", "--layout-out", "layout.json"]
])
func cliCaptionHarnessRejectsAmbiguousArguments(_ arguments: [String]) throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let destination = directory.appendingPathComponent("caption.png")
    let result = try runCLI(["render-caption", "--out", destination.path, "--json"] + arguments, directory: directory)
    #expect(result.status == 2)
    #expect(!FileManager.default.fileExists(atPath: destination.path))
}

@Suite(.serialized, .offlineFixtures) struct CLIInterruptTests {
@Test(.timeLimit(.minutes(5))) func cliInterruptTimingIsAbsentWithoutTestMode() async throws {
    let source = try await NativeMediaFixtures.shared.file("interrupt-aac.mov")
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = Transcript(durationSeconds: 60, engine: EngineRef(id: .elevenlabs, engineVersion: "synthetic-fixture"),
        rawKey: String(repeating: "0", count: 64), createdAt: Date(timeIntervalSince1970: 0))
    let transcriptURL = directory.appendingPathComponent("transcript.json")
    try ProjectJSON.encoder().encode(transcript).write(to: transcriptURL)
    let output = directory.appendingPathComponent("out.mp4")
    let result = try runCLI(["export", "--open", source.path, "--transcript", transcriptURL.path,
        "--export", output.path, "--style", "off", "--json", "--quiet"], directory: directory,
        interruptAfter: 0.5, recordInterruptTiming: false)
    #expect(result.interruptReadinessObserved)
    #expect(!result.watchdogFired)
    #expect(result.status == 6)
    // The CLI itself prints nothing with --quiet, but on a paravirtualized hosted runner VideoToolbox writes
    // "IOServiceMatchingfailed for: AppleM2ScalerParavirtDriver" to stderr, so check only for the timing line.
    #expect(!result.stderr.contains("VOXCLIP_TEST_INTERRUPT_TIMING"))
    #expect((try result.json["error"] as? [String: Any])?["code"] as? String == "cancelled")
    #expect(!FileManager.default.fileExists(atPath: output.path))
    #expect(!FileManager.default.fileExists(atPath: output.path + ".partial"))
}

@Test(.timeLimit(.minutes(5))) func cliInterruptBeforeExportExitsSixWithoutCreatingOutput() async throws {
    let source = try await NativeMediaFixtures.shared.file("bars-tone.mov")
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = Transcript(durationSeconds: 2, engine: EngineRef(id: .elevenlabs, engineVersion: "synthetic-fixture"),
        rawKey: String(repeating: "0", count: 64), createdAt: Date(timeIntervalSince1970: 0))
    let transcriptURL = directory.appendingPathComponent("transcript.json")
    try ProjectJSON.encoder().encode(transcript).write(to: transcriptURL)
    let output = directory.appendingPathComponent("early.mp4")
    let result = try runCLI(["export", "--open", source.path, "--transcript", transcriptURL.path,
        "--export", output.path, "--style", "off", "--json", "--quiet"], directory: directory,
        interruptAfter: 0.05, interruptBeforeExport: true)
    try #require(result.interruptReadinessObserved, "No readiness line before exit or the 60 s deadline: exit \(result.status), deadline \(result.watchdogFired), \(result.stderr)")
    try #require(!result.watchdogFired)
    try #require(result.status == 6)
    let timing = try result.internalInterruptTiming
    #expect(timing.exportStart == 0, "Cancellation must prevent exporter entry")
    let error = try #require(result.json["error"] as? [String: Any])
    #expect(error["code"] as? String == "cancelled")
    #expect(error["message"] as? String == "")
    #expect(!FileManager.default.fileExists(atPath: output.path))
    #expect(!FileManager.default.fileExists(atPath: output.path + ".partial"))
    let internalSeconds = Double(timing.exit - timing.handler) / 1e9
    let wallSeconds = try #require(result.interruptLatency)
    print("SIGINT_EARLY exportStart=0 internal=\(internalSeconds) wall=\(wallSeconds) watchdogs=0")
}

@Test(.timeLimit(.minutes(5))) func cliConcurrentInterruptWatchdogDeletesPartialAndUsesExitSix() async throws {
    let source = try await NativeMediaFixtures.shared.file("interrupt-aac.mov")
    let asset = AVURLAsset(url: source)
    #expect(try await asset.load(.duration).seconds == 60)
    let probe = try await AVMediaProbe().probe(source)
    #expect(probe.orientedSize == PixelSize(width: 1920, height: 1080))
    #expect(probe.videoCodec == "h264")
    let audioTrack = try #require(try await asset.loadTracks(withMediaType: .audio).first)
    let format = try #require(try await audioTrack.load(.formatDescriptions).first)
    #expect(CMFormatDescriptionGetMediaSubType(format) == kAudioFormatMPEG4AAC)
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = Transcript(durationSeconds: 60, engine: EngineRef(id: .elevenlabs, engineVersion: "synthetic-fixture"),
        rawKey: String(repeating: "0", count: 64), createdAt: Date(timeIntervalSince1970: 0))
    let transcriptURL = directory.appendingPathComponent("transcript.json")
    try ProjectJSON.encoder().encode(transcript).write(to: transcriptURL)
    let unrelated = directory.appendingPathComponent("interrupted-0.mp4.partial.sb-existing")
    try Data("preserve this file".utf8).write(to: unrelated)
    var latencies: [Double] = []
    var ownedLatencies: [Double] = []
    var writerLatencies: [Double] = []
    var wallLatencies: [Double] = []
    let interruptTimeout: Double = 15
    var slowestLatency: Double = -1
    var slowestBreakdown: String = ""
    var random: UInt64 = 0x564f58434c495034
    for iteration in 0..<30 {
        var offsets: [Double] = []
        for _ in 0..<2 {
            random = random &* 6364136223846793005 &+ 1442695040888963407
            offsets.append(2 * Double(random >> 11) / Double(UInt64.max >> 11))
        }
        let pair = try await withThrowingTaskGroup(of: (Int, CLIResult).self) { group in
            for pump in 0..<2 {
                let offset = offsets[pump]
                let output = directory.appendingPathComponent("interrupted-\(pump).mp4")
                group.addTask {
                    let result: CLIResult = try await withCheckedThrowingContinuation { continuation in
                        DispatchQueue.global(qos: .userInitiated).async {
                            continuation.resume(with: Result {
                                try runCLI(["export", "--open", source.path, "--transcript", transcriptURL.path,
                                    "--export", output.path, "--aspect", "9:16", "--style", "off", "--json", "--quiet"],
                                    directory: directory, interruptAfter: offset, interruptTimeout: interruptTimeout)
                            })
                        }
                    }
                    return (pump, result)
                }
            }
            var results: [(Int, CLIResult)] = []
            for try await result in group { results.append(result) }
            return results
        }
        for (pump, result) in pair {
            let output = directory.appendingPathComponent("interrupted-\(pump).mp4")
            try #require(result.interruptReadinessObserved, "Pair \(iteration), export \(pump): no partial before exit or the 60 s deadline: exit \(result.status), deadline \(result.watchdogFired), \(result.stderr)")
            try #require(!result.watchdogFired, "SIGINT watchdog fired in pair \(iteration), export \(pump)")
            try #require(result.status == 6, "SIGINT pair \(iteration), export \(pump), offset \(offsets[pump]): exit \(result.status), \(result.stderr)")
            let latency = try result.internalStopPathLatency
            let timing = try result.internalInterruptTiming
            let ownedLatency = try timing.ownedStopPathLatency
            let writerLatency = try timing.writerTeardownLatency
            let breakdown = "pair=\(iteration) export=\(pump) internal=\(latency) owned=\(ownedLatency) \(timing.breakdown)"
            if latency > 1 { print("SIGINT_SLOW \(breakdown)") }
            if latency > slowestLatency {
                slowestLatency = latency
                slowestBreakdown = breakdown
            }
            for phase in ["cancelRequest", "exportReturned"] {
                #expect(try #require(timing.phases[phase]) > 0, "Required stop phase \(phase) was not recorded")
            }
            for phase in ["cancelRequest", "pumpsStopped", "teardownStart", "readersStopped", "writerCancelStart", "writerCancelEnd", "partialDeleted", "exportReturned"] {
                let stamp = try #require(timing.phases[phase])
                #expect(stamp == 0 || (stamp >= timing.handler && stamp <= timing.exit), "Invalid stop phase \(phase): \(result.stderr)")
            }
            #expect(ownedLatency <= 2, "VoxClip-owned stop work exceeded 2 s: \(breakdown)")
            #expect(writerLatency < interruptTimeout, "Writer teardown exceeded the existing SIGINT watchdog: \(breakdown)")
            latencies.append(latency)
            ownedLatencies.append(ownedLatency)
            writerLatencies.append(writerLatency)
            wallLatencies.append(try #require(result.interruptLatency))
            let error = try #require(result.json["error"] as? [String: Any])
            #expect(error["code"] as? String == "cancelled")
            #expect(error["message"] as? String == "")
            #expect(!FileManager.default.fileExists(atPath: output.path))
            #expect(!FileManager.default.fileExists(atPath: output.path + ".partial"))
        }
        let remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(remaining.filter { $0.contains(".partial") || $0.hasPrefix("voxclip-export-") || $0.hasPrefix(".voxclip-export-") || $0.hasPrefix("Remaker-") } == [unrelated.lastPathComponent])
    }
    #expect(try Data(contentsOf: unrelated) == Data("preserve this file".utf8))
    let internalSummary = "internal_min=\(latencies.min() ?? 0) internal_max=\(latencies.max() ?? 0) internal_mean=\(latencies.reduce(0, +) / Double(latencies.count))"
    let wallSummary = "wall_min=\(wallLatencies.min() ?? 0) wall_max=\(wallLatencies.max() ?? 0) wall_mean=\(wallLatencies.reduce(0, +) / Double(wallLatencies.count))"
    let summary = "SIGINT_STRESS pairs=30 exports=\(latencies.count) watchdogs=0 \(internalSummary) owned_max=\(ownedLatencies.max() ?? 0) writer_max=\(writerLatencies.max() ?? 0) \(wallSummary) slowest_\(slowestBreakdown)"
    print(summary)
    if ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" {
        print("::notice title=SIGINT_STRESS::\(summary)")
    }
}
}

@Test func cliRejectsFoldersAndInputOverwritesBeforeReadingMedia() throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let victim = directory.appendingPathComponent("victim")
    try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: false)
    let sentinel = victim.appendingPathComponent("keep.txt")
    try Data("keep".utf8).write(to: sentinel)
    let absent = directory.appendingPathComponent("absent.mov").path
    for option in ["--export", "--srt", "--audio-out"] {
        var arguments = ["export", "--open", absent, "--json", "--quiet"]
        if option != "--export" { arguments += ["--export", directory.appendingPathComponent("out.mp4").path] }
        arguments += [option, victim.path]
        let result = try runCLI(arguments, directory: directory)
        #expect(result.status == 2)
        #expect((try result.json["error"] as? [String: Any])?["code"] as? String == "usageError")
        #expect((try result.json["error"] as? [String: Any])?["message"] as? String == "An output must be a file path, not a folder or special file")
        #expect(try Data(contentsOf: sentinel) == Data("keep".utf8))
    }
    for option in ["--export", "--srt", "--audio-out"] {
        let transcript = directory.appendingPathComponent("transcript.json")
        try Data("keep transcript".utf8).write(to: transcript)
        var arguments = ["export", "--open", absent, "--transcript", transcript.path, "--json"]
        if option != "--export" { arguments += ["--export", directory.appendingPathComponent("out.mp4").path] }
        let result = try runCLI(arguments + [option, transcript.path], directory: directory)
        #expect(result.status == 2)
        #expect((try result.json["error"] as? [String: Any])?["message"] as? String == "Output paths must not overwrite inputs or each other")
        #expect(try Data(contentsOf: transcript) == Data("keep transcript".utf8))
    }
    let project = directory.appendingPathComponent("take.voxclip")
    try Data("keep project".utf8).write(to: project)
    let result = try runCLI(["--open", project.path, "--export", project.path, "--json"], directory: directory)
    #expect(result.status == 2)
    #expect(try Data(contentsOf: project) == Data("keep project".utf8))
}

@Test(arguments: ["--export", "--srt", "--audio-out"], ["special", "missing-parent", "overlap", "partial-overlap"])
func cliOutputPreflightUsesPinnedUsageCopy(_ option: String, _ scenario: String) throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appendingPathComponent("absent.mov")
    let output = directory.appendingPathComponent("out.mp4")
    let selected: URL
    let expected: String
    switch scenario {
    case "special":
        selected = directory.appendingPathComponent("output.pipe")
        try #require(mkfifo(selected.path, 0o600) == 0)
        expected = "An output must be a file path, not a folder or special file"
    case "missing-parent":
        selected = directory.appendingPathComponent("missing/output")
        expected = "The output folder does not exist for \(Redactor(homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path).redact(selected.path))"
    case "partial-overlap":
        selected = option == "--export" ? URL(fileURLWithPath: input.path + ".partial") : URL(fileURLWithPath: output.path + ".partial")
        expected = "Output paths must not overwrite inputs or each other"
    default:
        selected = input
        expected = "Output paths must not overwrite inputs or each other"
    }
    let source = scenario == "partial-overlap" && option == "--export" ? URL(fileURLWithPath: selected.path + ".partial") : input
    var arguments = ["--open", source.path, "--json", "--quiet"]
    if option != "--export" { arguments += ["--export", output.path] }
    let result = try runCLI(arguments + [option, selected.path], directory: directory)
    #expect(result.status == 2)
    let error = try #require(result.json["error"] as? [String: Any])
    #expect(error["code"] as? String == "usageError")
    #expect(error["message"] as? String == expected)
    #expect(!FileManager.default.fileExists(atPath: output.path))
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("data").path))
}

@Test func cliUsageErrorsAndJSONFlagAreConsistent() async throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = try await NativeMediaFixtures.shared.file()
    let transcriptURL = directory.appendingPathComponent("transcript.json")
    let transcript = Transcript(durationSeconds: 2, engine: EngineRef(id: .elevenlabs, engineVersion: "test"),
        rawKey: String(repeating: "0", count: 64), createdAt: Date(timeIntervalSince1970: 0))
    try ProjectJSON.encoder().encode(transcript).write(to: transcriptURL)
    for arguments in [["--aspect", "bogus"], ["--style", "no-such-style"], ["--style", "../x"],
                      ["--clip", "nosuch"], ["--range", "0:5"], ["--range", "5:9"]] {
        let result = try runCLI(["--open", source.path, "--transcript", transcriptURL.path, "--export", directory.appendingPathComponent("out.mp4").path,
            "--json", "--quiet"] + arguments, directory: directory)
        #expect(result.status == 2)
        #expect((try result.json["error"] as? [String: Any])?["code"] as? String == "usageError")
    }
    let result = try runCLI(["probe", source.path], directory: directory)
    #expect(result.status == 0)
    #expect(result.stdout.isEmpty)
    let version = try runCLI(["version"], directory: directory)
    // The release version lives only in the app's Info.plist (doc/release.md section 1), so the test follows it.
    let plist = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../Sources/VoxClip/Info.plist").standardizedFileURL
    let info = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any])
    let released = try #require(info["CFBundleShortVersionString"] as? String)
    #expect(String(decoding: version.stdout, as: UTF8.self) == "VoxClip \(released) (macos-arm64)\n")
}

@Test(.timeLimit(.minutes(1)), arguments: ["partial", "no-audio", "missing-parent", "unwritable-parent"])
func cliAudioFailuresLeaveTheVideoUnchanged(_ failure: String) async throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = try await NativeMediaFixtures.shared.file(failure == "no-audio" ? "bars.mov" : "bars-tone.mov")
    let transcript = Transcript(durationSeconds: 2, engine: EngineRef(id: .elevenlabs, engineVersion: "synthetic-fixture"),
        rawKey: String(repeating: "0", count: 64), createdAt: Date(timeIntervalSince1970: 0))
    let transcriptURL = directory.appendingPathComponent("transcript.json")
    try ProjectJSON.encoder().encode(transcript).write(to: transcriptURL)
    let output = directory.appendingPathComponent("out.mp4")
    try Data("original video".utf8).write(to: output)
    let audioFolder = directory.appendingPathComponent("audio")
    try FileManager.default.createDirectory(at: audioFolder, withIntermediateDirectories: false)
    defer { chmod(audioFolder.path, 0o700) }
    let audio = failure == "missing-parent" ? directory.appendingPathComponent("missing/audio.wav") : audioFolder.appendingPathComponent("audio.wav")
    if failure != "missing-parent" { try Data("original audio".utf8).write(to: audio) }
    let reserved = URL(fileURLWithPath: audio.path + ".partial")
    if failure == "partial" { try FileManager.default.createDirectory(at: reserved, withIntermediateDirectories: false) }
    if failure == "unwritable-parent" { try #require(chmod(audioFolder.path, 0o500) == 0) }
    let result = try runCLI(["export", "--open", source.path, "--transcript", transcriptURL.path,
        "--export", output.path, "--audio-out", audio.path, "--style", "off", "--json", "--quiet"], directory: directory)
    #expect(result.status == (failure == "unwritable-parent" ? 5 : 2))
    if failure == "no-audio" {
        let error = try #require(result.json["error"] as? [String: Any])
        #expect(error["code"] as? String == "usageError")
        #expect(error["message"] as? String == "This video has no audio track, so --audio-out has nothing to write.")
    }
    #expect(try Data(contentsOf: output) == Data("original video".utf8))
    if failure == "missing-parent" { #expect(!FileManager.default.fileExists(atPath: audio.path)) }
    else { #expect(try Data(contentsOf: audio) == Data("original audio".utf8)) }
    if failure == "partial" { #expect(try reserved.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true) }
    if failure == "missing-parent" || failure == "unwritable-parent" {
        let error = try #require(result.json["error"] as? [String: Any])
        let expectedPath = Redactor(homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path).redact(audio.path)
        #expect((error["message"] as? String)?.contains(expectedPath) == true)
        #expect((error["message"] as? String)?.contains(".partial") == false)
    }
    try #require(chmod(audioFolder.path, 0o700) == 0)
    let remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    // runCLI owns stdout-*, stderr-* and the subprocess's tmp scratch, which the CLI must leave empty.
    #expect(remaining.filter { !$0.hasPrefix("stdout-") && !$0.hasPrefix("stderr-") && $0 != "tmp" }.sorted() == ["audio", "out.mp4", "transcript.json"])
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("tmp").path).isEmpty)
    let expectedAudio = failure == "missing-parent" ? [] : failure == "partial" ? ["audio.wav", "audio.wav.partial"] : ["audio.wav"]
    #expect(try FileManager.default.contentsOfDirectory(atPath: audioFolder.path).sorted() == expectedAudio)
}

@Test(arguments: ["missing", "unreadable", "valid"], [false, true])
func cliProjectTranscriptFlagIsRejectedBeforeOpeningInput(_ projectKind: String, _ suppliedTranscript: Bool) throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let projectURL = directory.appendingPathComponent("take.VOXCLIP")
    if projectKind == "unreadable" { try Data("unchanged invalid project".utf8).write(to: projectURL) }
    if projectKind == "valid" { try FixtureLoader.data("fixtures/projects/interview-take.voxclip").write(to: projectURL) }
    let original = try? Data(contentsOf: projectURL)
    let transcriptURL = directory.appendingPathComponent("transcript.json")
    if suppliedTranscript {
        let transcript = Transcript(durationSeconds: 2, engine: EngineRef(id: .elevenlabs, engineVersion: "test"),
            rawKey: String(repeating: "0", count: 64), createdAt: Date(timeIntervalSince1970: 0))
        try ProjectJSON.encoder().encode(transcript).write(to: transcriptURL)
    }
    let output = directory.appendingPathComponent("out.mp4")
    try Data("original output".utf8).write(to: output)
    let result = try runCLI(["--open", projectURL.path, "--transcript", transcriptURL.path,
        "--export", output.path, "--json", "--quiet"], directory: directory)
    #expect(result.status == 2)
    let error = try #require(result.json["error"] as? [String: Any])
    #expect(error["code"] as? String == "usageError")
    #expect(error["message"] as? String == "--transcript only applies when --open is a media file.")
    #expect((try? Data(contentsOf: projectURL)) == original)
    #expect(try Data(contentsOf: output) == Data("original output".utf8))
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("data").path))
}

@Test(arguments: ["media-clip", "project-clip-empty", "project-range-empty", "project-clip", "project-range"])
func cliRejectsUnknownScopeBeforeTranscription(_ scenario: String) async throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let input: URL
    let isClip = scenario.contains("clip")
    var wordCount = 0
    let source = try await NativeMediaFixtures.shared.file()
    if scenario == "media-clip" { input = source }
    else {
        let transcript = scenario.hasSuffix("empty") ? nil : Transcript(words: [TimedWord(id: "word", text: "Hello", start: 0.2, end: 0.4)],
            durationSeconds: 2, engine: EngineRef(id: .elevenlabs, engineVersion: "synthetic-fixture"),
            rawKey: String(repeating: "0", count: 64), createdAt: Date(timeIntervalSince1970: 0))
        let project = try await cliProject(source: source, transcript: transcript)
        wordCount = project.transcript?.words.count ?? 0
        input = directory.appendingPathComponent("take.voxclip")
        try await JSONProjectStore(appVersion: "9.8.7").save(project, to: input)
    }
    let original = try Data(contentsOf: input)
    let output = directory.appendingPathComponent("out.mp4")
    try Data("original output".utf8).write(to: output)
    let result = try runCLI(["--open", input.path, "--export", output.path, "--json", "--quiet"] +
        (isClip ? ["--clip", "nosuch"] : ["--range", "\(wordCount):\(wordCount)"]), directory: directory)
    #expect(result.status == 2)
    let error = try #require(result.json["error"] as? [String: Any])
    #expect(error["code"] as? String == "usageError")
    #expect(error["message"] as? String == (isClip ? "The requested clip does not exist." : "Word range is outside the transcript."))
    #expect(try Data(contentsOf: input) == original)
    #expect(try Data(contentsOf: output) == Data("original output".utf8))
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("data").path))
}

@Test(arguments: ["clip", "range"], [false, true])
func cliMissingProjectMediaPrecedesInvalidScope(_ scope: String, _ scopeFirst: Bool) async throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = try await NativeMediaFixtures.shared.file()
    var project = try await cliProject(source: source, transcript: nil)
    project.media.source.absolutePath = directory.appendingPathComponent("missing.mov").path
    let input = directory.appendingPathComponent("take.voxclip")
    try await JSONProjectStore(appVersion: "9.8.7").save(project, to: input)
    let original = try Data(contentsOf: input)
    let output = directory.appendingPathComponent("out.mp4")
    try Data("original output".utf8).write(to: output)
    let scopeArguments = scope == "clip" ? ["--clip", "nosuch"] : ["--range", "0:99"]
    let inputArguments = ["--open", input.path, "--export", output.path, "--json", "--quiet"]
    let invocation = try runCLI(scopeFirst ? scopeArguments + inputArguments : inputArguments + scopeArguments, directory: directory)
    #expect(invocation.status == 3)
    #expect((try invocation.json["error"] as? [String: Any])?["code"] as? String == "mediaMissing")
    #expect(try Data(contentsOf: input) == original)
    #expect(try Data(contentsOf: output) == Data("original output".utf8))
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("data").path))
}

@Test(.timeLimit(.minutes(1)), arguments: ["silent-no-transcript", "silent-all-cut", "srt-default", "srt-off", "project-srt-off", "project-silent-all-cut", "project-srt-all-cut"])
func cliRejectsUnusableSidecarsBeforeTranscriptionAndEditing(_ scenario: String) async throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let silent = scenario.contains("silent")
    let allCut = scenario.contains("all-cut")
    let source = try await NativeMediaFixtures.shared.file(silent ? "bars.mov" : "bars-tone.mov")
    let transcript = Transcript(words: [TimedWord(id: "um", text: "um", start: 0.2, end: 0.4)], durationSeconds: 2,
        engine: EngineRef(id: .elevenlabs, engineVersion: "synthetic-fixture"),
        rawKey: String(repeating: "0", count: 64), createdAt: Date(timeIntervalSince1970: 0))
    let transcriptURL = directory.appendingPathComponent("transcript.json")
    try ProjectJSON.encoder().encode(transcript).write(to: transcriptURL)
    let output = directory.appendingPathComponent("out.mp4")
    let srt = directory.appendingPathComponent("out.srt")
    let audio = directory.appendingPathComponent("out.wav")
    for destination in [output, srt, audio] { try Data("original \(destination.pathExtension)".utf8).write(to: destination) }
    var arguments = ["export", "--export", output.path, "--json", "--quiet"]
    if scenario.hasPrefix("project") {
        let probe = try await AVMediaProbe().probe(source)
        let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        let project = Project(id: UUID().uuidString.lowercased(), createdAt: Date(), modifiedAt: Date(), savedBy: ProjectWriter(version: "9.8.7"),
            media: ProjectMedia(source: MediaReference(absolutePath: source.path,
                sizeBytes: try #require((attributes[.size] as? NSNumber)?.int64Value), durationSeconds: probe.durationSeconds,
                contentKey: try JSONProjectStore.contentKey(for: source), video: probe.video, audio: probe.audio)),
            transcript: allCut ? transcript : nil, edits: ProjectEdits(cutWordIds: allCut ? ["um"] : []))
        let projectURL = directory.appendingPathComponent("take.voxclip")
        try await JSONProjectStore(appVersion: "9.8.7").save(project, to: projectURL)
        let original = try Data(contentsOf: projectURL)
        arguments += ["--open", projectURL.path]
        let result = try runCLI(arguments + (silent ? ["--audio-out", audio.path] : ["--srt", srt.path]), directory: directory)
        #expect(result.status == 2)
        let error = try #require(result.json["error"] as? [String: Any])
        #expect(error["code"] as? String == "usageError")
        #expect(error["message"] as? String == (silent ? "This video has no audio track, so --audio-out has nothing to write." : "Captions are off, so --srt has nothing to write. Choose a caption style with --style."))
        #expect(try Data(contentsOf: projectURL) == original)
    } else {
        arguments += ["--open", source.path]
        if allCut { arguments += ["--transcript", transcriptURL.path, "--cut-fillers"] }
        if scenario == "srt-off" { arguments += ["--style", "off"] }
        let result = try runCLI(arguments + (silent ? ["--audio-out", audio.path] : ["--srt", srt.path]), directory: directory)
        #expect(result.status == 2)
        let error = try #require(result.json["error"] as? [String: Any])
        #expect(error["code"] as? String == "usageError")
        #expect(error["message"] as? String == (silent ? "This video has no audio track, so --audio-out has nothing to write." : "Captions are off, so --srt has nothing to write. Choose a caption style with --style."))
    }
    for destination in [output, srt, audio] { #expect(try Data(contentsOf: destination) == Data("original \(destination.pathExtension)".utf8)) }
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("data").path))
    #expect(try !FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.contains(".partial") || $0.contains(".rollback-") })
}

@Test(.timeLimit(.minutes(1))) func cliStagesRoundedEditedAudioThroughSymlinkDestinations() async throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = try await NativeMediaFixtures.shared.file("rounded-tail.mov")
    let probe = try await AVMediaProbe().probe(source)
    let transcript = Transcript(durationSeconds: probe.durationSeconds, engine: EngineRef(id: .elevenlabs, engineVersion: "synthetic-fixture"),
        rawKey: String(repeating: "0", count: 64), createdAt: Date(timeIntervalSince1970: 0))
    let transcriptURL = directory.appendingPathComponent("transcript.json")
    try ProjectJSON.encoder().encode(transcript).write(to: transcriptURL)
    let output = directory.appendingPathComponent("out.mp4")
    let target = directory.appendingPathComponent("target.wav")
    try Data("original audio".utf8).write(to: target)
    let symlink = directory.appendingPathComponent("audio.wav")
    try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: target)
    let srtTarget = directory.appendingPathComponent("target.srt")
    try Data("original subtitles".utf8).write(to: srtTarget)
    let srtLink = directory.appendingPathComponent("subtitles.srt")
    try FileManager.default.createSymbolicLink(at: srtLink, withDestinationURL: srtTarget)
    for destination in [output, target, srtTarget] {
        try Data("stale partial".utf8).write(to: URL(fileURLWithPath: destination.path + ".partial"))
    }
    let result = try runCLI(["export", "--open", source.path, "--transcript", transcriptURL.path,
        "--export", output.path, "--audio-out", symlink.path, "--srt", srtLink.path,
        "--style", "vox-highlight", "--json", "--quiet"], directory: directory)
    try #require(result.status == 0, "CLI exit \(result.status): \(result.stderr)")
    #expect(try symlink.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
    #expect(try srtLink.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
    #expect(try Data(contentsOf: srtTarget).isEmpty)
    #expect(try result.json["srt"] as? String == srtTarget.path)
    #expect(try Data(contentsOf: target).count == 44 + 96624 * 8)
    #expect((try result.json)["audioSamples"] as? Int == 96624)
    let retainedPartials = [output, target, srtTarget].map { URL(fileURLWithPath: $0.path + ".partial") }
    for partial in retainedPartials { #expect(try Data(contentsOf: partial) == Data("stale partial".utf8)) }
    let remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    #expect(Set(remaining.filter { $0.contains(".partial") }) == Set(retainedPartials.map(\.lastPathComponent)))
    #expect(!remaining.contains { $0.hasPrefix(".voxclip-audio-") || $0.hasPrefix(".voxclip-export-") || $0.contains(".rollback-") })
}

@Test(arguments: ["video", "srt", "audio"], ["directory", "symlink"])
func cliRejectsUnsafePartialTypes(_ outputKind: String, _ partialKind: String) throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let outputs = ["video": directory.appendingPathComponent("out.mp4"),
                   "srt": directory.appendingPathComponent("out.srt"),
                   "audio": directory.appendingPathComponent("out.wav")]
    for output in outputs.values { try Data("original".utf8).write(to: output) }
    let selected = try #require(outputs[outputKind])
    let partial = URL(fileURLWithPath: selected.path + ".partial")
    if partialKind == "directory" { try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: false) }
    else { try FileManager.default.createSymbolicLink(at: partial, withDestinationURL: selected) }
    let result = try runCLI(["export", "--open", directory.appendingPathComponent("missing.mov").path,
        "--export", try #require(outputs["video"]).path, "--srt", try #require(outputs["srt"]).path,
        "--audio-out", try #require(outputs["audio"]).path, "--style", "off", "--json", "--quiet"], directory: directory)
    #expect(result.status == 2)
    let error = try #require(result.json["error"] as? [String: Any])
    #expect(error["code"] as? String == "usageError")
    #expect(error["message"] as? String == "Choose a regular file for each .partial output; directories and links are not allowed.")
    for output in outputs.values { #expect(try Data(contentsOf: output) == Data("original".utf8)) }
    let values = try partial.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    #expect(partialKind == "directory" ? values.isDirectory == true : values.isSymbolicLink == true)
}

@Test(.timeLimit(.minutes(1)), arguments: ["mp4", "srt", "wav"])
func cliPublishFailurePreservesAllExistingDestinationsAndCopy(_ lockedExtension: String) async throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = try await NativeMediaFixtures.shared.file()
    let transcript = Transcript(durationSeconds: 2, engine: EngineRef(id: .elevenlabs, engineVersion: "synthetic-fixture"),
        rawKey: String(repeating: "0", count: 64), createdAt: Date(timeIntervalSince1970: 0))
    let transcriptURL = directory.appendingPathComponent("transcript.json")
    try ProjectJSON.encoder().encode(transcript).write(to: transcriptURL)
    let output = directory.appendingPathComponent("out.mp4")
    let srt = directory.appendingPathComponent("out.srt")
    let audio = directory.appendingPathComponent("out.wav")
    for destination in [output, srt, audio] { try Data("original \(destination.pathExtension)".utf8).write(to: destination) }
    let locked = directory.appendingPathComponent("out.\(lockedExtension)")
    try #require(chflags(locked.path, UInt32(UF_IMMUTABLE)) == 0)
    defer { chflags(locked.path, 0) }
    let result = try runCLI(["export", "--open", source.path, "--transcript", transcriptURL.path,
        "--export", output.path, "--srt", srt.path, "--audio-out", audio.path,
        "--style", "vox-highlight", "--json", "--quiet"], directory: directory)
    #expect(result.status == 5)
    for destination in [output, srt, audio] {
        #expect(try Data(contentsOf: destination) == Data("original \(destination.pathExtension)".utf8))
        #expect(!FileManager.default.fileExists(atPath: destination.path + ".partial"))
    }
    let error = try #require(result.json["error"] as? [String: Any])
    #expect(error["code"] as? String == "exportFailed")
    #expect((error["message"] as? String)?.contains("Your video and edits are unchanged.") == true)
    let remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    #expect(!remaining.contains { $0.contains(".partial") || $0.contains(".rollback-") })
}

@Test func cliTranscriptionOutputsCannotOverwriteInputsOrFolders() throws {
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = directory.appendingPathComponent("source.mov")
    try Data("preserve source".utf8).write(to: source)
    let folder = directory.appendingPathComponent("folder")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let project = directory.appendingPathComponent("project.voxclip")
    let scenarios = [["--out", source.path], ["--out", folder.path],
        ["--out", project.path, "--raw-out", source.path], ["--out", project.path, "--raw-out", project.path]]
    for arguments in scenarios {
        let result = try runCLI(["transcribe", "--open", source.path, "--engine", "whisper", "--json"] + arguments, directory: directory)
        #expect(result.status == 2)
        #expect((try result.json["error"] as? [String: Any])?["code"] as? String == "usageError")
        #expect(try Data(contentsOf: source) == Data("preserve source".utf8))
    }
    let removed = try runCLI(["extract-audio", source.path, "--out", source.path, "--json"], directory: directory)
    #expect(removed.status == 2)
    #expect(try Data(contentsOf: source) == Data("preserve source".utf8))
}

@Test(.timeLimit(.minutes(1)), arguments: ["big.mov", "counter.mov", "bars.mov"])
func cliExportsNativeCapCropAndColourFixtures(_ name: String) async throws {
    let source = try await NativeMediaFixtures.shared.file(name)
    let directory = try cliDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let transcript = Transcript(durationSeconds: 2, engine: EngineRef(id: .elevenlabs, engineVersion: "synthetic-fixture"),
        rawKey: String(repeating: "0", count: 64), createdAt: Date(timeIntervalSince1970: 0))
    let transcriptURL = directory.appendingPathComponent("transcript.json")
    try ProjectJSON.encoder().encode(transcript).write(to: transcriptURL)
    let destination = directory.appendingPathComponent("out.mp4")
    let portrait = name == "counter.mov"
    let invocation = try runCLI(["export", "--open", source.path, "--transcript", transcriptURL.path,
        "--export", destination.path, "--style", "off", "--aspect", portrait ? "9:16" : "source", "--json", "--quiet"], directory: directory)
    try #require(invocation.status == 0, "\(invocation.stderr)")
    let result = try invocation.json
    #expect(result["width"] as? Int == (portrait ? 1080 : 1920))
    #expect(result["height"] as? Int == (portrait ? 1920 : 1080))
    #expect(result["frames"] as? Int == 60)
    #expect(result["audioSamples"] as? Int == (name == "bars.mov" ? 0 : 96000))
    #expect(result["audioSampleRate"] as? Int == 48000)
    #expect(try await AVMediaProbe().probe(destination).isPlayable)
    // Exported bars colour is accepted by E2E case 8 under ADR-R22, not by decoded canonical RGB.
    if name == "bars.mov" { #expect(try await AVURLAsset(url: destination).loadTracks(withMediaType: .audio).isEmpty) }
    if portrait {
        var points = [(185, 1000), (895, 1000)]
        let scale = 1920.0 / 1080.0
        for bit in 0..<12 {
            let column = Int(((736.0 + Double(bit) * 40 - 656.25) * scale).rounded())
            points.append((column, Int((32 * scale).rounded())))
        }
        let frames = try await sampledFrames(destination, points: points)
        #expect(frames.count == 60)
        for frame in frames {
            #expect(frame.pixels[0].min()! > 200 && frame.pixels[1].min()! > 200)
            let code = frame.pixels.dropFirst(2).reduce(0) { ($0 << 1) | ($1[0] >= 128 ? 1 : 0) }
            #expect(code == Int((frame.time * 30).rounded()))
        }
    }
}
}

#if DEBUG
import AppKit
import Foundation
import Synchronization
import SwiftUI
import Testing
@testable import VoxClipCore
@testable import VoxClipMedia
@testable import VoxClip

actor StoryDropConnector: LLMConnector {
    nonisolated let id: ConnectorID = .claudeCode
    static let story = [75...84, 0...9, 50...59, 25...34]
    static let stretch = [100...129]
    private(set) var requests: [LLMRequest] = []
    private var failSelection: Bool
    private let windowClips: [ClosedRange<Int>]
    private let includeFragment: Bool
    private var scripted: [String]?

    init(failSelection: Bool = false, windowClips: [ClosedRange<Int>] = [], includeFragment: Bool = false, scripted: [String]? = nil) {
        self.failSelection = failSelection
        self.windowClips = windowClips
        self.includeFragment = includeFragment
        self.scripted = scripted
    }

    func status() -> ConnectorStatus { .ready }
    func knownCLIAuthMethod() async -> String? { "claude.ai" }
    func models(refresh: Bool) -> [LLMModel] { [] }
    func contextTokens(model: String) -> Int? { 128_000 }

    func send(_ request: LLMRequest, model: String) throws -> RawCompletion {
        requests.append(request)
        if scripted != nil {
            let reply = scripted?.isEmpty == false ? scripted?.removeFirst() : nil
            return RawCompletion(text: reply ?? "", model: model, stop: .complete)
        }
        if request.schemaName == "clip_listen_through" {
            return RawCompletion(text: #"{"problems":[]}"#, model: model, stop: .complete)
        }
        if request.schemaName == "clips", !windowClips.isEmpty {
            let clips: [[String: Any]] = requests.count == 1 ? windowClips.enumerated().map { index, lines in
                ["title": "Clip \(index)", "reason": "Synthetic", "score": 9 - index, "not_in_take": "",
                 "parts": [["start_line": lines.lowerBound, "end_line": lines.upperBound]]]
            } : []
            let data = try JSONSerialization.data(withJSONObject: ["clips": clips])
            return RawCompletion(text: String(decoding: data, as: UTF8.self), model: model, stop: .complete)
        }
        if request.schemaName == "clip_autopilot_moments", failSelection {
            failSelection = false
            throw LLMError.cliFailed("Synthetic selection failure")
        }
        return RawCompletion(text: try Self.output(moments: request.schemaName == "clip_autopilot_moments",
                                                   stretch: request.cachedBlock?.contains("[100]w100") == true, includeFragment: includeFragment),
                             model: model, stop: .complete)
    }

    static func output(moments: Bool, stretch isStretch: Bool, includeFragment: Bool = false) throws -> String {
        let story = Self.reply(Self.story + (includeFragment ? [90...94] : []), title: "Story", kind: "story", score: 9)
        let stretch = Self.reply(Self.stretch, title: "Stretch", kind: "stretch", score: 8)
        let reply = moments ? ["clips": [story, stretch]] : Self.plan(isStretch ? stretch : story)
        return String(decoding: try JSONSerialization.data(withJSONObject: reply), as: UTF8.self)
    }

    fileprivate static func reply(_ parts: [ClosedRange<Int>], title: String, kind: String, score: Int) -> [String: Any] {
        ["parts": parts.map { ["startWord": $0.lowerBound, "endWord": $0.upperBound] }, "title": title, "kind": kind,
         "idea": title, "score": score, "verdict": "post", "captionStyle": "karaoke", "not_in_take": "", "captionReason": "", "scoreReason": ""]
    }

    static func plan(_ moment: [String: Any]) -> [String: Any] {
        var plan = moment
        plan.removeValue(forKey: "idea")
        for key in ["corrections", "cuts", "pauseCuts", "rewrites", "zooms", "music", "questions", "lookAlternatives"] { plan[key] = [String]() }
        for key in ["hook", "toneSummary", "lengthReason", "lookReason", "speedReason", "musicTrackId"] { plan[key] = "" }
        plan["captionFont"] = ""; plan["captionWeight"] = 0; plan["captionCase"] = "asIs"; plan["wordsPerCaption"] = 4
        plan["look"] = "original"; plan["lookAmount"] = 100; plan["lookFix"] = false; plan["speed"] = 1; plan["musicPick"] = 0
        plan["postText"] = "Synthetic post"; plan["tone"] = "none"
        plan["frames"] = ["blur": [String](), "cover": ["id": "", "reason": ""]]
        return plan
    }
}

private actor StoryDropCLIRunner: ProcessRunner {
    private(set) var schemas: [String] = []
    private var throttleStory = true

    func run(_ request: ProcessRequest) throws -> ProcessResult {
        func result(_ text: String) -> ProcessResult {
            ProcessResult(exitCode: 0, stdout: Data(text.utf8), stderr: Data())
        }
        if request.arguments == ["--version"] { return result("2.1.309 (Claude Code)") }
        if request.arguments == ["--help"] {
            return result("--print --output-format --json-schema --tools --system-prompt --model --no-session-persistence --safe-mode --strict-mcp-config --disable-slash-commands --effort --fallback-model")
        }
        if request.arguments == ["auth", "status", "--json"] {
            return result(#"{"loggedIn":true,"authMethod":"claude_ai"}"#)
        }
        let schemaIndex = try #require(request.arguments.firstIndex(of: "--json-schema"))
        if request.arguments[schemaIndex + 1].contains("\"problems\"") {
            schemas.append("clip_listen_through")
            return result(#"{"type":"result","is_error":false,"structured_output":{"problems":[]}}"#)
        }
        let moments = request.arguments[schemaIndex + 1].contains("\"clips\"")
        let stretch = String(decoding: request.stdin ?? Data(), as: UTF8.self).contains("[100]w100")
        schemas.append(moments ? "clip_autopilot_moments" : "clip_autopilot_plan")
        if !moments, !stretch, throttleStory {
            throttleStory = false
            return result(#"{"type":"result","is_error":true,"api_error_status":429,"result":"Rate limit reached"}"#)
        }
        let output = try StoryDropConnector.output(moments: moments, stretch: stretch)
        return result("{\"type\":\"result\",\"is_error\":false,\"structured_output\":\(output)}")
    }
}

private final class ClaudeCalls: Sendable {
    private let value = Mutex<[String]>([])
    var all: [String] { value.withLock { $0 } }
    func record(_ call: String) { value.withLock { $0.append(call) } }
}

/// "✦ Claude does it all" (doc/design.md §6.6, §6.7) on a demo editor with its own data folder: the planner, the voice
/// and the music are stubs, settings live in memory, and nothing is sent, paid, copied to the pasteboard or read from
/// the keychain.
@Suite("Claude does it all", .serialized, .offlineFixtures)
@MainActor struct ClaudeModeTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"] != nil))
    func thinTranscriptWarnsAndContinuationFindsClipsOnce() async throws {
        _ = NSApplication.shared
        let app = AppModel(settingsStore: RegressionSettingsStore())
        app.loadCatalogue()
        #expect(app.set(ClipsMode.key, .string(ClipsMode.claude.rawValue)))
        #expect(app.set("llm.connector", .string("claude-code")))
        #expect(app.set("llm.cloudConsent.claude-code", .bool(true)))
        let stub = StoryDropConnector(failSelection: true)
        app.connectorOverride = { _ in stub }
        app.connectorConsentOverride = { _, _, _ in true }
        let provider = try #require(app.providers.first { $0.id == "claude-code" })
        _ = await app.connectorStatus(provider, using: stub)
        let shared = try SharedResources.locate()
        var project = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        project.transcript?.words = [
            TimedWord(id: "first", text: "Copper", start: 0, end: 0.3),
            TimedWord(id: "gap", text: "[unlabeled speech]", kind: .unlabeledSpeech, start: 0.3, end: 12),
            TimedWord(id: "last", text: "lanterns", start: 12, end: 12.4)
        ]
        project.edits = ProjectEdits(); project.ai = ProjectAI()
        let editor = EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: DemoPreviewEngine())
        defer { editor.close() }
        editor.mediaResolved = true; editor.refresh()
        editor.armClaudeMode(); editor.claudeModeContinue()
        #expect(editor.claudeMode.phase == .blocked(.thinTranscript))
        #expect(await stub.requests.isEmpty)

        editor.continueClaudeModeDespiteThinTranscript()
        editor.continueClaudeModeDespiteThinTranscript()
        await editor.findTask?.value
        await editor.claudeMode.afterFind?.value
        let requests = await stub.requests
        #expect(requests.map(\.schemaName) == ["clip_autopilot_moments"])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"] != nil))
    func switchingToClaudeKeepsThePendingSpokenRetakeCuts() throws {
        _ = NSApplication.shared
        let app = AppModel(settingsStore: RegressionSettingsStore())
        #expect(app.set(ClipsMode.key, .string(ClipsMode.pick.rawValue)))
        let shared = try SharedResources.locate()
        var project = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        var transcript = try #require(project.transcript)
        transcript.words = spokenRetakeWords()
        project.transcript = nil; project.edits = ProjectEdits(); project.ai = ProjectAI()
        let document = VoxClipDocument(project: project, demo: true)
        document.importClock = ClaudeModeClock()
        let editor = EditorModel(document: document, app: app, preview: DemoPreviewEngine())
        defer { editor.close() }
        editor.armClaudeMode()
        editor.replaceTranscript(transcript)
        try #require(editor.spokenRetakeReview != nil)
        let cuts = editor.project.edits.cutWordIds

        editor.chooseClipsMode(.claude)

        #expect(editor.spokenRetakeReview == nil)
        #expect(editor.project.pendingSpokenRetakes == nil)
        #expect(editor.project.edits.cutWordIds == cuts)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"] != nil), arguments: [false, true])
    func settingsKeepPendingSpokenRetakes(_ reopenedInClaudeMode: Bool) async throws {
        _ = NSApplication.shared
        let app = AppModel(settingsStore: RegressionSettingsStore())
        let initialMode: ClipsMode = reopenedInClaudeMode ? .claude : .pick
        #expect(app.set(ClipsMode.key, .string(initialMode.rawValue)))
        let shared = try SharedResources.locate()
        var saved = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        var transcript = try #require(saved.transcript)
        transcript.words = spokenRetakeWords()
        let cuts = ["w0", "w1", "w2", "w3", "w4"]
        saved.transcript = transcript
        saved.edits = ProjectEdits()
        saved.edits.cutWordIds = cuts
        saved.pendingSpokenRetakes = .init(commandCount: 1, cutWordIds: Set(cuts))

        await app.shell.attachForTesting(VoxClipDocument(project: saved, demo: true), preview: DemoPreviewEngine())
        let editor = try #require(app.activeEditor)
        defer { editor.close() }
        if !reopenedInClaudeMode {
            try #require(editor.spokenRetakeReview != nil)
            #expect(app.set(ClipsMode.key, .string(ClipsMode.claude.rawValue)))
        }

        #expect(editor.spokenRetakeReview == nil)
        #expect(editor.project.pendingSpokenRetakes == nil)
        #expect(editor.project.edits.cutWordIds == cuts)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"] != nil), arguments: [true, false])
    func spokenRetakesApplyOnImportAndReviewUndoPreservesManualRecuts(_ imported: Bool) throws {
        _ = NSApplication.shared
        let app = AppModel(settingsStore: RegressionSettingsStore())
        #expect(app.set(ClipsMode.key, .string(ClipsMode.pick.rawValue)))
        let shared = try SharedResources.locate()
        var project = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        var transcript = try #require(project.transcript)
        transcript.words = spokenRetakeWords()
        project.transcript = nil; project.edits = ProjectEdits(); project.ai = ProjectAI()
        let document = VoxClipDocument(project: project, demo: true)
        if imported { document.importClock = ClaudeModeClock() }
        let editor = EditorModel(document: document, app: app, preview: DemoPreviewEngine())
        defer { editor.close() }
        editor.mediaResolved = true; editor.refresh()
        editor.armClaudeMode()
        editor.replaceTranscript(transcript)
        #expect(Set(editor.project.edits.cutWordIds) == (imported ? Set(["w0", "w1", "w2", "w3", "w4"]) : []))
        #expect(editor.undoSteps == (imported ? 2 : 1))
        #expect(editor.spokenRetakeReview?.commandCount == (imported ? 1 : nil))
        if imported {
            editor.apply(.toggle(id: "w4"), name: "Restore word")
            #expect(!editor.project.edits.cutWordIds.contains("w4"))
            editor.apply(.toggle(id: "w4"), name: "Cut word")
            editor.apply(.toggle(id: "w7"), name: "Cut word")
            editor.undoSpokenRetakes()
            #expect(editor.project.edits.cutWordIds == ["w4", "w7"])
            #expect(editor.spokenRetakeReview == nil)
            editor.replaceTranscript(transcript)
            #expect(editor.project.edits.cutWordIds.isEmpty)
            #expect(editor.spokenRetakeReview == nil)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"] != nil))
    func standardUndoOfImportedSpokenRetakesKeepsTranscript() throws {
        _ = NSApplication.shared
        let app = AppModel(settingsStore: RegressionSettingsStore())
        #expect(app.set(ClipsMode.key, .string(ClipsMode.pick.rawValue)))
        let shared = try SharedResources.locate()
        var project = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        var transcript = try #require(project.transcript)
        transcript.words = spokenRetakeWords()
        project.transcript = nil; project.edits = ProjectEdits(); project.ai = ProjectAI()
        let document = VoxClipDocument(project: project, demo: true)
        document.importClock = ClaudeModeClock()
        let editor = EditorModel(document: document, app: app, preview: DemoPreviewEngine())
        defer { editor.close() }
        let undo = try #require(document.undoManager)
        editor.undoManager = undo
        #expect(undo.groupsByEvent)
        editor.mediaResolved = true; editor.refresh()
        editor.armClaudeMode()
        editor.replaceTranscript(transcript)
        try #require(!editor.project.edits.cutWordIds.isEmpty)

        undo.undo()
        #expect(editor.project.edits.cutWordIds.isEmpty)
        #expect(editor.project.transcript == transcript)
        try #require(undo.canUndo)
        undo.undo()
        #expect(editor.project.transcript == nil)
    }

    private func spokenRetakeWords() -> [TimedWord] {
        "Copper lanterns sputtered. Cut this. Copper lanterns glowed.".split(separator: " ").enumerated().map { index, text in
            let start = Double(index) * 0.3
            return TimedWord(id: "w\(index)", text: String(text), start: start, end: start + 0.28)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"] != nil), arguments: [false, true])
    func spokenRetakesStayOutOfClaudeMomentsAndPlans(_ withDraft: Bool) async throws {
        _ = NSApplication.shared
        let app = AppModel(settingsStore: RegressionSettingsStore())
        app.loadCatalogue()
        #expect(app.set(ClipsMode.key, .string(ClipsMode.claude.rawValue)))
        #expect(app.set("llm.connector", .string("claude-code")))
        #expect(app.set("llm.cloudConsent.claude-code", .bool(true)))
        let stub = StoryDropConnector()
        app.connectorOverride = { _ in stub }
        app.connectorConsentOverride = { _, _, _ in true }
        let provider = try #require(app.providers.first { $0.id == "claude-code" })
        _ = await app.connectorStatus(provider, using: stub)
        let shared = try SharedResources.locate()
        var project = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        var transcript = try #require(project.transcript)
        transcript.language = "en"
        transcript.durationSeconds = 42
        transcript.words = spokenRetakeWords() + (8..<140).map { index in
            let start = Double(index) * 0.3
            return TimedWord(id: "w\(index)", text: "Pebble\(index)", start: start, end: start + 0.28)
        }
        var draft = transcript
        for index in draft.words.indices { draft.words[index].id = "draft-\(index)" }
        draft.words[7].text = "shimmered."
        project.transcript = nil; project.edits = ProjectEdits(); project.ai = ProjectAI()
        let document = VoxClipDocument(project: project, demo: true)
        document.importClock = ClaudeModeClock()
        let editor = EditorModel(document: document, app: app, preview: DemoPreviewEngine())
        defer { editor.close() }
        editor.mediaResolved = true; editor.refresh()
        var plannedCuts: [[String]] = []
        editor.makeIt.services = MakeItServices(plan: { request, _, _, _ in
            plannedCuts.append(request.edits.cutWordIds)
            return ClipAutopilotSeries(plans: [])
        }, voice: { _, _ in MakeItRewriteOutcome(result: .voiced(segments: []), spent: 0) }, voiceAvailable: { _ in false })
        editor.transcription.phase = .choosing
        editor.transcription.engine = "local"
        editor.transcription.language = withDraft ? "en" : "auto"
        editor.transcription.readinessOverride = { _ in .ready }
        editor.transcription.runOverride = { $0.engine == .appleSpeech ? draft : transcript }
        editor.armClaudeMode()
        editor.transcription.startApprovedRun()
        await editor.workTask?.value
        await editor.findTask?.value
        await editor.claudeMode.afterFind?.value
        await editor.makeIt.waitForQueue()
        let requests = await stub.requests
        let moments = try #require(requests.first { $0.schemaName == "clip_autopilot_moments" }?.cachedBlock)
        #expect(moments.contains(withDraft ? "shimmered." : "glowed."))
        #expect(!moments.contains("sputtered.") && !moments.contains("Cut") && !moments.contains("this."))
        let cutIDs = ["w0", "w1", "w2", "w3", "w4"]
        #expect(!plannedCuts.isEmpty && plannedCuts.allSatisfy { $0 == cutIDs })
        #expect(editor.spokenRetakeReview == nil)
        let read = try await HarnessTools.call(.readTranscript, arguments: .object([:]), project: editor.project, shared: shared)
        let words = try #require(read.fields["words"]?.aiArray)
        #expect(words.filter { $0[ai: "cut"] == .bool(true) }.map { $0[ai: "id"] } == cutIDs.map(JSONValue.string))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"] != nil), arguments: [true, false], [false, true])
    func storyFirstDropPlansTheFourPartsInPlayOrder(_ automatic: Bool, rateLimited: Bool) async throws {
        try await checkStoryFirst(automatic: automatic, rateLimited: rateLimited)
    }

    @Test(arguments: [true, false], [true, false])
    func listenThroughRepairsAStitchOnce(repaired: Bool, showreel: Bool) async throws {
        try await checkListenThroughRepair(repaired: repaired, showreel: showreel, stretchFirst: false)
    }

    @Test func listenThroughRepairReportsNewShapeFallback() async throws {
        try await checkListenThroughRepair(repaired: true, showreel: true, stretchFirst: true)
    }

    private func checkListenThroughRepair(repaired: Bool, showreel: Bool, stretchFirst: Bool) async throws {
        let shared = try SharedResources.locate()
        let catalog = try LLMCatalog(shared: shared)
        let fixture = try Data(contentsOf: shared.root.appendingPathComponent("fixtures/autopilot/listen-through-repair.json"))
        let vector = try #require(JSONSerialization.jsonObject(with: fixture) as? [String: Any])
        func parts(_ name: String) throws -> [ClosedRange<Int>] {
            try #require(vector[name] as? [[String: Int]]).map { try #require($0["startWord"])...#require($0["endWord"]) }
        }
        func json(_ value: Any) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
        }
        let initial = StoryDropConnector.reply(stretchFirst ? [0...7] : try parts("initialParts"), title: "Lanterns",
                                               kind: stretchFirst ? "stretch" : "story", score: 9)
        let shape = showreel ? "showreel" : "story"
        let partsKey = showreel ? "showreelParts" : "repairedParts"
        let revised = StoryDropConnector.reply(try parts(partsKey), title: "Lanterns", kind: shape, score: 9)
        var revisedPlan = StoryDropConnector.plan(revised)
        if showreel {
            revisedPlan["effects"] = try #require(vector["showreelEffects"])
            revisedPlan["music"] = try #require(vector["showreelMusic"])
        }
        let failure = try #require(vector["failure"] as? [String: Any])
        let discovery = stretchFirst ? [] : [try json(["clips": [initial]])]
        let connector = StoryDropConnector(scripted: discovery + [try json(StoryDropConnector.plan(initial)),
            try json(failure), try json(revisedPlan), try json(#require(vector[repaired ? "pass" : "failure"]))])
        let project = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        var transcript = try #require(project.transcript)
        transcript.words = try #require(vector["words"] as? String).split(separator: " ").enumerated().map { index, word in
            TimedWord(id: "w\(index)", text: String(word), kind: .word, start: Double(index), end: Double(index + 1))
        }
        transcript.durationSeconds = Double(transcript.words.count)
        let runner = LLMRunner(keys: LLMEnvironmentKeyProvider(catalog: catalog), catalog: catalog, log: RedactingLogger(homeDirectory: NSHomeDirectory()))
        let shipped = try String(contentsOf: shared.root.appending(path: "skills/showreel/SKILL.md"), encoding: .utf8)
        let skills = SkillLibrary(shipped: ["showreel": shipped], creator: ["showreel": "Invalid override"])
        let service = ClipAutopilotService(runner: runner, shared: shared, skills: stretchFirst ? skills : nil)
        let notices = Mutex<[String]>([])
        let result = try await service.plan(.init(transcript: transcript, mode: stretchFirst ? .clip(0...7) : .series(nil)),
                                            connector: connector, model: "fixture", progress: { event in
            if case .skillNotice(let notice) = event { notices.withLock { $0.append(notice.text) } }
        })
        let requests = await connector.requests
        if stretchFirst {
            #expect(requests.map(\.schemaName) == ["clip_autopilot_plan", "clip_listen_through", "clip_autopilot_plan", "clip_listen_through"])
            #expect(notices.withLock { $0 } == ["Using the shipped skill showreel because your skill is unavailable."])
            #expect(result.skillNotices == ["showreel": "Using the shipped skill showreel because your skill is unavailable."])
            return
        }
        #expect(requests.map(\.schemaName) == ["clip_autopilot_moments", "clip_autopilot_plan", "clip_listen_through", "clip_autopilot_plan", "clip_listen_through"])
        let plan = try #require(result.series.plans.first)
        let repairedParts = try parts(partsKey)
        #expect(plan.parts.map { $0.startWord...$0.endWord } == repairedParts)
        #expect(plan.kind.rawValue == shape)
        #expect(plan.listenThrough?.holdsTogether == repaired)
        #expect(plan.listenThrough?.reason == (repaired ? nil : "Introduce the watchkeeper's red flag."))
        if requests.count == 5 {
            #expect(requests[3].schema[ai: "required"].aiArray.compactMap(\.aiString).contains("kind"))
            #expect(requests[3].schema[ai: "properties"][ai: "kind"][ai: "enum"].aiArray.compactMap(\.aiString) == vector["repairKinds"] as? [String])
            #expect(requests[3].instruction.contains("Introduce the watchkeeper's red flag."))
            #expect(!requests[2].instruction.contains("raised a red flag"))
            #expect(requests[4].instruction.contains("raised a red flag"))
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"] != nil))
    func sidebarRetryResumesManualTopPostable() async throws {
        try await checkStoryFirst(automatic: false, rateLimited: false, retrySelection: true)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"] != nil), arguments: [true, false])
    func longTakesUseWindowedFindBeforePlanning(_ automatic: Bool) async throws {
        try await checkStoryFirst(automatic: automatic, rateLimited: false, longTake: true)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"] != nil), arguments: [true, false])
    func longTakesIgnoreEmptyCustomPreset(_ automatic: Bool) async throws {
        try await checkStoryFirst(automatic: automatic, rateLimited: false, longTake: true)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"] != nil), arguments: [true, false])
    func longTakesPlanOnlyNewSuggestions(_ automatic: Bool) async throws {
        try await checkStoryFirst(automatic: automatic, rateLimited: false, longTake: true, olderSuggestion: true)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"] != nil))
    func dropsFiveSecondFragmentFromClaudeStory() async throws {
        try await checkStoryFirst(automatic: true, rateLimited: false, includeFragment: true)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"] != nil), arguments: [false, true])
    func draftWindowedClipsKeepOrRefreshListenThrough(_ changesSpeech: Bool) async throws {
        try await checkStoryFirst(automatic: true, rateLimited: false, longTake: true, draftChange: changesSpeech)
    }

    @Test func manualFindTreatsNotesAsSteeringAndIgnoresTheOldPreset() async throws {
        try await checkStoryFirst(automatic: false, rateLimited: false, manualNote: "hooks only")
    }

    @Test func manualFindTrimsBeforeLimitingTheNote() async throws {
        let expected = "hooks only " + String(repeating: "a", count: 489)
        let pasted = " \t" + expected + "suffix "
        try await checkStoryFirst(automatic: false, rateLimited: false, manualNote: pasted, expectedNote: expected)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"] != nil))
    func confirmedDraftKeepsDiscoveryNotices() async throws {
        try await checkStoryFirst(automatic: true, rateLimited: false, draftChange: false, brokenShowreel: true)
    }

    private func checkStoryFirst(automatic: Bool, rateLimited: Bool, retrySelection: Bool = false, longTake: Bool = false,
                                 olderSuggestion: Bool = false, includeFragment: Bool = false,
                                 draftChange: Bool? = nil, manualNote: String? = nil, expectedNote: String? = nil,
                                 brokenShowreel: Bool = false) async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appending(path: "voxclip-stretch-" + UUID().uuidString)
        defer { if brokenShowreel { try? FileManager.default.removeItem(at: root) } }
        let locations = brokenShowreel ? DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]) : nil
        if brokenShowreel {
            let folder = root.appending(path: "skills/showreel")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try "Invalid override".write(to: folder.appending(path: "SKILL.md"), atomically: true, encoding: .utf8)
        }
        let app = AppModel(settingsStore: RegressionSettingsStore(), locations: locations)
        app.loadCatalogue()
        #expect(app.set(ClipsMode.key, .string(ClipsMode.claude.rawValue)))
        #expect(app.set("llm.connector", .string("claude-code")))
        let shared = try SharedResources.locate()
        var project = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        var transcript = try #require(project.transcript)
        let wordCount = longTake ? 8_100 : 140
        let wordSeconds = longTake ? 0.3 : 1.0
        let sentenceEnds: Set<Int> = [9, 24, 34, 49, 59, 74, 84, 94, 99, 129]
        transcript.words = (0..<wordCount).map { (index: Int) -> TimedWord in
            // Split up for hosted Xcode 26, which times out type-checking the one-line form.
            let stop: String = (longTake ? index % 10 == 9 : sentenceEnds.contains(index)) ? "." : ""
            let start: Double = Double(index) * wordSeconds
            return TimedWord(id: "w\(index)", text: "w\(index)\(stop)", kind: .word, start: start, end: start + (longTake ? 0.28 : 1))
        }
        transcript.durationSeconds = Double(wordCount) * wordSeconds
        if draftChange != nil { transcript.language = "en" }
        project.transcript = transcript
        project.edits = ProjectEdits()
        project.ai.results = []
        if manualNote != nil {
            project.ai.results = [.init(id: "old-hooks", createdAt: Date(timeIntervalSince1970: 0), provider: "claude-code",
                                        model: "fixture", preset: .hooks, inputSha256: String(repeating: "0", count: 64), clips: [])]
        }
        if olderSuggestion {
            let clip = ProjectAIClip(title: "Older", reason: "Synthetic", score: 10, startWordId: "w200", endWordId: "w279")
            project.ai.results = [ProjectAIResult(id: "old-result", createdAt: Date(timeIntervalSince1970: 0), provider: "claude-code",
                                                  model: "fixture", preset: .best, inputSha256: String(repeating: "0", count: 64), clips: [clip])]
            project.edits.clips = [ClipRange(id: "old-clip", startWordId: clip.startWordId, endWordId: clip.endWordId,
                                             title: clip.title, origin: .ai, aiResultId: "old-result", aiClipIndex: 0, selected: false)]
        }
        let windows = longTake ? [0...79, 80...159].map { ClipRequestBuilder.lineRange(of: $0, words: transcript.words) } : []
        let stretch = StoryDropConnector.reply(StoryDropConnector.stretch, title: "Stretch", kind: "stretch", score: 8)
        let scripted = try brokenShowreel ? [["clips": [stretch]], StoryDropConnector.plan(stretch), ["problems": []]].map {
            String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self)
        } : nil
        let stub = StoryDropConnector(failSelection: retrySelection, windowClips: windows, includeFragment: includeFragment, scripted: scripted)
        let runner = StoryDropCLIRunner()
        let connector: any LLMConnector = rateLimited
            ? CLIConnector(id: .claudeCode, runner: runner, catalog: try LLMCatalog(shared: shared), log: app.log,
                           executable: URL(fileURLWithPath: "/bin/sh"), environment: [:], loginShellPATH: "/test")
            : stub
        app.connectorOverride = { _ in connector }
        app.connectorConsentOverride = { _, _, _ in true }
        let provider = try #require(app.providers.first { $0.id == "claude-code" })
        _ = await app.connectorStatus(provider, using: connector)
        let document = VoxClipDocument(project: project, demo: true)
        if draftChange != nil {
            project.transcript = nil
            document.replaceProject(project)
            document.importClock = ClaudeModeClock()
            #expect(app.set("llm.cloudConsent.claude-code", .bool(true)))
        }
        let editor = EditorModel(document: document, app: app, preview: DemoPreviewEngine())
        defer { editor.close() }
        editor.mediaResolved = true; editor.refresh()
        editor.musicPanel.services = MusicPanelServices(suggest: { _, _ in MusicSuggestionResult(candidates: []) }, fetch: { _ in Data() }, folder: { nil })
        var checked: ClipAutopilotSeries?
        var planModes: [ClipAutopilotRequest.Mode] = []
        editor.makeIt.services = MakeItServices(plan: { request, editor, _, progress in
            if longTake {
                planModes.append(request.mode)
                return ClipAutopilotSeries(plans: [])
            }
            let result = try await editor.makeItPlanLive(request, progress: progress)
            checked = result
            return result
        }, voice: { _, _ in MakeItRewriteOutcome(result: .voiced(segments: []), spent: 0) }, voiceAvailable: { _ in false })
        if let manualNote {
            editor.findClips(instruction: manualNote)
            await editor.findTask?.value
            let request = try #require(await stub.requests.first)
            #expect(request.feature == .clipAutopilot)
            let note = expectedNote ?? manualNote
            #expect(request.instruction.hasSuffix("The creator adds: \(note)"))
            #expect(editor.project.ai.results.first { $0.id == "old-hooks" }?.preset == .hooks)
            #expect(editor.project.ai.results.last?.clips.first?.parts?.count == StoryDropConnector.story.count)
            return
        }
        if let changesSpeech = draftChange {
            var draft = transcript
            for index in draft.words.indices { draft.words[index].id = "draft-\(index)" }
            if changesSpeech { draft.words[7].text = "draft-lantern" }
            editor.transcription.phase = .choosing
            editor.transcription.engine = "local"
            editor.transcription.language = "en"
            editor.transcription.readinessOverride = { _ in .ready }
            editor.transcription.runOverride = { $0.engine == .appleSpeech ? draft : transcript }
            editor.armClaudeMode()
            editor.transcription.startApprovedRun()
            await editor.workTask?.value
        } else if automatic {
            editor.armClaudeMode()
            if olderSuggestion {
                editor.findClips(storyCount: editor.clipsAutopilot.count)
                editor.claudeModeTranscribed(started: editor.findTask != nil)
            } else {
                editor.claudeModeTranscribed(started: editor.findClipsIfFree())
            }
        } else {
            editor.makeTopPostable(2)
        }
        await editor.findTask?.value
        if retrySelection {
            #expect(editor.clipError?.contains("Synthetic selection failure") == true)
            #expect(await stub.requests.map(\.schemaName) == ["clip_autopilot_moments"])
            editor.retryFindClips()
            await editor.findTask?.value
        }
        await editor.claudeMode.afterFind?.value
        await editor.makeIt.waitForQueue()
        let names = rateLimited ? await runner.schemas : await stub.requests.map(\.schemaName)
        if brokenShowreel {
            await editor.claudeMode.task?.value
            #expect(names == ["clip_autopilot_moments", "clip_autopilot_plan", "clip_listen_through"])
            let notice = "Using the shipped skill showreel because your skill is unavailable."
            #expect(editor.findSkillNotices.isEmpty)
            #expect(editor.claudeModeSteps.filter { $0.id == "skill-showreel" }.map(\.text) == [notice])
            let host = NSHostingView(rootView: AnyView(ClaudeModeCard(editor: editor).frame(width: 280).environment(editor.app)))
            host.frame = CGRect(x: 0, y: 0, width: 280, height: 420)
            host.layoutSubtreeIfNeeded()
            #expect(DebugRightColumn.markers(in: host)["claudeMode.step.skill-showreel"] != nil)
            let clipID = try #require(editor.makeIt.series.first)
            #expect(editor.makeIt.run(for: clipID)?.skillNotices == [notice])
            return
        }
        if longTake {
            #expect(names.filter { $0 == "clips" }.count > 1)
            #expect(names.allSatisfy { $0 == "clips" || $0 == "clip_listen_through" })
            #expect(editor.announcements.contains("Long take: finding clips in parts"))
            if let changesSpeech = draftChange {
                let checks = await stub.requests.filter { $0.schemaName == "clip_listen_through" }
                #expect(checks.count == (changesSpeech ? 3 : 2))
                #expect(checks.contains { $0.instruction.contains("draft-lantern") } == changesSpeech)
                #expect(checks.contains { $0.instruction.contains(" w7 ") })
                #expect(editor.project.edits.clips.filter { $0.listenThrough?.holdsTogether == true }.count == 2)
            }
            guard case .clips(let spans)? = planModes.first else { Issue.record("Expected windowed suggestions to enter the clips planner"); return }
            #expect(planModes.count == 1 && spans == [0...79, 80...159])
            if olderSuggestion { #expect(editor.suggestedClips.first?.id == "old-clip") }
            return
        }
        #expect(names.first == "clip_autopilot_moments")
        let selections = Array(repeating: "clip_autopilot_moments", count: retrySelection ? 2 : 1)
        #expect(names.filter { $0 != "clip_listen_through" } == selections + Array(repeating: "clip_autopilot_plan", count: rateLimited ? 3 : 2))
        #expect(names.filter { $0 == "clip_listen_through" }.count == 2)
        let saved = try JSONProjectStore.encode(editor.project)
        let reopened = try JSONProjectStore.decode(saved)
        #expect(reopened.edits.clips.contains { $0.listenThrough?.holdsTogether == true })
        if !rateLimited {
            let checks = await stub.requests.filter { $0.schemaName == "clip_listen_through" }
            #expect(checks.contains { $0.instruction.contains("w75") && $0.instruction.contains("w0") })
        }
        #expect(checked?.plans.count == 2)
        #expect(checked?.plan(atInputIndex: 0)?.parts.map { $0.startWord...$0.endWord } == StoryDropConnector.story)
        if includeFragment {
            #expect(checked?.plan(atInputIndex: 0)?.repairs.contains { $0.field == "parts[4]" && $0.action == .dropped } == true)
        }
        if rateLimited {
            let first = try #require(editor.makeIt.series.first)
            #expect(editor.makeIt.run(for: first)?.lines.contains("Waiting for Claude (rate limited) · retrying in 2 s") == true)
        }
    }

    private struct Fixture {
        let root: URL
        let app: AppModel
        let editor: EditorModel
        let undo: UndoManager
        let calls: ClaudeCalls
    }

    /// The fixture's words: 0 So · 1 um, · 2 today · (pause) · 3 we · 4 ship · 5 uh · 6 the · 7 clipper. · 8 Thanks. Two
    /// suggestions: "clip-early" (0…1, score 9) and "clip-main" (2…7, score 7).
    private func fixture(mode: ClipsMode? = .claude, cap: Int = 2, demo: Bool = true,
                         voice: @escaping @MainActor (MakeItRewriteRequest, Int) -> MakeItRewriteOutcome = { _, _ in
                             MakeItRewriteOutcome(result: .voiced(segments: []), spent: Decimal(string: "0.10")!) }) throws -> Fixture {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-claude-mode-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let app = AppModel(settingsStore: RegressionSettingsStore(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        if let mode { #expect(app.set(ClipsMode.key, .string(mode.rawValue))) }
        #expect(app.set(ClipsMode.capKey, .number(Double(cap))))
        let shared = try SharedResources.locate()
        var project = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/voice-lab/passage-render-v3.voxclip")))
        let result = ProjectAIResult(id: "result-1", createdAt: Date(timeIntervalSince1970: 0), provider: "claude-code", model: "fixture",
            preset: .best, inputSha256: String(repeating: "0", count: 64),
            clips: [ProjectAIClip(title: "Suggested", reason: "Good", score: 7, startWordId: "w3", endWordId: "w8"),
                    ProjectAIClip(title: "Early", reason: "Best", score: 9, startWordId: "w1", endWordId: "w2")])
        project.ai.results = [result]
        project.edits.clips = [
            ClipRange(id: "clip-main", startWordId: "w3", endWordId: "w8", title: "Suggested", origin: .ai, aiResultId: "result-1", aiClipIndex: 0, selected: false),
            ClipRange(id: "clip-early", startWordId: "w1", endWordId: "w2", title: "Early", origin: .ai, aiResultId: "result-1", aiClipIndex: 1, selected: false),
        ]
        let editor = EditorModel(document: VoxClipDocument(project: project, demo: demo), app: app, preview: DemoPreviewEngine())
        editor.mediaResolved = true
        editor.refresh()
        let undo = UndoManager(); undo.groupsByEvent = false; editor.undoManager = undo
        let calls = ClaudeCalls()
        editor.pasteboardOverride = { calls.record("copied \($0)") }
        editor.musicPanel.services = MusicPanelServices(suggest: { _, _ in MusicSuggestionResult(candidates: []) },
                                                        fetch: { _ in calls.record("fetch"); return Data() }, folder: { nil })
        var voiceCalls = 0
        editor.makeIt.services = MakeItServices(
            plan: { request, _, _, _ in
                calls.record("plan \(request.mode)")
                switch request.tone {
                case .fixed(let tone)?: calls.record("tone \(tone.id)")
                case .asSaid?: calls.record("tone as-said")
                case .auto?: calls.record("tone auto")
                case nil: calls.record("tone none")
                }
                guard case .clips(let spans) = request.mode else { return ClipAutopilotSeries(plans: []) }
                return ClipAutopilotSeries(plans: spans.map { span in
                    span.lowerBound == 0
                        ? ClipAutopilotPlan(startWord: 0, endWord: 1, title: "Early", hook: "", captions: MakeItPostableTestsPlan.captions, postText: "Early.", score: 9, verdict: .postFirst)
                        : MakeItPostableTestsPlan.main
                })
            },
            voice: { request, _ in
                voiceCalls += 1
                calls.record("voice \(request.text) budget \(request.budget.map { "\($0)" } ?? "none")")
                return voice(request, voiceCalls)
            },
            voiceAvailable: { _ in true })
        return Fixture(root: root, app: app, editor: editor, undo: undo, calls: calls)
    }

    private func close(_ fixture: Fixture) { fixture.editor.close(); try? FileManager.default.removeItem(at: fixture.root) }

    /// Waits, without sleeping, until the run stops at the cap.
    private func waitAtCap(_ editor: EditorModel) async throws {
        for _ in 0..<20_000 where editor.claudeMode.budget?.needed == nil { await Task.yield() }
        #expect(editor.claudeMode.budget?.needed != nil, "the run waits at the cap")
    }

    // MARK: A · asked once

    @Test func theFirstRunCardAsksOnceAndTheChoicePersists() throws {
        let fixture = try fixture(mode: nil)
        defer { close(fixture) }
        let editor = fixture.editor
        #expect(editor.showsClipsModeCard && !editor.showsClipStyleCard, "card A asks before the clip style card")
        #expect(editor.statusClipStyle?.text == "Choose how clips are made")
        #expect(editor.claudeModeMeta == "Top 3 clips · up to $2.00 per video for voice and music · Opus, extra high")
        #expect(editor.claudeModeButtonTitle == "✦ Claude does it all · up to $2.00")
        editor.chooseClipsMode(.pick)
        #expect(fixture.app.settings.values[ClipsMode.key] == .string("pick"))
        #expect(!editor.showsClipsModeCard, "never asked again")
        #expect(editor.showsClipStyleCard, "I'll pick: the clip style card shows once, as before")
        #expect(editor.makeIt.series.isEmpty, "I'll pick never starts a run")
        // Another video in the same app: the choice holds.
        let other = EditorModel(document: VoxClipDocument(project: editor.project, demo: true), app: fixture.app, preview: DemoPreviewEngine())
        defer { other.close() }
        other.mediaResolved = true; other.refresh()
        #expect(!other.showsClipsModeCard)
        // Card B's mode control and Settings › Clips write the same keys.
        editor.chooseClipsMode(.claude)
        editor.setClaudeClipCount(5); editor.setClaudeSpendCap(0)
        #expect(fixture.app.settings.clipsAutopilot == ClipsAutopilotSettings(mode: .claude, count: 5, capUSD: 0))
        #expect(editor.statusClipStyle?.text == "✦ Claude does it all · top 5 · ≤$0")
        #expect(editor.claudeModeButtonTitle == "✦ Claude does it all")
        #expect(!editor.showsClipStyleCard, "Claude mode: the card shows only when reopened")
        editor.reopenClipStyleCard()
        #expect(editor.showsClipStyleCard)
        #expect(!fixture.app.set(ClipsMode.countKey, .number(4)), "a count the schema refuses is not stored")
    }

    // MARK: C · running by itself

    @Test func claudeModeStartsAfterFindClipsWithTheCapAsItsBudget() async throws {
        let fixture = try fixture()
        defer { close(fixture) }
        let editor = fixture.editor
        await editor.makeIt.refreshVoiceReady(editor)
        editor.armClaudeMode()
        #expect(editor.claudeMode.phase == .waiting)
        // The transcript arrived and Find Clips (already found here) ended: the same hooks InlineTranscription and findClips call.
        let steps = editor.undoSteps
        editor.claudeModeTranscribed(started: false)
        #expect(editor.claudeMode.phase == .running && !editor.claudeMode.armed)
        #expect(editor.claudeMode.clipIDs == ["clip-early", "clip-main"], "best first, top 3 of 2")
        #expect(editor.claudeMode.budget?.cap == 2)
        #expect(editor.statusClipStyle?.text.hasPrefix("✦ Claude does it all · 0 of 2 ready · $") == true)
        #expect(editor.claudeClipState("clip-early") != nil)
        await editor.claudeMode.task?.value
        #expect(editor.claudeMode.phase == .done)
        #expect(fixture.calls.all.filter { $0.hasPrefix("plan clips") }.count == 1, "one request for the set: \(fixture.calls.all)")
        #expect(fixture.calls.all.contains("voice we finally ship budget 2"), "the voice gets the video's cap")
        #expect(editor.claudeModeReady.count == 2 && editor.claudeClipState("clip-main") == .ready)
        #expect(editor.undoSteps == steps + 2, "one undo step per clip")
        #expect(editor.claudeModeSummary.hasPrefix("Spent $0.10 of $2.00 · 1 phrase in your voice"))
        #expect(editor.claudeModeSteps.map(\.text).contains("Clip 1 “Early” ready"))
        #expect(editor.claudeModeNextStep == "Next: Export. Each post text is copied beside its video.")
        #expect(editor.statusClipStyle?.text == "✦ Claude does it all · top 3 · ≤$2")
    }

    @Test func claudeModeReviewsAStoryInPlayOrderWithDecisionReasons() async throws {
        let fixture = try fixture()
        defer { close(fixture) }
        let editor = fixture.editor
        var story = MakeItPostableTestsPlan.main
        story.orderedParts = [.init(startWord: 6, endWord: 7), .init(startWord: 2, endWord: 4)]
        story.rewrites = []
        story.cuts = []
        story.pauseCuts = []
        story.look = .init(id: .warm, reason: "Keep the take personal.")
        editor.makeIt.services?.plan = { request, _, _, _ in
            #expect(request.creativeShapes)
            return ClipAutopilotSeries(plans: [story])
        }
        editor.makeTopPostable(1, budget: MakeItBudget(cap: 2), only: ["clip-main"])
        await editor.makeIt.waitForQueue()
        let run = try #require(editor.makeIt.run(for: "clip-main"))
        let card = try #require(editor.creativeProposalData(run))
        #expect(card.source == "Story · made by Claude")
        #expect(card.parts.map(\.start) == [editor.words[6].start, editor.words[2].start])
        #expect(card.groups.map(\.id) == CreativeProposalGroup.Section.allCases)
        #expect(card.groups.first(where: { $0.id == .picture })?.items.contains { !$0.reason.isEmpty } == true)
        #expect(card.cost?.contains("of your $2 limit") == true)
        #expect(editor.project.edits.clips.first(where: { $0.id == run.clipID })?.kind == .story)
    }

    /// Through the real Find Clips on a newly opened video: a scripted Claude Code on its plan answers, Find Clips sends with
    /// no click, and once its task has ended (and released the AI lease) the run starts by itself.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"] != nil, "Use an isolated VOXCLIP_DATA_DIR; only stub connectors are called."))
    func aRealFindClipsOnANewVideoStartsTheRunWithNoClick() async throws {
        _ = NSApplication.shared
        let app = AppModel(settingsStore: RegressionSettingsStore())
        app.loadCatalogue()
        #expect(app.set(ClipsMode.key, .string(ClipsMode.claude.rawValue)))
        let shared = try SharedResources.locate()
        let base = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        var project = try DebugExplorer.fiveQuestions(from: base)
        project.edits.clips = []; project.ai.results = []
        let words = project.transcript?.words ?? []
        let fake = try ClaudeModeSmokeConnector(words: words, forPlans: false)
        app.connectorOverride = { _ in fake }
        app.connectorConsentOverride = { _, _, _ in true }
        #expect(app.set("llm.connector", .string("claude-code")))
        let provider = try #require(app.providers.first { $0.id == "claude-code" })
        _ = await app.connectorStatus(provider, using: fake)
        let editor = EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: DemoPreviewEngine())
        defer { editor.close() }
        editor.mediaResolved = true; editor.refresh()
        // Find Clips registers its step from its task, as in the app; undo is covered by the tests above.
        editor.undoManager = nil
        editor.musicPanel.services = MusicPanelServices(suggest: { _, _ in MusicSuggestionResult(candidates: []) }, fetch: { _ in Data() }, folder: { nil })
        var planned: [ClipAutopilotRequest.Mode] = []
        editor.makeIt.services = MakeItServices(
            plan: { request, _, _, _ in
                planned.append(request.mode)
                let spans = request.moments.map { $0.startWord...$0.endWord }
                return ClipAutopilotSeries(plans: spans.map {
                    ClipAutopilotPlan(startWord: $0.lowerBound, endWord: $0.upperBound, title: "Clip \($0.lowerBound)", hook: "",
                                      captions: MakeItPostableTestsPlan.captions, postText: "Post.", score: 8, verdict: .post)
                })
            },
            voice: { _, _ in MakeItRewriteOutcome(result: .voiced(segments: []), spent: 0) },
            voiceAvailable: { _ in false })
        editor.armClaudeMode()
        editor.claudeModeTranscribed(started: editor.findClipsIfFree())
        #expect(editor.claudeMode.phase == .waiting)
        await editor.findTask?.value
        await editor.claudeMode.afterFind?.value
        await editor.claudeMode.task?.value
        #expect(await fake.requests.count == 1 && editor.suggestedClips.count + editor.keptClips.count >= 3)
        #expect(planned == [.series(nil)])
        #expect(editor.claudeMode.phase == .done && editor.claudeModeReady.count == 3, "\(editor.claudeMode.phase) \(editor.clipError ?? "")")
        #expect(!editor.llmRuns.isBusy && !editor.finding)
    }

    /// The automatic run plans with the clip style's effective tone, exactly as ✦ Make it postable does: the card's Tone,
    /// and "As I said it" whenever Rewording is "Never reword".
    @Test(arguments: [false, true])
    func theRunSendsTheClipStylesEffectiveTone(neverReword: Bool) async throws {
        let fixture = try fixture()
        defer { close(fixture) }
        let editor = fixture.editor
        fixture.undo.beginUndoGrouping()
        editor.updateClipStyle { style in
            style.tone = .tone("viral-youtuber")
            if neverReword { style.rewording = .off }
        }
        fixture.undo.endUndoGrouping()
        #expect(editor.makeItStyle.tone == (neverReword ? .asSaid : .tone("viral-youtuber")))
        await editor.makeIt.refreshVoiceReady(editor)
        editor.armClaudeMode()
        editor.claudeModeTranscribed(started: false)
        await editor.claudeMode.task?.value
        #expect(fixture.calls.all.filter { $0.hasPrefix("tone") } == [neverReword ? "tone as-said" : "tone viral-youtuber"], "\(fixture.calls.all)")
        #expect(editor.claudeMode.phase == .done)
    }

    @Test func aReopenedOrReadOnlyProjectNeverStarts() async throws {
        let fixture = try fixture()
        defer { close(fixture) }
        let editor = fixture.editor
        // Not a newly opened video (it already has its transcript and clips): Find Clips ending starts nothing.
        await editor.transcription.openOnImport()
        #expect(!editor.claudeMode.armed)
        editor.claudeModeFindEnded(); await editor.claudeMode.afterFind?.value
        editor.claudeModeTranscribed(started: false)
        #expect(editor.claudeMode.phase == .idle && editor.makeIt.series.isEmpty)
        // Read-only (the video is missing): armed, but nothing starts.
        editor.armClaudeMode()
        editor.mediaResolved = false; editor.refresh()
        editor.claudeModeFindEnded(); await editor.claudeMode.afterFind?.value
        #expect(editor.makeIt.series.isEmpty)
        // Once a run happened, the video is no longer new: a later Find Clips starts nothing more.
        editor.mediaResolved = true; editor.refresh()
        editor.claudeModeFindEnded(); await editor.claudeMode.afterFind?.value
        await editor.claudeMode.task?.value
        #expect(editor.claudeMode.phase == .done)
        let plans = fixture.calls.all.filter { $0.hasPrefix("plan") }.count
        editor.claudeModeFindEnded(); await editor.claudeMode.afterFind?.value
        #expect(fixture.calls.all.filter { $0.hasPrefix("plan") }.count == plans && !editor.claudeMode.armed)
    }

    @Test func withoutAnAIItSaysSoWithTheOneFix() throws {
        let fixture = try fixture()
        defer { close(fixture) }
        let editor = fixture.editor
        var project = editor.project
        project.ai.results = []; project.edits.clips = []
        fixture.undo.beginUndoGrouping(); editor.replace(project, name: "Clear"); fixture.undo.endUndoGrouping()
        editor.armClaudeMode()
        editor.claudeModeTranscribed(started: false)
        guard case .blocked(let blocker) = editor.claudeMode.phase else { Issue.record("not blocked: \(editor.claudeMode.phase)"); return }
        #expect(blocker == .setUp("Claude isn't set up yet. Choose Claude Code in Settings › AI, then Claude starts on its own."))
        #expect(blocker.action == "Set Up Claude Code…")
        #expect(editor.claudeMode.armed, "it starts on its own once fixed")
    }

    // MARK: Readiness: "not checked yet" is not "missing"

    /// Claude Code whose status check waits for `release`, then reports `status` (signed in on the plan when ready), and
    /// answers Find Clips with `reply`.
    private actor GatedClaudeCode: LLMConnector {
        nonisolated let id: ConnectorID = .claudeCode
        let reply: String
        var status: ConnectorStatus
        var failures: [LLMError]
        private var gate: CheckedContinuation<Void, Never>?
        private var open = false
        private(set) var checks = 0
        private(set) var requests = 0
        init(reply: String, status: ConnectorStatus, gated: Bool, failures: [LLMError]) {
            self.reply = reply; self.status = status; open = !gated; self.failures = failures
        }
        func set(_ next: ConnectorStatus) { status = next }
        func release() { open = true; gate?.resume(); gate = nil }
        func status() async -> ConnectorStatus {
            checks += 1
            if !open { await withCheckedContinuation { gate = $0 } }
            return status
        }
        func knownCLIAuthMethod() async -> String? { status == .ready ? "claude.ai" : nil }
        func models(refresh: Bool) -> [LLMModel] { [LLMModel(id: "fixture", name: "Fixture", contextTokens: 128_000, source: .curated)] }
        func contextTokens(model: String) -> Int? { 128_000 }
        func send(_ request: LLMRequest, model: String) throws -> RawCompletion {
            requests += 1
            if !failures.isEmpty { throw failures.removeFirst() }
            return RawCompletion(text: reply, model: model, stop: .complete)
        }
    }

    private struct NewVideo {
        let app: AppModel
        let editor: EditorModel
        let fake: GatedClaudeCode
        let provider: ProviderChoice
    }

    /// A newly imported, transcribed video with no clips, Claude mode on and Claude Code chosen, before any status check.
    private func newVideo(status: ConnectorStatus, gated: Bool, failures: [LLMError] = []) throws -> NewVideo {
        _ = NSApplication.shared
        let app = AppModel(settingsStore: RegressionSettingsStore())
        app.loadCatalogue()
        #expect(app.set(ClipsMode.key, .string(ClipsMode.claude.rawValue)))
        let shared = try SharedResources.locate()
        let base = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        var project = try DebugExplorer.fiveQuestions(from: base)
        project.edits.clips = []; project.ai.results = []
        let fake = GatedClaudeCode(reply: try ClaudeModeSmokeConnector.momentsReply(words: project.transcript?.words ?? []),
                                   status: status, gated: gated, failures: failures)
        app.connectorOverride = { _ in fake }
        app.connectorConsentOverride = { _, _, _ in true }
        #expect(app.set("llm.connector", .string("claude-code")))
        let provider = try #require(app.providers.first { $0.id == "claude-code" })
        #expect(app.cliSignIn(.claudeCode) == nil, "no status check has run")
        let editor = EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: DemoPreviewEngine())
        editor.mediaResolved = true; editor.refresh()
        editor.undoManager = nil
        editor.musicPanel.services = MusicPanelServices(suggest: { _, _ in MusicSuggestionResult(candidates: []) }, fetch: { _ in Data() }, folder: { nil })
        editor.makeIt.services = MakeItServices(
            plan: { request, _, _, _ in
                let spans = request.moments.map { $0.startWord...$0.endWord }
                return ClipAutopilotSeries(plans: spans.map {
                    ClipAutopilotPlan(startWord: $0.lowerBound, endWord: $0.upperBound, title: "Clip \($0.lowerBound)", hook: "",
                                      captions: MakeItPostableTestsPlan.captions, postText: "Post.", score: 8, verdict: .post)
                })
            },
            voice: { _, _ in MakeItRewriteOutcome(result: .voiced(segments: []), spent: 0) },
            voiceAvailable: { _ in false })
        return NewVideo(app: app, editor: editor, fake: fake, provider: provider)
    }

    private func setUpShown(_ phase: ClaudeModeState.Phase) -> Bool {
        if case .blocked(.setUp) = phase { return true }
        return false
    }

    @Test(.timeLimit(.minutes(1))) func unavailableFindModelBlocksAfterOneRequest() async throws {
        let video = try newVideo(status: .ready, gated: false, failures: [.modelNotFound("missing-model")])
        let editor = video.editor
        defer { editor.close() }
        editor.armClaudeMode()
        editor.claudeModeTranscribed(started: editor.findClipsIfFree())
        await editor.claudeMode.detection?.value
        _ = try await TestDeadline.value(editor.findTask, "first Find Clips")
        await editor.claudeMode.afterFind?.value
        _ = try await TestDeadline.value(editor.findTask, "any repeated Find Clips")
        #expect(await video.fake.requests == 1)
        guard case .blocked(let blocker) = editor.claudeMode.phase else {
            Issue.record("Find Clips did not show a blocker: \(editor.claudeMode.phase)")
            return
        }
        #expect(blocker.reason.contains("missing-model"))
        #expect(blocker.action == "AI Settings…")
        editor.fixClaudeModeBlocker()
        #expect(video.app.settingsPane == "ai")
        editor.claudeModeContinue()
        #expect(await video.fake.requests == 1)
    }

    private struct FindRetryCase: Decodable {
        enum Failure: String, Decodable {
            case modelNotFound, cliSignedOut, quotaExceeded, network, timeout

            var error: LLMError {
                switch self {
                case .modelNotFound: .modelNotFound("missing-model")
                case .cliSignedOut: .cliSignedOut
                case .quotaExceeded: .quotaExceeded
                case .network: .network
                case .timeout: .timeout
                }
            }
        }

        let name: String
        let failures: [Failure]
        let requests: Int
        let retrySeconds: [Int]
        let action: String
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["unavailable model", "signed out", "out of quota", "network stays down", "recovers after a timeout"])
    func findFailuresStopOrRetryTheRun(_ name: String) async throws {
        let shared = try SharedResources.locate()
        let fixture = try Data(contentsOf: shared.root.appendingPathComponent("fixtures/clips-mode/find-retry-cases.json"))
        let cases = try JSONDecoder().decode([FindRetryCase].self, from: fixture)
        let retryCase = try #require(cases.first { $0.name == name })
        let video = try newVideo(status: .ready, gated: false, failures: retryCase.failures.map(\.error))
        let editor = video.editor
        var delays: [Duration] = []
        editor.claudeMode.waitForFindRetry = { [weak editor] delay in
            delays.append(delay)
            editor?.claudeModeContinue()
        }
        defer { editor.close() }
        editor.armClaudeMode()
        editor.claudeModeTranscribed(started: editor.findClipsIfFree())
        await editor.claudeMode.detection?.value
        while let find = editor.findTask {
            _ = try await TestDeadline.value(find, "Find Clips")
            await editor.claudeMode.afterFind?.value
            if editor.findTask == find { break }
        }
        _ = try await TestDeadline.value(editor.claudeMode.task, "the run")
        editor.claudeModeContinue()
        let requests = await video.fake.requests
        #expect(requests == retryCase.requests)
        let expectedDelays = retryCase.retrySeconds.map { Duration.seconds($0) }
        #expect(delays == expectedDelays)
        if retryCase.action == "done" {
            #expect(editor.claudeMode.phase == .done && editor.claudeModeReady.count == 3)
            return
        }
        guard case .blocked(let blocker) = editor.claudeMode.phase else {
            Issue.record("Find Clips did not show a blocker: \(editor.claudeMode.phase)")
            return
        }
        #expect(blocker.action == (retryCase.action == "settings" ? "AI Settings…" : "Find Clips Again"))
        #expect(blocker.reason.hasSuffix("Your edits are saved."))
    }

    @Test(.timeLimit(.minutes(1))) func declinedFindApprovalWaitsWithoutSending() async throws {
        let video = try newVideo(status: .ready, gated: false)
        let editor = video.editor
        defer { editor.close() }
        var approvals = 0
        video.app.connectorConsentOverride = { _, _, _ in approvals += 1; return false }
        editor.armClaudeMode()
        editor.claudeModeTranscribed(started: editor.findClipsIfFree())
        await editor.claudeMode.detection?.value
        _ = try await TestDeadline.value(editor.findTask, "declined Find Clips")
        await editor.claudeMode.afterFind?.value
        editor.claudeModeContinue()
        #expect(approvals == 1)
        #expect(await video.fake.requests == 0)
        guard case .blocked(.approveSend(let reason)) = editor.claudeMode.phase else {
            Issue.record("Find Clips did not wait for approval: \(editor.claudeMode.phase)")
            return
        }
        #expect(reason.contains("waits for your OK"))
    }

    @Test(.timeLimit(.minutes(1))) func cancelledFindDoesNotRestartOrShowAnError() async throws {
        let video = try newVideo(status: .ready, gated: false, failures: [.cancelled])
        let editor = video.editor
        defer { editor.close() }
        editor.armClaudeMode()
        editor.claudeModeTranscribed(started: editor.findClipsIfFree())
        await editor.claudeMode.detection?.value
        _ = try await TestDeadline.value(editor.findTask, "cancelled Find Clips")
        await editor.claudeMode.afterFind?.value
        editor.claudeModeContinue()
        #expect(await video.fake.requests == 1)
        #expect(editor.claudeMode.phase == .idle && editor.clipError == nil)
    }

    /// The user's MVP53 case: the transcript lands before Claude Code's status check has run. The card waits on the check,
    /// never says "isn't installed", and goes on by itself once the check finds Claude Code on its plan.
    @Test(.timeLimit(.minutes(1))) func aTranscriptBeforeTheStatusCheckWaitsForItThenGoesOn() async throws {
        let video = try newVideo(status: .ready, gated: true)
        let editor = video.editor
        defer { editor.close() }
        editor.armClaudeMode()
        #expect(editor.claudeMode.checking == "Claude Code", "the free check starts with the transcription")
        let detection = try #require(editor.claudeMode.detection)
        // What InlineTranscription does as the transcription ends, while the check still runs.
        editor.claudeModeTranscribed(started: editor.findClipsIfFree())
        #expect(editor.claudeMode.phase == .waiting && !setUpShown(editor.claudeMode.phase), "\(editor.claudeMode.phase)")
        #expect(editor.claudeModeSteps.contains { $0.id == "checking" && $0.state == .now && $0.text == "Checking Claude Code…" },
                "\(editor.claudeModeSteps.map(\.text))")
        #expect(!editor.finding, "Find Clips waits for the check")
        await video.fake.release()
        await detection.value
        #expect(!setUpShown(editor.claudeMode.phase) && editor.claudeMode.checking == nil, "\(editor.claudeMode.phase)")
        #expect(video.app.cliSignIn(.claudeCode) == .plan)
        _ = try await TestDeadline.value(editor.findTask, "Find Clips")
        await editor.claudeMode.afterFind?.value
        _ = try await TestDeadline.value(editor.claudeMode.task, "the run")
        let requests = await video.fake.requests, checks = await video.fake.checks
        #expect(requests == 1 && checks >= 1, "\(requests) Find Clips request(s), \(checks) check(s)")
        #expect(editor.claudeMode.phase == .done && editor.claudeModeReady.count == 3, "\(editor.claudeMode.phase) \(editor.clipError ?? "")")
    }

    /// Only a check that ran can say Claude Code is missing, signed out or too old, each in its own words.
    @Test(.timeLimit(.minutes(1)), arguments: [
        (ConnectorStatus.cliMissing, "Claude Code isn't installed on this Mac. Install it, then check it in Settings › AI."),
        (.cliSignedOut, "Claude Code isn't signed in. Sign in once in Terminal, then check it in Settings › AI."),
        (.cliTooOld(version: "1.0.2", missing: ["--json-schema"]), "Your Claude Code 1.0.2 is too old for VoxClip. Update it, then check it in Settings › AI."),
    ])
    func aCheckThatFindsClaudeCodeMissingSaysWhatToFix(status: ConnectorStatus, reason: String) async throws {
        let video = try newVideo(status: status, gated: false)
        let editor = video.editor
        defer { editor.close() }
        editor.armClaudeMode()
        editor.claudeModeTranscribed(started: editor.findClipsIfFree())
        await editor.claudeMode.detection?.value
        #expect(editor.claudeMode.phase == .blocked(.setUp(reason)), "\(editor.claudeMode.phase)")
        #expect(editor.claudeMode.armed && !editor.finding && editor.claudeMode.checking == nil)
        #expect(await video.fake.requests == 0, "nothing was sent")
    }

    enum ReadinessTrigger: String, CaseIterable, Sendable { case rewriteSend, settingsClosed, connectorChanged }

    /// A card blocked on set-up looks again, and goes on by itself, once the creator fixes Claude Code: after a Rewrite
    /// answers through it, when Settings closes, or when the chosen AI changes.
    @Test(.timeLimit(.minutes(1)), arguments: ReadinessTrigger.allCases)
    func aBlockedCardLooksAgainAndGoesOn(trigger: ReadinessTrigger) async throws {
        let video = try newVideo(status: .cliSignedOut, gated: false)
        let editor = video.editor, app = video.app
        defer { editor.close() }
        editor.armClaudeMode()
        editor.claudeModeTranscribed(started: editor.findClipsIfFree())
        await editor.claudeMode.detection?.value
        #expect(setUpShown(editor.claudeMode.phase), "\(editor.claudeMode.phase)")
        // The creator signs in, in Terminal: nothing in VoxClip knows yet.
        await video.fake.set(.ready)
        #expect(setUpShown(editor.claudeMode.phase))
        switch trigger {
        case .rewriteSend:
            // Rewrite's send runs the status check and answers.
            #expect(try await app.authorizeConnectorRequest(video.provider, connector: video.fake, action: .rewrite, wordCount: 3))
            app.connectorSendSucceeded()
        case .settingsClosed: app.settingsClosed()
        case .connectorChanged: #expect(app.set("llm.cliPath.claude-code", .string("/opt/claude/bin/claude")))
        }
        #expect(await TestDeadline.until { editor.finding || editor.claudeMode.phase == .running || editor.claudeMode.phase == .done },
                "\(trigger): \(editor.claudeMode.phase)")
        _ = try await TestDeadline.value(editor.findTask, "Find Clips")
        await editor.claudeMode.afterFind?.value
        _ = try await TestDeadline.value(editor.claudeMode.task, "the run")
        #expect(editor.claudeMode.phase == .done && editor.claudeModeReady.count == 3, "\(trigger): \(editor.claudeMode.phase) \(editor.clipError ?? "")")
    }

    /// Claude Code signed in with an API key bills each send: the check still runs first, and the card then waits for the
    /// inline OK instead of saying it isn't set up.
    @Test(.timeLimit(.minutes(1))) func anAPIKeySignInStillWaitsForItsOK() async throws {
        let video = try newVideo(status: .ready, gated: false)
        let editor = video.editor
        defer { editor.close() }
        video.app.knownCLIAuthMethods = [:]
        let keyed = KeyedClaudeCode()
        video.app.connectorOverride = { _ in keyed }
        editor.armClaudeMode()
        editor.claudeModeTranscribed(started: editor.findClipsIfFree())
        await editor.claudeMode.detection?.value
        #expect(editor.claudeMode.phase == .blocked(.approveSend("Claude Code bills each send to your key, so Claude waits for your OK to find clips.")),
                "\(editor.claudeMode.phase)")
        #expect(!editor.finding)
    }

    private actor KeyedClaudeCode: LLMConnector {
        nonisolated let id: ConnectorID = .claudeCode
        func status() -> ConnectorStatus { .ready }
        func knownCLIAuthMethod() async -> String? { "api_key" }
        func models(refresh: Bool) -> [LLMModel] { [] }
        func contextTokens(model: String) -> Int? { 128_000 }
        func send(_ request: LLMRequest, model: String) -> RawCompletion { RawCompletion(text: "{}", model: model, stop: .complete) }
    }

    // MARK: Money

    @Test func theCapStopsTheRunAndContinueApprovesExactlyTheShortfall() async throws {
        // The first take would cost $1.40 after $0.10 spent: $0.50 past the $1 cap.
        let fixture = try fixture(cap: 1) { _, call in
            call == 1 ? MakeItRewriteOutcome(result: .overCap(nextUSD: Decimal(string: "1.40")), spent: Decimal(string: "0.10")!)
                      : MakeItRewriteOutcome(result: .voiced(segments: []), spent: Decimal(string: "1.40")!)
        }
        defer { close(fixture) }
        let editor = fixture.editor
        await editor.makeIt.refreshVoiceReady(editor)
        editor.armClaudeMode()
        editor.claudeModeFindEnded(); await editor.claudeMode.afterFind?.value
        try await waitAtCap(editor)
        let budget = try #require(editor.claudeMode.budget)
        #expect(budget.needed == Decimal(string: "0.50") && budget.spent == Decimal(string: "0.10"))
        #expect(editor.claudeModeFooter == "Spent $0.10 of $1.00 · Next: Continue, or Stop to keep what's done.")
        #expect(editor.makeIt.run(for: "clip-main")?.lines.last == "Needs about $0.50 more…")
        editor.continueClaudeMode()
        await editor.claudeMode.task?.value
        #expect(fixture.calls.all.contains("voice we finally ship budget 1.4"), "Continue approved exactly the shortfall")
        #expect(budget.approved == Decimal(string: "1.50") && budget.spent == budget.approved && budget.needed == nil)
        #expect(editor.makeIt.run(for: "clip-main")?.rows.first { $0.id == "rewrite-0" }?.undoable == true)
        #expect(editor.claudeMode.phase == .done)
    }

    /// The Make it panel's footer carries the sidebar card's priced Continue (design.md §6.7 item 4): one action, the same
    /// title, exactly the shortfall. VOXCLIP_CLIP_FINISH_CAPTURES=<dir> writes the footer's picture.
    @Test func theMakeItPanelsFooterCarriesTheSameContinue() async throws {
        let fixture = try fixture(cap: 1) { _, call in
            call == 1 ? MakeItRewriteOutcome(result: .overCap(nextUSD: Decimal(string: "1.40")), spent: Decimal(string: "0.10")!)
                      : MakeItRewriteOutcome(result: .voiced(segments: []), spent: Decimal(string: "1.40")!)
        }
        defer { close(fixture) }
        let editor = fixture.editor
        await editor.makeIt.refreshVoiceReady(editor)
        editor.armClaudeMode()
        editor.claudeModeFindEnded(); await editor.claudeMode.afterFind?.value
        try await waitAtCap(editor)
        let run = try #require(editor.makeIt.run(for: "clip-main"))
        #expect(run.running && editor.makeItNextStep(run) == "Next: Continue, or Stop to keep what's done.")
        let card = try #require(editor.capContinueAction(id: "claudeMode.continue"))
        let footer = try #require(editor.capContinueAction(id: "makeIt.continue"))
        #expect(footer.title == "Continue · $0.50" && footer.priced && footer.title == card.title && card.priced)

        func markers(_ view: some View, height: CGFloat) -> (host: NSHostingView<AnyView>, frames: [String: CGRect]) {
            let host = NSHostingView(rootView: AnyView(view.environment(editor.app)))
            host.appearance = NSAppearance(named: .darkAqua)
            host.frame = CGRect(x: 0, y: 0, width: 404, height: height)
            host.layoutSubtreeIfNeeded()
            return (host, DebugRightColumn.markers(in: host))
        }
        let panel = markers(MakeItPanel(model: editor, run: run).frame(width: 404, height: 520).background(DesignValues.color("bg.window")), height: 520)
        let button = try #require(panel.frames["director.button.makeIt.continue"], "the footer shows Continue")
        let next = try #require(panel.frames["makeIt.next"])
        #expect(panel.frames["makeIt.needsMore"] != nil && panel.frames["makeIt.stop"] != nil)
        #expect(button.minY > 520 / 2 && abs(button.midY - next.midY) < 80, "in the footer, by the next step")
        let sidebar = markers(ClaudeModeCard(editor: editor).frame(width: 224), height: 400)
        #expect(sidebar.frames["director.button.claudeMode.continue"] != nil, "the sidebar card shows the same Continue")
        if let folder = ProcessInfo.processInfo.environment["VOXCLIP_CLIP_FINISH_CAPTURES"] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            let rep = try #require(panel.host.bitmapImageRepForCachingDisplay(in: panel.host.bounds))
            panel.host.cacheDisplay(in: panel.host.bounds, to: rep)
            try #require(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent("footer-continue.png"))
        }

        // The footer's button is the one action: it approves exactly the shortfall and the step goes on.
        footer.perform()
        await editor.claudeMode.task?.value
        let budget = try #require(editor.claudeMode.budget)
        #expect(budget.approved == Decimal(string: "1.50") && budget.spent == budget.approved && budget.needed == nil)
        #expect(fixture.calls.all.contains("voice we finally ship budget 1.4"))
        #expect(editor.capContinueAction(id: "makeIt.continue") == nil)
        #expect(markers(MakeItPanel(model: editor, run: run).frame(width: 404, height: 520), height: 520).frames["director.button.makeIt.continue"] == nil)
    }

    @Test func aZeroCapNeverVoicesOrAsks() async throws {
        let fixture = try fixture(cap: 0)
        defer { close(fixture) }
        let editor = fixture.editor
        await editor.makeIt.refreshVoiceReady(editor)
        editor.armClaudeMode()
        editor.claudeModeFindEnded(); await editor.claudeMode.afterFind?.value
        await editor.claudeMode.task?.value
        #expect(!fixture.calls.all.contains { $0.hasPrefix("voice") }, "no paid voice at $0")
        let row = try #require(editor.makeIt.run(for: "clip-main")?.rows.first { $0.id == "rewrite-0" })
        #expect(row.kind == .note && row.detail.hasPrefix("Spend is $0"))
        #expect(editor.claudeMode.budget?.spent == 0 && editor.claudeMode.phase == .done)
    }

    @Test func stopAtTheCapKeepsWhatIsDone() async throws {
        let fixture = try fixture(cap: 1) { _, _ in MakeItRewriteOutcome(result: .overCap(nextUSD: Decimal(string: "1.40")), spent: Decimal(string: "0.10")!) }
        defer { close(fixture) }
        let editor = fixture.editor
        await editor.makeIt.refreshVoiceReady(editor)
        editor.armClaudeMode()
        editor.claudeModeFindEnded(); await editor.claudeMode.afterFind?.value
        try await waitAtCap(editor)
        editor.stopClaudeMode()
        await editor.claudeMode.task?.value
        #expect(editor.claudeMode.phase == .stopped)
        #expect(editor.claudeClipState("clip-early") == .ready && editor.claudeClipState("clip-main") == .stopped)
        let row = try #require(editor.makeIt.run(for: "clip-main")?.rows.first { $0.id == "rewrite-0" })
        #expect(row.text == "Kept your words for “we finally ship”" && row.detail.contains("this video's cap"))
        #expect(editor.claudeMode.budget?.spent == Decimal(string: "0.10") && editor.claudeMode.budget?.approved == 1, "nothing more was approved or spent")
        #expect(fixture.calls.all.filter { $0.hasPrefix("voice") }.count == 1)
        #expect(editor.project.edits.cutWordIds.contains("w6"), "the cuts made before Stop stay")
    }

    @Test func reloadingTheProjectClearsStoppedClaudeCardAndNotices() async throws {
        let fixture = try fixture(cap: 1) { _, _ in MakeItRewriteOutcome(result: .overCap(nextUSD: Decimal(string: "1.40")), spent: Decimal(string: "0.10")!) }
        defer { close(fixture) }
        let editor = fixture.editor
        let saved = editor.project
        let notice = "Using the shipped skill looks because your skill is unavailable."
        let basePlan = try #require(editor.makeIt.services?.plan)
        editor.makeIt.services?.plan = { request, editor, frames, progress in
            progress(.skillNotice(.init(name: "looks", text: notice)))
            return try await basePlan(request, editor, frames, progress)
        }
        await editor.makeIt.refreshVoiceReady(editor)
        editor.armClaudeMode()
        editor.claudeModeFindEnded(); await editor.claudeMode.afterFind?.value
        try await waitAtCap(editor)
        editor.stopClaudeMode()
        await editor.claudeMode.task?.value
        #expect(editor.claudeMode.phase == .stopped)
        #expect(editor.claudeMode.notices.lines == [notice])
        #expect(editor.claudeModeSteps.contains { $0.id == "skill-looks" && $0.text == notice })

        editor.document.replaceProject(saved)
        editor.reloadFromDocument(previousProjectID: saved.id)
        #expect(editor.claudeMode.phase == .idle)
        #expect(editor.claudeMode.notices.lines.isEmpty)
        #expect(editor.claudeMode.clipIDs.isEmpty)
        #expect(!editor.claudeModeSteps.contains { $0.id.hasPrefix("skill-") })
        #expect(editor.findSkillNotices.isEmpty)
    }

    @Test(arguments: [false, true]) func aQueueThatDrainsAfterReloadLeavesTheNewCardAlone(startsAgain: Bool) async throws {
        let fixture = try fixture(cap: 1) { _, _ in MakeItRewriteOutcome(result: .overCap(nextUSD: Decimal(string: "1.40")), spent: Decimal(string: "0.10")!) }
        defer { close(fixture) }
        let editor = fixture.editor
        let saved = editor.project
        await editor.makeIt.refreshVoiceReady(editor)
        editor.armClaudeMode()
        editor.claudeModeFindEnded(); await editor.claudeMode.afterFind?.value
        try await waitAtCap(editor)
        let stale = try #require(editor.claudeMode.task)

        editor.document.replaceProject(saved)
        editor.reloadFromDocument(previousProjectID: saved.id)
        #expect(editor.claudeMode.phase == .idle)
        if startsAgain {
            editor.armClaudeMode()
            try #require(editor.claudeMode.phase == .waiting)
        }
        editor.stopMakeIt()
        await stale.value
        #expect(editor.claudeMode.phase == (startsAgain ? .waiting : .idle))
        #expect(editor.claudeMode.clipIDs.isEmpty)
    }

    // MARK: D · Export all

    @Test(arguments: [false, true])
    func exportAllWritesEveryClipInEveryShapeWithItsPostText(failing: Bool) async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-claude-export-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = AppModel(settingsStore: RegressionSettingsStore())
        #expect(app.set("export.folder", .string(folder.path)))
        let shell = WorkspaceShell(app: app)
        let shared = try SharedResources.locate()
        let base = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        var project = try DebugExplorer.fiveQuestions(from: base)
        project.id = UUID().uuidString.lowercased()
        project.export.folder = nil
        let exporter = RegressionExporter(failingJobs: failing ? [2] : [], writesFiles: true)
        await shell.attachForTesting(VoxClipDocument(project: project), selection: .fullTake, preview: DemoPreviewEngine(), exporter: exporter)
        let editor = try #require(shell.editor)
        defer { editor.close() }
        editor.mediaResolved = true; editor.mediaUnreadable = false; editor.refresh()
        var copied: [String] = []
        editor.pasteboardOverride = { copied.append($0) }
        for id in ["five-1", "five-2"] {
            let run = MakeItRun(clipID: id, cap: 2)
            run.phase = .ready
            run.postText = "Post for \(id)"
            editor.makeIt.insert(run)
        }
        editor.claudeMode.clipIDs = ["five-1", "five-2"]
        editor.claudeMode.phase = .done
        editor.makeIt.style = MakeItStyle(shapes: [.landscape, .portrait])
        #expect(editor.claudeExportAllTitle == "Export all 2 · 16:9 + 9:16" && editor.canClaudeExportAll)
        editor.claudeExportAll()
        await editor.exportTask?.value
        #expect(await exporter.jobs.count == 4, "2 clips × 2 shapes, past a failed file")
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        let videos = files.filter { $0.hasSuffix(".mp4") }, texts = files.filter { $0.hasSuffix(".txt") }
        #expect(videos.count == (failing ? 3 : 4) && texts.count == videos.count, "\(files)")
        for video in videos {
            let text = try String(contentsOf: folder.appendingPathComponent(video).deletingPathExtension().appendingPathExtension("txt"), encoding: .utf8)
            #expect(text.hasPrefix("Post for five-"), "\(video): \(text)")
        }
        #expect(copied == ["Post for five-1"], "the first post text is copied")
        #expect(editor.exportFileFailures.count == (failing ? 1 : 0))
        if failing { #expect(editor.exportFileFailures.first?.contains("9:16") == true && editor.exportError == nil) }
        #expect(editor.claudeModeNextStep.hasPrefix("Next: post them"))
    }

    /// Each clip exports in its own caption look (design.md §6.6): three clips, three picks (two of Claude's, one the
    /// creator's), one Export all; every file's render and ledger entry carry its clip's style.
    @Test func exportAllRendersEachClipInItsOwnCaptionStyle() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-claude-looks-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = AppModel(settingsStore: RegressionSettingsStore())
        #expect(app.set("export.folder", .string(folder.path)))
        let shell = WorkspaceShell(app: app)
        let shared = try SharedResources.locate()
        let base = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        var project = try DebugExplorer.fiveQuestions(from: base)
        project.id = UUID().uuidString.lowercased()
        project.export.folder = nil
        project.captions.styleId = "vox-highlight"
        let lower: [String: JSONValue] = ["text": .object(["transform": .string("lowercase")])]
        project.clipStyle = ClipStyle(preset: .auto, captions: .auto, music: .auto, maxLengthSec: 60, shapes: [.landscape], rewording: .fixOnly,
            captionPicks: ["five-1": ClipCaptionPick(styleId: "marker", reason: "Bold claims.", overrides: lower),
                           "five-2": ClipCaptionPick(styleId: "minimal", reason: "A quiet line."),
                           "five-3": ClipCaptionPick(styleId: "glow", reason: "", by: .user)])
        let exporter = RegressionExporter(writesFiles: true)
        await shell.attachForTesting(VoxClipDocument(project: project), selection: .fullTake, preview: DemoPreviewEngine(), exporter: exporter)
        let editor = try #require(shell.editor)
        defer { editor.close() }
        editor.mediaResolved = true; editor.mediaUnreadable = false; editor.refresh()
        editor.pasteboardOverride = { _ in }
        let ids = ["five-1", "five-2", "five-3"]
        for id in ids {
            let run = MakeItRun(clipID: id, cap: 2)
            run.phase = .ready
            editor.makeIt.insert(run)
        }
        editor.claudeMode.clipIDs = ids
        editor.claudeMode.phase = .done
        editor.makeIt.style = MakeItStyle(shapes: [.landscape])
        editor.claudeExportAll()
        await editor.exportTask?.value
        let jobs = await exporter.jobs
        try #require(jobs.count == 3)
        var styles: [String: String] = [:]
        for job in jobs {
            guard case .clip(let id) = job.target else { Issue.record("a full-take job"); continue }
            styles[id] = job.render.captionLayout?.style.id
            #expect(app.exportLedger.entry(projectID: editor.project.id, targetID: id, aspect: .landscape)?.styleId == styles[id], "\(id)")
        }
        #expect(styles == ["five-1": "marker", "five-2": "minimal", "five-3": "glow"])
        let marker = try #require(jobs.first { $0.target == .clip("five-1") }?.render.captionLayout)
        #expect(marker.style.text.transform == .lowercase, "Claude's case for that clip")
        #expect(editor.project.captions.styleId == "vox-highlight", "the project default is untouched")
        // The fingerprint follows each clip's look: a new style for one clip marks only that clip's export stale.
        let before = try ids.map { try ExportFingerprint.value(editor.project, target: .clip($0)) }
        var next = editor.project
        next.clipStyle?.captionPicks["five-2"] = ClipCaptionPick(styleId: "punch-in", reason: "", by: .user)
        let after = try ids.map { try ExportFingerprint.value(next, target: .clip($0)) }
        #expect(before[0] == after[0] && before[1] != after[1] && before[2] == after[2])
    }
}

/// The Make it postable tests' main plan, shared so the two suites plan the same clip.
// MARK: Each clip as soon as it is ready (ai.md §16.12)

/// A gate the stub planner waits at until the test opens it; never a sleep.
private actor StreamGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var cancelled = false
    func wait() async {
        guard !opened else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() { opened = true; let all = waiters; waiters = []; for waiter in all { waiter.resume() } }
    func cancel() { cancelled = true; open() }
}

extension ClaudeModeTests {
    private struct SeriesLookConnector: LLMConnector {
        let id: ConnectorID = .ollama
        let winner: String
        let other: String
        func status() -> ConnectorStatus { .ready }
        func models(refresh: Bool) -> [LLMModel] { [.init(id: "fixture", name: "Fixture", contextTokens: 128_000, source: .curated)] }
        func contextTokens(model: String) -> Int? { 128_000 }
        func send(_ request: LLMRequest, model: String) throws -> RawCompletion {
            if request.schemaName == "clip_listen_through" {
                return RawCompletion(text: #"{"problems":[]}"#, model: model, stop: .complete)
            }
            let span = try #require(request.instruction.firstMatch(of: #/Plan the clip from word (\d+) to word (\d+)/#))
            let first = span.1 == "0"
            let look = first ? winner : other
            let reply = """
                {"parts":[{"startWord":\(span.1),"endWord":\(span.2)}],"kind":"stretch","not_in_take":"",
                 "title":"Series clip","hook":"","postText":"Series clip.","score":\(first ? 9 : 8),"verdict":"post","scoreReason":"",
                 "captionStyle":"vox-bold","captionReason":"","captionFont":"Roboto","captionWeight":900,"captionCase":"upper","wordsPerCaption":3,
                 "look":"\(look)","lookAmount":\(first ? 80 : 85),"lookFix":false,"lookReason":"\(first ? "The series light" : "The film look")","lookAlternatives":["airy"],
                 "corrections":[],"cuts":[],"pauseCuts":[],"rewrites":[],"tone":"none","toneSummary":"","lengthReason":"",
                 "speed":1,"speedReason":"","zooms":[],"music":[],"musicPick":0,"musicTrackId":"","questions":[],
                 "frames":{"blur":[],"cover":{"id":"","reason":""}}}
                """
            return RawCompletion(text: reply, model: model, stop: .complete)
        }
    }

    @Test(arguments: ["goldenHour", "original", "originalWithUnknown"])
    func streamedSeriesUsesTheAssembledLookAndItsUndo(choice: String) async throws {
        let winner = choice == "goldenHour" ? choice : "original"
        let fixture = try fixture()
        defer { close(fixture) }
        let editor = fixture.editor
        let ids = ["clip-early", "clip-main"]
        let before = ids.enumerated().map { index, _ in
            ClipColorState(look: .warm, adjustments: .init(warmth: 15 + index),
                           grade: .init(preset: "warmPrint", amount: 40 + index, exposure: 12 + index))
        }
        var project = editor.project
        for (id, colour) in zip(ids, before) { project = try ClipControlsProject.settingColorState(colour, clipId: id, in: project) }
        fixture.undo.beginUndoGrouping()
        editor.replace(project, name: "Set initial colour")
        fixture.undo.endUndoGrouping()
        fixture.undo.removeAllActions()
        let shared = try SharedResources.locate()
        let catalog = try LLMCatalog(shared: shared)
        let runner = LLMRunner(keys: LLMEnvironmentKeyProvider(catalog: catalog), catalog: catalog, log: RedactingLogger(homeDirectory: NSHomeDirectory()))
        let planner = ClipAutopilotService(runner: runner, shared: shared)
        let connector = SeriesLookConnector(winner: winner, other: choice == "originalWithUnknown" ? "not-a-look" : "warmPrint")
        editor.makeIt.services?.plan = { request, _, _, progress in
            try await planner.plan(request, connector: connector, model: "fixture", progress: progress).series
        }
        editor.makeTopPostable(2, budget: nil)
        await editor.makeIt.waitForQueue()

        func colour(_ id: String) -> ClipColorState? { ClipControlsProject.controls(for: id, in: editor.project)?.colorState }
        let expected = try ids.map { id in
            let library = try #require(ClipLookLibrary.app)
            let graded = try ClipControlsProject.settingLookPreset(id: winner, amount: 80, clipId: id, in: project, looks: library)
            return try #require(ClipControlsProject.controls(for: id, in: graded)).colorState
        }
        let text = winner == "original" ? "Claude chose As filmed" : "Claude chose Golden Hour at 80%"
        #expect(ids.map(colour) == expected.map(Optional.some))
        for (index, id) in ids.enumerated() {
            let run = try #require(editor.makeIt.run(for: id))
            #expect(run.phase == .ready)
            let row = try #require(run.rows.first { $0.change == .look })
            #expect(row.text == text)
            #expect(row.detail == "The series light")
            #expect(row.undoable && !row.options.isEmpty)
            #expect(row.options.contains("70%") == (winner != "original"))
            #expect(editor.looks.picks[id]?.look.id.rawValue == winner)
            fixture.undo.beginUndoGrouping()
            editor.makeItUndo(row.id, in: run)
            fixture.undo.endUndoGrouping()
            #expect(colour(id) == before[index])
        }
        fixture.undo.undo()
        fixture.undo.undo()
        let last = try #require(editor.makeIt.shownClipID)
        let other = try #require(ids.first { $0 != last })
        fixture.undo.undo()
        #expect(colour(last) == before[ids.firstIndex(of: last)!])
        #expect(colour(other) == expected[ids.firstIndex(of: other)!], "undoing one clip keeps the other clip's final colour")
        fixture.undo.undo()
        #expect(ids.map(colour) == before.map(Optional.some))
        #expect(!fixture.undo.canUndo)
    }

    private static var early: ClipAutopilotPlan {
        ClipAutopilotPlan(startWord: 0, endWord: 1, title: "Early", hook: "", rewrites: [.init(startWord: 0, endWord: 1, text: "so today", reason: "Clearer")],
                          captions: MakeItPostableTestsPlan.captions, postText: "Early.", score: 9, verdict: .postFirst)
    }

    @Test(arguments: ["same", "two", "saved", "free", "missing", "deleted", "legacy", "wording", "order", "descriptor"])
    func seriesSharesMusicByMood(_ scenario: String) async throws {
        let fixture = try fixture()
        defer { close(fixture) }
        let editor = fixture.editor
        var project = editor.project
        project.edits.clips.append(ClipRange(id: "clip-third", startWordId: "w9", endWordId: "w9", title: "Third",
                                             origin: .ai, selected: false))
        fixture.undo.beginUndoGrouping()
        editor.replace(project, name: "Find clips")
        fixture.undo.endUndoGrouping()

        let piano = scenario == "free" ? MakeItPostableTests.library : MakeItPostableTests.generated("0.10")
        var drums = piano
        drums.title = "Light drums"
        drums.id = "eleven-drums"
        let drumCandidate = drums
        func audio(_ frames: Int) throws -> Data {
            let url = fixture.root.appendingPathComponent("fixture-\(frames).wav")
            let file = try PCMFile(url: url, rate: 48_000, channels: 2, float: false)
            try file.append(Data(count: frames * 4))
            try file.finish()
            return try Data(contentsOf: url)
        }
        let pianoAudio = try audio(4_800), drumAudio = try audio(7_200)
        let saved = ["saved", "missing", "deleted", "legacy"].contains(scenario) ? try await MusicAssetStore.importing(drumAudio, candidate: drumCandidate,
            projectId: project.id, clipId: nil, dataRoot: fixture.root) : nil
        if let saved { try MusicProject.validate(saved, projectId: project.id) }
        let savedFile = saved.map { MusicRenderInput.url(for: $0.asset, dataRoot: fixture.root) }
        if let saved, ["missing", "deleted", "legacy"].contains(scenario) {
            let withMusic = try MusicProject.setting(saved, clipId: nil, in: editor.project)
            fixture.undo.beginUndoGrouping()
            editor.replace(withMusic, name: "Save music")
            fixture.undo.endUndoGrouping()
        }
        if scenario == "missing", let savedFile { try FileManager.default.removeItem(at: savedFile) }
        if scenario == "legacy", let savedFile {
            try FileManager.default.removeItem(at: savedFile.appendingPathExtension("generated.json"))
            _ = try await MusicAssetStore.importing(pianoAudio, candidate: MakeItPostableTests.library,
                                                   projectId: project.id, clipId: "clip-third", dataRoot: fixture.root)
            _ = try MusicAssetStore.store(pianoAudio, title: "Another project", fileExtension: "wav",
                                          projectId: UUID().uuidString.lowercased(), dataRoot: fixture.root)
            _ = try MusicAssetStore.store(Data([1, 2, 3]), title: "Unreadable", fileExtension: "wav",
                                          projectId: project.id, dataRoot: fixture.root)
        }
        let calls = fixture.calls
        editor.musicPanel.services = MusicPanelServices(suggest: { brief, _ in
            MusicSuggestionResult(candidates: [brief.mood.lowercased().contains("drums") ? drumCandidate : piano])
        }, fetch: { candidate in
            calls.record("fetch bed \(candidate.id)")
            var bytes = candidate.id == piano.id ? pianoAudio : drumAudio
            bytes[bytes.index(before: bytes.endIndex)] = UInt8(calls.all.filter { $0.hasPrefix("fetch bed ") }.count)
            return bytes
        }, folder: { nil })

        editor.makeIt.services?.plan = { request, _, _, progress in
            if let saved, scenario == "missing" {
                #expect(request.musicTracks[saved.id] == nil)
            } else if let saved, scenario == "legacy" {
                #expect(request.musicTracks == [saved.id: "\(saved.title) · 0.15 s · Mood: \(saved.title)"])
            } else if let saved {
                #expect(request.musicTracks[saved.id]?.contains(saved.title) == true)
                #expect(request.musicTracks[saved.id]?.contains("0.15") == true)
            }
            if scenario == "deleted", let savedFile { try FileManager.default.removeItem(at: savedFile) }
            var plans = request.moments.enumerated().map { index, moment in
                let mood = switch scenario {
                case "wording": ["Warm piano", "A warm piano", " WARM,  PIANO! "][index]
                case "order": ["Piano with light drums", "Piano with light drums", "Drums with light piano"][index]
                case "descriptor": ["Warm piano", "Warm piano", "Warm and gentle piano"][index]
                default: index == 2 ? (scenario == "two" ? "Light drums" : " CALM PIANO ") : "Calm piano"
                }
                return ClipAutopilotPlan(startWord: moment.startWord, endWord: moment.endWord, title: moment.title, hook: "",
                    captions: MakeItPostableTestsPlan.captions,
                    music: [.init(title: mood, mood: mood, prompt: "Instrumental cue \(index)", reason: "Under speech", underVoiceDb: 18)],
                    musicPick: 0, postText: "Ready.", score: 8, verdict: .post)
            }
            plans[1].orderedParts = [.init(startWord: 6, endWord: 7), .init(startWord: 2, endWord: 4)]
            plans[1].music[0].segments = [.init(startWord: 6, endWord: 7, songFrom: nil, loop: true,
                                               gainDb: nil, fadeIn: nil, fadeOut: nil)]
            if let saved {
                for index in plans.indices { plans[index].savedMusicTrackId = saved.id }
            }
            for (index, plan) in plans.enumerated().reversed() { progress(.ready(clip: index, of: plans.count, plan)) }
            return ClipAutopilotSeries(plans: plans)
        }
        let budget = MakeItBudget(cap: scenario == "free" ? 0 : 2)
        editor.makeTopPostable(3, budget: budget)
        let task = editor.makeIt.run(for: "clip-main")?.task
        await task?.value

        let beds = editor.makeIt.series.compactMap { MusicProject.entry(for: $0, in: editor.project) }
        let distinct = ["two", "order", "descriptor"].contains(scenario)
        let expected = ["saved", "legacy"].contains(scenario) ? 0 : distinct ? 2 : 1
        #expect(calls.all.filter { $0.hasPrefix("fetch bed ") }.count == expected)
        #expect(budget.spent == (scenario == "free" ? 0 : Decimal(expected) / 10))
        try #require(beds.count == 3)
        #expect(beds[0].asset.sha256 == beds[1].asset.sha256)
        #expect((beds[0].asset.sha256 != beds[2].asset.sha256) == distinct)
        if let saved, ["saved", "legacy"].contains(scenario) { #expect(beds.allSatisfy { $0.asset.sha256 == saved.asset.sha256 }) }
        if scenario == "same" { #expect(editor.makeItMusicSummary(editor.makeIt.series) == "Music: “Calm piano” for 3 clips") }
        let story = beds[1]
        #expect(story.segments == nil)
        let storyID = try #require(story.clipId)
        let rate = 48_000.0
        let pieces = MusicMix.loopPieces(trackFrames: Int(story.asset.durationSeconds * rate), offsetFrames: 0,
            outputFrames: Int(editor.makeItRenderedSeconds(storyID) * rate), crossfadeFrames: Int(MusicMix.loopCrossfadeSeconds * rate))
        #expect(pieces.count > 1 && pieces.dropFirst().contains { $0.fadeIn > 0 })
    }

    /// The planner as the service streams it: clip 1 ("clip-early", the best) is ready at once; clip 2 waits at `gate`.
    private func streamingPlanner(_ fixture: Fixture, gate: StreamGate, failSecond: Bool = false, failFirst: Bool = false,
                                  abort: Bool = false, earlyLook: ClipAutopilotPlan.Look = .original,
                                  mainLook: ClipAutopilotPlan.Look? = nil) {
        fixture.editor.makeIt.services?.plan = { request, _, _, progress in
            fixture.calls.record("plan \(request.mode) moments \(request.moments.map(\.title))")
            guard case .clips(let spans) = request.mode, spans.count == 2 else { return ClipAutopilotSeries(plans: []) }
            progress(.planning(clip: 0, of: 2)); progress(.planning(clip: 1, of: 2))
            var early = Self.early
            early.look = earlyLook
            if failFirst { progress(.failed(clip: 0, of: 2)) } else { progress(.ready(clip: 0, of: 2, early)); progress(.planned(clip: 0, of: 2)) }
            await withTaskCancellationHandler { await gate.wait() } onCancel: { Task { await gate.cancel() } }
            if Task.isCancelled { throw CancellationError() }
            if abort { throw CocoaError(.fileReadCorruptFile) }
            if failSecond { progress(.failed(clip: 1, of: 2)); return ClipAutopilotSeries(plans: failFirst ? [] : [early]) }
            var main = MakeItPostableTestsPlan.main
            if let mainLook { main.look = mainLook }
            progress(.ready(clip: 1, of: 2, main)); progress(.planned(clip: 1, of: 2))
            return ClipAutopilotSeries(plans: (failFirst ? [] : [early]) + [main])
        }
    }

    /// Yields (never sleeps) until `condition` holds or the bound runs out.
    private func until(_ condition: () -> Bool) async {
        for _ in 0..<20_000 where !condition() { await Task.yield() }
    }

    @Test(.timeLimit(.minutes(1))) func theFirstClipIsAppliedWhileTheOthersAreStillPlanned() async throws {
        let fixture = try fixture()
        defer { close(fixture) }
        let editor = fixture.editor
        let gate = StreamGate()
        streamingPlanner(fixture, gate: gate)
        await editor.makeIt.refreshVoiceReady(editor)
        editor.armClaudeMode()
        editor.claudeModeTranscribed(started: false)
        await until { editor.makeIt.run(for: "clip-early")?.phase == .ready }
        #expect(editor.makeIt.run(for: "clip-early")?.phase == .ready, "the best clip is ready before the second plan returns")
        #expect(editor.makeIt.run(for: "clip-main")?.phase == .planning)
        #expect(editor.claudeClipState("clip-early") == .ready && editor.claudeClipState("clip-main") == .making)
        #expect(editor.statusClipStyle?.text.hasPrefix("✦ Claude does it all · 1 of 2 ready · $") == true, "\(editor.statusClipStyle?.text ?? "")")
        #expect(editor.claudeModeSteps.contains { $0.id == "clip-early" && $0.state == .done } && editor.claudeModeSteps.contains { $0.id == "clip-main" && $0.state == .now })
        #expect(editor.llmRuns.isBusy == false, "the stub planner holds no lease; the voice step ran inside the shared window")
        await gate.open()
        await editor.claudeMode.task?.value
        #expect(editor.claudeMode.phase == .done && editor.claudeModeReady.count == 2)
        // One request, told Find Clips' titles so the series stays varied; one undo step per clip.
        #expect(fixture.calls.all.filter { $0.hasPrefix("plan") } == ["plan clips([ClosedRange(0...1), ClosedRange(2...7)]) moments [\"Early\", \"Suggested\"]"], "\(fixture.calls.all)")
        #expect(fixture.calls.all.filter { $0.hasPrefix("voice") }.first?.hasPrefix("voice so today") == true, "the best clip voiced first")
        // The run's stage times, numbers only.
        let line = try #require(editor.claudeMode.clock?.logLine())
        #expect(line.hasPrefix("claude-mode timings ") && line.contains("apply1=") && line.contains("apply2=") && line.contains(" first=") && !line.contains("Early"))
    }

    /// design.md §6.7 progress: "Finding clips…" in card C and the status bar while Find Clips runs, then each clip's row
    /// on its own and "N of M ready".
    @Test(.timeLimit(.minutes(1))) func progressSaysFindingClipsThenCountsReadyClips() async throws {
        let fixture = try fixture()
        defer { close(fixture) }
        let editor = fixture.editor
        editor.armClaudeMode()
        editor.finding = true
        #expect(editor.claudeModeSteps.first { $0.id == "found" } == EditorModel.ClaudeStep(id: "found", state: .now, text: "Finding clips…"))
        #expect(editor.statusClipStyle?.text == "✦ Claude does it all · Finding clips…")
        editor.finding = false
        #expect(editor.statusClipStyle?.text == "✦ Claude does it all · top 3 · ≤$2", "the summary again once it ends")
        let gate = StreamGate()
        streamingPlanner(fixture, gate: gate)
        await editor.makeIt.refreshVoiceReady(editor)
        editor.claudeModeTranscribed(started: false)
        #expect(editor.statusClipStyle?.text.hasPrefix("✦ Claude does it all · 0 of 2 ready · $") == true)
        await until { editor.makeIt.run(for: "clip-early")?.phase == .ready }
        #expect(editor.statusClipStyle?.text.hasPrefix("✦ Claude does it all · 1 of 2 ready · $") == true, "\(editor.statusClipStyle?.text ?? "")")
        await gate.open()
        await editor.claudeMode.task?.value
        #expect(editor.claudeMode.phase == .done && editor.statusClipStyle?.text == "✦ Claude does it all · top 3 · ≤$2")
    }

    @Test(.timeLimit(.minutes(1))) func stopCancelsEveryPlanStillInFlight() async throws {
        let fixture = try fixture()
        defer { close(fixture) }
        let editor = fixture.editor
        let gate = StreamGate()
        streamingPlanner(fixture, gate: gate)
        await editor.makeIt.refreshVoiceReady(editor)
        editor.armClaudeMode()
        editor.claudeModeTranscribed(started: false)
        await until { editor.makeIt.run(for: "clip-early")?.phase == .ready }
        editor.stopClaudeMode()
        await editor.claudeMode.task?.value
        #expect(await gate.cancelled, "the plan in flight was cancelled")
        #expect(editor.makeIt.run(for: "clip-early")?.phase == .ready, "what was done is kept")
        #expect(editor.makeIt.run(for: "clip-main")?.phase == .stopped)
        #expect(editor.claudeMode.phase == .stopped && editor.makeIt.running.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aPlannerInterruptionFinishesTheReadyClipsColour(abort: Bool) async throws {
        let fixture = try fixture()
        defer { close(fixture) }
        let editor = fixture.editor
        let gate = StreamGate()
        let id = "clip-early"
        let before = ClipControlsProject.controls(for: id, in: editor.project)?.colorState
        streamingPlanner(fixture, gate: gate, abort: abort, earlyLook: .init(id: "goldenHour", amount: 80, reason: "The early light"))
        editor.makeTopPostable(2, budget: nil)
        await until { editor.makeIt.run(for: id)?.phase == .ready }
        let run = try #require(editor.makeIt.run(for: id))
        #expect(run.phase == .ready && run.rows.allSatisfy { $0.change != .look })
        let task = run.task
        if abort { await gate.open() } else { editor.stopMakeIt() }
        await task?.value
        #expect(run.phase == .ready)
        #expect(run.rows.first { $0.change == .look }?.text == "Claude chose Golden Hour at 80%")
        #expect(ClipControlsProject.controls(for: id, in: editor.project)?.colorState.grade?.preset == "goldenHour")
        fixture.undo.undo()
        #expect(ClipControlsProject.controls(for: id, in: editor.project)?.colorState == before)
        #expect(editor.isSuggestion(id), "the original edits and colour are one undo step")
    }

    @Test(.timeLimit(.minutes(1))) func aStreamedReviewWaitsForColourBeforeExporting() async throws {
        let fixture = try fixture(demo: false)
        defer { close(fixture) }
        #expect(fixture.app.set("export.folder", .string(fixture.root.path)))
        #expect(fixture.app.set("export.openFolderAfter", .bool(false)))
        let editor = fixture.editor
        let gate = StreamGate()
        streamingPlanner(fixture, gate: gate)
        await editor.makeIt.refreshVoiceReady(editor)
        editor.armClaudeMode()
        editor.claudeModeTranscribed(started: false)
        await until { editor.makeIt.run(for: "clip-early")?.phase == .ready }
        let run = try #require(editor.makeIt.run(for: "clip-early"))
        #expect(editor.canExport && editor.mediaExportable)
        #expect(!editor.canClaudeExportAll)
        #expect(editor.makeItNextStep(run) == "Next: wait for the series colour before exporting.")
        editor.makeItExport(run)
        #expect(!fixture.calls.all.contains { $0.hasPrefix("copied ") })
        await gate.open()
        await editor.claudeMode.task?.value
        #expect(editor.canClaudeExportAll)
        #expect(editor.makeItNextStep(run) == "Next: Export. The post text is copied with it.")
    }

    @Test(.timeLimit(.minutes(1)), arguments: [(1, 1), (2, 1), (2, 2)])
    func stopOnlyFinishesColourForReadyClipsStillKept(readyCount: Int, undoCount: Int) async throws {
        let fixture = try fixture()
        defer { close(fixture) }
        let editor = fixture.editor
        let gate = StreamGate()
        let best = "clip-early", retained = "clip-main"
        let before = ClipControlsProject.controls(for: best, in: editor.project)?.colorState
        var project = editor.project
        project.edits.clips.append(ClipRange(id: "clip-third", startWordId: "w9", endWordId: "w9", title: "Third",
                                             origin: .ai, selected: false))
        fixture.undo.beginUndoGrouping()
        editor.replace(project, name: "Find clips")
        fixture.undo.endUndoGrouping()
        editor.makeIt.services?.plan = { _, _, _, progress in
            var lower = MakeItPostableTestsPlan.main
            lower.look = .init(id: "warmPrint", amount: 85)
            lower.music = []
            lower.musicPick = nil
            var higher = Self.early
            higher.look = .init(id: "goldenHour", amount: 80)
            if readyCount == 2 { progress(.ready(clip: 1, of: 3, lower)) }
            progress(.ready(clip: 0, of: 3, higher))
            await withTaskCancellationHandler { await gate.wait() } onCancel: { Task { await gate.cancel() } }
            throw CancellationError()
        }
        editor.makeTopPostable(3, budget: nil)
        await until { editor.makeIt.run(for: best)?.phase == .ready }
        let run = try #require(editor.makeIt.run(for: best))
        try #require(run.phase == .ready)
        try #require((editor.makeIt.run(for: retained)?.phase == .ready) == (readyCount == 2))
        let task = run.task
        for _ in 0..<undoCount { fixture.undo.undo() }
        try #require(editor.isSuggestion(best))
        editor.stopMakeIt()
        await task?.value

        #expect(ClipControlsProject.controls(for: best, in: editor.project)?.colorState == before)
        #expect(run.rows.allSatisfy { $0.change != .look })
        let retainedReady = readyCount > undoCount
        #expect(ClipControlsProject.controls(for: retained, in: editor.project)?.colorState.grade?.preset == (retainedReady ? "warmPrint" : nil))
        #expect(editor.makeIt.run(for: retained)?.rows.first { $0.change == .look }?.text == (retainedReady ? "Claude chose Warm Print at 85%" : nil))
        #expect(fixture.undo.canRedo)
        if !retainedReady {
            fixture.undo.redo()
            #expect(ClipControlsProject.controls(for: best, in: editor.project)?.colorState == before)
            #expect(ClipControlsProject.controls(for: retained, in: editor.project)?.colorState.grade == nil)
        }
    }

    @Test(.timeLimit(.minutes(1))) func redoingAnUndoneStreamedClipRestoresItsAssembledColourAndReview() async throws {
        let fixture = try fixture()
        defer { close(fixture) }
        let editor = fixture.editor
        let gate = StreamGate()
        let id = "clip-early"
        let before = ClipControlsProject.controls(for: id, in: editor.project)?.colorState
        streamingPlanner(fixture, gate: gate, failSecond: true, earlyLook: .init(id: "goldenHour", amount: 80))
        editor.makeTopPostable(2, budget: nil)
        await until { editor.makeIt.run(for: id)?.phase == .ready }
        let run = try #require(editor.makeIt.run(for: id))
        try #require(run.phase == .ready)
        fixture.undo.undo()
        let steps = editor.undoSteps
        await gate.open()
        await editor.makeIt.waitForQueue()
        #expect(editor.isSuggestion(id) && fixture.undo.canRedo)
        #expect(ClipControlsProject.controls(for: id, in: editor.project)?.colorState == before)
        #expect(run.rows.allSatisfy { $0.change != .look })
        #expect(editor.undoSteps == steps, "assembly does not add an undo step")

        fixture.undo.redo()
        #expect(!editor.isSuggestion(id))
        #expect(ClipControlsProject.controls(for: id, in: editor.project)?.colorState.grade?.preset == "goldenHour")
        let row = try #require(run.rows.first { $0.change == .look })
        #expect(row.text == "Claude chose Golden Hour at 80%")
        #expect(run.inverses[row.id] != nil)
        fixture.undo.undo()
        #expect(editor.isSuggestion(id))
        #expect(ClipControlsProject.controls(for: id, in: editor.project)?.colorState == before)
        #expect(run.rows.allSatisfy { $0.change != .look })
        #expect(run.inverses[row.id] == nil)
        fixture.undo.redo()
        #expect(ClipControlsProject.controls(for: id, in: editor.project)?.colorState.grade?.preset == "goldenHour")
        #expect(run.rows.filter { $0.change == .look }.map(\.text) == ["Claude chose Golden Hour at 80%"])
        #expect(run.inverses[row.id] != nil)
    }

    @Test(.timeLimit(.minutes(1))) func undoingAHandLookRestoresTheSeriesColourAndReview() async throws {
        let fixture = try fixture()
        defer { close(fixture) }
        let editor = fixture.editor
        let gate = StreamGate()
        let id = "clip-early"
        streamingPlanner(fixture, gate: gate, failSecond: true, earlyLook: .init(id: "goldenHour", amount: 80))
        editor.makeTopPostable(2, budget: nil)
        await until { editor.makeIt.run(for: id)?.phase == .ready }
        let run = try #require(editor.makeIt.run(for: id))
        try #require(run.seriesColourPending)
        let pending = editor.makeIt.agentWorkers.snapshot.first { $0.id == id }
        #expect(pending?.state == .applying)
        #expect(pending?.endedAt == nil)
        fixture.undo.beginUndoGrouping()
        let choice = editor.chooseLook("warmPrint", clipID: id)
        fixture.undo.endUndoGrouping()
        await gate.open()
        await editor.makeIt.waitForQueue()
        #expect(editor.makeIt.agentWorkers.snapshot.first { $0.id == id }?.state == .done)

        #expect(choice == .changed)
        #expect(ClipControlsProject.controls(for: id, in: editor.project)?.colorState.grade?.preset == "warmPrint")
        #expect(run.rows.allSatisfy { $0.change != .look })
        fixture.undo.undo()
        #expect(ClipControlsProject.controls(for: id, in: editor.project)?.colorState.grade?.preset == "goldenHour")
        #expect(run.rows.first { $0.change == .look }?.text == "Claude chose Golden Hour at 80%")
        fixture.undo.redo()
        #expect(ClipControlsProject.controls(for: id, in: editor.project)?.colorState.grade?.preset == "warmPrint")
        #expect(run.rows.allSatisfy { $0.change != .look })
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func finishedCardDoesNotOfferReviewWithoutATarget(remove: Bool) async throws {
        let fixture = try fixture(demo: false)
        defer { close(fixture) }
        let editor = fixture.editor
        let gate = StreamGate()
        await gate.open()
        streamingPlanner(fixture, gate: gate, failSecond: true)
        await editor.makeIt.refreshVoiceReady(editor)
        editor.armClaudeMode()
        editor.claudeModeTranscribed(started: false)
        await editor.claudeMode.task?.value
        let ready = try #require(editor.claudeModeReady.first)
        #expect(try await reviewButtonEnabled(editor), "Review is enabled while a kept Ready clip remains")
        if remove {
            fixture.undo.beginUndoGrouping()
            editor.removeClip(ready.clipID)
            fixture.undo.endUndoGrouping()
        } else {
            fixture.undo.undo()
        }
        #expect(editor.claudeModeReady.isEmpty)
        #expect(editor.claudeModeNextStep == "Next: ✦ Make it postable on a clip.")
        #expect(editor.claudeModeReviewUnavailable == "No ready clips to review.")
        #expect(try await reviewButtonEnabled(editor) == false, "Review is disabled with no kept Ready clip")

        let card = ClaudeModeCard(editor: editor).frame(width: 224).environment(editor.app)
        let host = NSHostingView(rootView: card)
        host.frame = CGRect(x: 0, y: 0, width: 224, height: 400)
        host.layoutSubtreeIfNeeded()
        #expect(DebugRightColumn.texts(in: host)["director.button.claudeMode.review"] == "disabled:Review")

        editor.makeIt.shownClipID = nil
        editor.reviewClaudeMode()
        #expect(editor.makeIt.shownClipID == nil)
    }

    /// The card's Review control, read from the offscreen AppKit tree. A layout marker can say "disabled" while the button stays enabled.
    private func reviewButtonEnabled(_ editor: EditorModel) async throws -> Bool {
        let host = NSHostingView(rootView: ClaudeModeCard(editor: editor).frame(width: 224).environment(editor.app))
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 224, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.frame = NSRect(x: 0, y: 0, width: 224, height: 400)
        for _ in 0..<5 { await Task.yield(); host.layoutSubtreeIfNeeded() }
        window.displayIfNeeded()
        host.displayIfNeeded()
        func controls(_ view: NSView) -> [NSButton] {
            ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap(controls)
        }
        let appKit = controls(host).filter {
            $0.accessibilityIdentifier() == "voxclip.director.claudeMode.review" || $0.title == "Review"
        }
        if !appKit.isEmpty {
            let flags = Set(appKit.map(\.isEnabled))
            try #require(flags.count == 1, "Review controls disagree: \(appKit.map(\.isEnabled))")
            return flags.contains(true)
        }
        let elements = DebugRightColumn.accessibilityElements(host)
        let matches = elements.filter { element in
            element.accessibilityIdentifier() == "voxclip.director.claudeMode.review"
                || (element.accessibilityRole() == .button && element.accessibilityLabel() == "Review")
        }
        let named = elements.compactMap { element -> String? in
            let id = element.accessibilityIdentifier()
            let label = element.accessibilityLabel()
            guard id != nil || label != nil || element.accessibilityRole() == .button else { return nil }
            return "\(element.accessibilityRole()?.rawValue ?? "-"):\(id ?? label ?? "?")"
        }
        func classes(_ view: NSView, _ depth: Int) -> [String] {
            guard depth < 6 else { return [] }
            return [String(describing: type(of: view))] + view.subviews.flatMap { classes($0, depth + 1) }
        }
        let kinds = Array(Set(classes(host, 0))).prefix(8).joined(separator: ",")
        try #require(!matches.isEmpty, "Review missing among \(elements.count) elements, named \(named.prefix(8).joined(separator: " | ")), views \(kinds)")
        let flags = Set(matches.map { $0.isAccessibilityEnabled() })
        try #require(flags.count == 1, "Review elements disagree")
        return flags.contains(true)
    }

    @Test(.timeLimit(.minutes(1))) func removingAStreamedClipLeavesOnlyTheOtherClipReady() async throws {
        let fixture = try fixture(demo: false)
        defer { close(fixture) }
        let editor = fixture.editor
        let gate = StreamGate()
        let removed = "clip-early", remaining = "clip-main"
        streamingPlanner(fixture, gate: gate, earlyLook: .init(id: "goldenHour", amount: 80), mainLook: .init(id: "warmPrint", amount: 85))
        await editor.makeIt.refreshVoiceReady(editor)
        editor.armClaudeMode()
        editor.claudeModeTranscribed(started: false)
        await until { editor.makeIt.run(for: removed)?.phase == .ready }
        fixture.undo.beginUndoGrouping()
        editor.removeClip(removed)
        fixture.undo.endUndoGrouping()
        await gate.open()
        await editor.claudeMode.task?.value
        #expect(!editor.project.edits.clips.contains { $0.id == removed })
        #expect(editor.makeIt.run(for: remaining)?.rows.contains { $0.change == .look } == true)
        #expect(editor.canClaudeExportAll && editor.claudeModeReady.map(\.clipID) == [remaining])
        editor.reviewClaudeMode()
        #expect(editor.makeIt.shownClipID == remaining)

        fixture.undo.undo()
        fixture.undo.undo()
        #expect(editor.keptClips.contains { $0.id == removed })
        #expect(ClipControlsProject.controls(for: removed, in: editor.project)?.colorState.grade?.preset == "goldenHour")
        fixture.undo.redo()
        fixture.undo.redo()
        #expect(!editor.project.edits.clips.contains { $0.id == removed })
        #expect(ClipControlsProject.controls(for: remaining, in: editor.project)?.colorState.grade?.preset == "warmPrint")
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aFailedClipDoesNotStopTheOthers(firstFails: Bool) async throws {
        let fixture = try fixture()
        defer { close(fixture) }
        let editor = fixture.editor
        let gate = StreamGate()
        streamingPlanner(fixture, gate: gate, failSecond: !firstFails, failFirst: firstFails)
        await editor.makeIt.refreshVoiceReady(editor)
        editor.armClaudeMode()
        editor.claudeModeTranscribed(started: false)
        if firstFails { await until { if case .failed = editor.makeIt.run(for: "clip-early")?.phase { true } else { false } } }
        else { await until { editor.makeIt.run(for: "clip-early")?.phase == .ready } }
        await gate.open()
        await editor.claudeMode.task?.value
        let failed = firstFails ? "clip-early" : "clip-main", made = firstFails ? "clip-main" : "clip-early"
        if case .failed = editor.makeIt.run(for: failed)?.phase {} else { Issue.record("\(failed): \(String(describing: editor.makeIt.run(for: failed)?.phase))") }
        #expect(editor.makeIt.run(for: made)?.phase == .ready)
        #expect(editor.claudeMode.phase == .done && editor.claudeModeReady.map(\.clipID) == [made])
    }

    /// Both plans arrive at once, but clips are applied one at a time on the video's one pool: the second voice step sees
    /// only what the first left, and waits at the cap instead of spending past it.
    @Test(.timeLimit(.minutes(1))) func theCapCoversClipsPlannedAtOnce() async throws {
        let fixture = try fixture(cap: 2)
        defer { close(fixture) }
        let editor = fixture.editor
        // A voice step takes a while (it yields, never sleeps): a second clip applied meanwhile would see the same budget.
        let price = Decimal(string: "1.50")!
        editor.makeIt.services?.voice = { request, _ in
            fixture.calls.record("voice \(request.text) budget \(request.budget.map { "\($0)" } ?? "none")")
            for _ in 0..<50 { await Task.yield() }
            guard let budget = request.budget, budget >= price else { return MakeItRewriteOutcome(result: .overCap(nextUSD: price)) }
            return MakeItRewriteOutcome(result: .voiced(segments: []), spent: price)
        }
        let gate = StreamGate()
        streamingPlanner(fixture, gate: gate)
        await gate.open()
        await editor.makeIt.refreshVoiceReady(editor)
        editor.armClaudeMode()
        editor.claudeModeTranscribed(started: false)
        try await waitAtCap(editor)
        let budget = try #require(editor.claudeMode.budget)
        #expect(budget.spent == Decimal(string: "1.50") && budget.spent <= budget.approved, "\(budget.spent) of \(budget.approved)")
        #expect(budget.needed == Decimal(string: "1.00"), "the second clip needs exactly the shortfall")
        #expect(fixture.calls.all.filter { $0.hasPrefix("voice") } == ["voice so today budget 2", "voice we finally ship budget 0.5"], "\(fixture.calls.all)")
        editor.stopClaudeMode()
        await editor.claudeMode.task?.value
        #expect(budget.spent == Decimal(string: "1.50"))
    }
}

enum MakeItPostableTestsPlan {
    static let captions = ClipAutopilotPlan.Captions(styleId: "vox-bold", font: .init(family: "Roboto", weight: 900), textCase: .upper, wordsPerCaption: 3)
    static var main: ClipAutopilotPlan {
        ClipAutopilotPlan(startWord: 2, endWord: 7, title: "Ship day", hook: "We ship today",
            cuts: [.init(startWord: 5, endWord: 5, kind: .filler, reason: "Filler")],
            rewrites: [.init(startWord: 3, endWord: 4, text: "we finally ship", reason: "Stronger verb")],
            captions: captions,
            music: [.init(title: "Calm piano", mood: "calm piano", prompt: "Instrumental calm piano", reason: "Warm and quiet", underVoiceDb: 18)],
            musicPick: 0, postText: "We ship the clipper today.", score: 7, verdict: .post)
    }
}
// MARK: Revoice the whole clip (ADR-R46)

@MainActor private final class WholeClipOutcomes {
    var all: [WholeClipAutoOutcome] = []
}

private final class Revoiced: Sendable {
    private let value = Mutex<[Decimal?]>([])
    var all: [Decimal?] { value.withLock { $0 } }
    func record(_ budget: Decimal?) { value.withLock { $0.append(budget) } }
}

extension ClaudeModeTests {
    private func record() -> WholeClipRevoiceRecord {
        WholeClipRevoiceRecord(id: "wholeclip-test", clipId: "clip-main", segmentIds: ["seg"], script: "we finally ship", consentRecordId: "r",
                               videoRetime: 0.99, lipsyncModel: WholeClipRevoice.Lipsync.lipsync2.rawValue, usd: 1.5, match: nil, createdAt: Date())
    }

    /// Runs Claude mode over the fixture with the whole clip quoted at `price` for `reason`; returns the run of "clip-main".
    private func runWholeClip(_ fixture: Fixture, reason: WholeClipRevoice.Reason?, price: Decimal, revoiced: Revoiced) async -> MakeItRun? {
        let editor = fixture.editor
        let made = record()
        editor.makeIt.services?.wholeClipQuote = { request, _ in
            fixture.calls.record("quote \(request.clipID) \(request.rewrites.map(\.text))")
            return WholeClipAutoQuote(reason: reason, price: price)
        }
        editor.makeIt.services?.revoiceWholeClip = { request, _ in
            revoiced.record(request.budget)
            return .revoiced(made, spent: price)
        }
        await editor.makeIt.refreshVoiceReady(editor)
        editor.armClaudeMode()
        editor.claudeModeTranscribed(started: false)
        await editor.claudeMode.task?.value
        return editor.claudeModeRuns.first { $0.clipID == "clip-main" }
    }

    @Test func withinTheCapAStitchedClipIsRevoicedWholeInsteadOfPatched() async throws {
        let fixture = try fixture()
        defer { close(fixture) }
        let revoiced = Revoiced()
        let run = try #require(await runWholeClip(fixture, reason: .manyWords(revoiced: 3, spoken: 5), price: Decimal(string: "1.5")!, revoiced: revoiced))
        #expect(revoiced.all == [2], "revoiced once, within the video's cap: \(fixture.calls.all)")
        #expect(!fixture.calls.all.contains { $0.hasPrefix("voice ") }, "no phrase was patched: \(fixture.calls.all)")
        let row = try #require(run.rows.first { $0.id == "wholeClip" })
        #expect(row.text == "Revoiced the whole clip in your voice, lip synced" && row.undoable)
        if case .wholeClip(let saved)? = run.inverses["wholeClip"] { #expect(saved.id == "wholeclip-test") } else { Issue.record("no whole-clip inverse") }
        #expect(fixture.editor.claudeMode.budget?.spent == Decimal(string: "1.5"))
        #expect(!run.rows.contains { $0.id == "wholeClipOffer" })
    }

    @Test func anUnconfirmedLipSyncStopsTheBatchBeforeItCanBuyPhraseVoices() async throws {
        let fixture = try fixture()
        defer { close(fixture) }
        let editor = fixture.editor
        editor.makeIt.services?.wholeClipQuote = { _, _ in .init(reason: .manyWords(revoiced: 3, spoken: 5), price: 1.5) }
        let stubs = WholeClipRevoiceSessionTests.Stubs()
        stubs.lipsyncError = WholeClipRevoiceSession.LipsyncFailed(error: LipsyncError.submissionUncertain, local: false, usd: 1.44)
        editor.makeIt.services?.revoiceWholeClip = { _, _ in
            let session = WholeClipRevoiceSession()
            session.backend = WholeClipRevoiceSessionTests.backend(stubs)
            session.start(automatic: true); await session.waitForRun()
            return WholeClipAutoOutcome(session)
        }
        await editor.makeIt.refreshVoiceReady(editor)
        editor.armClaudeMode(); editor.claudeModeTranscribed(started: false); await editor.claudeMode.task?.value
        let run = try #require(editor.claudeModeRuns.first { $0.clipID == "clip-main" })
        #expect(run.phase == .stopped && run.rows.contains { $0.text == "Stopped to check the lip-sync charge" })
        #expect(!fixture.calls.all.contains { $0.hasPrefix("voice ") } && stubs.voices.count == 1 && stubs.lipsyncs.count == 1)
        #expect(editor.claudeMode.budget?.spent == 0.06)
    }

    @Test func overTheCapThePatchRunsAndTheOfferWaitsUnpaidUntilClicked() async throws {
        let fixture = try fixture()
        defer { close(fixture) }
        let revoiced = Revoiced()
        let price = Decimal(string: "2.5")!
        let run = try #require(await runWholeClip(fixture, reason: .manyWords(revoiced: 3, spoken: 5), price: price, revoiced: revoiced))
        #expect(revoiced.all.isEmpty, "nothing spent on the whole clip over the cap")
        #expect(fixture.calls.all.contains("voice we finally ship budget 2"), "the phrase was patched as before")
        let offer = try #require(run.rows.first { $0.id == "wholeClipOffer" })
        #expect(offer.actionTitle == "Revoice the Whole Clip · ≈ $2.50" && offer.change == .wholeClip)
        #expect(fixture.editor.claudeMode.budget?.spent == Decimal(string: "0.10"))
        // The click is the approval for exactly the offered price.
        fixture.editor.makeItChange(.wholeClip, run: run)
        for _ in 0..<10_000 where revoiced.all.isEmpty { await Task.yield() }
        for _ in 0..<1_000 where !run.rows.contains(where: { $0.id == "wholeClip" }) { await Task.yield() }
        #expect(revoiced.all == [price])
        #expect(run.rows.contains { $0.id == "wholeClip" && $0.undoable })
    }

    /// A whole clip whose parts can't be placed: nothing is spent on it, the changed phrases are patched on their own, and
    /// the review says so. No card is left waiting.
    @Test func aWholeClipThatCantBePlacedFallsBackToThePatchOnItsOwn() async throws {
        let fixture = try fixture()
        defer { close(fixture) }
        let editor = fixture.editor
        let stubs = WholeClipRevoiceSessionTests.Stubs()
        stubs.voiceError = WholeClipRevoiceSession.Unsent(error: WholeClipRevoiceSessionTests.refusal)
        let outcomes = WholeClipOutcomes()
        editor.makeIt.services?.wholeClipQuote = { _, _ in WholeClipAutoQuote(reason: .manyWords(revoiced: 3, spoken: 5), price: Decimal(string: "1.5")!) }
        editor.makeIt.services?.revoiceWholeClip = { _, _ in
            // The live service's run and mapping, over stub steps that refuse part 2's placement.
            let session = WholeClipRevoiceSession()
            session.backend = WholeClipRevoiceSessionTests.backend(stubs)
            session.start(automatic: true)
            await session.waitForRun()
            let outcome = WholeClipAutoOutcome(session)
            outcomes.all.append(outcome)
            return outcome
        }
        await editor.makeIt.refreshVoiceReady(editor)
        editor.armClaudeMode()
        editor.claudeModeTranscribed(started: false)
        await editor.claudeMode.task?.value
        let run = try #require(editor.claudeModeRuns.first { $0.clipID == "clip-main" })
        let copy = "Part 2 can't be joined to the recording there. Nothing was sent."
        #expect(outcomes.all == [.patchInstead(copy, spent: 0)])
        #expect(stubs.reports.count == 1 && stubs.voices.isEmpty && stubs.lipsyncs.isEmpty, "\(stubs.reports)")
        #expect(fixture.calls.all.contains("voice we finally ship budget 2"), "the phrase was patched: \(fixture.calls.all)")
        let row = try #require(run.rows.first { $0.id == "wholeClip" })
        #expect(row.text == "Voiced only the changed phrases: the whole clip couldn't be revoiced here" && row.detail == copy)
        #expect(editor.claudeMode.budget?.spent == Decimal(string: "0.10"), "only the patch was paid")
        #expect(!run.rows.contains { $0.id == "wholeClipOffer" })
    }

    /// Claude mode's whole clip uses the same fit (ADR-R46): a voice shorter than the clip as edited is laid out with no
    /// longer wording and revoiced; one too long for it, with no shorter wording to be had, stops with its paid voice kept in
    /// Rewrite for the creator, its cost charged to the run, and the changed phrases are not voiced on top of it.
    @Test func claudeModesWholeClipFollowsTheSameFit() async throws {
        for tooLong in [false, true] {
            let fixture = try fixture()
            defer { close(fixture) }
            let editor = fixture.editor
            let stubs = WholeClipRevoiceSessionTests.Stubs()
            stubs.voiceSeconds = [tooLong ? 40 : 27]
            stubs.video = WholeClipUserCase.editedSeconds
            stubs.reword = nil
            let outcomes = WholeClipOutcomes()
            editor.makeIt.services?.wholeClipQuote = { _, _ in WholeClipAutoQuote(reason: .manyWords(revoiced: 3, spoken: 5), price: Decimal(string: "1.5")!) }
            editor.makeIt.services?.revoiceWholeClip = { _, _ in
                let session = WholeClipRevoiceSession()
                session.backend = WholeClipRevoiceSessionTests.backend(stubs)
                session.start(automatic: true)
                await session.waitForRun()
                let outcome = WholeClipAutoOutcome(session)
                outcomes.all.append(outcome)
                return outcome
            }
            await editor.makeIt.refreshVoiceReady(editor)
            editor.armClaudeMode()
            editor.claudeModeTranscribed(started: false)
            await editor.claudeMode.task?.value
            let run = try #require(editor.claudeModeRuns.first { $0.clipID == "clip-main" })
            let row = try #require(run.rows.first { $0.id == "wholeClip" })
            if tooLong {
                #expect(stubs.rewords.count == 1 && stubs.voices.count == 1 && stubs.lipsyncs.isEmpty, "one shorter wording asked, no second voice")
                guard case .needsYou(let line, let spent)? = outcomes.all.first else { Issue.record("\(outcomes.all)"); continue }
                #expect(line.hasPrefix("The new voice runs 0:40 for 0:31.4 of video") && spent == Decimal(string: "0.06"))
                #expect(!fixture.calls.all.contains { $0.hasPrefix("voice ") }, "nothing is paid twice: \(fixture.calls.all)")
                #expect(row.text == "Finish the whole clip in Rewrite: its paid voice is kept")
                #expect(editor.claudeMode.budget?.spent == Decimal(string: "0.06"), "only the whole clip's voice was paid")
            } else {
                #expect(stubs.rewords.isEmpty && stubs.voices.count == 1 && stubs.lipsyncs == [.sync3], "laid out, never a longer wording")
                guard case .revoiced? = outcomes.all.first else { Issue.record("\(outcomes.all)"); continue }
                #expect(row.text == "Revoiced the whole clip in your voice, lip synced")
                #expect(!fixture.calls.all.contains { $0.hasPrefix("voice ") }, "no phrase was patched: \(fixture.calls.all)")
            }
        }
    }

    /// Claude mode's automatic whole clip follows the same Fit (ADR-R46, "Your own pace"): the user's 20.2 s voice for
    /// 0:31.3 plays the picture 1.2× and is lip synced at that speed; a picture that can't be matched stops at Fit with no
    /// lip-sync call, its paid voice kept in Rewrite for the creator and its cost charged to the run.
    @Test func claudeModesWholeClipChecksThePictureAtFit() async throws {
        for unmatched in [false, true] {
            let fixture = try fixture()
            defer { close(fixture) }
            let editor = fixture.editor
            let stubs = WholeClipRevoiceSessionTests.Stubs()
            stubs.voiceSeconds = [20.2]
            stubs.video = 31.3
            stubs.picture = .init(speed: 1.2, outputSeconds: 24.12, laidOut: true)
            if unmatched { stubs.pictureError = WholeClipRevoiceSession.Stop.pictureUnmatched(part: 1) }
            let outcomes = WholeClipOutcomes()
            editor.makeIt.services?.wholeClipQuote = { _, _ in WholeClipAutoQuote(reason: .manyWords(revoiced: 3, spoken: 5), price: Decimal(string: "1.5")!) }
            editor.makeIt.services?.revoiceWholeClip = { _, _ in
                let session = WholeClipRevoiceSession()
                session.backend = WholeClipRevoiceSessionTests.backend(stubs)
                session.start(automatic: true)
                await session.waitForRun()
                let outcome = WholeClipAutoOutcome(session)
                outcomes.all.append(outcome)
                return outcome
            }
            await editor.makeIt.refreshVoiceReady(editor)
            editor.armClaudeMode()
            editor.claudeModeTranscribed(started: false)
            await editor.claudeMode.task?.value
            let run = try #require(editor.claudeModeRuns.first { $0.clipID == "clip-main" })
            let row = try #require(run.rows.first { $0.id == "wholeClip" })
            #expect(stubs.pictures == [20.2], "the picture is checked at Fit")
            if unmatched {
                #expect(stubs.lipsyncs.isEmpty, "no lip-sync call")
                guard case .needsYou(let line, let spent)? = outcomes.all.first else { Issue.record("\(outcomes.all)"); continue }
                #expect(line.hasPrefix("Part 1's picture can't be matched to its voice") && spent == Decimal(string: "0.06"))
                #expect(row.text == "Finish the whole clip in Rewrite: its paid voice is kept")
                #expect(!fixture.calls.all.contains { $0.hasPrefix("voice ") }, "nothing is paid twice: \(fixture.calls.all)")
            } else {
                #expect(stubs.lipsyncFactors == [1.2])
                guard case .revoiced(let record, _)? = outcomes.all.first else { Issue.record("\(outcomes.all)"); continue }
                #expect(record.videoRetime == 1.2)
            }
        }
    }

    @Test func aClipThatWouldNotSoundStitchedIsPatchedWithNoOffer() async throws {
        let fixture = try fixture()
        defer { close(fixture) }
        let revoiced = Revoiced()
        let run = try #require(await runWholeClip(fixture, reason: nil, price: 1, revoiced: revoiced))
        #expect(revoiced.all.isEmpty)
        #expect(fixture.calls.all.contains("voice we finally ship budget 2"))
        #expect(!run.rows.contains { $0.id == "wholeClipOffer" || $0.id == "wholeClip" })
    }
}
#endif

#if DEBUG
import Foundation
import VoxClipCore
import VoxClipMedia

// S-claude-does-it-all (doc/release.md, design.md §6.6, §6.7): in Claude mode a newly transcribed video runs Find Clips,
// then Make top 3 postable within the $2 cap, with no click; then one click on Export all renders every clip in its
// shapes, each with its post text beside it. A scripted Claude Code connector answers selection and per-moment plans,
// music uses the Make it smoke's stubs, and the export is the real one into the smoke's own folder.

actor ClaudeModeSmokeConnector: LLMConnector {
    private struct Moment {
        let span: ClosedRange<Int>
        let title: String
        let score: Int
        let planScore: Int
        let style: String

        var parts: [[String: Int]] { [["startWord": span.lowerBound, "endWord": span.upperBound]] }

        var selection: [String: Any] {
            ["title": title, "parts": parts, "kind": "stretch",
             "not_in_take": "", "idea": "Smoke", "captionStyle": "karaoke", "captionReason": "",
             "scoreReason": "", "verdict": "post", "score": score]
        }

        var plan: [String: Any] {
            let cut = span.lowerBound + 1
            let cuts: [[String: Any]] = span.count > 4 ? [["startWord": cut, "endWord": cut, "kind": "other", "reason": "Not needed"]] : []
            return ["parts": parts, "kind": "stretch", "not_in_take": "", "title": "Clip at \(span.lowerBound)",
                    "hook": "Edit video like a doc", "corrections": [], "cuts": cuts, "pauseCuts": [], "rewrites": [],
                    "tone": "none", "toneSummary": "", "lengthReason": "", "captionStyle": style, "captionReason": "Matches the clip",
                    "captionFont": "Roboto", "captionWeight": 900, "captionCase": "upper", "wordsPerCaption": 3,
                    "look": "warm", "lookAmount": 100, "lookFix": false, "lookAlternatives": [], "lookReason": "Friendly",
                    "speed": 1.1, "speedReason": "A slow start", "zooms": [],
                    "music": [["title": "Calm piano", "mood": "calm piano", "prompt": "Instrumental calm piano",
                               "reason": "Warm under the voice", "underVoiceDb": 18]], "musicPick": 0, "musicTrackId": "",
                    "postText": "How cloud tools edit video, in one minute.", "score": planScore, "verdict": "post",
                    "scoreReason": "One idea, clear payoff", "questions": [], "frames": ["blur": [], "cover": ["id": "", "reason": ""]]]
        }
    }

    nonisolated let id: ConnectorID = .claudeCode
    private let moments: [Moment]
    private(set) var requests: [LLMRequest] = []
    private(set) var plannedMoments: Set<Int> = []

    init(words: [TimedWord], forPlans: Bool) throws {
        moments = try Self.makeMoments(words: words, forPlans: forPlans)
    }

    static func momentsReply(words: [TimedWord]) throws -> String {
        try encode(selection(for: makeMoments(words: words, forPlans: false)))
    }

    private static func selection(for moments: [Moment]) -> [String: Any] {
        ["clips": moments.map(\.selection)]
    }

    private static func encode(_ reply: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: reply), as: UTF8.self)
    }

    private static func makeMoments(words: [TimedWord], forPlans: Bool) throws -> [Moment] {
        var moments: [Moment] = []
        var first = 0
        let scores = [6, 9, 7, 5]
        let styles = ["marker", "minimal", "punch-in"]
        let minimumSourceSeconds = forPlans ? 10.0 : 6.0
        while moments.count < scores.count, first < words.count {
            var last = first
            while last + 1 < words.count, words[last].end - words[first].start < minimumSourceSeconds { last += 1 }
            while last + 1 < words.count, !words[last].text.hasSuffix("."), words[last + 1].end - words[first].start <= 14 { last += 1 }
            guard words[last].end - words[first].start >= minimumSourceSeconds,
                  !forPlans || words[last].text.hasSuffix(".") else { break }
            moments.append(Moment(span: first...last, title: "Moment \(moments.count + 1)", score: scores[moments.count],
                                  planScore: words[first].text.count % 3 + 7, style: styles[moments.count % styles.count]))
            first = last + 1
        }
        let minimumCandidates = forPlans ? scores.count : 3
        guard moments.count >= minimumCandidates else {
            throw DebugRewriteSmoke.Failure.setup("the script is too short for \(minimumCandidates) candidate clips")
        }
        return moments
    }

    func status() -> ConnectorStatus { .ready }
    func knownCLIAuthMethod() async -> String? { "claude.ai" }
    func models(refresh: Bool) -> [LLMModel] { [LLMModel(id: "smoke-claude", name: "Smoke Claude", contextTokens: 128_000, source: .curated)] }
    func contextTokens(model: String) -> Int? { 128_000 }
    func send(_ request: LLMRequest, model: String) throws -> RawCompletion {
        requests.append(request)
        let reply: [String: Any]
        switch (request.feature, request.schemaName) {
        case (.clipAutopilot, "clip_autopilot_moments"):
            reply = Self.selection(for: moments)
        case (.clipAutopilot, "clip_listen_through"):
            reply = ["problems": [] as [String]]
        case (.clipAutopilot, "clip_autopilot_plan"):
            guard let moment = moments.first(where: {
                request.instruction.contains("Plan the clip from word \($0.span.lowerBound) to word \($0.span.upperBound) as one")
            }) else {
                throw LLMError.invalidOutput(reason: "no scripted moment for the smoke plan request")
            }
            plannedMoments.insert(moment.span.lowerBound)
            reply = moment.plan
        default:
            throw LLMError.invalidOutput(reason: "unexpected smoke request: \(request.schemaName)")
        }
        return RawCompletion(text: try Self.encode(reply), model: model, stop: .complete)
    }
}

extension DebugRewriteSmoke {
    private static var claudeModeFixture: Fixture {
        Fixture(script: "For this demo we filmed a short interview beside the window with only a phone and a small microphone. " + baseScript,
                rewrites: [], voice: RewriteSmokeVoiceScript(exactFit: true))
    }

    /// No takes are made, so the exact-length pass would only repeat it.
    static var claudeModeScenarios: [Definition] { [
        Definition(id: "S-claude-does-it-all", title: "✦ Claude does it all: drop a video, wait, then Export all, with no click in between",
                   requiresCompletion: false, fixture: claudeModeFixture) { harness in
            try await harness.claudeDoesItAll()
        },
        Definition(id: "S-claude-check-pending", title: "✦ Claude does it all on a video transcribed before Claude Code's status check: it waits, then goes on",
                   requiresCompletion: false, fixture: claudeModeFixture) { harness in
            try await harness.claudeModeCheckPending()
        },
    ] }
}

/// A Claude mode scenario's editor and scripted Claude Code, with the settings to put back.
@MainActor struct ClaudeModeSmokeStage {
    let editor: EditorModel
    let fake: ClaudeModeSmokeConnector
    let consents: ConsentLog
    let folder: URL
    let restore: () -> Void
}

extension DebugRewriteSmoke.Harness {
    /// A newly dropped, transcribed video with no clips, Claude mode on (top 3, $2) and Claude Code chosen. `detected`
    /// runs Claude Code's status check first, as the harness picker does; otherwise nothing has checked it yet.
    func claudeModeStage(_ scenario: String, detected: Bool, copied: @escaping (String) -> Void) async throws -> ClaudeModeSmokeStage {
        let editor = try makeItPrepare()
        let app = self.app
        let keys = [ClipsMode.key, ClipsMode.countKey, ClipsMode.capKey, "llm.connector", "export.folder"]
        let before = keys.map { app.settings.values[$0] }
        let words = editor.project.transcript?.words ?? []
        let fake = try ClaudeModeSmokeConnector(words: words, forPlans: true)
        let consents = ConsentLog()
        let methods = app.knownCLIAuthMethods, statuses = app.detectedConnectorStatus
        app.connectorOverride = { _ in fake }
        app.connectorConsentOverride = { _, action, _ in consents.actions.append(action); return true }
        editor.pasteboardOverride = copied
        let presetBefore = editor.preset
        let restore = {
            app.connectorOverride = nil; app.connectorConsentOverride = nil
            editor.smokeExportsDemo = false; editor.pasteboardOverride = nil
            for (key, value) in zip(keys, before) { app.settings.values[key] = value }
            app.knownCLIAuthMethods = methods; app.detectedConnectorStatus = statuses
            editor.preset = presetBefore
        }
        let folder = directory.appendingPathComponent(scenario, isDirectory: true).appendingPathComponent("export", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        app.set("llm.connector", .string("claude-code"))
        app.set("export.folder", .string(folder.path))
        app.set(ClipsMode.key, .string(ClipsMode.claude.rawValue))
        app.set(ClipsMode.countKey, .number(3))
        app.set(ClipsMode.capKey, .number(2))
        editor.preset = .quotes
        if detected {
            // Detection, as the harness picker runs it: Claude Code on a plan, so Find Clips sends with no click.
            if let provider = app.providers.first(where: { $0.id == ConnectorID.claudeCode.rawValue }) { _ = await app.connectorStatus(provider, using: fake) }
        } else {
            // Nothing has checked Claude Code yet in this app: its sign-in is unknown.
            app.knownCLIAuthMethods = methods.filter { !$0.key.hasPrefix(ConnectorID.claudeCode.rawValue + ":") }
            app.detectedConnectorStatus[ConnectorID.claudeCode.rawValue] = nil
        }
        // The newly dropped video: its transcript, and no clips yet.
        var project = editor.project
        project.ai.results = []
        project.edits.clips = []
        project.export.folder = nil
        editor.replace(project, name: "New video")
        editor.smokeExportsDemo = true
        return ClaudeModeSmokeStage(editor: editor, fake: fake, consents: consents, folder: folder, restore: restore)
    }

    func claudeDoesItAll() async throws {
        var copied: [String] = []
        let stage = try await claudeModeStage("S-claude-does-it-all", detected: true) { copied.append($0) }
        defer { stage.restore() }
        let editor = stage.editor, fake = stage.fake, consents = stage.consents, folder = stage.folder
        let steps = editor.undoSteps

        try await act("drop a new video; it is transcribed on this Mac; then wait (no clicks)") {
            // What InlineTranscription does as the import's transcription ends (InlineTranscription+Run.swift).
            editor.armClaudeMode()
            editor.claudeModeTranscribed(started: editor.findClipsIfFree())
            await editor.findTask?.value
            await editor.claudeMode.afterFind?.value
            await editor.claudeMode.task?.value
        }
        let runs = editor.claudeModeRuns
        let budget = editor.claudeMode.budget
        let requests = await fake.requests
        let selections = requests.filter { $0.schemaName == "clip_autopilot_moments" }
        let checks = requests.filter { $0.schemaName == "clip_listen_through" }
        let planned = await fake.plannedMoments.count
        makeItAppend([
            DebugRewriteSmoke.Check(invariant: "C1", passed: selections.count == 1 && requests.first == selections.first
                    && selections.first?.feature == .clipAutopilot && consents.actions.allSatisfy { $0 == .findClips },
                detail: "\(selections.count) moments request(s) out of \(requests.count), consent asked \(consents.actions.count)×"),
            DebugRewriteSmoke.Check(invariant: "C2", passed: editor.claudeMode.phase == .done && runs.count == 3 && runs.allSatisfy { $0.phase == .ready }
                    && planRequests == [.series(nil)] && requests.count == 7 && planned == 3 && checks.count == 3
                    && editor.makeIt.series == editor.claudeMode.clipIDs,
                detail: runs.map { "\($0.clipID) \(editor.makeItHeadline($0))" }.joined(separator: "; ")
                    + " · \(planRequests.count) series request(s) · \(planned) distinct moments planned · \(checks.count) checks"
                    + " · \(editor.claudeMode.phase) · \(editor.suggestedClips.count) suggestions" + (editor.clipError.map { " · " + $0 } ?? "")),
            DebugRewriteSmoke.Check(invariant: "C3", passed: budget.map { $0.cap == 2 && $0.spent <= $0.approved && $0.approved == 2 } ?? false,
                detail: editor.claudeModeSpent),
            DebugRewriteSmoke.Check(invariant: "C4", passed: editor.undoSteps - steps == 4,
                detail: "\(editor.undoSteps - steps) undo steps: Find clips, then one per clip"),
            DebugRewriteSmoke.Check(invariant: "C5", passed: editor.canClaudeExportAll && editor.claudeExportAllTitle == "Export all 3 · 16:9 + 9:16"
                    && editor.statusClipStyle?.text == "✦ Claude does it all · top 3 · ≤$2",
                detail: "\(editor.claudeExportAllTitle) · \(editor.claudeModeNextStep) · status \(editor.statusClipStyle?.text ?? "none")"),
        ])

        try await act("click [\(editor.claudeExportAllTitle)]", clicked: "claudeMode.exportAll") {
            editor.claudeExportAll()
            await editor.exportTask?.value
        }
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        let videos = files.filter { $0.hasSuffix(".mp4") }, texts = files.filter { $0.hasSuffix(".txt") }
        let posts = Set(runs.map { editor.makeItPostCopy($0) })
        let written = Set(texts.compactMap { try? String(contentsOf: folder.appendingPathComponent($0), encoding: .utf8) })
        completed = videos.count == 6 && editor.exportFileFailures.isEmpty; ended = true
        makeItAppend([
            DebugRewriteSmoke.Check(invariant: "E1", passed: videos.count == 6 && editor.exportFileFailures.isEmpty && editor.exportError == nil,
                detail: "\(videos.count) videos: \(videos.joined(separator: ", ")) \(editor.exportFileFailures) \(editor.exportError ?? "")"),
            DebugRewriteSmoke.Check(invariant: "E2", passed: texts.count == 6 && written == posts && copied.first == runs.first.map { editor.makeItPostCopy($0) },
                detail: "\(texts.count) post texts beside them; the first copied"),
            DebugRewriteSmoke.Check(invariant: "E3", passed: editor.claudeModeNextStep.hasPrefix("Next: post them"), detail: editor.claudeModeNextStep),
            claudeModeLooksCheck(editor, runs: runs),
        ])
    }
}
extension DebugRewriteSmoke.Harness {
    /// MVP53: the transcript lands before anything has checked Claude Code. The card waits on the free status check
    /// ("Checking Claude Code…"), never says it isn't installed, and goes on with no click once the check finds it on its plan.
    func claudeModeCheckPending() async throws {
        let stage = try await claudeModeStage("S-claude-check-pending", detected: false) { _ in }
        defer { stage.restore() }
        let editor = stage.editor, fake = stage.fake
        let unknown = app.cliSignIn(.claudeCode) == nil
        var waited = "", setUpShown: [String] = []
        func note() { if case .blocked(.setUp(let reason)) = editor.claudeMode.phase { setUpShown.append(reason) } }
        try await act("drop a new video; it is transcribed before Claude Code is checked; then wait (no clicks)") {
            editor.armClaudeMode()
            editor.claudeModeTranscribed(started: editor.findClipsIfFree())
            note()
            waited = "\(editor.claudeMode.phase) · " + editor.claudeModeSteps.map(\.text).joined(separator: " / ")
            let checking = editor.claudeMode.checking == "Claude Code" && editor.claudeModeSteps.contains { $0.text == "Checking Claude Code…" }
            if !checking { waited += " · no check shown" }
            await editor.claudeMode.detection?.value
            note()
            await editor.findTask?.value
            await editor.claudeMode.afterFind?.value
            note()
            await editor.claudeMode.task?.value
            note()
        }
        let runs = editor.claudeModeRuns
        let requests = await fake.requests
        let selections = requests.filter { $0.schemaName == "clip_autopilot_moments" }
        let checks = requests.filter { $0.schemaName == "clip_listen_through" }
        let planned = await fake.plannedMoments.count
        completed = editor.claudeMode.phase == .done; ended = true
        makeItAppend([
            DebugRewriteSmoke.Check(invariant: "P1", passed: unknown && waited.hasPrefix("waiting · ") && !waited.contains("no check shown"),
                detail: "sign-in unknown at open: \(unknown) · \(waited)"),
            DebugRewriteSmoke.Check(invariant: "P2", passed: setUpShown.isEmpty, detail: setUpShown.isEmpty ? "never asked to set up" : setUpShown.joined(separator: "; ")),
            DebugRewriteSmoke.Check(invariant: "P3", passed: selections.count == 1 && requests.first == selections.first
                    && selections.first?.feature == .clipAutopilot && requests.count == 7 && checks.count == 3
                    && planned == 3 && planRequests == [.series(nil)]
                    && stage.consents.actions.allSatisfy { $0 == .findClips }
                    && editor.claudeMode.phase == .done && runs.count == 3 && runs.allSatisfy { $0.phase == .ready },
                detail: "\(selections.count) moments request(s) · \(planned) distinct moments planned · \(checks.count) checks · \(editor.claudeMode.phase) · "
                    + runs.map { "\($0.clipID) \(editor.makeItHeadline($0))" }.joined(separator: "; ")
                    + (editor.clipError.map { " · " + $0 } ?? "")),
        ])
    }

    /// E4: each exported clip carries its own caption look (design.md §6.6). The export ledger records the style every
    /// file rendered in; each clip's equals Claude's pick for it, and the three differ.
    func claudeModeLooksCheck(_ editor: EditorModel, runs: [MakeItRun]) -> DebugRewriteSmoke.Check {
        let shapes = editor.makeItStyle.shapes
        var rendered: [String] = []
        var matched = true
        for run in runs {
            let picked = editor.project.clipStyle?.captionPicks[run.clipID]?.styleId
            for shape in shapes {
                let style = app.exportLedger.entry(projectID: editor.project.id, targetID: run.clipID, aspect: shape)?.styleId
                if style == nil || style != picked { matched = false }
            }
            rendered.append("\(run.clipID) \(picked ?? "none")")
        }
        let distinct = Set(runs.compactMap { editor.project.clipStyle?.captionPicks[$0.clipID]?.styleId }).count
        return DebugRewriteSmoke.Check(invariant: "E4", passed: matched && distinct == runs.count && runs.count == 3,
                                       detail: rendered.joined(separator: "; ") + " · \(distinct) styles")
    }
}
#endif

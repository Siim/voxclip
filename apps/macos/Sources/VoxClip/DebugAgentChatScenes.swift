#if DEBUG
import AppKit
import SwiftUI
import VoxClipCore

@MainActor enum DebugAgentChatScenes {
    private struct Fixtures: Decodable { var projects: [String: JSONValue] }

    struct Scene {
        let name: String
        let width: CGFloat
        let steps: AgentChatViewModel.Steps
        let project: Project
    }

    static func scenes(root: URL) throws -> [Scene] {
        let data = try Data(contentsOf: root.appendingPathComponent("fixtures/agent-chat/suggestion-cases.json"))
        let fixtures = try JSONDecoder().decode(Fixtures.self, from: data)
        guard let fixture = fixtures.projects["three"] else { throw CocoaError(.coderInvalidValue) }
        var empty = try ProjectJSON.decode(JSONEncoder().encode(fixture))
        empty.title = "One X clip from the best parts"
        empty.captions.styleId = "off"
        return try projects(from: empty).enumerated().map { index, project in
            Scene(name: "chat-frame-\(index + 1)", width: index == 5 ? 960 : 1440,
                  steps: index == 1 ? .show : .hideSuccessful, project: project)
        }
    }

    static func capture(app: AppModel, root: URL, directory: URL) async throws -> [DebugUISuite.Result] {
        let scenes = try scenes(root: root)
        let connector = AskClaudeSmokeConnector(reply: "{\"say\":\"Ready.\",\"calls\":[],\"done\":true}")
        let previousStatus = app.detectedConnectorStatus[connector.id.rawValue]
        let previousCap = app.settings.values[ClipsMode.capKey], previousSteps = app.settings.values["ui.chat.steps"]
        let previousProvider = app.settings.values["llm.connector"], previousConnector = app.connectorOverride
        defer {
            app.settings.values[ClipsMode.capKey] = previousCap
            app.settings.values["ui.chat.steps"] = previousSteps
            app.settings.values["llm.connector"] = previousProvider
            app.connectorOverride = previousConnector
            app.detectedConnectorStatus[connector.id.rawValue] = previousStatus
        }
        app.connectorOverride = { _ in connector }
        app.detectedConnectorStatus[connector.id.rawValue] = .ready
        app.settings.values["llm.connector"] = .string(connector.id.rawValue)
        app.settings.values[ClipsMode.capKey] = .number(2)
        var results: [DebugUISuite.Result] = []
        for scene in scenes {
            let project = scene.project
            if DebugUISuite.sessionLocked {
                results.append(.init(name: scene.name, passed: false, skipped: "the console session is locked"))
                continue
            }
            app.settings.values["ui.chat.steps"] = .string(scene.steps.rawValue)
            let shell = WorkspaceShell(app: app)
            await shell.attachForTesting(VoxClipDocument(project: project, demo: true),
                                         selection: project.edits.activeClipId.map(SidebarItem.clip) ?? .fullTake,
                                         preview: DemoPreviewEngine())
            guard let editor = shell.editor else { throw CocoaError(.coderInvalidValue) }
            defer { editor.close() }
            shell.focusChat(for: editor, includeSelection: false)
            editor.smokeExportsDemo = project.agentThread?.turns.last?.check?.ok == true
            shell.windowWidth = scene.width
            try await DebugUISuite.snapshot(WorkspaceView(shell: shell).environment(app), name: scene.name,
                size: NSSize(width: scene.width, height: 900), appearance: .darkAqua, directory: directory,
                active: true, mainWindow: true, native: true, checkRightColumn: false)
            results.append(.init(name: scene.name, passed: true))
        }
        return results
    }

    private static func projects(from empty: Project) throws -> [Project] {
        let words = ProjectClock.build(empty).words
        guard words.indices.contains(43) else { throw CocoaError(.coderInvalidValue) }
        let parts = [4...5, 8...9, 20...23, 32...34, 40...43].enumerated().map { index, range in
            ClipPart(id: "chat-part-\(index + 1)", startWordId: words[range.lowerBound].id, endWordId: words[range.upperBound].id)
        }
        let clip = ClipRange(id: "chat-clip", startWordId: parts[0].startWordId, endWordId: parts[4].endWordId,
                             title: "Clip 1", parts: parts, kind: .story)
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        var proposed = empty
        proposed.edits.clips = [clip]; proposed.edits.activeClipId = clip.id
        let clipChange = try change(empty, proposed, id: "t1-c1", label: "Clip 1")
        let steps: [AgentTurn.Step] = [
            .init(tool: HarnessTool.readTranscript.rawValue, ok: true, digest: "Three spoken recordings", ms: 1000),
            .init(tool: HarnessTool.readTakes.rawValue, ok: true, digest: "14 lines, 3 only in one recording", ms: 2000),
            .init(tool: HarnessTool.readClips.rawValue, ok: true, digest: "No clips yet", ms: 1000),
            .init(tool: HarnessTool.readDecisions.rawValue, ok: true, digest: "No previous decisions", ms: 1000),
            .init(tool: HarnessTool.proposeTimeline.rawValue, ok: true, digest: "Five parts", ms: 4000),
            .init(tool: HarnessTool.check.rawValue, ok: true, digest: "Five parts in order", ms: 3000),
        ]
        let first = AgentTurn(id: "t1", createdAt: at, request: .init(text: "Make one X clip from the best parts"),
                              connector: "claude", model: "fixture", summary: "Clip 1 from 0007's flow with 0010's opening and its punchline: five parts, 1:48. I left out 0007's restart.",
                              steps: steps, state: .pending, changes: [clipChange])
        let pending = try AgentTurns.record(first, in: proposed, threadId: "chat-audit")
        var revised = pending
        revised.edits.clips[0].startWordId = words[8].id
        revised.edits.clips[0].parts?[0].startWordId = words[16].id
        revised.edits.clips[0].parts?[0].endWordId = words[17].id
        revised = try AgentTurns.revise(pending, proposed: revised, turnId: first.id, revisionId: "t2", changeId: "t1-c2",
                                       label: "Opening", undoName: "Revise agent edit")
        var shorter = revised
        shorter.edits.clips[0].parts?[2].endWordId = words[22].id
        let trimmed = try AgentTurns.logHandEdit(from: revised, to: shorter, undoName: "Trim part", target: "part 3's end by 1.2 s", at: at)

        var withMusic = trimmed
        withMusic.music = [.init(id: "chat-music", clipId: clip.id,
            asset: .init(file: "\(empty.id)/music-chat-fixture.wav", sha256: String(repeating: "a", count: 64), durationSeconds: 107),
            source: .library, title: "Library music", license: .cc0, sourceUrl: "https://example.com/chat-fixture")]
        var captioned = withMusic
        captioned.captions.styleId = "vox-highlight"
        let warm = try ClipControlsProject.settingLook(.warm, clipId: clip.id, in: captioned)
        let changes = try [change(trimmed, withMusic, id: "t3-c1", label: "Library music"),
                           change(withMusic, captioned, id: "t3-c2", label: "Captions"),
                           change(captioned, warm, id: "t3-c3", label: "Warm look")]
        let offer = AgentTurn.Offer(id: "t3-o1", kind: .generateMusic, label: "♪ Generate a track for 1:47", quoteUSD: "0.40", target: clip.id)
        let second = AgentTurn(id: "t3", createdAt: at, request: .init(text: "Add music and captions, then export"),
                               connector: "claude", model: "fixture", summary: "Added library music, captions and a warm look.", state: .pending,
                               changes: changes, offers: [offer])
        let polished = try AgentTurns.record(second, in: warm, threadId: "chat-audit")
        let undo = try AgentTurns.planUndo(polished, turnId: second.id, changeId: "t3-c3")
        let reviewing = try AgentTurns.undo(polished, plan: undo, confirmed: true)
        var ready = reviewing
        if let index = ready.agentThread?.turns.indices.last {
            ready.agentThread?.turns[index].check = .init(ok: true, lines: ["16:9 · Ready to export", "9:16 · Ready to export"])
        }
        return [empty, pending, trimmed, reviewing, ready, ready]
    }

    private static func change(_ before: Project, _ after: Project, id: String, label: String) throws -> AgentChange {
        guard let change = try AgentTurns.change(from: before, to: after, id: id, label: label, undoName: label) else {
            throw CocoaError(.coderInvalidValue)
        }
        return change
    }
}
#endif

#if DEBUG
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import VoxClipCore
@testable import VoxClip

/// A Claude Code fake on a plan (no send confirmation) that answers the caption pick with `reply`.
private actor PickFixtureConnector: LLMConnector {
    nonisolated let id: ConnectorID = .claudeCode
    let reply: String
    private(set) var requests: [LLMRequest] = []
    init(reply: String) { self.reply = reply }
    func status() -> ConnectorStatus { .ready }
    func knownCLIAuthMethod() async -> String? { "claude.ai" }
    func models(refresh: Bool) -> [LLMModel] { [LLMModel(id: "fixture-local", name: "Fixture", contextTokens: 128_000, source: .curated)] }
    func contextTokens(model: String) -> Int? { 128_000 }
    func send(_ request: LLMRequest, model: String) -> RawCompletion {
        requests.append(request)
        return RawCompletion(text: reply, model: model, stop: .complete)
    }
}

/// The clip style card and Claude's caption pick (design.md §6.6): shown once above the clip list, collapsed to the
/// status bar's "Style: …" item that reopens it, the Auto pick from a stub reply, and a fixed style no pick replaces.
/// Stub connectors only, settings in memory, nothing shown on screen.
@Suite("Clip style", .serialized, .offlineFixtures)
@MainActor final class ClipStyleTests {
    @Test func malformedKitImportExplainsTheFieldInline() throws {
        let fixtures = try SharedResources.locate().root.appending(path: "fixtures/agent-chat/replays/style-kit-request.json")
        let replay = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: fixtures)) as? [String: Any])
        let scenario = try #require(replay["importErrorReplay"] as? [String: Any])
        let request = try #require(replay["request"] as? [String: Any])
        var kit = try #require(request["styleKit"] as? [String: Any])
        var style = try #require(kit["clipStyle"] as? [String: Any])
        style["maxLengthSec"] = scenario["maxLengthSec"]
        kit["clipStyle"] = style
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).voxclipkit")
        defer { try? FileManager.default.removeItem(at: file) }
        try JSONSerialization.data(withJSONObject: kit).write(to: file)
        let library = StyleKitLibrary(data: dataRoot)
        do {
            _ = try library.importing(contentsOf: file)
            Issue.record("Expected the kit's clip length to be rejected")
        } catch {
            #expect(StyleKitSettings.importErrorMessage(error) == scenario["expected"] as? String)
        }
    }

    @Test func settingsDescribeSavedEffects() throws {
        let style = ClipStyle(preset: .auto, captions: .auto, music: .auto, maxLengthSec: 30, shapes: [.portrait], rewording: .fixOnly)
        var kit = StyleKit(id: "weekend", name: "Weekend", clipStyle: style)
        kit.effectTemplates = [
            "overlay-text": .object(["text": .string("Copper lantern"), "position": .string("bottom"), "animation": .string("fade")]),
            "look": .object(["look": .string("softSkin"), "amount": .number(65)])
        ]
        let effects = StyleKitSettings.savedEffects(kit)
        #expect(effects.map(\.kind) == ["Look", "Overlay text"])
        #expect(effects.map(\.details) == ["Look: softSkin · Amount: 65%", "Copper lantern · Position: bottom · Animation: fade"])
    }

    @Test func staleStyleKitSaveReloadsAndKeepsTheTypedName() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = StyleKitLibrary(data: directory)
        let style = ClipStyle(preset: .auto, captions: .auto, music: .auto, maxLengthSec: 30, shapes: [.portrait], rewording: .fixOnly)
        let loaded = StyleKit(id: "weekend", name: "Weekend", clipStyle: style)
        try library.save(loaded)
        var changed = loaded
        changed.musicTaste = "Soft bells"
        let latest = try library.update(changed)
        let result = try StyleKitSettings.save(loaded, name: "  Evening  ", music: "", in: library)
        #expect(result.kit == latest && result.name == "  Evening  ")
        #expect(result.notice == "This kit changed elsewhere. Reloaded it.")
        let saved = try StyleKitSettings.save(result.kit, name: result.name, music: result.kit.musicTaste ?? "", in: library)
        #expect(saved.kit.name == "Evening" && saved.kit.musicTaste == "Soft bells" && saved.kit.version == latest.version + 1)
    }

    private let dataRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    deinit { try? FileManager.default.removeItem(at: dataRoot) }

    private func makeApp() -> AppModel {
        AppModel(settingsStore: RegressionSettingsStore(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": dataRoot.path]))
    }

    private func open(app suppliedApp: AppModel? = nil) async throws -> (WorkspaceShell, EditorModel) {
        let app = suppliedApp ?? makeApp()
        _ = NSApplication.shared
        app.loadCatalogue()
        // "I'll pick" (design §6.6): the clip style card shows once, as before Claude mode; card A has been answered.
        #expect(app.set(ClipsMode.key, .string(ClipsMode.pick.rawValue)))
        let shared = try SharedResources.locate()
        let base = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        var project = try DebugExplorer.fiveQuestions(from: base)
        project.captions.styleId = "box-highlight"
        project.clipStyle = nil
        let shell = WorkspaceShell(app: app)
        await shell.attachForTesting(VoxClipDocument(project: project, demo: true), selection: .fullTake)
        let editor = try #require(shell.editor)
        editor.mediaResolved = true
        editor.refresh()
        #expect(!editor.project.edits.clips.isEmpty)
        return (shell, editor)
    }

    @Test func savedClipSkillsReachTheirActionsWithoutAnotherQuestion() async throws {
        let (shell, editor) = try await open()
        defer { editor.close(); _ = shell }
        let library = SkillLibrary(shipped: [:], creator: [
            "my-discovery": "---\nname: my-discovery\ndescription: My clip taste.\ncategory: Clips\nruns: Claude mode\n---\nBegin quietly.",
            "my-post": "---\nname: my-post\ndescription: My post taste.\ncategory: Posting\nruns: Make it postable\n---\nEnd with a question."
        ])
        let settings = ClipsSettings(app: editor.app)
        let discovery = settings.skillSelection(.claudeMode, library: library)
        let post = settings.skillSelection(.makeItPostable, library: library)
        discovery.wrappedValue = "my-discovery"
        post.wrappedValue = "my-post"
        #expect(discovery.wrappedValue == "my-discovery")
        #expect(post.wrappedValue == "my-post")
        let transcript = try #require(editor.project.transcript)
        let claude = editor.makeStoryRequest(transcript, claudeRun: true)
        #expect(claude.discoveryRun == .claudeMode)
        #expect(claude.discoverySkill == "my-discovery")
        #expect(editor.makeStoryRequest(transcript).discoverySkill == nil)
        let clip = try #require(editor.project.edits.clips.first)
        #expect(editor.makeItRequest(clip.id)?.postSkill == "my-post")
    }

    @Test func theCardShowsOnceCollapsesToTheStatusBarAndReopensInline() async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        #expect(editor.showsClipStyleCard && editor.project.clipStyle == nil)
        #expect(editor.cardClipStyle?.preset == .auto && editor.statusClipStyle == nil)
        #expect(StatusBarContent.make(app: editor.app, editor: editor, now: Date())[.clipStyle] == nil)

        editor.chooseClipPreset(.auto)
        #expect(!editor.showsClipStyleCard)
        let style = try #require(editor.project.clipStyle)
        #expect(style.preset == .auto && style.captions == .auto && style.maxLengthSec == 60 && style.shapes == [.landscape, .portrait])
        #expect(editor.statusClipStyle?.text == "Style: Auto · ≤60 s · 16:9+9:16")
        #expect(StatusBarContent.make(app: editor.app, editor: editor, now: Date())[.clipStyle]?.text == "Style: Auto · ≤60 s · 16:9+9:16")
        #expect(editor.savedClipStyle == style.settingsDefault)
        #expect(editor.project.captions.styleId == "box-highlight", "Auto leaves the caption style to Claude")

        // The status bar item reopens the card in place; Done collapses it again without another choice.
        let bar = StatusBarView(shell: shell)
        defer { bar.tearDown() }
        bar.render()
        let item = try #require(bar.itemView(.clipStyle))
        #expect(item.onPress != nil)
        item.onPress?()
        #expect(editor.showsClipStyleCard)
        editor.collapseClipStyleCard()
        #expect(!editor.showsClipStyleCard && editor.project.clipStyle == style)

        // A preset with a fixed caption style applies it; a row change makes it "My style".
        editor.reopenClipStyleCard()
        editor.chooseClipPreset(.punchy)
        #expect(editor.project.clipStyle?.preset == .punchy && editor.project.captions.styleId == "punch-in" && !editor.showsClipStyleCard)
        editor.updateClipStyle { $0.maxLengthSec = 30 }
        #expect(editor.project.clipStyle?.preset == .mine && editor.project.clipStyle?.maxLengthSec == 30)
        #expect(editor.statusClipStyle?.text == "Style: My style · ≤30 s · 9:16")
    }

    @Test func aNewProjectStartsFromTheSavedDefault() async throws {
        let app = makeApp()
        let (_, first) = try await open(app: app)
        first.chooseClipPreset(.calm)
        first.close()
        let (_, second) = try await open(app: app)
        defer { second.close() }
        #expect(second.showsClipStyleCard && second.cardClipStyle?.preset == .calm && second.project.clipStyle == nil)
        #expect(second.cardClipStyle?.captions == .style("minimal"))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"] != nil, "Use an isolated VOXCLIP_DATA_DIR; only stub connectors are called."))
    func autoPicksAStylePerClipFromAStubReply() async throws {
        let app = makeApp()
        let reply = #"{"picks":[{"clip":"C1","style":"punch-in","reason":"Punchy hook."},{"clip":"C2","style":"minimal","reason":"Quiet story."}]}"#
        let fake = PickFixtureConnector(reply: reply)
        app.connectorOverride = { _ in fake }
        app.set("llm.connector", .string("claude-code"))
        app.connectorConsentOverride = { _, action, _ in #expect(action == .pickCaptions); return true }
        let (shell, editor) = try await open(app: app)
        defer { editor.close() }
        editor.chooseClipPreset(.auto)
        let clips = editor.keptClips + editor.suggestedClips
        try #require(clips.count >= 2)
        #expect(editor.canPickCaptionStyles && editor.unpickedClipCount == editor.project.edits.clips.count)
        editor.pickCaptionStyles()
        await editor.clipStyleState.task?.value
        let requests = await fake.requests
        #expect(requests.count == 1 && requests.first?.feature == .captionPick && requests.first?.effort == .xhigh)
        let picks = try #require(editor.project.clipStyle?.captionPicks)
        #expect(picks[clips[0].id] == ClipCaptionPick(styleId: "punch-in", reason: "Punchy hook."))
        #expect(picks[clips[1].id] == ClipCaptionPick(styleId: "minimal", reason: "Quiet story."))
        #expect(editor.clipStyleState.error == nil && !editor.clipStyleState.picking && !editor.llmRuns.isBusy)

        // Each clip renders with its own pick; the project default stays, and the Captions panel names the source.
        let projectDefault = editor.project.captions.styleId
        shell.selection = .clip(clips[1].id)
        #expect(editor.activeCaptions.styleId == "minimal" && editor.project.captions.styleId == projectDefault)
        #expect(editor.activeCaptionSourceText == "This clip: Minimal · Claude's pick")
        shell.selection = .clip(clips[0].id)
        #expect(editor.activeCaptions.styleId == "punch-in")
        #expect(editor.project.captionSettings(forClip: nil).styleId == projectDefault)
    }

    @Test func aStyleTheUserChoseIsNeverOverridden() async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        editor.chooseClipPreset(.auto)
        let clips = editor.keptClips + editor.suggestedClips
        try #require(clips.count >= 2)
        let clip = clips[0], other = clips[1]
        shell.selection = .clip(clip.id)
        #expect(editor.activeClip?.id == clip.id && editor.activeCaptionSourceText == "Project default")
        // A gallery tile with a clip open is that clip's own choice: Claude's later picks never replace it.
        let projectDefault = editor.project.captions.styleId
        editor.setStyle("marker")
        #expect(editor.project.clipStyle?.captionPicks[clip.id] == ClipCaptionPick(styleId: "marker", reason: "", by: .user))
        #expect(editor.project.captions.styleId == projectDefault && editor.project.clipStyle?.captions == .auto)
        #expect(editor.activeCaptions.styleId == "marker" && editor.activeCaptionSourceText == "This clip: Marker · your pick")
        var next = editor.project
        next.clipStyle = next.clipStyle?.recording([clip.id: ClipCaptionPick(styleId: "glow", reason: "Later."),
                                                    other.id: ClipCaptionPick(styleId: "glow", reason: "Glows.")])
        editor.replace(next, name: "Claude picked")
        #expect(editor.activeCaptions.styleId == "marker" && editor.project.captionSettings(forClip: other.id).styleId == "glow")
        // With no clip open the choice is the project default: it fixes the captions, so Claude's pick for the other clip
        // stops applying, while the creator's own pick stays.
        shell.selection = .fullTake
        #expect(editor.activeClip == nil && editor.activeCaptionSourceText == nil)
        editor.setStyle("minimal")
        #expect(editor.project.captions.styleId == "minimal" && editor.project.clipStyle?.captions == .style("minimal"))
        #expect(!editor.canPickCaptionStyles)
        #expect(editor.project.captionSettings(forClip: other.id).styleId == "minimal")
        #expect(editor.project.captionSettings(forClip: clip.id).styleId == "marker")
        // Back to Auto in the card, Claude's pick applies again; Use project default drops the clip's own.
        editor.setClipCaptions(.auto)
        #expect(editor.project.captionSettings(forClip: other.id).styleId == "glow")
        shell.selection = .clip(clip.id)
        let undo = UndoManager(); undo.groupsByEvent = false; editor.undoManager = undo
        undo.beginUndoGrouping(); editor.useProjectCaptions(); undo.endUndoGrouping()
        #expect(editor.activeCaptions.styleId == "minimal" && editor.activeCaptionSourceText == "Project default")
        undo.undo()
        #expect(editor.activeCaptions.styleId == "marker")
    }

    /// Offscreen pictures of the card, the pick row and the status bar for review (the gallery, whose tiles render
    /// in a window, comes from `-layoutAudit <dir> -spacingCaptures`), only when VOXCLIP_CLIP_STYLE_CAPTURES names a folder.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_CLIP_STYLE_CAPTURES"] != nil))
    func capturesTheCardThePickRowAndTheStatusBar() async throws {
        let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["VOXCLIP_CLIP_STYLE_CAPTURES"]), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let (shell, editor) = try await open()
        defer { editor.close() }
        for (name, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", NSAppearance.Name.aqua)] {
            let card = ClipStyleCard(editor: editor).frame(width: 224 - 24).padding(12).background(DesignValues.color("bg.window"))
            try await Self.capture(card, size: CGSize(width: 224, height: 360), appearance: appearance, to: folder.appendingPathComponent("card-\(name).png"))
        }
        editor.chooseClipPreset(.auto)
        var next = editor.project
        if let clip = editor.activeClip ?? editor.keptClips.first ?? editor.suggestedClips.first {
            next.clipStyle = next.clipStyle?.recording([clip.id: ClipCaptionPick(styleId: "punch-in", reason: "Fast, direct advice; bold caps punch each word.")])
            next.edits.activeClipId = clip.id
        }
        editor.replace(next, name: "Capture")
        let row = VStack(alignment: .leading) { ClipStyleCaptionRow(model: editor) }.frame(width: 372).padding(16).background(DesignValues.color("bg.window"))
        try await Self.capture(row, size: CGSize(width: 404, height: 120), appearance: .darkAqua, to: folder.appendingPathComponent("captions-pick-row.png"))
        let bar = StatusBarView(shell: shell)
        defer { bar.tearDown() }
        bar.appearance = NSAppearance(named: .darkAqua)
        bar.frame = NSRect(x: 0, y: 0, width: 1280, height: ShellMetrics.statusBar)
        bar.render(); bar.layoutSubtreeIfNeeded()
        try Self.write(bar, to: folder.appendingPathComponent("status-bar.png"))
    }

    /// Lays `view` out offscreen, settling until `ready` (every gallery tile drawn) or `settle` layout passes.
    private static func capture(_ view: some View, size: CGSize, appearance: NSAppearance.Name, to url: URL, settle: Int = 40,
                                ready: (NSView) -> Bool = { _ in false }) async throws {
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: appearance)
        host.frame = CGRect(origin: .zero, size: size)
        for _ in 0..<settle {
            host.layoutSubtreeIfNeeded()
            if ready(host) { break }
            await Task.yield()
        }
        host.layoutSubtreeIfNeeded()
        try write(host, to: url)
    }

    private static func write(_ view: NSView, to url: URL) throws {
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        try #require(rep.representation(using: .png, properties: [:])).write(to: url)
    }
}
#endif

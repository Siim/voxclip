#if DEBUG
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import VoxClipCore
@testable import VoxClipMedia
@testable import VoxClip

/// Context demo opened from the chat with a web address, laid out offscreen in the right column (404 × 800, 324 × 640 and the
/// short 324 × 322 column): the page JavaScript control and its chart line are inside the visible scroll area, without
/// scrolling or opening anything, and the control stays off. Opened any other way, the line is not shown.
@Suite("Context demo panel from the chat", .serialized, .offlineFixtures)
@MainActor struct ContextDemoPanelLayoutTests {
    private func openShell() async throws -> (WorkspaceShell, EditorModel, ContextDemoSession) {
        _ = NSApplication.shared
        let shared = try SharedResources.locate()
        let project = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        // Its own settings and data folder: nothing is read from or written to the user's.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-demo-layout-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let app = AppModel(settingsStore: RegressionSettingsStore(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        // The app's own shell: opening the job from the chat goes through it.
        let shell = app.shell
        await shell.attachForTesting(VoxClipDocument(project: project, demo: true), selection: .fullTake)
        let editor = try #require(shell.editor)
        editor.mediaResolved = true
        editor.refresh()
        let session = ContextDemoSession(model: editor, backend: ContextDemoRecordingProbe(), permissions: ContextDemoPermissionProbe())
        editor.contextDemoSession = session
        return (shell, editor, session)
    }

    private func layout(_ shell: WorkspaceShell, _ editor: EditorModel, size: CGSize) async -> [String: CGRect] {
        let host = NSHostingView(rootView: PanelHost(model: editor, shell: shell, width: size.width, height: size.height))
        host.frame = CGRect(origin: .zero, size: size)
        // An offscreen window: a scroll view without one never moves, so the panel's own scrolling would go unseen.
        let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: size.width, height: size.height), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<30 {
            host.layoutSubtreeIfNeeded()
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
        return DebugRightColumn.markers(in: host)
    }

    @Test func theChatsAddressShowsThePageJavaScriptControlAndItsChartLineInView() async throws {
        let (shell, editor, session) = try await openShell()
        defer { editor.close() }
        // A link this session's chat made from an address the creator wrote.
        let link = AgentTurn.Link(panel: "contextDemo", label: "Open Context Demo", target: nil, url: "https://example.com/startups/revenue",
                                  addressFromCreator: true)
        editor.agentChat.follow(link, in: shell)
        #expect(shell.panelJob(for: editor) == .demo)
        #expect(session.suggestsPageScripts && !session.allowsPageScripts)
        for size in [CGSize(width: 404, height: 800), CGSize(width: 324, height: 640), CGSize(width: 324, height: 322)] {
            let markers = await layout(shell, editor, size: size)
            let name = "\(Int(size.width))×\(Int(size.height))"
            let scroll = try #require(markers["demo.scroll"], Comment(rawValue: name))
            let toggle = try #require(markers["demo.pageScripts"], Comment(rawValue: name))
            let hint = try #require(markers["demo.pageScripts.hint"], Comment(rawValue: name))
            #expect(scroll.insetBy(dx: -0.5, dy: -0.5).contains(toggle), Comment(rawValue: "\(name): control \(toggle) outside \(scroll)"))
            #expect(scroll.insetBy(dx: -0.5, dy: -0.5).contains(hint), Comment(rawValue: "\(name): line \(hint) outside \(scroll)"))
        }
        // Still the creator's choice: the control stays off and nothing was reviewed or loaded.
        #expect(!session.allowsPageScripts && session.request == nil)
        // Another address typed in the field, or the panel opened without one, shows no chart line.
        session.setURL("https://example.com/other")
        #expect(!session.suggestsPageScripts)
        let typed = await layout(shell, editor, size: CGSize(width: 404, height: 800))
        #expect(typed["demo.pageScripts"] != nil && typed["demo.pageScripts.hint"] == nil)
        editor.agentChat.follow(AgentTurn.Link(panel: "contextDemo", label: "Open Context Demo", target: nil, source: "webPage"), in: shell)
        #expect(!session.suggestsPageScripts)
    }
}
#endif

#if DEBUG
import AppKit
import ImageIO
import Testing
import UniformTypeIdentifiers
import VoxClipCore
@testable import VoxClipMedia
@testable import VoxClip

/// Following the chat's Open Context Demo link (spec/agent-chat-proposals.md, "Open Context Demo"): the panel opens with the
/// address, position and length set, mapped from the clip's clock to the full edited narration as the panel maps the playhead,
/// and nothing loads, records or asks for permission until the creator presses the panel's own buttons.
@MainActor
@Suite("Open Context Demo from the chat", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"] != nil), .offlineFixtures)
struct ContextDemoChatLinkTests {
    /// interview-take with a clip that starts late in the take (w4, 2.6 s in) and a cut before it (w2, "um,").
    private func editor() async throws -> (EditorModel, ContextDemoSession, ContextDemoRecordingProbe, ContextDemoPermissionProbe) {
        _ = NSApplication.shared
        let app = AppModel()
        let fixture = try SharedResources.locate().root.appendingPathComponent("fixtures/projects/interview-take.voxclip")
        var project = try JSONProjectStore.decode(Data(contentsOf: fixture))
        #expect(project.edits.cutWordIds.contains("w2"))
        project.edits.clips = [ClipRange(id: "late", startWordId: "w4", endWordId: "w9", origin: .manual)]
        await app.shell.attachForTesting(VoxClipDocument(project: project, demo: true), selection: .fullTake)
        let model = try #require(app.shell.editor)
        model.mediaResolved = true
        model.refresh()
        try FileManager.default.createDirectory(at: model.app.locations.root, withIntermediateDirectories: true)
        let backend = ContextDemoRecordingProbe(), permissions = ContextDemoPermissionProbe()
        let session = ContextDemoSession(model: model, backend: backend, permissions: permissions)
        model.contextDemoSession = session
        return (model, session, backend, permissions)
    }

    private func eventually(_ session: ContextDemoSession, _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while !condition(), ContinuousClock.now < deadline, session.phase != .failed, session.phase != .stale {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition(), "\(session.phase): \(session.message ?? "no message")")
    }

    private func picture(at url: URL) throws {
        let context = try #require(CGContext(data: nil, width: 320, height: 180, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.1, green: 0.4, blue: 0.9, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(destination))
    }

    @Test func theLinkFillsInThePanelOnTheFullNarrationAndNothingLoadsOrRecords() async throws {
        let (model, session, backend, permissions) = try await editor()
        defer { model.close() }
        let address = "https://example.com/startups/revenue"
        let link = AgentTurn.Link(panel: "contextDemo", label: "Open Context Demo", target: "late", url: address, start: 0.25, end: 1.75)
        model.agentChat.follow(link, in: model.app.shell)
        #expect(model.contextDemoSession === session)
        #expect(session.startingPoint == .webPage && session.urlText == address)
        #expect(session.chatRange == .init(clipID: "late", start: 0.25, end: 1.75))
        #expect(session.captureSeconds == 2)
        // Only the draft changed: no page loaded, nothing reviewed or recorded, no permission asked.
        #expect(session.phase == .choosing && session.request == nil && session.recordedAsset == nil)
        #expect(backend.prepared.isEmpty && backend.started.isEmpty && permissions.requests.isEmpty)
        #expect(model.contextDemoDocument == nil)

        let scoped = try RenderCallerInputs.timeline(project: model.project, clipID: "late")
        let full = try RenderCallerInputs.timeline(project: model.project)
        let expected = full.mapTime(scoped.sourceTime(0.25))
        #expect(expected > 1, "the clip starts late in the narration")
        #expect(expected < scoped.sourceTime(0.25) - 0.1, "the cut before the clip is gone from the narration")
        let rate = full.sampleRate

        // Review uses the chat's position, not wherever the playhead is now.
        model.playhead = 0
        session.review()
        try await eventually(session) { session.phase == .ready }
        #expect(abs(session.editedStart - expected) <= 1 / rate)
        session.start()
        try await eventually(session) { session.phase == .result }
        #expect(abs(session.trimEnd - 1.5) <= 2 / rate)

        // A picture link opens on Image file, and the chosen picture lands at the same position for the same length.
        let pictureLink = AgentTurn.Link(panel: "contextDemo", label: "Open Context Demo", target: "late", start: 0.25, end: 1.75,
                                         source: "picture")
        model.agentChat.follow(pictureLink, in: model.app.shell)
        #expect(session.startingPoint == .picture && session.recordedAsset == nil)
        let file = model.app.locations.root.appendingPathComponent("chart-\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try picture(at: file)
        session.choosePicture(file)
        try await eventually(session) { session.phase != .preparing }
        try #require(session.phase == .result, "\(session.message ?? "")")
        #expect(abs(session.editedStart - expected) <= 1 / rate)
        #expect(abs(session.trimEnd - 1.5) <= 2 / rate)
        #expect(permissions.requests.isEmpty && backend.prepared.count == 1)

        // A duration the creator picks replaces the chat's length; the position stays.
        session.setCaptureSeconds(3)
        #expect(session.chatRange?.end == nil && session.chatRange?.start == 0.25)
        #expect(abs(session.trimEnd - 3) <= 1 / rate)
    }
}
#endif

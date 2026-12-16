#if DEBUG
import Foundation
import Testing
@testable import VoxClip
@testable import VoxClipCore

@MainActor struct AgentChatSceneTests {
    @Test func sceneProposalsAreValidWithoutCapturingWindows() throws {
        let scenes = try DebugAgentChatScenes.scenes(root: SharedResources.locate().root)
        try #require(scenes.map(\.name) == (1...6).map { "chat-frame-\($0)" })
        #expect(scenes.map(\.width) == [1440, 1440, 1440, 1440, 1440, 960])
        #expect(scenes[1].steps == .show)
        #expect(scenes[5].steps == .hideSuccessful)
        let frames = scenes.map(\.project)
        #expect(frames[0].agentThread == nil)
        #expect(frames[1].edits.clips.first?.parts?.count == 5)
        #expect(frames[1].agentThread?.turns.first?.steps.count == 6)
        #expect(frames[2].agentThread?.turns.first?.events.contains { $0.undoName == "Trim part" } == true)
        #expect(frames[3].music.first?.source == .library)
        #expect(frames[3].agentThread?.turns.last?.offers.first?.quoteUSD == "0.40")
        #expect(frames[3].agentThread?.turns.last?.changes.contains { $0.label == "Warm look" && $0.state == .undone } == true)
        #expect(frames[4].agentThread?.turns.last?.check?.ok == true)
        #expect(frames[5].agentThread == frames[4].agentThread)
    }

    /// #135: the shared queue cases stay, and Chat does not draw a waiting request twice.
    @Test func queueCasesStayTheSharedActivityContract() throws {
        let root = try SharedResources.locate().root
        let cases = try String(contentsOf: root.appendingPathComponent("fixtures/agent-chat/queue-cases.json"), encoding: .utf8)
        #expect(cases.contains("same clip runs in order"))
        #expect(cases.contains("upNext"))
        let app = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let view = try String(contentsOf: app.appendingPathComponent("Sources/VoxClip/AgentChatView.swift"), encoding: .utf8)
        #expect(!view.contains("ForEach(chat.queuedBubbles)"))
        #expect(view.contains("accessibilityHidden(true)"))
        let inbox = try String(contentsOf: app.appendingPathComponent("Sources/VoxClip/AgentReviewInbox.swift"), encoding: .utf8)
        #expect(inbox.contains("AgentActivityRows(chat: chat"))
    }
}
#endif

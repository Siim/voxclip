#if DEBUG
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
}
#endif

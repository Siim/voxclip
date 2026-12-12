import Foundation
import Testing
@testable import VoxClipCore

/// Agent chat with a local Ollama or LM Studio server (issue #139). The real `HTTPConnector` gate runs over a stubbed
/// transport: no sockets, keychain or network.
@Suite(.serialized, .httpStubs, .timeLimit(.minutes(1)), .offlineFixtures) @MainActor
struct AgentChatLocalServerTests {
    struct Server: Sendable, CustomTestStringConvertible {
        let id: ConnectorID
        let base: String
        var testDescription: String { "\(id.rawValue) at \(base)" }
    }

    /// Loopback servers, and hosts that only look local. The Core send gate goes by connector type, as preflight does, so
    /// no host needs key approval. Mac Chat itself offers only loopback servers; that restriction lives in the app.
    nonisolated static let servers: [Server] = [
        .init(id: .ollama, base: "http://127.0.0.1:11434"),
        .init(id: .ollama, base: "http://localhost:11434"),
        .init(id: .lmstudio, base: "http://[::1]:1234"),
        .init(id: .lmstudio, base: "http://localhost:1234"),
        .init(id: .ollama, base: "http://localhost.example.com:11434"),
        .init(id: .lmstudio, base: "http://192.168.1.20:1234"),
    ]

    @Test(arguments: servers)
    func ordinaryChatToAReadyLocalModelSendsWithoutKeyApproval(_ server: Server) async throws {
        let say = "Trimmed the opening pause."
        let reply = #"{"say":"\#(say)","calls":[],"done":true}"#
        let harness = try HTTPHarness(server.id, replies: Self.readyToSend(server.id) + [HTTPFixtures.success(server.id, text: reply)],
                                      key: nil, baseURL: URL(string: server.base))
        defer { harness.finish() }
        let session = try AgentChatSession(project: Self.syntheticProject(), shared: SharedResources.locate(),
                                           connector: harness.connector, model: "local-chat")

        await session.send(.init(text: "Tighten the opening"))

        #expect(session.status == .finished)
        let turn = try #require(session.project.agentThread?.turns.last)
        #expect(turn.state == .kept)
        #expect(turn.summary.contains(say))
        #expect(!session.hasKeyApproval(for: server.id))
        let chat = try #require(HTTPStubProtocol.requests.last)
        #expect(chat.request.url?.host() == URL(string: server.base)?.host())
        #expect(chat.request.url?.path.hasSuffix(server.id == .ollama ? "/api/chat" : "/chat/completions") == true)
    }

    @Test(arguments: [(ConnectorID.ollama, ""), (.lmstudio, " ")])
    func readyLocalServerWithNoSelectedModelRefusesBeforeAnyChatRequest(_ id: ConnectorID, model: String) async throws {
        let harness = try HTTPHarness(id, replies: Self.readyStatus(id), key: nil)
        defer { harness.finish() }
        let session = try AgentChatSession(project: Self.syntheticProject(), shared: SharedResources.locate(),
                                           connector: harness.connector, model: model)

        await session.send(.init(text: "Tighten the opening"))

        #expect(session.status == .unavailable(.noModels))
        #expect(session.project.agentThread?.turns.isEmpty ?? true)
        #expect(!HTTPStubProtocol.requests.contains { $0.request.httpMethod == "POST" && $0.request.url?.path.contains("chat") == true })
        #expect(AgentChatSession.chatAvailability(.ready, connector: id, model: model) == .noModels)
        #expect(AgentChatSession.chatAvailability(.ready, connector: id, model: "local-chat") == .ready)
        #expect(AgentChatSession.chatAvailability(.notRunning(url: "http://127.0.0.1:1234"), connector: id, model: model)
                == .notRunning(url: "http://127.0.0.1:1234"))
    }

    @Test(arguments: [ConnectorID.anthropic, .openai])
    func billedRemoteKeyStillNeedsApprovalAtTheGate(_ id: ConnectorID) async throws {
        let refused = try HTTPHarness(id, replies: [])
        var request = try refused.catalog.connectionTest(for: id)
        request.feature = .agentChat
        await #expect(throws: LLMError.unavailable(reason: "Approve the API key before sending an agent chat request.")) {
            _ = try await refused.connector.send(request, model: refused.model)
        }
        #expect(HTTPStubProtocol.requests.isEmpty)
        refused.finish()

        let approved = try HTTPHarness(id, replies: [HTTPFixtures.success(id)])
        defer { approved.finish() }
        request.agentChatKeyApproved = true
        _ = try await approved.connector.send(request, model: approved.model)
        #expect(HTTPStubProtocol.requests.count == 1)
    }

    /// The replies a ready local server gives its status check: one listed chat model.
    static func readyStatus(_ id: ConnectorID) throws -> [HTTPReply] {
        id == .ollama
            ? [.json(#"{"version":"test"}"#), .json(#"{"models":[{"name":"local-chat"}]}"#)] + (try HTTPFixtures.localDetails(.ollama))
            : [.json(#"{"data":[{"id":"local-chat"}]}"#), .json(#"{"data":[{"id":"local-chat"}]}"#)]
    }

    /// The status check, then the model details a send reads first (LM Studio reads them at send time).
    static func readyToSend(_ id: ConnectorID) throws -> [HTTPReply] {
        try readyStatus(id) + (id == .lmstudio ? HTTPFixtures.localDetails(.lmstudio) : [])
    }

    static func syntheticProject() throws -> Project {
        var project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        for index in project.transcript?.words.indices ?? 0..<0 { project.transcript?.words[index].text = "moon" }
        return project
    }
}

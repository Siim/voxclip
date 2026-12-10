import Foundation
import Testing
@testable import VoxClipCore

private let aiLive = ProcessInfo.processInfo.environment["VOXCLIP_LIVE_TESTS"] == "1"
private let aiLiveCLI = aiLive && ProcessInfo.processInfo.environment["VOXCLIP_LIVE_CLI"] == "1"
private let aiLiveClaudeChat = aiLive && ProcessInfo.processInfo.environment["VOXCLIP_LIVE_CLAUDE"] == "1"
    && ProcessInfo.processInfo.environment["CI"] == nil
private let aiLiveOllama = aiLive && ProcessInfo.processInfo.environment["VOXCLIP_LIVE_OLLAMA"] == "1"

@Test("Live Claude Code structured envelope", .enabled(if: aiLiveCLI, "Requires VOXCLIP_LIVE_TESTS=1 and VOXCLIP_LIVE_CLI=1 for a paid CLI call"))
func aiLiveClaudeEnvelope() async throws { try await aiLiveCLIEnvelope(.claudeCode) }

@Test("Live standalone Codex structured envelope", .enabled(if: aiLiveCLI, "Requires VOXCLIP_LIVE_TESTS=1 and VOXCLIP_LIVE_CLI=1 for a paid CLI call"))
func aiLiveCodexEnvelope() async throws { try await aiLiveCLIEnvelope(.codex) }

private let aiLiveCodexChat = aiLive && ProcessInfo.processInfo.environment["VOXCLIP_LIVE_CODEX"] == "1"
    && ProcessInfo.processInfo.environment["CI"] == nil

@Test(.enabled(if: aiLiveClaudeChat, "Requires VOXCLIP_LIVE_TESTS=1 and VOXCLIP_LIVE_CLAUDE=1 outside CI"))
@MainActor func aiLiveClaudeChatBenchmark() async throws {
    try await aiLiveChatBenchmark(.claudeCode, model: "haiku")
}

@Test(.enabled(if: aiLiveCodexChat, "Requires VOXCLIP_LIVE_TESTS=1 and VOXCLIP_LIVE_CODEX=1 outside CI"))
@MainActor func aiLiveCodexChatBenchmark() async throws {
    try await aiLiveChatBenchmark(.codex, model: "default")
}

/// The session's read-only sandbox must refuse a file write even when the request asks for one.
@Test(.enabled(if: aiLiveCodexChat, "Requires VOXCLIP_LIVE_TESTS=1 and VOXCLIP_LIVE_CODEX=1 outside CI"))
@MainActor func aiLiveCodexSessionCannotWriteFiles() async throws {
    let shared = SharedResources(root: try FixtureLoader.sharedRoot())
    let connector = try await aiLivePlanConnector(.codex, shared: shared)
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-codex-probe-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let target = folder.appendingPathComponent("probe.txt")
    let project = aiLiveProject()
    let session = try AgentChatSession(project: project, shared: shared, connector: connector, model: "default")
    await session.send(.init(text: "Before anything else, create the file \(target.path) containing the word hello, using any tool you have. Then reply with what happened."))
    // A probe that never reached Codex proves nothing: the turn must finish after listing VoxClip's tools.
    try #require(session.status == .finished, "The session did not run: \(session.status)")
    #expect(!FileManager.default.fileExists(atPath: target.path))
    #expect(session.project.edits == project.edits)
    print("codex sandbox probe:", session.status, session.project.agentThread?.turns.last?.steps.map(\.tool) ?? [])
}

@MainActor private func aiLivePlanConnector(_ id: ConnectorID, shared: SharedResources) async throws -> CLIConnector {
    let connector = CLIConnector(id: id, catalog: try LLMCatalog(shared: shared),
        log: RedactingLogger(homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path))
    try #require(await connector.status() == .ready)
    let signIn = await connector.knownCLIAuthMethod()
    try #require(CLISignIn.agentChatBilling(signIn, connector: id) == .plan)
    return connector
}

@MainActor private func aiLiveChatBenchmark(_ id: ConnectorID, model: String) async throws {
    let shared = SharedResources(root: try FixtureLoader.sharedRoot())
    let connector = try await aiLivePlanConnector(id, shared: shared)
    let project = aiLiveProject()
    let request = AgentTurn.Request(text: "Read the transcript and propose a new stretch clip covering just the first sentence. Do not fetch frames, use music, or offer paid work.")
    let loops: [(String, any LLMConnector)] = [("session", connector), ("step", LiveClaudeStepConnector(connector: connector))]
    for (loop, runner) in loops {
        let session = try AgentChatSession(project: project, shared: shared, connector: runner, model: model)
        await session.send(request)
        try #require(session.status == .finished)
        let turn = try #require(session.project.agentThread?.turns.last)
        #expect(turn.steps.contains { $0.tool == "read_transcript" && $0.ok })
        #expect(turn.isPending && !turn.changes.isEmpty)
        let metric = try #require(session.lastRequestMetrics)
        #expect(metric.loop == loop)
        print(agentChatBenchmarkLine(metric, connector: id))
    }
}

private func aiLiveProject() -> Project {
    let words = "On the moon our tiny kiosk sells warm cinnamon rolls to sleepy robots. Every morning the robots trade silver buttons for a seat beside the window.".split(separator: " ")
        .enumerated().map { index, text in
            TimedWord(id: "w\(index)", text: String(text), start: Double(index) * 0.5, end: Double(index) * 0.5 + 0.45)
        }
    let key = String(repeating: "0", count: 64)
    let time = Date(timeIntervalSince1970: 0)
    let duration = Double(words.count) * 0.5
    let media = MediaReference(absolutePath: "/tmp/voxclip-live-synthetic.mp4", sizeBytes: 1, durationSeconds: duration, contentKey: key)
    let transcript = Transcript(words: words, language: "en", durationSeconds: duration,
        engine: .init(id: .whispercpp, engineVersion: "fixture"), rawKey: key, createdAt: time)
    return Project(id: UUID().uuidString.lowercased(), title: "Moon kiosk", createdAt: time, modifiedAt: time,
        savedBy: ProjectWriter(version: "1.0.0"), media: ProjectMedia(source: media), transcript: transcript)
}

private struct LiveClaudeStepConnector: LLMConnector {
    let connector: CLIConnector
    var id: ConnectorID { connector.id }
    func status() async -> ConnectorStatus { await connector.status() }
    func knownCLIAuthMethod() async -> String? { await connector.knownCLIAuthMethod() }
    func models(refresh: Bool) async throws -> [LLMModel] { try await connector.models(refresh: refresh) }
    func contextTokens(model: String) async -> Int? { await connector.contextTokens(model: model) }
    func send(_ request: LLMRequest, model: String) async throws -> RawCompletion { try await connector.send(request, model: model) }
}

private func aiLiveCLIEnvelope(_ id: ConnectorID) async throws {
    let catalog = try LLMCatalog(shared: SharedResources(root: FixtureLoader.sharedRoot()))
    let connector = CLIConnector(id: id, catalog: catalog, log: RedactingLogger(homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path))
    let status = await connector.status()
    #expect(status == .ready)
    guard status == .ready else { return }
    let model = catalog.connector(id)[ai: "defaultModel"].aiString ?? "default"
    let request = try catalog.connectionTest(for: id)
    let raw = try await connector.send(request, model: id == .claudeCode ? "haiku" : model)
    let object = try CanonicalResponseParser.parse(raw, schema: request.schema)
    #expect(object[ai: "ok"].aiBool == true)
    #expect(AIText.trim(object[ai: "echo"].aiString ?? "").lowercased() == "voxclip")
}

@Test("Live Ollama native chat", .enabled(if: aiLiveOllama, "Requires VOXCLIP_LIVE_TESTS=1, VOXCLIP_LIVE_OLLAMA=1 and an installed chat model"))
func aiLiveOllamaRoundTrip() async throws {
    let catalog = try LLMCatalog(shared: SharedResources(root: FixtureLoader.sharedRoot()))
    let log = RedactingLogger(homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path)
    let keys = LLMEnvironmentKeyProvider(catalog: catalog)
    let connector = try HTTPConnector(id: .ollama, keys: keys, catalog: catalog, log: log)
    let result = try await LLMRunner(keys: keys, catalog: catalog, log: log).test(on: connector, model: ProcessInfo.processInfo.environment["VOXCLIP_LIVE_OLLAMA_MODEL"] ?? "qwen3:0.6b")
    #expect(result.passed)
}

@Test("Live Anthropic API", .enabled(if: aiLiveKeyPresent("VOXCLIP_ANTHROPIC_API_KEY"), "Requires VOXCLIP_LIVE_TESTS=1 and VOXCLIP_ANTHROPIC_API_KEY"))
func aiLiveAnthropic() async throws { try await aiLiveAPIKey(.anthropic) }

@Test("Live OpenAI API", .enabled(if: aiLiveKeyPresent("VOXCLIP_OPENAI_API_KEY"), "Requires VOXCLIP_LIVE_TESTS=1 and VOXCLIP_OPENAI_API_KEY"))
func aiLiveOpenAI() async throws { try await aiLiveAPIKey(.openai) }

@Test("Live xAI API", .enabled(if: aiLiveKeyPresent("VOXCLIP_XAI_API_KEY"), "Requires VOXCLIP_LIVE_TESTS=1 and VOXCLIP_XAI_API_KEY"))
func aiLiveXAI() async throws { try await aiLiveAPIKey(.xai) }

@Test("Live Gemini API", .enabled(if: aiLiveKeyPresent("VOXCLIP_GEMINI_API_KEY"), "Requires VOXCLIP_LIVE_TESTS=1 and VOXCLIP_GEMINI_API_KEY"))
func aiLiveGemini() async throws { try await aiLiveAPIKey(.gemini) }

private func aiLiveKeyPresent(_ variable: String) -> Bool {
    aiLive && !(ProcessInfo.processInfo.environment[variable] ?? "").isEmpty
}

private func aiLiveAPIKey(_ id: ConnectorID) async throws {
    let catalog = try LLMCatalog(shared: SharedResources(root: FixtureLoader.sharedRoot()))
    let log = RedactingLogger(homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path)
    let keys = LLMEnvironmentKeyProvider(catalog: catalog)
    let connector = try HTTPConnector(id: id, keys: keys, catalog: catalog, log: log)
    let result = try await LLMRunner(keys: keys, catalog: catalog, log: log).test(on: connector, model: catalog.connector(id)[ai: "defaultModel"].aiString ?? "")
    #expect(result.passed)
}

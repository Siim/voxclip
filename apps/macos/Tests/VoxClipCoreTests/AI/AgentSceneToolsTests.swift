import CryptoKit
import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// Scene plan package 5, step 1: the guide is a tool, one switch keeps the scene and music tools out of every list, prompt
/// and schema while it is off, and their argument rules are the shared cases Windows checks too.
@Suite(.offlineFixtures) struct AgentSceneToolsTests {
    struct Cases: Decodable {
        struct Fill: Decodable { let pointer: String; let letter: String; let count: Int }
        struct Case: Decodable { let name: String; let tool: String; let arguments: JSONValue; let fill: [Fill]?; let refusal: String? }
        let windows: String
        let unknownWhenOff: String
        let cases: [Case]
    }

    nonisolated static let cases = try! FixtureLoader.decode(Cases.self, at: "fixtures/agent-chat/scene-tool-cases.json")

    static func sha(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }

    /// Sections 1 to 10 of doc/spec/scenes.md, the page contract: the paragraph before section 1, then the sections.
    static func contract() throws -> String {
        let shared = try SharedResources.locate()
        let url = shared.root.deletingLastPathComponent().appendingPathComponent("doc/spec/scenes.md")
        let spec = try String(contentsOf: url, encoding: .utf8)
        let first = try #require(spec.range(of: "\n## 1. "))
        let head = String(spec[..<first.lowerBound]).replacingOccurrences(of: "\n+$", with: "", options: .regularExpression)
        let intro = try #require(head.components(separatedBy: "\n\n").last)
        let rest = spec[spec.index(after: first.lowerBound)...]
        let end = try #require(rest.range(of: "\n## 11. "))
        let body = String(rest[..<end.lowerBound]).replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        return intro + "\n\n" + body
    }

    /// `value` with `text` at `pointer`, so the fixture file needn't hold the long texts.
    static func filled(_ value: JSONValue, _ pointer: String, _ text: String) throws -> JSONValue {
        let parts = pointer.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
            .map { $0.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~") }
        func set(_ node: JSONValue, _ path: ArraySlice<String>) throws -> JSONValue {
            guard let key = path.first else { return .string(text) }
            switch node {
            case .object(var fields):
                fields[key] = try set(try #require(fields[key]), path.dropFirst())
                return .object(fields)
            case .array(var items):
                let index = try #require(Int(key))
                items[index] = try set(items[index], path.dropFirst())
                return .array(items)
            default:
                throw HarnessError.invalid("No such place: \(pointer)")
            }
        }
        return try set(value, parts[...])
    }

    static func arguments(_ test: Cases.Case) throws -> JSONValue {
        try (test.fill ?? []).reduce(test.arguments) { try filled($0, $1.pointer, String(repeating: $1.letter, count: $1.count)) }
    }

    static func names(_ list: String) throws -> [String] {
        try JSONDecoder().decode(JSONValue.self, from: Data(list.utf8)).aiArray.compactMap { $0[ai: "name"].aiString }
    }

    /// Decision 1: the guide holds the page contract, sections 1 to 10 of doc/spec/scenes.md, word for word, after the
    /// director's rules, which fit on one page (decision 8).
    @Test func guideHoldsThePageContractWordForWord() throws {
        let shared = try SharedResources.locate()
        let guide = try SceneGuide.text(shared: shared)
        let parts = guide.components(separatedBy: "\n\n# Page contract\n\n")
        try #require(parts.count == 2)
        #expect(parts[1] == (try Self.contract()) + "\n")
        #expect(parts[0].hasPrefix("# Director's rules\n"))
        #expect(parts[0].utf8.count <= 3_000)
        let answer = try SceneTools.guide(arguments: .object([:]), shared: shared)
        #expect(answer == .object(["guide": .string(guide)]))
    }

    /// Decision 10: with the switch off, the prompt, both tool lists and the tools Claude Code may call are what they were
    /// before package 5, byte for byte (the hashes were taken on the code before it).
    @Test func switchOffKeepsThePromptAndToolsAsBefore() throws {
        let shared = try SharedResources.locate()
        #expect(!AgentScenes.enabled)
        let prompt = try AgentChatPrompt(shared: shared)
        #expect(prompt.version == 14)
        let mcp = AgentChatPrompt.text(.array(try HarnessTool.mcpDefinitions(shared: shared)))
        #expect(Self.sha(prompt.system) == "1332b77eae9bfad8260a7fc7bc42cb7b336040718785fdec0be40dc57e910c26")
        #expect(Self.sha(prompt.harnessSystem) == "e45c354d5d2207ab015e266cd3daa289ce53a2bcd462ab6400f2e1376082c326")
        #expect(Self.sha(prompt.tools) == "b92e540ed9463cee33b5b4108c5b2539a2bd41d0abbfc26268a16631a2b19377")
        // Taken on step 1's code with the switch off, whose path to this list is the code before it.
        #expect(Self.sha(mcp) == "661ed06907a56ffc39bea7a3f3d3d2d0269e8bc35318e4f430aaf6447ae13fba")
        #expect(CLIConnector.allowedHarnessTools(scenes: false) == HarnessTool.allCases.map { "mcp__voxclip__\($0.rawValue)" }.joined(separator: ","))
        for name in SceneTool.allCases.map(\.rawValue) {
            #expect(![prompt.system, prompt.harnessSystem, prompt.tools].contains { $0.contains(name) }, "\(name)")
        }
    }

    /// Decision 10: on, the tools follow the harness tools in every list, the prompt says in two sentences when to ask for
    /// the guide, and the prompt is version 15.
    @Test func switchOnListsTheToolsAndVersion15() throws {
        let shared = try SharedResources.locate()
        let off = try AgentChatPrompt(shared: shared)
        let on = try AgentChatPrompt(shared: shared, scenes: true)
        let raw = try FixtureLoader.decode(JSONValue.self, at: "prompts/agent-chat.json")
        let sentences = try #require(raw[ai: "scenes"][ai: "system"].aiString)
        #expect(raw[ai: "scenes"][ai: "promptVersion"] == .number(15))
        #expect(sentences.split(separator: ".").count == 2 && sentences.hasSuffix("."))
        #expect(on.version == 15)
        #expect(on.system == off.system + "\n\n" + sentences)
        #expect(on.harnessSystem == on.system + String(off.harnessSystem.dropFirst(off.system.count)))
        let expected = HarnessTool.allCases.map(\.rawValue) + SceneTool.allCases.map(\.rawValue)
        #expect(try Self.names(on.tools) == expected)
        #expect(try HarnessTool.mcpDefinitions(shared: shared, scenes: true).compactMap { $0[ai: "name"].aiString } == expected)
        #expect(CLIConnector.allowedHarnessTools(scenes: true) == expected.map { "mcp__voxclip__\($0)" }.joined(separator: ","))
        #expect(try SceneTool.definitions(shared: shared).compactMap { $0[ai: "name"].aiString } == SceneTool.allCases.map(\.rawValue))
    }

    /// Decisions 2 to 7 and 11: every argument rule of the scene and music tools, as both apps check them.
    @Test func argumentsFollowTheSharedCases() throws {
        let cases = Self.cases
        #expect(Set(cases.cases.map(\.tool)) == Set(SceneTool.allCases.map(\.rawValue)))
        for test in cases.cases {
            let tool = try #require(SceneTool(rawValue: test.tool), "\(test.name)")
            let arguments = try Self.arguments(test)
            do {
                try SceneToolArguments.check(tool, arguments)
                #expect(test.refusal == nil, "\(test.name): accepted")
            } catch {
                #expect((error as? LocalizedError)?.errorDescription == test.refusal, "\(test.name)")
            }
        }
    }
}

/// The chat's own calls: off, a scene tool is an unknown tool as before; on, the guide comes back as data.
@Suite(.offlineFixtures) @MainActor struct AgentSceneGuideCallTests {
    static func ask(scenes: Bool, connector id: ConnectorID = .claudeCode) async throws -> [LLMRequest] {
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/scenes/v11-project.voxclip"))
        let replies: [JSONValue] = [
            .object(["say": .string("Reading the guide."), "calls": .array([.object(["tool": .string("scene_guide"), "args": .object([:])])]),
                     "done": .bool(false)]),
            .object(["say": .string("Done."), "calls": .array([]), "done": .bool(true)])
        ]
        let connector = ScriptedConnector(id: id, replies: replies)
        try await AgentScenes.$override.withValue(scenes) {
            let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
            session.context = .init(clipID: "clip-two")
            await session.send(.init(text: "Put the number behind me."))
            if case .approvalRequired(let approval) = session.status {
                await session.respond(to: approval, allow: true)
                await session.waitUntilIdle()
            }
        }
        return await connector.requests
    }

    @Test func offTheGuideIsAnUnknownTool() async throws {
        let requests = try await Self.ask(scenes: false)
        try #require(requests.count == 2)
        let refusal = AgentSceneToolsTests.cases.unknownWhenOff.replacingOccurrences(of: "{tool}", with: "scene_guide")
        #expect(requests[1].instruction.contains(refusal))
        #expect(!requests[0].system.contains("scene_guide") && !requests[0].instruction.contains("scene_guide"))
    }

    /// On a connector that bills by the token nothing asks the creator about a long directing run's cost yet (package 7
    /// will): the tools aren't listed, the prompt is the one with the switch off, and the guide answers in words.
    @Test func onAnAPIKeyTheToolsAreNotListed() async throws {
        let requests = try await Self.ask(scenes: true, connector: .anthropic)
        try #require(requests.count == 2)
        let off = try AgentChatPrompt(shared: SharedResources.locate())
        #expect(requests[0].system == off.system)
        #expect(!requests[0].instruction.contains("scene_guide"))
        #expect(requests[1].instruction.contains(AgentScenes.notListedRefusal))
    }

    /// Step 6: a local model's requests carry the whole run every step, the 15 KB guide and every page again, so only
    /// connections that keep the conversation (Claude Code, Codex) list the tools; there each thing is sent once.
    @Test(arguments: [ConnectorID.ollama, .lmstudio])
    func onALocalServerTheToolsAreNotListed(_ id: ConnectorID) async throws {
        let requests = try await Self.ask(scenes: true, connector: id)
        try #require(requests.count == 2)
        let off = try AgentChatPrompt(shared: SharedResources.locate())
        #expect(requests[0].system == off.system)
        #expect(!requests[0].instruction.contains("scene_guide"))
        #expect(requests[1].instruction.contains(AgentScenes.notListedRefusal))
        #expect(AgentScenes.notListedRefusal == "Graphics need Claude Code or Codex for now.")
    }

    @Test func onTheGuideComesBackAsData() async throws {
        let requests = try await Self.ask(scenes: true)
        try #require(requests.count == 2)
        let guide = try SceneGuide.text(shared: SharedResources.locate())
        #expect(requests[0].system.contains("scene_guide"))
        #expect(requests[1].instruction.contains(AgentChatPrompt.text(.string(guide))))
        #expect(!requests[1].instruction.contains("Unknown tool"))
    }
}

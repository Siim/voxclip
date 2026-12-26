import Foundation
import Testing
@testable import VoxClipCore

@Suite(.offlineFixtures) @MainActor struct HarnessHTTPTests {
    /// Claude Code drops a server's whole tool list when one input schema's root is not an object (Claude Code 2.1.341
    /// saw no VoxClip tools at all while propose_timeline's schema root was a bare oneOf).
    @Test func everyLiveToolSchemaIsOneRootObject() throws {
        let tools = try HarnessTool.mcpDefinitions(shared: SharedResources.locate())
        #expect(tools.count == HarnessTool.allCases.count)
        for tool in tools {
            let schema = tool[ai: "inputSchema"]
            #expect(schema[ai: "type"].aiString == "object", "\(tool[ai: "name"].aiString ?? "?")")
            for combinator in ["oneOf", "anyOf", "allOf"] { #expect(schema[ai: combinator] == .null, "\(tool[ai: "name"].aiString ?? "?") \(combinator)") }
        }
        let proposal = try #require(tools.first { $0[ai: "name"].aiString == "propose_timeline" })
        #expect(proposal[ai: "inputSchema"][ai: "properties"][ai: "timelines"] != .null)
        #expect(proposal[ai: "inputSchema"][ai: "properties"][ai: "parts"] != .null)
    }

    @Test func authenticatedLiveToolsAndShutdown() async throws {
        let shared = try SharedResources.locate()
        let tools = try HarnessTool.agentDefinitions(shared: shared)
        let rpc = HarnessRPC(tools: tools, allowed: HarnessTool.allCases, instructions: "Read the open project.") { tool, arguments in
            guard tool == .readClips, arguments == .object([:]) else { throw HarnessError.invalid("Refused by fixture.") }
            return HarnessResult(["clips": .array([])])
        }
        let host = try await HarnessHTTP.start(rpc: rpc)
        defer { host.stop() }
        func send(_ method: String, _ params: String = "{}", secret: String? = nil) async throws -> (Int, JSONValue) {
            var request = URLRequest(url: host.url, timeoutInterval: 2)
            request.httpMethod = "POST"
            request.setValue("Bearer \(secret ?? host.secret)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            request.httpBody = Data("""
                {"jsonrpc":"2.0","id":1,"method":"\(method)","params":\(params)}
                """.utf8)
            let (body, response) = try await URLSession.shared.data(for: request)
            return (try #require(response as? HTTPURLResponse).statusCode,
                    (try? JSONDecoder().decode(JSONValue.self, from: body)) ?? .null)
        }
        #expect(try await send("initialize", secret: "incorrect").0 == 401)
        #expect(try await send("initialize", #"{"protocolVersion":"2025-11-25"}"#).0 == 200)
        let listed = try await send("tools/list").1[ai: "result"][ai: "tools"].aiArray
        #expect(Set(listed.compactMap { $0[ai: "name"].aiString }) == Set(HarnessTool.allCases.map(\.rawValue)))
        // Codex lists tools with a progress token in `_meta`; a real cursor still has no page to point at.
        #expect(try await send("tools/list", #"{"_meta":{"progressToken":0},"cursor":null}"#).1[ai: "result"][ai: "tools"].aiArray.count == listed.count)
        #expect(try await send("tools/list", #"{"cursor":"next"}"#).1[ai: "error"][ai: "code"] == .number(-32602))
        #expect(try await send("tools/list", #"{"_meta":5}"#).1[ai: "error"][ai: "code"] == .number(-32602))
        #expect(try await send("tools/list", #"{"_meta":{"progressToken":true}}"#).1[ai: "error"][ai: "code"] == .number(-32602))
        let call = try await send("tools/call", #"{"name":"read_clips"}"#).1[ai: "result"]
        #expect(call[ai: "structuredContent"][ai: "clips"] == .array([]))
        let refused = try await send("tools/call", #"{"name":"read_clips","arguments":{"project":"other"}}"#).1[ai: "result"]
        #expect(refused[ai: "isError"] == .bool(true))
        host.stop()
        await #expect(throws: URLError.self) { try await send("tools/list") }
    }

    /// Codex gives the model only an answer's `structuredContent` when it has one and drops every content block with it,
    /// pictures included (codex-rs `CallToolResult::as_function_call_output_payload`, `PreferStructured` by default). An
    /// answer with pictures carries its fields only in its JSON text, before the pictures; one without keeps both copies.
    @Test func anAnswerWithPicturesKeepsItsFieldsInItsTextOnly() async throws {
        let rpc = HarnessRPC(tools: [], allowed: HarnessTool.allCases, instructions: "Read the open project.") { tool, _ in
            guard tool == .readFrames else { return HarnessResult(["clips": .array([])]) }
            return HarnessResult(["frames": .array([.object(["actual": .number(1.5)])])], images: [.init(requested: 1.5, actual: 1.5, jpeg: "AAEC")])
        }
        func call(_ name: String) async throws -> JSONValue {
            let reply = await rpc.receive(Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"\#(name)"}}"#.utf8))
            return try #require(reply)[ai: "result"]
        }
        _ = await rpc.receive(Data(#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#.utf8))
        let look = try await call("read_frames")
        #expect(look.aiObject?["structuredContent"] == nil, "\(look)")
        let content = look[ai: "content"].aiArray
        try #require(content.count == 2, "\(look)")
        let text = try #require(content[0][ai: "text"].aiString)
        #expect(try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) == .object(["frames": .array([.object(["actual": .number(1.5)])])]))
        #expect(content[1] == .object(["type": .string("image"), "mimeType": .string("image/jpeg"), "data": .string("AAEC")]))
        let clips = try await call("read_clips")
        #expect(clips[ai: "structuredContent"] == .object(["clips": .array([])]))
        #expect(clips[ai: "content"].aiArray.first?[ai: "text"] == .string(#"{"clips":[]}"#))
    }
}

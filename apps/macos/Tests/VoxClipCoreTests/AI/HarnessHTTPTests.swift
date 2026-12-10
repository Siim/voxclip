import Foundation
import Testing
@testable import VoxClipCore

@Suite(.offlineFixtures) @MainActor struct HarnessHTTPTests {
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
        let call = try await send("tools/call", #"{"name":"read_clips"}"#).1[ai: "result"]
        #expect(call[ai: "structuredContent"][ai: "clips"] == .array([]))
        let refused = try await send("tools/call", #"{"name":"read_clips","arguments":{"project":"other"}}"#).1[ai: "result"]
        #expect(refused[ai: "isError"] == .bool(true))
        host.stop()
        await #expect(throws: URLError.self) { try await send("tools/list") }
    }
}

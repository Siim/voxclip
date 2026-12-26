import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// Scene plan package 5: the live endpoint takes a scene call of up to 2 MB while the scene switch is on, after the bearer
/// secret and without collecting more than that, and says in words when a call is larger. With the switch off it keeps its
/// 128 KB and its bare answer. Off the main actor, and each request may wait two minutes: on a slow runner under load the
/// endpoint answers late, never wrongly.
@Suite(.offlineFixtures) struct HarnessSceneLimitTests {
    static func send(_ host: HarnessHTTP, _ body: Data, secret: String? = nil) async throws -> (Int, JSONValue) {
        let bearer: String
        if let secret { bearer = secret } else { bearer = await host.secret }
        var request = URLRequest(url: await host.url, timeoutInterval: 120)
        request.httpMethod = "POST"
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (data, response) = try await URLSession.shared.data(for: request)
        return (try #require(response as? HTTPURLResponse).statusCode, (try? JSONDecoder().decode(JSONValue.self, from: data)) ?? .null)
    }

    /// `body` with `host` serving, which then stops, whatever `body` did.
    static func serving(_ host: HarnessHTTP, _ body: () async throws -> Void) async throws {
        do { try await body() } catch { await host.stop(); throw error }
        await host.stop()
    }

    static let head = Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"write_scene","arguments":{"text":""#.utf8)
    static let tail = Data(#""}}}"#.utf8)

    /// A tools/call of exactly `bytes` bytes.
    static func call(_ bytes: Int) -> Data {
        head + Data(repeating: UInt8(ascii: "a"), count: bytes - head.count - tail.count) + tail
    }

    static let initialize = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#.utf8)

    @Test func withTheSwitchOnAPageArrivesAndALargerCallHearsWhy() async throws {
        let rpc = HarnessRPC(tools: [], allowed: [], instructions: "Read the open project.", scenes: [.writeScene],
                             sceneDispatch: { _, arguments in HarnessResult(["length": .number(Double(arguments[ai: "text"].aiString?.utf8.count ?? 0))]) }) { _, _ in
            throw HarnessError.invalid("Refused by fixture.")
        }
        let host = try await HarnessHTTP.start(rpc: rpc, maximumBytes: SceneTools.maximumRequestBytes)
        try await Self.serving(host) {
            #expect(try await Self.send(host, Self.initialize).0 == 200)
            let page = try await Self.send(host, Self.call(1_500_000))
            #expect(page.0 == 200)
            #expect(page.1[ai: "result"][ai: "structuredContent"][ai: "length"].aiInt == 1_500_000 - Self.head.count - Self.tail.count)
            let over = try await Self.send(host, Self.call(SceneTools.maximumRequestBytes + 1))
            #expect(over.0 == 413)
            #expect(over.1[ai: "error"][ai: "message"] == .string(SceneTools.tooLarge))
            #expect(try await Self.send(host, Self.call(SceneTools.maximumRequestBytes + 1), secret: "incorrect").0 == 401)
        }
    }

    @Test func withTheSwitchOffTheLimitStays128KB() async throws {
        let rpc = HarnessRPC(tools: [], allowed: [], instructions: "Read the open project.") { _, _ in throw HarnessError.invalid("Refused by fixture.") }
        let host = try await HarnessHTTP.start(rpc: rpc)
        try await Self.serving(host) {
            #expect(try await Self.send(host, Self.initialize).0 == 200)
            let over = try await Self.send(host, Self.call(HarnessInbox.maximumBytes + 1))
            #expect(over.0 == 400 && over.1 == .null)
        }
    }
}

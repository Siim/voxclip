import Foundation
import Network
import Synchronization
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

    /// Whether a wait ran out (a class: the hosted Xcode 26 refuses a local Mutex captured by addTask).
    final class RanOut: Sendable { let value = Mutex(false) }

    /// Sends the head of a call whose body never comes, then waits up to `seconds` for the endpoint to answer or close.
    static func stalled(_ host: HarnessHTTP, waiting seconds: Double, sent: (@Sendable () async -> Void)? = nil) async -> Bool {
        let url = await host.url, secret = await host.secret
        let port = url.port ?? 0
        let head = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(secret)\r\n"
            + "Content-Type: application/json\r\nContent-Length: 100\r\n\r\n{\"jsonrpc\":"
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(port))!, using: .tcp)
        connection.start(queue: .global())
        await withCheckedContinuation { continuation in
            connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in continuation.resume() })
        }
        await sent?()
        let ranOut = RanOut()
        let ended = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await withCheckedContinuation { continuation in
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, done, error in
                        continuation.resume(returning: data != nil || done || error != nil)
                    }
                }
            }
            group.addTask {
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return false }
                ranOut.value.withLock { $0 = true }
                connection.cancel()
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        connection.cancel()
        return ended && !ranOut.value.withLock { $0 }
    }

    /// Review 5, cause 8 (finding 17): a call that stops halfway is closed once no new byte came for the endpoint's idle
    /// time (30 s in the app, a second here), so a stalled client never holds a place. Stop closes one still waiting.
    @Test func aCallThatStallsHalfwayIsClosed() async throws {
        let rpc = HarnessRPC(tools: [], allowed: [], instructions: "Read the open project.") { _, _ in throw HarnessError.invalid("Refused by fixture.") }
        let host = try await HarnessHTTP.start(rpc: rpc, idle: .seconds(1))
        try await Self.serving(host) {
            #expect(await Self.stalled(host, waiting: 30), "closed after a second without a new byte")
        }
        let waiting = try await HarnessHTTP.start(rpc: rpc)
        #expect(await Self.stalled(waiting, waiting: 30, sent: { await waiting.stop() }), "Stop closes it")
    }
}

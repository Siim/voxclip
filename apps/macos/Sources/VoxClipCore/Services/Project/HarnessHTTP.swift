import Foundation
import Network

struct HarnessConnection: Sendable, Equatable {
    let url: URL
    let secret: String
    /// Whether Claude Code may call the scene and music tools (the session's scene switch).
    var scenes = false

    var config: JSONValue {
        .object(["mcpServers": .object(["voxclip": .object([
            "type": .string("http"), "url": .string(url.absoluteString),
            "headers": .object(["Authorization": .string("Bearer \(secret)")])
        ])])])
    }
}

@MainActor final class HarnessHTTP {
    let url: URL
    let secret = UUID().uuidString + UUID().uuidString
    var connection: HarnessConnection { .init(url: url, secret: secret) }
    private let listener: NWListener
    private let rpc: HarnessRPC
    /// The largest body read: 128 KB, or the scene tools' 2 MB while they are listed.
    private let maximumBytes: Int
    /// How long a request may go without a new byte before its connection is closed (review 5, cause 8).
    private let idle: Duration
    private var connections: [UUID: NWConnection] = [:]
    private var stopped = false

    private init(listener: NWListener, port: NWEndpoint.Port, rpc: HarnessRPC, maximumBytes: Int, idle: Duration) {
        self.listener = listener
        self.rpc = rpc
        self.maximumBytes = maximumBytes
        self.idle = idle
        url = URL(string: "http://127.0.0.1:\(port.rawValue)/mcp")!
    }

    static func start(rpc: HarnessRPC, maximumBytes: Int = HarnessInbox.maximumBytes, idle: Duration = .seconds(30)) async throws -> HarnessHTTP {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let (ready, continuation) = AsyncThrowingStream<Void, Error>.makeStream()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: continuation.yield(()); continuation.finish()
            case .failed(let error): continuation.finish(throwing: error)
            case .cancelled: continuation.finish()
            default: break
            }
        }
        listener.newConnectionHandler = { $0.cancel() }
        listener.start(queue: .global(qos: .userInitiated))
        do {
            var iterator = ready.makeAsyncIterator()
            guard try await iterator.next() != nil, let port = listener.port else { throw LLMError.cancelled }
            try Task.checkCancellation()
            let host = HarnessHTTP(listener: listener, port: port, rpc: rpc, maximumBytes: maximumBytes, idle: idle)
            listener.newConnectionHandler = { [weak host] connection in
                Task { @MainActor in
                    guard let host else { connection.cancel(); return }
                    await host.serve(connection)
                }
            }
            return host
        } catch {
            listener.cancel()
            throw error
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        listener.cancel()
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
    }

    private func serve(_ connection: NWConnection) async {
        guard !stopped, connections.count < 16 else { connection.cancel(); return }
        let id = UUID()
        connections[id] = connection
        connection.start(queue: .global(qos: .userInitiated))
        defer { connections[id] = nil; connection.cancel() }
        let (status, body) = await response(to: connection)
        guard !stopped else { return }
        var wire = Data("HTTP/1.1 \(status)\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
        wire.append(body)
        await withCheckedContinuation { continuation in
            connection.send(content: wire, completion: .contentProcessed { _ in continuation.resume() })
        }
    }

    /// The answer to one request. While the scene tools are listed (calls of up to 2 MB), an answer that comes before the
    /// body was read (a wrong secret, host or path) first reads the rest of the body and drops it, up to 16 MB and never
    /// kept, as the 413 does: a client still sending a large body would otherwise never hear it and wait until its time-out.
    private func response(to connection: NWConnection) async -> (String, Data) {
        var unread: (have: Int, length: Int)?
        let answer = await answer(to: connection, unread: &unread)
        if let unread, maximumBytes > HarnessInbox.maximumBytes, unread.length <= Self.droppedBytes {
            var dropped = unread.have
            while dropped < unread.length, !stopped, let chunk = await Self.read(connection, idle: idle) { dropped += chunk.count }
        }
        return answer
    }

    /// `unread` is the body still on its way when the answer comes before it is read.
    private func answer(to connection: NWConnection, unread: inout (have: Int, length: Int)?) async -> (String, Data) {
        let separator = Data([13, 10, 13, 10])
        var buffer = Data()
        while buffer.range(of: separator) == nil {
            guard !stopped, let chunk = await Self.read(connection, idle: idle) else { return ("400 Bad Request", Data()) }
            buffer.append(chunk)
            if buffer.count > 16_384, (buffer.range(of: separator)?.lowerBound ?? buffer.count) > 16_384 {
                return ("431 Request Header Fields Too Large", Data())
            }
        }
        guard let boundary = buffer.range(of: separator), let header = String(data: buffer[..<boundary.lowerBound], encoding: .utf8) else {
            return ("400 Bad Request", Data())
        }
        let lines = header.components(separatedBy: "\r\n")
        var fields: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return ("400 Bad Request", Data()) }
            let name = line[..<colon].lowercased()
            guard fields[name] == nil else { return ("400 Bad Request", Data()) }
            fields[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if let length = fields["content-length"].flatMap(Int.init), length > 0 { unread = (buffer.count - boundary.upperBound, length) }
        guard fields["host"] == url.host.map({ "\($0):\(url.port!)" }), fields["origin"] == nil else {
            return ("403 Forbidden", Data())
        }
        guard fields["authorization"] == "Bearer \(secret)" else { return ("401 Unauthorized", Data()) }
        let request = lines[0].split(separator: " ")
        guard request.count == 3, request[2] == "HTTP/1.1" else { return ("400 Bad Request", Data()) }
        guard request[1] == "/mcp" else { return ("404 Not Found", Data()) }
        guard request[0] == "POST" else { return ("405 Method Not Allowed", Data()) }
        guard fields["content-type"]?.split(separator: ";").first?.lowercased() == "application/json",
              fields["transfer-encoding"] == nil, let contentLength = fields["content-length"].flatMap(Int.init), contentLength >= 1 else {
            return ("400 Bad Request", Data())
        }
        guard contentLength <= maximumBytes else {
            // While the scene tools are listed (scene plan package 5) a larger call hears why: its body is read and dropped,
            // up to 16 MB and never kept, so the answer arrives. Otherwise the bare answer stays as it was.
            guard maximumBytes > HarnessInbox.maximumBytes, contentLength <= Self.droppedBytes else { return ("400 Bad Request", Data()) }
            unread = nil
            var dropped = buffer.count - boundary.upperBound
            while dropped < contentLength {
                guard !stopped, let chunk = await Self.read(connection, idle: idle) else { return ("400 Bad Request", Data()) }
                dropped += chunk.count
            }
            return ("413 Content Too Large", (try? JSONEncoder().encode(HarnessRPC.error(.null, code: -32600, SceneTools.tooLarge))) ?? Data())
        }
        unread = nil
        var body = Data(buffer[boundary.upperBound...])
        while body.count < contentLength {
            guard !stopped, let chunk = await Self.read(connection, idle: idle) else { return ("400 Bad Request", Data()) }
            body.append(chunk)
        }
        guard !stopped, body.count == contentLength else { return ("400 Bad Request", Data()) }
        guard let reply = await rpc.receive(body) else { return ("202 Accepted", Data()) }
        guard let data = try? JSONEncoder().encode(reply) else { return ("500 Internal Server Error", Data()) }
        return ("200 OK", data)
    }

    /// The most a call too large for a scene tool may send before the answer that says so.
    static let droppedBytes = 16 * 1_024 * 1_024

    /// The next bytes, or nil when the connection ended, failed, or sent nothing new for `idle`: then it is closed, so a
    /// client that stops halfway never holds one of the places (review 5, cause 8). Stop closes every connection.
    private nonisolated static func read(_ connection: NWConnection, idle: Duration) async -> Data? {
        let closing = DispatchWorkItem { connection.cancel() }
        let seconds = Double(idle.components.seconds) + Double(idle.components.attoseconds) / 1e18
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds, execute: closing)
        defer { closing.cancel() }
        return await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                continuation.resume(returning: data?.isEmpty == false ? data : nil)
            }
        }
    }
}

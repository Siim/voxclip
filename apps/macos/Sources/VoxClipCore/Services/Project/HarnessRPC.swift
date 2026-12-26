import Foundation

package actor HarnessRPC {
    private let tools: [JSONValue]
    private let allowed: Set<HarnessTool>
    private let scenes: Set<SceneTool>
    private let instructions: String
    private let requireToolDiscovery: Bool
    private let dispatch: @Sendable (HarnessTool, JSONValue) async throws -> HarnessResult
    private let sceneDispatch: (@Sendable (SceneTool, JSONValue) async throws -> HarnessResult)?
    private var initialized = false
    private(set) var hasListedTools = false
    private var lastCall: Task<HarnessResult, Error>?
    private var activeCalls: [UUID: Task<HarnessResult, Error>] = [:]
    private var closed = false

    /// `scenes` are the scene and music tools the session lists (scene plan package 5), answered by `sceneDispatch`.
    package init(tools: [JSONValue], allowed: [HarnessTool], instructions: String, requireToolDiscovery: Bool = false,
                 scenes: [SceneTool] = [], sceneDispatch: (@Sendable (SceneTool, JSONValue) async throws -> HarnessResult)? = nil,
                 dispatch: @escaping @Sendable (HarnessTool, JSONValue) async throws -> HarnessResult) {
        self.tools = tools
        self.allowed = Set(allowed)
        self.scenes = sceneDispatch == nil ? [] : Set(scenes)
        self.sceneDispatch = sceneDispatch
        self.instructions = instructions
        self.requireToolDiscovery = requireToolDiscovery
        self.dispatch = dispatch
    }

    package func receive(_ data: Data) async -> JSONValue? {
        guard !closed else { return nil }
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: data) else { return Self.error(.null, code: -32700, "Invalid JSON.") }
        guard case .object(let request) = value, request["jsonrpc"] == .string("2.0"), case .string(let method) = request["method"] else {
            return Self.error(.null, code: -32600, "Invalid request.")
        }
        guard let id = request["id"] else { return nil }
        switch id {
        case .number(let number) where number.rounded() == number: break
        case .string: break
        default: return Self.error(.null, code: -32600, "Invalid request id.")
        }
        let params = request["params"] ?? .object([:])
        let fields: [String: JSONValue]
        if case .object(let object) = params { fields = object }
        else { return Self.error(id, code: -32602, "Expected an object for params.") }
        if method == "initialize" {
            guard case .string(let asked) = fields["protocolVersion"] else { return Self.error(id, code: -32602, "Missing protocol version.") }
            let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
            initialized = true
            return Self.reply(id, ["protocolVersion": .string(versions.contains(asked) ? asked : "2025-11-25"),
                                   "capabilities": .object(["tools": .object([:])]),
                                   "serverInfo": .object(["name": .string("voxclip"), "version": .string(AppVersion.current)]),
                                   "instructions": .string("\(instructions)")])
        }
        if method == "ping" { return Self.reply(id, [:]) }
        guard initialized else { return Self.error(id, code: -32002, "Initialize first.") }
        switch method {
        case "tools/list":
            // MCP allows `_meta` on any request (Codex sends a progress token); there is only one page, so no cursor.
            // `_meta` is an object; its progress token, when present, is a string or a number.
            let metaIsObject: Bool = {
                guard case .object(let meta) = fields["_meta"] ?? .object([:]) else { return false }
                switch meta["progressToken"] { case nil, .string?, .number?: return true; default: return false }
            }()
            guard Set(fields.keys).isSubset(of: ["cursor", "_meta"]), (fields["cursor"] ?? .null) == .null, metaIsObject else {
                return Self.error(id, code: -32602, "There is no tools cursor.")
            }
            hasListedTools = true
            return Self.reply(id, ["tools": .array(tools)])
        case "tools/call":
            guard !requireToolDiscovery || hasListedTools else { return Self.error(id, code: -32002, "List tools first.") }
            guard Set(fields.keys).isSubset(of: ["name", "arguments", "_meta"]), case .string(let name) = fields["name"], let work = handler(name) else {
                return Self.error(id, code: -32602, "Unknown tool or invalid call.")
            }
            do {
                let result = try await call(fields["arguments"] ?? .object([:]), work)
                let metadata = try JSONEncoder().encode(JSONValue.object(result.fields))
                let content = [Self.text(String(decoding: metadata, as: UTF8.self))] + result.images.map {
                    JSONValue.object(["type": .string("image"), "mimeType": .string("image/jpeg"), "data": .string($0.jpeg)])
                }
                // An answer with pictures carries its fields only in its JSON text, before the pictures: Claude Code and
                // Codex give the model only `structuredContent` when an answer has it, and Codex drops the pictures with
                // the text (doc/harness.md).
                var reply: [String: JSONValue] = ["content": .array(content)]
                if result.images.isEmpty { reply["structuredContent"] = .object(result.fields) }
                return Self.reply(id, reply)
            } catch let error as HarnessError {
                return Self.reply(id, ["isError": .bool(true), "content": .array([Self.text(error.localizedDescription)])])
            } catch {
                return Self.reply(id, ["isError": .bool(true), "content": .array([Self.text("VoxClip couldn't complete this request. No project edits were applied.")])])
            }
        default: return Self.error(id, code: -32601, "Method not found.")
        }
    }

    func stop() {
        closed = true
        for task in activeCalls.values { task.cancel() }
    }

    /// What answers a listed tool's name: a harness tool, or a scene tool while the session lists them.
    private func handler(_ name: String) -> (@Sendable (JSONValue) async throws -> HarnessResult)? {
        if let tool = HarnessTool(rawValue: name), allowed.contains(tool) { return { [dispatch] in try await dispatch(tool, $0) } }
        if let tool = SceneTool(rawValue: name), scenes.contains(tool), let sceneDispatch { return { try await sceneDispatch(tool, $0) } }
        return nil
    }

    private func call(_ arguments: JSONValue, _ work: @escaping @Sendable (JSONValue) async throws -> HarnessResult) async throws -> HarnessResult {
        let previous = lastCall
        let task = Task {
            if let previous { _ = await previous.result }
            try Task.checkCancellation()
            return try await work(arguments)
        }
        let id = UUID()
        activeCalls[id] = task
        lastCall = task
        defer {
            activeCalls[id] = nil
            if activeCalls.isEmpty { lastCall = nil }
        }
        return try await task.value
    }

    private static func text(_ value: String) -> JSONValue { .object(["type": .string("text"), "text": .string(value)]) }

    private static func reply(_ id: JSONValue, _ result: [String: JSONValue]) -> JSONValue {
        .object(["jsonrpc": .string("2.0"), "id": id, "result": .object(result)])
    }

    package static func error(_ id: JSONValue, code: Double, _ message: String) -> JSONValue {
        .object(["jsonrpc": .string("2.0"), "id": id, "error": .object(["code": .number(code), "message": .string(message)])])
    }
}

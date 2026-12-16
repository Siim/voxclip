import VoxClipCore

package actor ScriptedConnector: LLMConnector {
    package struct Exhausted: Error {}
    package typealias Reply = @Sendable (LLMRequest, String) async throws -> RawCompletion

    package nonisolated let id: ConnectorID
    package nonisolated let authMethod: String?
    private var script: [Reply]
    private let availability: @Sendable () async -> ConnectorStatus
    private let contextSize: Int?
    private var imageSupport = false
    private var beforeImages: (@Sendable () async -> Void)?
    package func setImageSupport(_ supported: Bool) { imageSupport = supported }
    /// A test can pause inside image support, where a write hold must not publish a stopped row (KK10).
    package func setBeforeImages(_ hook: (@Sendable () async -> Void)?) { beforeImages = hook }
    package func supportsImages() async -> Bool {
        await beforeImages?()
        return imageSupport
    }
    package private(set) var requests: [LLMRequest] = []
    private var signInOverride: String??

    package init(id: ConnectorID = .claudeCode, authMethod: String? = "plan", script: [Reply],
         contextSize: Int? = nil,
         availability: @escaping @Sendable () async -> ConnectorStatus = { .ready }) {
        self.id = id
        self.authMethod = authMethod
        self.script = script
        self.contextSize = contextSize
        self.availability = availability
    }

    package init(id: ConnectorID = .claudeCode, authMethod: String? = "plan", replies: [JSONValue]) {
        self.init(id: id, authMethod: authMethod, script: replies.map { reply in
            { _, model in RawCompletion(object: reply, model: model, stop: .complete) }
        })
    }

    package func append(_ reply: JSONValue) {
        script.append { _, model in RawCompletion(object: reply, model: model, stop: .complete) }
    }

    package func status() async -> ConnectorStatus { await availability() }
    package func knownCLIAuthMethod() -> String? { signInOverride ?? authMethod }
    /// Changes how the fake CLI reports its sign-in, as when the creator switches it to an API key or billing changes outside
    /// the app.
    package func setAuthMethod(_ value: String?) { signInOverride = .some(value) }
    package func setSignIn(_ method: String?) { setAuthMethod(method) }
    package func models(refresh: Bool) -> [LLMModel] { [] }
    package func contextTokens(model: String) -> Int? { contextSize }

    package func send(_ request: LLMRequest, model: String) async throws -> RawCompletion {
        let index = requests.count
        requests.append(request)
        guard script.indices.contains(index) else { throw Exhausted() }
        return try await script[index](request, model)
    }
}

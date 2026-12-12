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
    package func setImageSupport(_ supported: Bool) { imageSupport = supported }
    package func supportsImages() async -> Bool { imageSupport }
    package private(set) var requests: [LLMRequest] = []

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
    /// The sign-in the connector reports now; a test changes it to model billing changed outside the app.
    private var signIn: String??
    package func setSignIn(_ method: String?) { signIn = .some(method) }
    package func knownCLIAuthMethod() -> String? { signIn ?? authMethod }
    package func models(refresh: Bool) -> [LLMModel] { [] }
    package func contextTokens(model: String) -> Int? { contextSize }

    package func send(_ request: LLMRequest, model: String) async throws -> RawCompletion {
        let index = requests.count
        requests.append(request)
        guard script.indices.contains(index) else { throw Exhausted() }
        return try await script[index](request, model)
    }
}

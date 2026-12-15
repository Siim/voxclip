import Foundation

/// The connector a chat's busy period runs on (#112). The app's provider returns it at the idle → busy edge, and the
/// session pins it until it is idle again, so nothing in that busy period goes anywhere else. Two bindings are equal when
/// they name the same connector, model, CLI path, base URL, effort, estimate, billing and default mode. Billing is a label
/// from sign-in detection, which can update later, so it isn't part of the key.
public struct AgentChatBinding: Equatable, Sendable {
    public var connectorID: ConnectorID
    public var model: String
    public var cliPath: String
    public var baseURL: String
    public var effort: Effort
    public var estimatedUSD: ClosedRange<Decimal>?
    public var billing: String
    public var defaultMode: AgentThread.Mode

    public init(connectorID: ConnectorID, model: String, cliPath: String = "", baseURL: String = "", effort: Effort = .high,
                estimatedUSD: ClosedRange<Decimal>? = nil, billing: String = "", defaultMode: AgentThread.Mode = .propose) {
        self.connectorID = connectorID
        self.model = model
        self.cliPath = cliPath
        self.baseURL = baseURL
        self.effort = effort
        self.estimatedUSD = estimatedUSD
        self.billing = billing
        self.defaultMode = defaultMode
    }

    /// The binding's identity: what key approval is kept under, and what Allow and Run on carry.
    public var key: String {
        let estimate: String = estimatedUSD.map { "\($0.lowerBound)-\($0.upperBound)" } ?? ""
        return [connectorID.rawValue, model, cliPath, baseURL, effort.rawValue, estimate, defaultMode.rawValue]
            .joined(separator: "\n")
    }
}

extension AgentChatBinding {
    /// The billing line for `connector` as a check found it (#112). A nil `signIn` means VoxClip hasn't found out how a CLI
    /// is signed in yet, which is never shown as a plan.
    public static func billingLabel(_ connector: ConnectorID, signIn: CLISignIn?) -> String {
        switch connector {
        case .claudeCode, .codex:
            guard let signIn else { return "billing unknown" }
            if signIn == .apiKey { return "billed to your key" }
            return connector == .codex ? "on your ChatGPT plan" : "on your plan"
        case .anthropic, .openai: return "billed to your key"
        case .ollama, .lmstudio: return "on this Mac"
        default: return ""
        }
    }
}

/// What the app's provider says at the idle → busy edge: a binding with the connector it names, or why the chat can't
/// start (none selected, unsupported, still loading, or a local server on another machine).
public enum AgentChatProvision {
    case bound(AgentChatBinding, any LLMConnector)
    case refused(String)
}

/// The connector a session holds before its first busy period, when the provider had no binding to give. It never sends:
/// admission reads the provider again and refuses with its reason first.
struct UnboundConnector: LLMConnector {
    let reason: String
    var id: ConnectorID { .claudeCode }
    func status() async -> ConnectorStatus { .unavailable(reason: reason) }
    func models(refresh: Bool) async throws -> [LLMModel] { [] }
    func contextTokens(model: String) async -> Int? { nil }
    func send(_ request: LLMRequest, model: String) async throws -> RawCompletion { throw LLMError.noConnector }
    func supportsImages() async -> Bool { false }
}

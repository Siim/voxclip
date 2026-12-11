import Foundation

public struct AgentChatApproval: Sendable, Equatable {
    public enum Action: String, Sendable { case agentChat }

    public let action: Action = .agentChat
    public let connector: ConnectorID
    public let model: String
    public let estimatedUSD: ClosedRange<Decimal>?
    let threadID: String
    let nonce = UUID()

    public var billing: String {
        let key = connector == .openai || connector == .codex ? "OpenAI" : "Anthropic"
        return "Billed to your \(key) key"
    }
}

extension CLISignIn {
    static func agentChatBilling(_ raw: String?, connector: ConnectorID) -> CLISignIn? {
        guard let raw else { return nil }
        let method = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: ".", with: "_")
        if ["api_key", "apikey"].contains(method) { return .apiKey }
        let plans = connector == .claudeCode ? ["plan", "claude_ai", "claudeai", "oauth", "oauth_token"] : ["plan", "chatgpt"]
        return plans.contains(method) ? .plan : nil
    }
}

public enum AgentChatPricing {
    /// Conservative per-request fallback when a paid connector is not listed in `llm-image-prices.json`.
    public static let fallbackMaxQuoteUSD = Decimal(string: "0.15", locale: Locale(identifier: "en_US_POSIX"))!
    /// Matches the displayed $0.06 upper bound for `claude-sonnet-5-5` ($2 / M input tokens).
    private static let tokensPerTurnScale = Decimal(string: "0.03", locale: Locale(identifier: "en_US_POSIX"))!

    public static func estimatedTurnUSD(model: String) -> ClosedRange<Decimal>? {
        model == "claude-sonnet-5-5" ? (Decimal(2) / 100)...(Decimal(6) / 100) : nil
    }

    public static func isPaid(connector: ConnectorID, cliSignIn: CLISignIn? = nil) -> Bool {
        switch connector {
        case .anthropic, .openai, .xai, .gemini: return true
        case .claudeCode, .codex: return cliSignIn == .apiKey
        default: return false
        }
    }

    /// Quotes one paid agent-chat request. Unlisted models on a paid connector hold the connector's maximum quote.
    public static func spendQuoteUSD(
        connector: ConnectorID,
        model: String,
        shared: SharedResources?,
        estimatedUSD: ClosedRange<Decimal>? = nil,
        cliSignIn: CLISignIn? = nil
    ) -> Decimal {
        guard isPaid(connector: connector, cliSignIn: cliSignIn) else { return 0 }
        if let estimatedUSD { return max(0, estimatedUSD.upperBound) }
        let catalogConnector: ConnectorID = switch connector {
        case .claudeCode: .anthropic
        case .codex: .openai
        default: connector
        }
        if let shared, let prices = try? ClipAutopilotImagePrices(shared: shared),
           let models = prices.perMillion[catalogConnector],
           let rate = models[model] ?? models.values.max() {
            return roundUpToCent(rate * tokensPerTurnScale)
        }
        return fallbackMaxQuoteUSD
    }

    private static func roundUpToCent(_ value: Decimal) -> Decimal {
        var scaled = max(0, value) * 100
        var rounded = Decimal()
        NSDecimalRound(&rounded, &scaled, 0, .up)
        return max(Decimal(1) / 100, rounded / 100)
    }
}

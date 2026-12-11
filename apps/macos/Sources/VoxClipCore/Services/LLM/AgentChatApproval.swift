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

    /// What a finished paid chat turn costs: reported tokens priced the way card planning prices them
    /// (input and cache at 5/4, output at 10 times the listed input rate), or the quote when any reply's
    /// usage is unknown. Nothing when no reply came back. Rounded up to the cent.
    public static func chatChargeUSD(usage: [LLMUsage?], connector: ConnectorID, model: String, shared: SharedResources?,
                                     quoteUSD: Decimal) -> Decimal {
        guard !usage.isEmpty else { return 0 }
        let priced: ConnectorID = switch connector {
        case .claudeCode: .anthropic
        case .codex: .openai
        default: connector
        }
        guard let shared, let prices = try? ClipAutopilotImagePrices(shared: shared),
              let rate = prices.usd(tokens: 1_000_000, connector: priced, model: model) else { return quoteUSD }
        var input = 0
        var output = 0
        for reply in usage {
            guard let reply, let replyInput = reply.input, let replyOutput = reply.output else { return quoteUSD }
            // Codex reports cached tokens inside its input count.
            input += replyInput + (connector == .codex ? 0 : (reply.cacheRead ?? 0) + (reply.cacheWrite ?? 0))
            output += replyOutput
        }
        return roundUpToCent((Decimal(input) * 5 / 4 + Decimal(output) * 10) * rate / 1_000_000)
    }

    /// "$1.05": rounded up to the cent, as the composer shows money.
    public static func dollars(_ usd: Decimal) -> String {
        var value = max(0, usd) * 100
        var rounded = Decimal()
        NSDecimalRound(&rounded, &value, 0, .up)
        let cents = NSDecimalNumber(decimal: rounded).intValue
        return String(format: "$%d.%02d", cents / 100, cents % 100)
    }

    /// Why a paid step was refused at the video cap.
    public static func capReason(needsUSD: Decimal, remainingUSD: Decimal, capUSD: Decimal) -> String {
        "Needs \(dollars(needsUSD)) more — \(dollars(remainingUSD)) left of \(dollars(capUSD)) cap. Nothing was sent."
    }

    private static func roundUpToCent(_ value: Decimal) -> Decimal {
        var scaled = max(0, value) * 100
        var rounded = Decimal()
        NSDecimalRound(&rounded, &scaled, 0, .up)
        return max(Decimal(1) / 100, rounded / 100)
    }
}

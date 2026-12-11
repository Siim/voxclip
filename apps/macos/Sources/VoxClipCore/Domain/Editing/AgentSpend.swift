import Foundation

/// What a video's chat history has spent (ADR-R58). Bought events price each purchase; a thread's `evictedSpend` keeps
/// the total of purchases whose rows were evicted from history, and of charges whose terminal save was refused, so a
/// reopened budget counts every charge exactly once.
public enum AgentSpend {
    /// The dollars a bought event recorded, from the amount after its undo name's last "$".
    public static func purchaseUSD(_ event: AgentTurn.Event) -> Decimal? {
        guard event.kind == .bought, let separator = event.undoName.lastIndex(of: "$") else { return nil }
        return Decimal(string: String(event.undoName[event.undoName.index(after: separator)...]), locale: posix)
    }

    /// The purchases a turn recorded.
    public static func spentUSD(in turn: AgentTurn) -> Decimal {
        turn.events.compactMap(purchaseUSD).reduce(0, +)
    }

    /// The thread's evicted spend, or zero.
    public static func evictedUSD(_ thread: AgentThread) -> Decimal {
        thread.evictedSpend.flatMap(parse) ?? 0
    }

    /// Everything the project's chat spent: surviving bought events plus the thread's evicted spend.
    public static func spentUSD(in project: Project) -> Decimal {
        guard let thread = project.agentThread else { return 0 }
        return thread.turns.map(spentUSD(in:)).reduce(evictedUSD(thread), +)
    }

    /// `evictedSpend` plus `usd`, as the stored decimal string.
    static func adding(_ usd: Decimal, to thread: AgentThread) -> String? {
        let total = evictedUSD(thread) + max(0, usd)
        return total > 0 ? NSDecimalNumber(decimal: total).stringValue : thread.evictedSpend
    }

    /// A stored amount: a plain non-negative decimal string such as "0.06".
    static func parse(_ text: String) -> Decimal? {
        func digits(_ part: Substring) -> Bool { !part.isEmpty && part.allSatisfy { $0.isASCII && $0.isNumber } }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2, let whole = parts.first, digits(whole), whole == "0" || !whole.hasPrefix("0"),
              parts.count == 1 || digits(parts[1]) else { return nil }
        return Decimal(string: text, locale: posix)
    }

    private static let posix = Locale(identifier: "en_US_POSIX")
}

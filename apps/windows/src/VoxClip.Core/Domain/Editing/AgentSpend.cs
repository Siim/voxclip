using System.Globalization;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;

namespace VoxClip.Core.Domain.Editing;

/// <summary>What a video's chat history has spent (ADR-R58). Bought events price each purchase; a thread's
/// <see cref="AgentThread.EvictedSpend"/> keeps the total of purchases whose rows were evicted from history, and of charges
/// whose terminal save was refused, so a reopened budget counts every charge exactly once.</summary>
public static class AgentSpend
{
    /// <summary>The dollars a bought event recorded, from the amount after its undo name's last "$".</summary>
    public static decimal? Purchase(AgentEvent entry) =>
        entry.Kind == AgentEventKind.Bought && entry.UndoName.LastIndexOf('$') is var dollar && dollar >= 0
            ? AgentOfferCatalog.Amount(entry.UndoName[(dollar + 1)..]) : null;

    /// <summary>The purchases a turn recorded.</summary>
    public static decimal Spent(AgentTurn turn) => turn.Events.Sum(entry => Purchase(entry) ?? 0m);

    /// <summary>The thread's evicted spend, or zero.</summary>
    public static decimal Evicted(AgentThread thread) => thread.EvictedSpend is { } text ? Parse(text) ?? 0m : 0m;

    /// <summary>Everything the project's chat spent: surviving bought events plus the thread's evicted spend.</summary>
    public static decimal Spent(Project project) =>
        project.AgentThread is { } thread ? Evicted(thread) + thread.Turns.Sum(Spent) : 0m;

    /// <summary><see cref="AgentThread.EvictedSpend"/> plus <paramref name="usd"/>, as the stored decimal string.</summary>
    internal static string? Adding(decimal usd, AgentThread thread)
    {
        var total = Evicted(thread) + Math.Max(0m, usd);
        return total > 0m ? total.ToString("0.############################", CultureInfo.InvariantCulture) : thread.EvictedSpend;
    }

    /// <summary>A stored amount: a plain non-negative decimal string such as "0.06".</summary>
    internal static decimal? Parse(string text)
    {
        static bool Digits(string part) => part.Length > 0 && part.All(char.IsAsciiDigit);
        var parts = text.Split('.');
        if (parts.Length > 2 || !Digits(parts[0]) || (parts[0] != "0" && parts[0].StartsWith('0')) ||
            (parts.Length == 2 && !Digits(parts[1]))) return null;
        return decimal.TryParse(text, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out var value) ? value : null;
    }
}

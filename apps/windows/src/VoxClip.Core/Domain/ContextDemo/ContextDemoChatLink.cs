namespace VoxClip.Core.Domain.ContextDemo;

/// <summary>The creator's own web addresses in chat text (Mac <c>ContextDemoChatLink</c>): the thread the agent sees carries the ones
/// written in turns older than its window, so an address pasted early in a long chat still reaches it.</summary>
public static class ContextDemoChatLink
{
    private const string Leading = "([{<\"'“‘«";
    private const string Trailing = ".,;:!?)]}>\"'”’»";

    /// <summary>The web addresses written in <paramref name="text"/>, in order and once each: the words that start with https:// or
    /// http://, without surrounding punctuation. Shared vectors: <c>shared/fixtures/agent-chat/creator-addresses.json</c>.</summary>
    public static IReadOnlyList<string> Addresses(string text)
    {
        var found = new List<string>();
        foreach (var word in text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries))
        {
            var token = word.TrimStart(Leading.ToCharArray()).TrimEnd(Trailing.ToCharArray());
            if ((token.StartsWith("https://", StringComparison.OrdinalIgnoreCase) || token.StartsWith("http://", StringComparison.OrdinalIgnoreCase))
                && token.Length is > 8 and <= 2048 && !found.Contains(token, StringComparer.Ordinal))
                found.Add(token);
        }
        return found;
    }
}

using System.Text;
using VoxClip.Core.Domain.Editing;

namespace VoxClip.Core.Domain.ContextDemo;

/// <summary>The creator's own web addresses in chat text (Mac <c>ContextDemoChatLink</c>): the thread the agent sees carries the ones
/// written in turns older than its window, so an address pasted early in a long chat still reaches it. Also what Windows says about
/// an Open Context Demo link, which needs the Mac's recorder.</summary>
public static class ContextDemoChatLink
{
    /// <summary>What point_to answers for Context demo on Windows (doc/spec/agent-chat-proposals.md, "Open Context Demo"): no link, and
    /// words the chat passes on. A saved Mac link shows the same words in place of its button.</summary>
    public const string NeedsMacText =
        "This step needs VoxClip for Mac: recording a web page or an app window, or adding a picture over the video, isn't available on Windows.";

    /// <summary>Why Windows can't follow a saved link, or null when it can: a Mac's Open Context Demo link stays in the file unchanged,
    /// and the chat shows <see cref="NeedsMacText"/> in its place instead of a button that does nothing. Public because the Windows app,
    /// which sees only Core's public types, calls it.</summary>
    public static string? NeedsMac(AgentLink link) => link.Panel == "contextDemo" ? NeedsMacText : null;

    private const string Leading = "([{<\"'“‘«";
    private const string Trailing = ".,;:!?\"'”’»";
    private const string Closers = ")]}>";
    private const string Openers = "([{<";

    /// <summary>The one answer to which addresses the creator wrote in <paramref name="text"/>, in order and once each (ordinal).
    /// Each word between Unicode white space is taken as written, then only the punctuation around it goes: leading
    /// <c>( [ { &lt; " ' “ ‘ «</c>, trailing <c>. , ; : ! ? " ' ” ’ »</c>, and a trailing <c>) ] } &gt;</c> only when the word has more of
    /// it than of its opening bracket, so a bracket that belongs to the address stays. What is left counts when it starts with
    /// https:// or http:// (ASCII letters in any case) and names a host, or without a scheme when its host is an IPv4 address or
    /// dotted (two or more labels of letters, digits or hyphens, the last at least two long and not all digits). A plain word
    /// never counts; an IPv6 host needs the scheme, as its leading <c>[</c> reads as punctuation. At most 2048 Unicode scalars. Shared vectors: <c>shared/fixtures/agent-chat/creator-addresses.json</c>.</summary>
    public static IReadOnlyList<string> Addresses(string text)
    {
        var found = new List<string>();
        var word = new StringBuilder();
        void Take()
        {
            var token = Trimmed(word.ToString());
            word.Clear();
            var scalars = token.EnumerateRunes().Count();
            if (scalars is >= 1 and <= 2048 && IsAddress(token) && !found.Contains(token, StringComparer.Ordinal)) found.Add(token);
        }
        foreach (var character in text)
        {
            if (char.IsWhiteSpace(character)) Take();
            else word.Append(character);
        }
        Take();
        return found;
    }

    private static string Trimmed(string word)
    {
        var start = 0;
        var end = word.Length;
        while (start < end && Leading.Contains(word[start])) start++;
        while (end > start)
        {
            var last = word[end - 1];
            if (Trailing.Contains(last)) { end--; continue; }
            var closer = Closers.IndexOf(last);
            if (closer < 0) break;
            var token = word.AsSpan(start, end - start);
            if (Count(token, last) <= Count(token, Openers[closer])) break;
            end--;
        }
        return word[start..end];
    }

    private static int Count(ReadOnlySpan<char> text, char value)
    {
        var count = 0;
        foreach (var character in text) if (character == value) count++;
        return count;
    }

    // The length of the token's https:// or http:// prefix, ASCII letters in any case, or null.
    private static int? Scheme(string token)
    {
        foreach (var prefix in new[] { "https://", "http://" })
        {
            if (token.Length < prefix.Length) continue;
            var matches = true;
            for (var index = 0; index < prefix.Length && matches; index++)
            {
                var character = token[index];
                if (character is >= 'A' and <= 'Z') character = (char)(character + 32);
                matches = character == prefix[index];
            }
            if (matches) return prefix.Length;
        }
        return null;
    }

    private static bool IsAddress(string token)
    {
        var scheme = Scheme(token);
        var rest = token[(scheme ?? 0)..];
        var slash = rest.IndexOfAny(['/', '?', '#']);
        var authority = slash < 0 ? rest : rest[..slash];
        if (scheme is not null)
        {
            // With a scheme, any host: the address policy decides the rest.
            var signIn = authority.LastIndexOf('@');
            var host = signIn < 0 ? authority : authority[(signIn + 1)..];
            return host.Length > 0 && host[0] != ':';
        }
        // Without one, never a sign-in, another scheme or a plain word.
        if (authority.Contains('@') || token.Contains("://", StringComparison.Ordinal)) return false;
        var name = authority;
        var colon = authority.IndexOf(':');
        if (colon >= 0)
        {
            if (!IsPort(authority[colon..])) return false;
            name = authority[..colon];
        }
        var labels = name.Split('.');
        if (labels.Length < 2 || labels.Any(label => label.Length == 0)) return false;
        if (labels.Length == 4 && labels.All(IsOctet)) return true;
        return labels.All(IsLabel) && labels[^1].EnumerateRunes().Count() >= 2 && !labels[^1].All(char.IsAsciiDigit);
    }

    // A host label: ASCII letters, digits and inner hyphens, or anything outside ASCII (an international name).
    private static bool IsLabel(string label) =>
        label[0] != '-' && label[^1] != '-' && label.All(character => char.IsAsciiLetterOrDigit(character) || character == '-' || character >= 0x80);

    private static bool IsOctet(string label) => label.Length <= 3 && label.All(char.IsAsciiDigit) && int.Parse(label, System.Globalization.CultureInfo.InvariantCulture) <= 255;

    private static bool IsPort(string text) => text.Length == 0 || text[0] == ':' && text.Length >= 2 && text[1..].All(char.IsAsciiDigit);
}

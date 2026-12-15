using System.Security.Cryptography;

namespace VoxClip.Core.Services.LLM;

/// <summary>How the chat names a new turn (r25 E7). A row ID names one request for good: <c>t&lt;N&gt;-&lt;8 hex&gt;</c>,
/// where N keeps IDs readable and in order and the random part keeps two versions of a document from giving one ID to
/// different requests, as plain <c>t&lt;N&gt;</c> IDs did once numbering restarted after a reopen. The project wire allows
/// any non-empty string, so older projects' plain IDs ("legacy") stay as they are.</summary>
public sealed class AgentTurnIds(Func<string> suffix)
{
    /// <summary>The app's: <c>t&lt;N&gt;-&lt;8 hex&gt;</c>.</summary>
    public static readonly AgentTurnIds Unique = new(() => "-" + Convert.ToHexString(RandomNumberGenerator.GetBytes(4)).ToLowerInvariant());

    /// <summary>Plain <c>t&lt;N&gt;</c>, which tests read.</summary>
    public static readonly AgentTurnIds Sequential = new(() => "");

    /// <summary>What a new session uses: the app's unique IDs, unless a test host chose sequential ones.</summary>
    public static AgentTurnIds Standard { get; set; } = Unique;

    internal string Make(int ordinal) => $"t{ordinal}{suffix()}";

    /// <summary>The number in <paramref name="id"/>, <c>t&lt;N&gt;</c> or <c>t&lt;N&gt;-…</c>, if it has one.</summary>
    internal static int? Ordinal(string id)
    {
        if (id.Length < 2) return null;
        var digits = id.AsSpan(1);
        var dash = digits.IndexOf('-');
        return int.TryParse(dash < 0 ? digits : digits[..dash], System.Globalization.NumberStyles.None, null, out var number) ? number : null;
    }

    /// <summary>Whether <paramref name="id"/> is a plain <c>t&lt;N&gt;</c> ID, which can repeat across a document's versions.</summary>
    public static bool IsLegacy(string id) => id.Length > 1 && id[0] == 't' && id.AsSpan(1).IndexOfAnyExceptInRange('0', '9') < 0;
}

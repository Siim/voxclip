namespace VoxClip.Core.Services.LLM;

/// <summary>Whether a request built while the project may be changing goes out (#112, Q6): the one decision every chat
/// build loop uses. The Mac decides with the same rule, and the shared vector <c>fixtures/agent-chat/stale-build.json</c>
/// covers both.</summary>
public static class AgentStaleBuild
{
    /// <summary>The most builds one request gets; the change on the last of them refuses it.</summary>
    public const int MaxBuilds = 4;

    /// <summary>What one build saw: its number, and the project revision when the build started and when it finished. When
    /// the hand-off to the connector found the project moved after the build, <paramref name="Dispatched"/> is the revision
    /// then.</summary>
    public sealed record Attempt(int Number, long Before, long Built, long? Dispatched = null);

    /// <summary>What happens to the request after a build.</summary>
    public enum Decision
    {
        /// <summary>The project held still through the build and the hand-off: it goes out.</summary>
        Send,
        /// <summary>The project changed: it is built again from the edited project.</summary>
        Rebuild,
        /// <summary>The project changed on the last allowed build: it is refused and nothing is sent.</summary>
        Refuse,
    }

    /// <summary>The decision after the last attempt.</summary>
    public static Decision Decide(IReadOnlyList<Attempt> attempts)
    {
        if (attempts.Count == 0) return Decision.Rebuild;
        var last = attempts[^1];
        if (last.Before == last.Built && (last.Dispatched ?? last.Built) == last.Built) return Decision.Send;
        return last.Number >= MaxBuilds ? Decision.Refuse : Decision.Rebuild;
    }
}

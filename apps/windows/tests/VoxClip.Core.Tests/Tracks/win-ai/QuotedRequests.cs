using System.Collections;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Services.LLM;

namespace VoxClip.Core.Tests.Tracks.WinAi;

/// <summary>What the session quoted back so far, read from #112's quote each time it is read (r16). Joined, each batch the
/// session handed back reads as #114's one-line notice; otherwise each request's text.</summary>
internal sealed class QuotedRequests(AgentChatSession session, bool joined = true) : IEnumerable<string>
{
    private readonly List<string> kept = [];
    private readonly List<string> reasons = [];
    private readonly List<AgentAim?> aims = [];

    /// <summary>Each quoted request's reason, in the order the session quoted them, as of the last read.</summary>
    public IReadOnlyList<string> Reasons => reasons;

    /// <summary>Each quoted request's aim, where Edit sends it, in the same order, as of the last read.</summary>
    public IReadOnlyList<AgentAim?> Aims => aims;

    /// <summary>Each quoted request's source row, when one was kept, in the same order, as of the last read (r22 DD6).</summary>
    public IReadOnlyList<string?> SourceTurnIds => sourceTurnIds;
    private readonly List<string?> sourceTurnIds = [];

    public IEnumerator<string> GetEnumerator()
    {
        var refused = session.TakeRefusedRequests();
        if (refused.Count > 0)
        {
            reasons.AddRange(refused.Select(item => item.Reason));
            aims.AddRange(refused.Select(item => item.Request.Aim));
            sourceTurnIds.AddRange(refused.Select(item => item.SourceTurnId));
            if (joined) kept.Add(AgentChatSession.NotSentNotice(refused.Select(item => item.Request.Text)));
            else kept.AddRange(refused.Select(item => item.Request.Text));
        }
        return kept.GetEnumerator();
    }

    IEnumerator IEnumerable.GetEnumerator() => GetEnumerator();
}

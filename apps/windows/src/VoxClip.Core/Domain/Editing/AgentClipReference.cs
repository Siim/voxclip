using System.Text.Json.Serialization;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.Core.Domain.Editing;

/// <summary>Identifies a proposed clip and retains its original display name if it is removed.</summary>
/// <param name="Id">Project clip identifier.</param>
/// <param name="Number">Clip number at proposal time.</param>
/// <param name="Title">Clip title at proposal time.</param>
public sealed record AgentClipReference(string Id, int Number, string Title)
{
    /// <summary>Whether this clip was kept separately from its turn.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public bool WasKept { get; init; }

    private static bool ProposesPendingClip(AgentTurn turn, string id) =>
        turn.IsPending && turn.ProposedClips?.Any(clip => clip.Id == id && !clip.WasKept) == true;

    /// <summary>Whether the clip is an unkept suggestion or an unresolved chat proposal.</summary>
    public static bool IsPending(Project project, ClipRange clip) => (clip.Origin == ClipOrigin.Ai && !clip.Selected) ||
        IsPendingChatClip(project, clip.Id);

    /// <summary>Whether the clip belongs to a chat proposal that is still unresolved.</summary>
    public static bool IsPendingChatClip(Project project, string id) =>
        project.AgentThread?.Turns.Any(turn => ProposesPendingClip(turn, id)) == true;

    /// <summary>Keeps this clip without resolving its sibling proposals, or returns null when it is not pending.</summary>
    public static Project? KeepingPendingClip(Project project, string id)
    {
        if (project.AgentThread is not { } thread || !project.Edits.Clips.Any(clip => clip.Id == id)) return null;
        var turns = thread.Turns.ToArray();
        var index = Array.FindIndex(turns, turn => ProposesPendingClip(turn, id));
        if (index < 0) return null;
        turns[index] = AgentTurns.ResolveKeptClipChanges(KeepClip(ref project, turns[index], id));
        return project with { AgentThread = thread with { Turns = turns } };
    }

    internal static AgentTurn KeepAddedClips(ref Project project, AgentTurn turn, AgentChange change)
    {
        foreach (var clip in turn.ProposedClips ?? [])
        {
            var path = $"/edits/clips[id={AgentPatchPath.Escape(clip.Id)}]";
            if (!clip.WasKept && change.Patch.Any(patch => patch.Path == path && patch.BeforeMissing == true) &&
                project.Edits.Clips.Any(candidate => candidate.Id == clip.Id)) turn = KeepClip(ref project, turn, clip.Id);
        }
        return turn;
    }

    private static AgentTurn KeepClip(ref Project project, AgentTurn turn, string id)
    {
        project = project with { Edits = project.Edits with
        {
            Clips = project.Edits.Clips.Select(clip => clip.Id == id ? clip with { Selected = true } : clip).ToArray()
        } };
        return turn with { ProposedClips = turn.ProposedClips!.Select(clip => clip.Id == id ? clip with { WasKept = true } : clip).ToArray() };
    }

    internal static AgentTurn WithClipReferences(AgentTurn turn, IEnumerable<string> ids, Project project)
    {
        List<AgentClipReference> references = [.. turn.ProposedClips ?? []];
        var known = references.Select(reference => reference.Id).ToHashSet(StringComparer.Ordinal);
        var clips = project.Edits.Clips.Select((clip, index) => (clip, index)).ToDictionary(item => item.clip.Id);
        foreach (var id in ids)
            if (known.Add(id) && clips.TryGetValue(id, out var item))
                references.Add(new(id, item.index + 1, item.clip.Title ?? "Untitled clip"));
        return turn with { ProposedClips = references.Count == 0 ? null : references };
    }

    /// <summary>Records clips added by a run in the chat thread without adding an editing checkpoint.</summary>
    public static Project RecordProposal(Project project, Project before, string title, AgentMode mode)
    {
        var previous = before.Edits.Clips.Select(clip => clip.Id).ToHashSet(StringComparer.Ordinal);
        var added = project.Edits.Clips.Select(clip => clip.Id).Where(id => !previous.Contains(id)).ToArray();
        if (added.Length == 0) return project;
        var thread = project.AgentThread ?? new AgentThread($"agent-{project.Id}", mode, []);
        if (thread.Turns.Count >= AgentThreadWire.MaxTurns) return project;
        var turn = new AgentTurn($"run-{Guid.NewGuid():N}", AgentTurnKind.Run, DateTimeOffset.UtcNow, new(title, []),
            "", "", "", [], AgentTurnState.Kept, [], [], []);
        return project with { AgentThread = thread with { Turns = [.. thread.Turns, WithClipReferences(turn, added, project)] } };
    }
}

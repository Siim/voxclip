using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.App.ViewModels;

/// <summary>The story's joins and the ink of their marks, rebuilt only when what they come from changes (G16, K4, L7): a redraw
/// of the same story revision on the same axis keeps the same join index without reading a part, and the same view keeps the same
/// ink.</summary>
internal sealed class TimelineJoinCache
{
    private object? story;
    private bool edited;
    private object? inkKey;

    /// <summary>The joins from the last <see cref="Joins"/>.</summary>
    internal TimelineJoinIndex Index { get; private set; } = TimelineJoinIndex.Empty;

    /// <summary>The joins of <paramref name="revision"/> on the axis: the cached index while the revision and the axis are the
    /// same, else a new one from <paramref name="build"/>. The revision is an immutable snapshot of the story and its parts (the
    /// timeline makes a new story on every project change), so the fast path reads no part.</summary>
    internal TimelineJoinIndex Joins(object revision, bool editedAxis, Func<IReadOnlyList<TimelineJoinGraphic>> build)
    {
        if (ReferenceEquals(story, revision) && edited == editedAxis) return Index;
        story = revision; edited = editedAxis;
        Index = new(build());
        inkKey = null;
        return Index;
    }

    /// <summary>Whether the ink must be drawn again for <paramref name="key"/>: false while it equals the last key.</summary>
    internal bool NeedsInk(object key)
    {
        if (Equals(inkKey, key)) return false;
        inkKey = key;
        return true;
    }

    /// <summary>Forgets the story, as when the timeline is cleared.</summary>
    internal void Clear()
    {
        story = null; Index = TimelineJoinIndex.Empty; inkKey = null;
    }
}

/// <summary>The keys shown in the last draw (G16, L7), so a redraw collapses only the controls that left the view, never every
/// control made so far: its work follows the controls in view.</summary>
internal sealed class TimelineShownKeys<TKey> where TKey : notnull
{
    private readonly HashSet<TKey> shown = [];
    private readonly List<TKey> leaving = [];

    /// <summary>The keys shown last time and not in <paramref name="now"/>, which then becomes what is shown.</summary>
    internal IReadOnlyList<TKey> Leaving(IReadOnlySet<TKey> now)
    {
        leaving.Clear();
        foreach (var key in shown)
            if (!now.Contains(key)) leaving.Add(key);
        shown.Clear();
        shown.UnionWith(now);
        return leaving;
    }
}

/// <summary>Targets kept by key across redraws (G17, K11): a key that stays keeps its target, so Narrator keeps its place on it; a
/// new key gets a new target and a key that leaves has its target removed.</summary>
internal sealed class TimelineKeyedTargets<TKey, TTarget> where TKey : notnull where TTarget : class
{
    private readonly Dictionary<TKey, TTarget> targets = [];

    /// <summary>The targets by key.</summary>
    internal IReadOnlyDictionary<TKey, TTarget> Targets => targets;

    /// <summary>Keeps a target for each of <paramref name="keys"/>, creating missing ones and removing the rest.</summary>
    internal void Update(IReadOnlyCollection<TKey> keys, Func<TKey, TTarget> create, Action<TTarget> remove)
    {
        var wanted = keys as IReadOnlySet<TKey> ?? keys.ToHashSet();
        foreach (var gone in targets.Keys.Where(key => !wanted.Contains(key)).ToArray())
        {
            remove(targets[gone]);
            targets.Remove(gone);
        }
        foreach (var key in keys)
            if (!targets.ContainsKey(key)) targets[key] = create(key);
    }
}

/// <summary>The join open in the story's join row (G3, M1): the clip and part a join control opened, until Done or the same
/// control closes it. Its part is looked up only when the selection or the story changes, never on a redraw: with nothing open
/// there is nothing to look up, and a new story first tries the part's last position, so a redraw reads at most one part.</summary>
internal sealed class TimelineJoinSelection
{
    private string? clipId;
    private string? partId;
    private int position;
    private object? story;
    private ClipPart? part;

    /// <summary>Opens the join into <paramref name="partId"/>, at <paramref name="at"/> in <paramref name="clip"/>'s parts,
    /// or closes it when it is the one open.</summary>
    internal void Toggle(string clip, string partId, int at)
    {
        if (clipId == clip && this.partId == partId) { Close(); return; }
        clipId = clip; this.partId = partId; position = at;
        story = null; part = null;
    }

    /// <summary>Closes the join, as Done does: nothing is left to look up.</summary>
    internal void Close()
    {
        clipId = partId = null; story = null; part = null;
    }

    /// <summary>The open join's part in <paramref name="revision"/>, the story the timeline shows, while
    /// <paramref name="activeClipId"/> is the clip it was opened in. The revision is an immutable snapshot (the timeline makes a
    /// new story on every project change, as <see cref="TimelineJoinCache"/> relies on), so the same one reads no part.</summary>
    internal ClipPart? Current(object? revision, string? activeClipId, Func<IReadOnlyList<ClipPart>?> parts)
    {
        if (partId is null || revision is null || activeClipId != clipId) return null;
        if (ReferenceEquals(story, revision)) return part;
        story = revision; part = null;
        if (parts() is not { } list) return null;
        if (position >= 1 && position < list.Count && list[position] is { } at && at.Id == partId) return part = at;
        for (var index = 1; index < list.Count; index++)
        {
            if (list[index] is not { } candidate || candidate.Id != partId) continue;
            position = index;
            return part = candidate;
        }
        return null;
    }
}

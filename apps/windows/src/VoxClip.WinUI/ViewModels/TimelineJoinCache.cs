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

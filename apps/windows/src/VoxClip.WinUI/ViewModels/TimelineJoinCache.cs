using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.App.ViewModels;

/// <summary>The story's joins and the ink of their marks, rebuilt only when what they come from changes (G16, K4): a redraw of
/// the same story on the same axis with the same parts keeps the same join index, and the same view keeps the same ink.</summary>
internal sealed class TimelineJoinCache
{
    private object? story;
    private bool edited;
    private ClipPart[] parts = [];
    private object? inkKey;

    /// <summary>The joins from the last <see cref="Joins"/>.</summary>
    internal TimelineJoinIndex Index { get; private set; } = TimelineJoinIndex.Empty;

    /// <summary>The joins of <paramref name="source"/> on the axis: the cached index while the story, the axis and the parts are
    /// the same, else a new one from <paramref name="build"/>.</summary>
    internal TimelineJoinIndex Joins(object source, bool editedAxis, IReadOnlyList<ClipPart> clipParts, Func<IReadOnlyList<TimelineJoinGraphic>> build)
    {
        if (ReferenceEquals(story, source) && edited == editedAxis && SameParts(clipParts)) return Index;
        story = source; edited = editedAxis; parts = [.. clipParts];
        Index = new(build());
        inkKey = null;
        return Index;
    }

    private bool SameParts(IReadOnlyList<ClipPart> clipParts)
    {
        if (parts.Length != clipParts.Count) return false;
        for (var index = 0; index < parts.Length; index++)
            if (!Equals(parts[index], clipParts[index])) return false;
        return true;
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
        story = null; parts = []; Index = TimelineJoinIndex.Empty; inkKey = null;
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

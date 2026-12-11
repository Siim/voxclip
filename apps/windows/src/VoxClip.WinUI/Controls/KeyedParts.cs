namespace VoxClip.App.Controls;

/// <summary>
/// Keyed child views, reconciled in place: a part whose key stays is the same instance, updated where it is, so focus and the next
/// click target survive an error or status change beside it. Parts for new keys are created, and parts for gone keys removed.
/// </summary>
internal static class KeyedParts
{
    internal static void Reconcile<T>(IList<T> children, Dictionary<string, T> parts, IReadOnlyList<string> keys, Func<string, T> create,
        Action<string, T> update) where T : class
    {
        var wanted = keys.ToHashSet(StringComparer.Ordinal);
        foreach (var gone in parts.Keys.Where(key => !wanted.Contains(key)).ToArray())
        {
            children.Remove(parts[gone]);
            parts.Remove(gone);
        }
        for (var index = 0; index < keys.Count; index++)
        {
            if (!parts.TryGetValue(keys[index], out var part))
            {
                part = create(keys[index]);
                parts[keys[index]] = part;
                children.Insert(Math.Min(index, children.Count), part);
            }
            else if (children.IndexOf(part) != index)
            {
                // Only a reordered part moves; inserting or removing its neighbours never does.
                children.Remove(part);
                children.Insert(Math.Min(index, children.Count), part);
            }
            update(keys[index], part);
        }
    }
}

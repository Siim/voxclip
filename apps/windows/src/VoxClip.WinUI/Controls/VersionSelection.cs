namespace VoxClip.App.Controls;

/// <summary>
/// UI Automation selection rules for change-card versions (#114 B4). The pills and rows are a single-selection container
/// that always has one version selected. Select replaces the selection. Adding another version, or removing the selected
/// one, is refused with <see cref="InvalidOperationException"/>, as UIA expects of such a container. A change updates
/// every item's state before any event goes out, so a client that queries the container during an event never finds two
/// selected versions. UI-free so tests run on every platform.
/// </summary>
internal static class VersionSelection
{
    internal const string AddRefusal = "Only one version can be selected. Select another version instead.";
    internal const string RemoveRefusal = "One version must stay selected. Select another version instead.";
    internal const string MatchRefusal = "Exactly one version must match the selection.";

    /// <summary>AddToSelection: true when the item should be selected (nothing is selected yet); a no-op on the selected
    /// item; refused for any other item.</summary>
    internal static bool Add(bool itemSelected, bool anySelected)
    {
        if (itemSelected) return false;
        if (anySelected) throw new InvalidOperationException(AddRefusal);
        return true;
    }

    /// <summary>RemoveFromSelection: refused on the selected item; a no-op on any other.</summary>
    internal static void Remove(bool itemSelected)
    {
        if (itemSelected) throw new InvalidOperationException(RemoveRefusal);
    }

    /// <summary>Sets every item's state first, then returns the items whose state changed, deselected ones first, for the
    /// caller to raise their events in that order. Exactly one item must match <paramref name="shouldSelect"/>; none or
    /// several is refused with <see cref="InvalidOperationException"/> before any state changes (#114 V5).</summary>
    internal static IReadOnlyList<T> Apply<T>(IEnumerable<T> items, Func<T, bool> shouldSelect, Func<T, bool> isSelected,
        Action<T, bool> setSelected)
    {
        var all = items.ToArray();
        if (all.Count(shouldSelect) != 1) throw new InvalidOperationException(MatchRefusal);
        var changed = new List<T>();
        foreach (var item in all)
        {
            var next = shouldSelect(item);
            if (isSelected(item) == next) continue;
            setSelected(item, next);
            changed.Add(item);
        }
        return [.. changed.Where(item => !isSelected(item)), .. changed.Where(isSelected)];
    }
}

using VoxClip.Core.Domain.Editing;

namespace VoxClip.App.Controls;

internal static class ChatChipStrip
{
    internal static T? Reconcile<T>(IList<T> rows, IReadOnlyList<AgentSuggestions.Chip> chips, Func<T, string> id,
        Func<AgentSuggestions.Chip, T> create, Action<T, AgentSuggestions.Chip> update, T? focused) where T : class
    {
        var current = rows.ToDictionary(id);
        var kept = chips.Select(chip => chip.Id).ToHashSet();
        var fallbackIndex = focused is null ? 0 : rows.TakeWhile(row => !ReferenceEquals(row, focused)).Count(row => kept.Contains(id(row)));
        for (var index = rows.Count - 1; index >= 0; index--)
            if (!kept.Contains(id(rows[index]))) rows.RemoveAt(index);

        for (var index = 0; index < chips.Count; index++)
        {
            var chip = chips[index];
            var row = current.TryGetValue(chip.Id, out var existing) ? existing : create(chip);
            if (index >= rows.Count || !ReferenceEquals(rows[index], row))
            {
                if (ReferenceEquals(row, focused))
                {
                    while (!ReferenceEquals(rows[index], row))
                    {
                        var displaced = rows[index];
                        rows.RemoveAt(index);
                        rows.Add(displaced);
                    }
                }
                else
                {
                    rows.Remove(row);
                    rows.Insert(index, row);
                }
            }
            update(row, chip);
        }

        if (focused is null) return null;
        var focusedIndex = rows.IndexOf(focused);
        if (focusedIndex >= 0 && chips[focusedIndex].Enabled) return focused;
        for (var index = focusedIndex >= 0 ? focusedIndex + 1 : fallbackIndex; index < chips.Count; index++)
            if (chips[index].Enabled) return rows[index];
        return null;
    }

    /// <summary>What an in-place button label update replaces: its visible text when that changed, and its UI Automation
    /// name whenever that changed, even when the text stays (a renumbered clip's Stop still reads "Stop").</summary>
    internal static (bool Text, bool Name) ButtonLabelChanges(string? currentText, string? currentName, string text, string name) =>
        (currentText != text, currentName != name);

    /// <summary>Updates keyed rows in place so unchanged controls and their buttons keep keyboard and Narrator focus.</summary>
    internal static void ReconcileByKey<TControl, TItem>(IList<TControl> rows, IReadOnlyList<TItem> items,
        Func<TControl, string> controlKey, Func<TItem, string> itemKey,
        Func<TItem, TControl> create, Action<TControl, TItem> update) where TControl : class
    {
        var current = rows.ToDictionary(controlKey, StringComparer.Ordinal);
        var kept = items.Select(itemKey).ToHashSet(StringComparer.Ordinal);
        for (var index = rows.Count - 1; index >= 0; index--)
            if (!kept.Contains(controlKey(rows[index]))) rows.RemoveAt(index);

        for (var index = 0; index < items.Count; index++)
        {
            var item = items[index];
            var key = itemKey(item);
            var row = current.TryGetValue(key, out var existing) ? existing : create(item);
            if (index >= rows.Count || !ReferenceEquals(rows[index], row))
            {
                rows.Remove(row);
                rows.Insert(index, row);
            }
            update(row, item);
        }
    }
}

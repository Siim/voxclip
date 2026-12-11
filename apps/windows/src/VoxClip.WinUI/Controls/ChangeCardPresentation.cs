namespace VoxClip.App.Controls;

/// <summary>
/// Pure keyed-part structure and focus rules for the Windows change card (#114 A4), kept UI-free so tests can exercise
/// reconciliation and focus fallback directly on every platform.
/// </summary>
internal static class ChangeCardPresentation
{
    internal const string NextVersionAutomationId = "Chat.ChangeCard.NextVersion";

    internal static string PillAutomationId(string alternateId) => $"Chat.ChangeCard.Version.{alternateId}";
    internal static string VersionRowAutomationId(string alternateId) => $"Chat.ChangeCard.VersionRow.{alternateId}";
    internal static string ControlAutomationId(string key) => $"Chat.ChangeCard.{key}";

    internal static string[] SectionKeys(bool hasAlternates, bool hasVersionWait, bool hasOffer, bool hasOfferReason,
        bool hasCheck, bool hasDisabled, bool hasUndoConfirmation)
    {
        var keys = new List<string> { "header" };
        if (hasAlternates)
        {
            keys.Add("versions");
            if (hasVersionWait) keys.Add("versionWait");
            if (hasOffer) keys.Add("offerActions");
            if (hasOffer && hasOfferReason) keys.Add("offerReason");
        }
        else
        {
            keys.Add("before");
            keys.Add("after");
        }
        if (hasCheck) keys.Add("check");
        keys.Add("controls");
        if (hasDisabled) keys.Add("disabled");
        if (hasUndoConfirmation)
        {
            keys.Add("undoExplanation");
            keys.Add("undoButtons");
        }
        return [.. keys];
    }

    internal static string[] HeaderTrailingKeys(bool hasAlternates) => hasAlternates ? ["pills"] : ["hint"];
    internal static string[] ControlKeys(bool hasAlternates) => hasAlternates
        ? ["Compare", "NextVersion", "Revise", "Undo", "Keep"]
        : ["Compare", "Revise", "Undo", "Keep"];
    internal static int ControlTrailingStart(bool hasAlternates) => hasAlternates ? 2 : 1;
    internal static string[] OfferActionKeys(bool hasTopUp) => hasTopUp ? ["GenerateToHear", "GenerateToHearTopUp"] : ["GenerateToHear"];
    internal static string[] UndoConfirmationKeys() => ["UndoBoth", "Cancel"];

    internal readonly record struct CardItemRect(double X, double Y, double Width, double Height);

    /// <summary>Lays out the change card's action row: single row with trailing actions right-aligned when wide, two
    /// semantic rows below ~360 px when each cluster fits, and full flow wrapping down to 220 px with zero overlap.</summary>
    internal static (double Width, double Height, CardItemRect[] Rects) WrapControls(
        IReadOnlyList<(double Width, double Height)> items, double availableWidth, double spacing = 6, int trailingStart = -1)
    {
        if (items.Count == 0) return (0, 0, []);
        var rects = new CardItemRect[items.Count];
        var finite = double.IsFinite(availableWidth) && availableWidth > 0;
        var singleWidth = 0d;
        var singleHeight = 0d;
        for (var i = 0; i < items.Count; i++)
        {
            if (i > 0) singleWidth += spacing;
            singleWidth += items[i].Width;
            singleHeight = Math.Max(singleHeight, items[i].Height);
        }
        if (!finite || singleWidth <= availableWidth)
        {
            var shift = finite && trailingStart > 0 && trailingStart < items.Count ? availableWidth - singleWidth : 0d;
            var x = 0d;
            for (var i = 0; i < items.Count; i++)
            {
                if (i == trailingStart) x += shift;
                rects[i] = new(x, 0, items[i].Width, items[i].Height);
                x += items[i].Width + spacing;
            }
            var totalWidth = finite && trailingStart > 0 && trailingStart < items.Count ? availableWidth : singleWidth;
            return (totalWidth, singleHeight, rects);
        }

        var breakAtTrailing = false;
        if (trailingStart > 0 && trailingStart < items.Count)
        {
            double leadingWidth = 0, trailingWidth = 0;
            for (var i = 0; i < trailingStart; i++) leadingWidth += (i > 0 ? spacing : 0) + items[i].Width;
            for (var i = trailingStart; i < items.Count; i++) trailingWidth += (i > trailingStart ? spacing : 0) + items[i].Width;
            breakAtTrailing = leadingWidth <= availableWidth && trailingWidth <= availableWidth;
        }

        double cx = 0, cy = 0, lineHeight = 0, widest = 0;
        for (var i = 0; i < items.Count; i++)
        {
            var width = Math.Min(items[i].Width, availableWidth);
            if (cx > 0 && (cx + width > availableWidth || (breakAtTrailing && i == trailingStart)))
            {
                cy += lineHeight + spacing;
                cx = 0;
                lineHeight = 0;
            }
            rects[i] = new(cx, cy, width, items[i].Height);
            cx += width + spacing;
            lineHeight = Math.Max(lineHeight, items[i].Height);
            widest = Math.Max(widest, cx - spacing);
        }
        return (Math.Min(widest, availableWidth), cy + lineHeight, rects);
    }

    /// <summary>Picks which card control holds focus after an in-place refresh. An enabled focused control stays focused;
    /// when cycling disables it, focus moves to the selected version pill, with Next version as the fallback.</summary>
    internal static string? ResolveFocusTarget(string? focusedId, IReadOnlyDictionary<string, bool> enabledById, string? activeAlternateId)
    {
        if (string.IsNullOrEmpty(focusedId)) return null;
        if (enabledById.TryGetValue(focusedId, out var enabled) && enabled) return focusedId;
        if (activeAlternateId is not null)
        {
            var pill = PillAutomationId(activeAlternateId);
            if (enabledById.TryGetValue(pill, out var pillEnabled) && pillEnabled) return pill;
            if (enabledById.TryGetValue(NextVersionAutomationId, out var nextEnabled) && nextEnabled) return NextVersionAutomationId;
        }
        foreach (var (id, isEnabled) in enabledById)
            if (isEnabled) return id;
        return null;
    }
}

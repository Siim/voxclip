using System.Globalization;

namespace VoxClip.App.Controls;

/// <summary>
/// Pure keyed-part structure and focus rules for the Windows change card (#114 A4), kept UI-free so tests can exercise
/// reconciliation and focus fallback directly on every platform.
/// </summary>
internal static class ChangeCardPresentation
{
    internal const string NextVersionAutomationId = "Chat.ChangeCard.NextVersion";
    internal const string GenerateAutomationId = "Chat.ChangeCard.Generate";
    internal const string RaiseCapAutomationId = "Chat.ChangeCard.RaiseCap";
    internal const string PlacePaidAutomationId = "Chat.ChangeCard.PlacePaid";
    internal const string GenerateFirstReason = "Generate to hear this version first.";
    internal const string KeepFirstReason = "Generate this version before keeping it.";
    internal const string GeneratingTitle = "Generating…";
    internal const string PlaceTakeTitle = "Place paid take";
    internal const string PlaceTrackTitle = "Place paid track";

    internal static string VersionRowAutomationId(string alternateId) => $"Chat.ChangeCard.VersionRow.{alternateId}";
    internal static string ControlAutomationId(string key) => $"Chat.ChangeCard.{key}";

    internal static string[] SectionKeys(bool hasAlternates, bool hasCheck, bool hasDisabled, bool hasUndoConfirmation, bool hasOfferActions = false)
    {
        var keys = new List<string> { "header" };
        if (hasAlternates) keys.Add("versions");
        if (hasOfferActions) keys.Add("offerActions");
        keys.Add("before");
        keys.Add("after");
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

    internal static string[] ControlKeys(bool hasAlternates) => hasAlternates
        ? ["Replay", "Compare", "NextVersion", "Revise", "Undo", "Keep"]
        : ["Compare", "Revise", "Undo", "Keep"];
    internal static int ControlTrailingStart(bool hasAlternates) => hasAlternates ? 3 : 1;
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
    /// when cycling disables it, focus moves to the selected version row, with Next version as the fallback.</summary>
    internal static string? ResolveFocusTarget(string? focusedId, IReadOnlyDictionary<string, bool> enabledById, string? activeAlternateId)
    {
        if (string.IsNullOrEmpty(focusedId)) return null;
        if (enabledById.TryGetValue(focusedId, out var enabled) && enabled) return focusedId;
        if (activeAlternateId is not null)
        {
            var selector = VersionRowAutomationId(activeAlternateId);
            if (enabledById.TryGetValue(selector, out var selectable) && selectable) return selector;
            if (enabledById.TryGetValue(NextVersionAutomationId, out var nextEnabled) && nextEnabled) return NextVersionAutomationId;
        }
        foreach (var (id, isEnabled) in enabledById)
            if (isEnabled) return id;
        return null;
    }

    internal sealed record CardOfferAction(string Title, string? Reason, string? TopUpTitle, bool Recovery, string? Notice);

    internal static string GenerateTitle(bool voice, decimal usd) =>
        voice
            ? "Generate to hear · about $" + usd.ToString("0.00", CultureInfo.InvariantCulture)
            : "Generate to hear · $" + usd.ToString("0.00", CultureInfo.InvariantCulture);

    internal static string RaiseCapTitle(decimal usd) =>
        "Raise cap by $" + usd.ToString("0.00", CultureInfo.InvariantCulture) + " & Generate";

    internal static string PriceUpdatedNotice(decimal usd) =>
        "Price updated to $" + usd.ToString("0.00", CultureInfo.InvariantCulture) + ". Click Generate to hear again.";

    internal static string CapReason(decimal left, decimal cap) =>
        "$" + left.ToString("0.00", CultureInfo.InvariantCulture) + " is left of this video's $" + cap.ToString("0.00", CultureInfo.InvariantCulture) + " cap.";

    internal static string VersionPriceSuffix(bool voice, decimal usd) =>
        voice ? "about $" + usd.ToString("0.00", CultureInfo.InvariantCulture) : "$" + usd.ToString("0.00", CultureInfo.InvariantCulture);

    /// <summary>The inline paid action under the version rows. Null when the active version is already bound.</summary>
    internal static CardOfferAction? OfferAction(bool unboundOffer, bool bought, bool generating, bool voice, decimal price,
        string? blockedReason, decimal? left, decimal? cap, bool canTopUp, bool assetReady, string? notice)
    {
        if (!unboundOffer) return null;
        if (generating) return new(GeneratingTitle, GeneratingTitle, null, false, notice);
        if (bought)
        {
            var title = voice ? PlaceTakeTitle : PlaceTrackTitle;
            var waiting = voice ? "The paid take is saved but isn't ready to place." : "The paid track is saved but isn't ready to place.";
            return new(title, assetReady ? null : waiting, null, true, notice);
        }
        var generate = GenerateTitle(voice, price);
        if (blockedReason is not null) return new(generate, blockedReason, null, false, notice);
        if (left is { } remaining && cap is { } limit && price > remaining)
        {
            var topUp = canTopUp && limit > 0 ? Math.Ceiling((price - remaining) * 100) / 100 : (decimal?)null;
            return new(generate, CapReason(remaining, limit), topUp is { } extra && extra > 0 ? RaiseCapTitle(extra) : null, false, notice);
        }
        return new(generate, null, null, false, notice);
    }
}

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
    internal static string[] LeftControlKeys(bool hasAlternates) => hasAlternates ? ["Compare", "NextVersion"] : ["Compare"];
    internal static string[] ActionControlKeys() => ["Revise", "Undo", "Keep"];
    internal static string[] OfferActionKeys(bool hasTopUp) => hasTopUp ? ["GenerateToHear", "GenerateToHearTopUp"] : ["GenerateToHear"];
    internal static string[] UndoConfirmationKeys() => ["UndoBoth", "Cancel"];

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

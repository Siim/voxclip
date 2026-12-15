namespace VoxClip.App.ViewModels;

internal sealed class RightColumnTabs(bool hasMusic = true)
{
    internal const string Transcript = "Transcript";
    internal const string Captions = "Captions";
    internal const string Music = "Music";

    private readonly List<string> available = hasMusic ? [Transcript, Captions, Music, "Rewrite"] : [Transcript, Captions, "Rewrite"];

    internal IReadOnlyList<string> Available => available;

    /// <summary>The pane tab <paramref name="selected"/> shows, or null: the editor's transcript pane only on Transcript while
    /// its body may show. Every other pane is the right column's own, and the column hides all but the one shown, so the
    /// editor's notices sit outside it (r24 D2).</summary>
    internal static string? Pane(string selected, bool transcriptBodyAllowed)
        => selected == Transcript && !transcriptBodyAllowed ? null : selected;
    internal string Selected { get; private set; } = Transcript;

    internal bool Select(string tab)
    {
        if (!available.Contains(tab)) return false;
        Selected = tab;
        return true;
    }

    internal void SetAvailable(string tab, bool visible)
    {
        if (visible && !available.Contains(tab))
        {
            if (tab == "Picture") available.Insert(2, tab);
            else available.Add(tab);
        }
        else if (!visible) Close(tab);
    }

    internal void Open(string tab)
    {
        SetAvailable(tab, true);
        Select(tab);
    }

    internal void Close(string tab)
    {
        if (tab != "Rewrite" && !available.Remove(tab)) return;
        if (Selected == tab) Selected = Transcript;
    }
}

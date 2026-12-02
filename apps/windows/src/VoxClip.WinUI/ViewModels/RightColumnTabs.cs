namespace VoxClip.App.ViewModels;

internal sealed class RightColumnTabs(bool hasMusic = true)
{
    internal const string Chat = "Chat";
    internal const string Captions = "Captions";
    internal const string Music = "Music";

    private readonly List<string> available = hasMusic ? [Chat, Captions, Music] : [Chat, Captions];

    internal IReadOnlyList<string> Available => available;
    internal string Selected { get; private set; } = Chat;

    internal bool Select(string tab)
    {
        if (!available.Contains(tab)) return false;
        Selected = tab;
        return true;
    }

    internal void SetAvailable(string tab, bool visible)
    {
        if (visible && !available.Contains(tab)) available.Add(tab);
        else if (!visible) Close(tab);
    }

    internal void Open(string tab)
    {
        SetAvailable(tab, true);
        Select(tab);
    }

    internal void Close(string tab)
    {
        if (available.Remove(tab) && Selected == tab) Selected = Chat;
    }
}

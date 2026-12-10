using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.Settings;

namespace VoxClip.App.ViewModels;

/// <summary>The clip style card (design §6.6); the decisions are VoxClip.Core's <see cref="ClipStyleCard"/>.</summary>
public sealed partial class EditorViewModel
{
    private bool clipStyleReopened;

    /// <summary>The status bar item reopened the card after a choice.</summary>
    public bool ClipStyleReopened
    {
        get => clipStyleReopened;
        set { if (SetProperty(ref clipStyleReopened, value)) OnPropertyChanged(nameof(ShowsClipStyleCard)); }
    }

    /// <summary>True while the card shows above the clip list.</summary>
    public bool ShowsClipStyleCard => ClipStyleCard.Shows(project, clipStyleReopened, !IsReadOnly && !isLeaving);

    /// <summary>Stores <paramref name="style"/> as one undo step and, when <paramref name="collapse"/>, folds the card.</summary>
    public void ChooseClipStyle(ClipStyle style, IReadOnlySet<string> libraryStyles, bool collapse, StyleKit? defaultKit = null, ClipLookLibrary? looks = null)
    {
        if (isLeaving || IsReadOnly || Busy) return;
        if (collapse && project.ClipStyle is null && defaultKit is not null && style.SameAs(defaultKit.ClipStyle))
            ReplaceProject(ApplyStyleKit(defaultKit, libraryStyles, looks), "Choose clip style");
        else
            RecordClipStyle(ClipStyleCard.Choose(project, style, libraryStyles));
        if (collapse) ClipStyleReopened = false;
    }

    /// <summary>The caption style the active clip renders in (its pick, else the project default); the full video's otherwise.</summary>
    public string CaptionStyleId => ClipCaptionStyles.StyleId(project, project.Edits.ActiveClipId);

    /// <summary>The Captions panel's line: "This clip: Bold Pop · Claude's pick" or "Project default".</summary>
    public string CaptionStyleSource(Func<string, string> name) => ClipCaptionStyles.Source(project, project.Edits.ActiveClipId, name);

    internal string? StyleKitNotice { get; private set; }
    internal (StyleKit? Default, StyleKit? Latest, string? Error) ReadStyleKitsForCard(Func<StyleKitLibrary> openStyleKits)
    {
        StyleKit? defaultKit = null;
        try
        {
            var kits = openStyleKits();
            if (kits.DefaultId is { } defaultId) defaultKit = kits.Kit(defaultId);
            var latest = project.StyleKit is { } snapshot && kits.Kit(snapshot.Id) is { } stored && stored.IsNewerThan(snapshot)
                ? stored : null;
            return (defaultKit, latest, null);
        }
        catch (Exception error) when (error is IOException or FormatException or UnauthorizedAccessException or VoxClipException)
        {
            var message = error is VoxClipException ? $"Couldn't read the style kit: {error.Message}." : error.Message;
            return (defaultKit, null, message);
        }
    }

    internal void SaveMigratedStyleKitForCard(StyleKit? loadedDefault, ClipStyle saved, Func<StyleKitLibrary> openStyleKits)
    {
        if (loadedDefault is not { Id: StyleKit.MigrationId } kit || saved.SameAs(kit.ClipStyle)) return;
        try
        {
            var kits = openStyleKits();
            if (kits.DefaultId == kit.Id)
                kits.Update(kit with { ClipStyle = saved });
        }
        catch (Exception error) when (error is IOException or FormatException or UnauthorizedAccessException or VoxClipException) { }
    }

    internal string? StyleKitUpdateBlockReason(StyleKit? kit) => kit?.Look is not null && project.Edits.ActiveClipId is null
        ? "Select a clip to update it" : null;

    internal bool UpdateToLatestStyleKit(StyleKit kit, IReadOnlySet<string> styles, ClipLookLibrary? looks = null)
    {
        if (isLeaving || IsReadOnly || Busy || project.StyleKit is not { } snapshot || !kit.IsNewerThan(snapshot) ||
            StyleKitUpdateBlockReason(kit) is not null) return false;
        var updated = ApplyStyleKit(kit, styles, looks);
        var previousNotice = StyleKitNotice;
        StyleKitNotice = kit.UpdateNotice(snapshot, project, updated);
        if (ReplaceProject(updated, "Update to latest kit")) return true;
        StyleKitNotice = previousNotice;
        return false;
    }

    private Project ApplyStyleKit(StyleKit kit, IReadOnlySet<string> styles, ClipLookLibrary? looks) =>
        kit.Applying(project, styles, looks: kit.Look is null ? null : looks ?? ClipLookLibrary.Load(SharedResources.ResolveRoot()));

    private void RecordClipStyle(Project next)
    {
        CaptionDrag.Cancel();
        if (next.ClipStyle?.SameAs(project.ClipStyle) == true && next.Captions.StyleId == project.Captions.StyleId
            || next.ClipStyle is null && project.ClipStyle is null && next.Captions.StyleId == project.Captions.StyleId) return;
        PushHistory();
        project = next with { ModifiedAt = DateTimeOffset.UtcNow };
        foreach (var name in new[] { nameof(IsDirty), nameof(CanUndo), nameof(CanRedo), nameof(UndoActionName), nameof(RedoActionName), nameof(ShowsClipStyleCard) }) OnPropertyChanged(name);
        Changed?.Invoke(this, EventArgs.Empty);
    }
}

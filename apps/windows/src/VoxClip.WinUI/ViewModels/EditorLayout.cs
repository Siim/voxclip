using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Settings;

namespace VoxClip.App.ViewModels;

internal enum WorkspaceVariant { ChatCentre, StageCentre, TwoPaneFocus }
internal enum WorkspaceCanvasTab { Viewer, Transcript }

internal static class WorkspaceLayouts
{
    internal const string SettingKey = "ui.layout.variant";
    internal static WorkspaceVariant Parse(string? value) => value switch
    {
        "stageCentre" => WorkspaceVariant.StageCentre,
        "twoPaneFocus" => WorkspaceVariant.TwoPaneFocus,
        _ => WorkspaceVariant.ChatCentre
    };

    internal static WorkspaceVariant Read(AppSettings settings) => Parse(settings.GetString(SettingKey));
    internal static string SettingValue(this WorkspaceVariant variant) => variant switch
    {
        WorkspaceVariant.StageCentre => "stageCentre",
        WorkspaceVariant.TwoPaneFocus => "twoPaneFocus",
        _ => "chatCentre"
    };

    internal static string Title(this WorkspaceVariant variant) => variant switch
    {
        WorkspaceVariant.StageCentre => "Stage Centre",
        WorkspaceVariant.TwoPaneFocus => "Two-Pane Focus",
        _ => "Chat Centre"
    };

    internal static bool StageBeforeChat(this WorkspaceVariant variant) => variant == WorkspaceVariant.StageCentre;
    internal static bool TimelineInCanvas(this WorkspaceVariant variant) => variant == WorkspaceVariant.TwoPaneFocus;
}

/// <summary>The editor's layout rules (delta §3.3, §3.5, §3.7 and §5.1), kept apart from the page so they can be tested.
/// Sizes come in from the page's tokens.</summary>
public static class EditorLayout
{
    internal static (double ProjectsWidth, bool ProjectsRail, bool PanelMenu) WorkspaceLayout(double windowWidth,
        WorkspaceVariant variant = WorkspaceVariant.ChatCentre, double preference = 224) =>
        (windowWidth is > 0 and < 1200 ? 48 : VoxClip.Core.Domain.Shared.ShelfDock.Clamp(preference), windowWidth is > 0 and < 1200, windowWidth < (variant == WorkspaceVariant.ChatCentre ? 1040 : 1200));

    internal static double WorkspaceStageWidth(double pageWidth, double chatMinimum, double splitterWidth, double stageMinimum, double preferredWidth,
        WorkspaceVariant variant = WorkspaceVariant.ChatCentre, double windowWidth = 1280)
    {
        var room = pageWidth - splitterWidth;
        var target = variant switch
        {
            WorkspaceVariant.StageCentre => room - (windowWidth < 1200 ? 435 : 484),
            WorkspaceVariant.TwoPaneFocus => room - Math.Max(chatMinimum, Math.Floor(room * 0.4475)),
            _ => preferredWidth
        };
        return Math.Clamp(target, stageMinimum, Math.Max(stageMinimum, room - chatMinimum));
    }

    internal static (double TimelineHeight, double ViewerHeight) WorkspaceStageHeights(double innerWidth, double availableHeight,
        double chromeHeight, double preferredTimelineHeight, double minimumTimelineHeight, bool timelineMaximized = false)
    {
        const double panelBodyMinimum = 160;
        const double viewerMinimum = 120;
        var spaceAfterPanel = Math.Max(0, availableHeight - chromeHeight - panelBodyMinimum);
        var preferredViewerHeight = Viewer(innerWidth).Height;
        var reservedViewerHeight = timelineMaximized ? 0 : Math.Min(preferredViewerHeight, viewerMinimum);
        var timelineBudget = Math.Min(spaceAfterPanel, Math.Max(minimumTimelineHeight, spaceAfterPanel - reservedViewerHeight));
        var timelineHeight = Math.Min(preferredTimelineHeight, timelineBudget);
        return (timelineHeight, Math.Min(preferredViewerHeight, spaceAfterPanel - timelineHeight));
    }

    internal static (bool Overlay, bool Compact, double Width) ChatLayout(double windowWidth) =>
        (windowWidth < 1200, windowWidth < 1040, windowWidth < 1200 ? 360 : 380);

    public static bool StackMeasuredRow(double availableWidth, double leadingWidth, double trailingWidth, double gap) =>
        leadingWidth > 0 && leadingWidth + trailingWidth + gap > availableWidth;

    /// <summary>The Frame row's order, 9:16 · 1:1 · 16:9 · Original; export.aspect keeps its persisted values.</summary>
    public static IReadOnlyList<ExportAspect> Frames { get; } = [ExportAspect.Portrait, ExportAspect.Square, ExportAspect.Landscape, ExportAspect.Source];

    /// <summary>The v2 right column follows 404 + (W − 1280) × 0.25 within the existing native splitter limits.</summary>
    public static double RightColumnWidth(double windowWidth, double min, double max) => Math.Clamp(404 + (windowWidth - 1280) * 0.25, min, max);

    /// <summary>The width ui.rightColumnWidth holds, kept to the column's own range (300–560 from the tokens; the schema
    /// allows 240–720), or null when the user has never moved the splitter and the column follows
    /// <see cref="RightColumnWidth"/>.</summary>
    public static double? StoredRightColumnWidth(double? stored, double min, double max) =>
        stored is { } width && double.IsFinite(width) ? Math.Clamp(width, min, max) : null;

    /// <summary>The width to store after the user moves the splitter: whole epx in the column's range.</summary>
    public static double? RightColumnWidthToStore(double width, double min, double max) =>
        double.IsFinite(width) ? Math.Clamp(Math.Round(width), min, max) : null;

    /// <summary>Whether the transcript keeps its minimum beside the splitter and a right column of this width.</summary>
    public static bool TranscriptFits(double pageWidth, double splitter, double rightColumn, double transcriptMin) =>
        pageWidth - splitter - rightColumn >= transcriptMin;

    /// <summary>The v2 viewer keeps a 16:9 envelope while the compositor letterboxes the actual export aspect inside it.</summary>
    public static (double Width, double Height) Viewer(double inner)
    {
        var width = double.IsFinite(inner) ? Math.Max(0, inner) : 0;
        return (width, width * 9 / 16);
    }

    public static double CaptionHeaderViewport(double availableForCaptions, double fixedContentHeight, double measuredHeaderHeight) =>
        Math.Clamp(availableForCaptions - fixedContentHeight, 56, Math.Max(56, measuredHeaderHeight));

    /// <summary>Why Export is unavailable for the scope, or null when it can run. The text is the button's tooltip and
    /// accessible description (delta §3.5, placeholder spec §5.4.4), and what Ctrl+E says. While transcription, clip search
    /// or an export runs it is design §14's "Finish the current task first."</summary>
    public static string? ExportBlocked(bool demo, bool videoUnavailable, bool busy, bool hasKeptWords, bool suggestionSelected) =>
        demo ? "Demo projects have no video to export."
        : videoUnavailable ? "Locate the video to export."
        : busy ? "Finish the current task first."
        : !hasKeptWords ? "Keep at least one word before exporting."
        : suggestionSelected ? "Keep this clip to export it."
        : null;
}

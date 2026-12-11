using Microsoft.UI;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.UI.Xaml.Shapes;
using VoxClip.App.Controls;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Media.Frames;
using VoxClip.Media.Pipeline;
using Windows.Foundation;
using Windows.System;
using Windows.UI.Core;

namespace VoxClip.App.Pages;

public sealed partial class EditorPage
{
    private readonly FrameMarkComposer markComposer = new();
    private FrameMarkKind? markTool;
    private FrameMark? pendingMark;
    private ((int, double, string?) Key, (ProjectClipControls? Controls, ClipEffectRect Crop)? Framing)? markFraming;
    private bool readingMarkFraming;
    private readonly List<FrameMarkPoint> markPoints = [];
    private uint? markPointer;
    private int markRevision;

    private Rect MarkBounds()
    {
        if (PreviewImage.Source is not BitmapSource { PixelWidth: > 0, PixelHeight: > 0 } bitmap ||
            MarkSurface.ActualWidth <= 0 || MarkSurface.ActualHeight <= 0) return default;
        var scale = Math.Min(MarkSurface.ActualWidth / bitmap.PixelWidth, MarkSurface.ActualHeight / bitmap.PixelHeight);
        var width = bitmap.PixelWidth * scale;
        var height = bitmap.PixelHeight * scale;
        return new((MarkSurface.ActualWidth - width) / 2, (MarkSurface.ActualHeight - height) / 2, width, height);
    }

    private void UpdateMarkTools(bool? playing)
    {
        var show = FrameMarkComposer.ShowsTool(playing, preview is PreviewEngine);
        MarkTools.Visibility = MarkSurface.Visibility = show ? Visibility.Visible : Visibility.Collapsed;
        if (!show && (markTool is not null || pendingMark is not null)) ResetMarkTool();
        MarkBox.IsEnabled = MarkArrow.IsEnabled = MarkScribble.IsEnabled = show && ViewModel.CanAskClaude;
        var help = ViewModel.CanAskClaude ? "" : "Transcribe to mark the picture";
        ToolTipService.SetToolTip(MarkBox, help.Length > 0 ? help : "Mark with a box");
        ToolTipService.SetToolTip(MarkArrow, help.Length > 0 ? help : "Mark with an arrow");
        ToolTipService.SetToolTip(MarkScribble, help.Length > 0 ? help : "Mark freehand");
        RefreshPictureMark();
    }

    private void RefreshPictureMark()
    {
        MarkSurface.Children.Clear();
        MarkSurface.Background = markTool is null ? null : new SolidColorBrush(Colors.Transparent);
        MarkBox.IsChecked = markTool == FrameMarkKind.Box;
        MarkArrow.IsChecked = markTool == FrameMarkKind.Arrow;
        MarkScribble.IsChecked = markTool == FrameMarkKind.Scribble;
        var aim = agentChat?.Aim;
        MarkClear.IsEnabled = pendingMark is not null || aim?.Kind == AgentAimKind.Mark;
        if (MarkSurface.Visibility != Visibility.Visible || preview?.Position is not { IsPlaying: false } position) return;
        var mark = pendingMark ?? FrameMarkComposer.Shown(aim, previewClipId, position.EditedTime, MarkFraming(aim, position.EditedTime));
        var bounds = MarkBounds();
        if (mark is null || bounds.Width <= 0 || bounds.Height <= 0) return;
        foreach (var stroke in mark.Strokes())
        {
            foreach (var (color, thickness) in new[] { (Colors.Black, 4), (Colors.Gold, 2) })
            {
                var line = new Polyline { Stroke = new SolidColorBrush(color), StrokeThickness = thickness, IsHitTestVisible = false,
                    StrokeLineJoin = PenLineJoin.Round, StrokeStartLineCap = PenLineCap.Round, StrokeEndLineCap = PenLineCap.Round };
                foreach (var point in stroke) line.Points.Add(new(bounds.X + point.X * bounds.Width, bounds.Y + point.Y * bounds.Height));
                MarkSurface.Children.Add(line);
            }
        }
    }

    private void MarkSurfaceSizeChanged(object sender, SizeChangedEventArgs args) => RefreshPictureMark();

    /// <summary>The paused frame's picture mapping for the mark overlay, read again whenever the preview installs a new
    /// render (crop, flip, rotation or reframing changed), the playhead moves or the clip changes.</summary>
    private (ProjectClipControls? Controls, ClipEffectRect Crop)? MarkFraming(AgentAim? aim, double editedTime)
    {
        if (aim is not { Kind: AgentAimKind.Mark, Seconds: { } seconds } || Math.Abs(editedTime - seconds) >= 0.02 ||
            preview is not PreviewEngine engine) return null;
        var key = (engine.SnapshotRevision, editedTime, previewClipId);
        if (markFraming is { } cached && cached.Key == key) return cached.Framing;
        if (!readingMarkFraming) _ = ReadMarkFramingAsync(engine, key);
        return null;
    }

    private async Task ReadMarkFramingAsync(PreviewEngine engine, (int, double, string?) key)
    {
        readingMarkFraming = true;
        try { markFraming = (key, await engine.MarkFramingAsync(lifetime.Token)); }
        catch (OperationCanceledException) { return; }
        catch (VoxClipException) { markFraming = (key, null); }
        catch (InvalidOperationException) { markFraming = (key, null); }
        finally { readingMarkFraming = false; }
        RefreshPictureMark();
    }

    private void MarkToolClicked(object sender, RoutedEventArgs args)
    {
        var next = ReferenceEquals(sender, MarkBox) ? FrameMarkKind.Box : ReferenceEquals(sender, MarkArrow) ? FrameMarkKind.Arrow : FrameMarkKind.Scribble;
        var select = markTool != next;
        ResetMarkTool();
        markTool = select ? next : null;
        RefreshPictureMark();
    }

    private void MarkClearClicked(object sender, RoutedEventArgs args)
    {
        ResetMarkTool();
        if (agentChat is { Aim.Kind: AgentAimKind.Mark } chat) chat.SetAim(null);
        RefreshPictureMark();
    }

    private void ResetMarkTool()
    {
        markRevision++;
        markTool = null;
        pendingMark = null;
        markPointer = null;
        markPoints.Clear();
        MarkSurface.ReleasePointerCaptures();
    }

    private void MarkPointerPressed(object sender, PointerRoutedEventArgs args)
    {
        var pointer = args.GetCurrentPoint(MarkSurface);
        var bounds = MarkBounds();
        if (markTool is null || markPointer is not null || !pointer.Properties.IsLeftButtonPressed || bounds.Width <= 0 ||
            bounds.Height <= 0 || !bounds.Contains(pointer.Position) || !MarkSurface.CapturePointer(args.Pointer)) return;
        markPointer = args.Pointer.PointerId;
        markPoints.Clear();
        markPoints.Add(Normalized(pointer.Position, bounds));
        args.Handled = true;
    }

    private void MarkPointerMoved(object sender, PointerRoutedEventArgs args)
    {
        if (markPointer != args.Pointer.PointerId) return;
        DrawMark(args.GetCurrentPoint(MarkSurface).Position);
        args.Handled = true;
    }

    private void MarkPointerReleased(object sender, PointerRoutedEventArgs args)
    {
        if (markPointer != args.Pointer.PointerId) return;
        DrawMark(args.GetCurrentPoint(MarkSurface).Position);
        var mark = pendingMark;
        markPointer = null;
        MarkSurface.ReleasePointerCapture(args.Pointer);
        pendingMark = null;
        markPoints.Clear();
        RefreshPictureMark();
        if (mark is not null) _ = CommitPictureMark(mark);
        args.Handled = true;
    }

    private void MarkPointerLost(object sender, PointerRoutedEventArgs args)
    {
        if (markPointer != args.Pointer.PointerId) return;
        markPointer = null;
        pendingMark = null;
        markPoints.Clear();
        RefreshPictureMark();
    }

    private static FrameMarkPoint Normalized(Point point, Rect bounds) => new(
        Math.Clamp((point.X - bounds.X) / bounds.Width, 0, 1), Math.Clamp((point.Y - bounds.Y) / bounds.Height, 0, 1));

    private void DrawMark(Point point)
    {
        var bounds = MarkBounds();
        if (bounds.Width <= 0 || bounds.Height <= 0 || markPoints.Count == 0) return;
        var start = markPoints[0];
        var end = Normalized(point, bounds);
        if (markTool == FrameMarkKind.Scribble)
        {
            if (markPoints.Count == FrameMark.MaximumPoints)
                for (var index = markPoints.Count - 1; index > 0; index -= 2) markPoints.RemoveAt(index);
            if (markPoints[^1] != end) markPoints.Add(end);
        }
        pendingMark = markTool switch
        {
            FrameMarkKind.Box => FrameMark.Box(new(Math.Min(start.X, end.X), Math.Min(start.Y, end.Y), Math.Abs(start.X - end.X), Math.Abs(start.Y - end.Y))),
            FrameMarkKind.Arrow => FrameMark.Arrow(start, end),
            FrameMarkKind.Scribble => FrameMark.Scribble(markPoints),
            _ => null,
        };
        RefreshPictureMark();
    }

    // The still and its label take the edited time from the Core mapping of the mark's source frame (ADR-R48); this viewer's
    // still reads the edit plan's clock, so the clip's speed doesn't move the frame. Off the mark's clip, or while playing,
    // the still comes from the mark's recording instead.
    private Task<LlmImage?> RecaptureMark(AgentAim aim, CancellationToken ct) =>
        AgentChatViewModel.RecaptureMarkAsync(aim, ViewModel.Project, previewClipId, preview?.Position.IsPlaying == true,
            preview is PreviewEngine engine ? engine.RecaptureMarkAsync : null,
            key => ViewModel.RecordingReference(key) is { } reference ? ViewModel.ResolvedRecordingPath(reference) : null,
            (path, mark, token) => Task.Run(() => MarkedSourceFrame.Image(path, mark, token), token), ct);

    private void MarkKeyDown(object sender, KeyRoutedEventArgs args)
    {
        if (args.Key == VirtualKey.Z && Pressed(VirtualKey.Control) && agentChat is { } chat && chat.UndoMark(markComposer)) { }
        else if (args.Key == VirtualKey.Escape && markTool is not null) ResetMarkTool();
        else if (markTool != FrameMarkKind.Box || MarkBox.FocusState == FocusState.Unfocused) return;
        else if (args.Key == VirtualKey.Enter)
        {
            if (pendingMark is { } box) { pendingMark = null; _ = CommitPictureMark(box); }
            else pendingMark = FrameMarkComposer.KeyboardBox;
        }
        else if (args.Key is VirtualKey.Left or VirtualKey.Right or VirtualKey.Up or VirtualKey.Down)
        {
            var dx = args.Key == VirtualKey.Left ? -0.02 : args.Key == VirtualKey.Right ? 0.02 : 0;
            var dy = args.Key == VirtualKey.Up ? -0.02 : args.Key == VirtualKey.Down ? 0.02 : 0;
            pendingMark = FrameMarkComposer.Nudge(pendingMark ?? FrameMarkComposer.KeyboardBox, dx, dy, Pressed(VirtualKey.Shift));
        }
        else return;
        args.Handled = true;
        RefreshPictureMark();
    }

    private static bool Pressed(VirtualKey key) => (InputKeyboardSource.GetKeyStateForCurrentThread(key) & CoreVirtualKeyStates.Down) != 0;

    private async Task CommitPictureMark(FrameMark shown)
    {
        if (preview is not PreviewEngine engine || engine.Position is not { IsPlaying: false } position || agentChat is not { } chat) return;
        var revision = ++markRevision;
        var clip = previewClipId;
        var previous = chat.Aim;
        try
        {
            var result = await engine.MarkPictureAsync(clip, position.EditedTime, shown, lifetime.Token);
            if (result is not { } mark || revision != markRevision || preview != engine || clip != previewClipId || engine.Position != position || chat.Aim != previous ||
                AgentAim.Mark(clip, position.EditedTime, mark.Aim.Shape!, ViewModel.Project) is not { } aim) return;
            markComposer.Remember(new(aim, previous, mark.Image));
            chat.SetAim(aim);
            Ui.Announce(MarkTools, chat.AimLabel(aim) ?? "Picture marked", "PictureMark");
            RevealChat();
        }
        catch (OperationCanceledException) { }
        catch (VoxClipException) { }
        catch (InvalidOperationException) { }
    }
}

#if DEBUG
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using VoxClip.App.Controls;
using VoxClip.App.ViewModels;
using Windows.Foundation;

namespace VoxClip.App.Pages;

public sealed partial class EditorPage
{
    internal async Task DebugLayoutGateAsync(MainWindow window, string output, List<string> checks)
    {
        var root = (FrameworkElement)window.Content;
        var initial = window.AppWindow.Size;
        var theme = root.RequestedTheme;
        var savedDraft = agentChat?.Draft;
        var savedPlayhead = ViewModel.SourceTime;
        var observations = new List<object>();
        var failures = new List<Exception>();
        async Task Inspect(Func<Task> inspect)
        {
            try { await inspect(); }
            catch (Exception exception) when (exception is not OutOfMemoryException) { failures.Add(exception); }
        }
        try
        {
            foreach (var item in new[] { (1440, 900, 444, ElementTheme.Light), (1440, 900, 444, ElementTheme.Dark),
                (1280, 800, 404, ElementTheme.Light), (1440, 900, 300, ElementTheme.Light),
                (1440, 900, 560, ElementTheme.Light), (760, 600, 300, ElementTheme.Light), (1000, 800, 0, ElementTheme.Light) })
            {
                if (Environment.GetEnvironmentVariable("VOXCLIP_NATIVE_DIAGNOSTIC") == "bounds-critical" &&
                    item.Item3 != 560 && item.Item1 != 760) continue;
                root.RequestedTheme = item.Item4;
                var scale = XamlRoot.RasterizationScale;
                window.AppWindow.Resize(new((int)(item.Item1 * scale), (int)(item.Item2 * scale)));
                await Task.Delay(200);
                ShowViewer(item.Item3 > 0);
                if (item.Item3 is 300 or 560) RightColumn.Width = new(item.Item3);
                await Task.Delay(100);
                UpdateLayout();
                NativeRequire(Math.Abs(ClipBarHost.ActualHeight - Math.Max(Commands.DesiredSize.Height, ExportHost.DesiredSize.Height)) <= 4 &&
                    Math.Abs(TimelineHost.ActualHeight - Timeline.ActualHeight - TimelineHost.BorderThickness.Top) <= 4,
                    "Native command row/timeline differ from the mockups by more than 4 epx.");
                var expectedRight = item.Item3;
                if (expectedRight > 0)
                    NativeRequire(RightPane.Visibility == Visibility.Visible && Math.Abs(RightColumn.ActualWidth - expectedRight) <= 4,
                        "Native right column differs from the mockup by more than 4 epx.");
                else NativeRequire(RightPane.Visibility == Visibility.Visible && PreviewPane.Visibility == Visibility.Collapsed
                    && FrameRow.Visibility == Visibility.Collapsed, "Compact mockup did not hide the viewer while keeping Stage visible.");
                observations.Add(new { Width = item.Item1, Theme = item.Item4.ToString(), Command = ClipBarHost.ActualHeight,
                    Timeline = Timeline.ActualHeight, Right = RightColumn.ActualWidth, expectedRight, RightVisible = RightPane.Visibility.ToString() });
                var label = $"layout-{item.Item1}-{item.Item3}-{item.Item4}";
                if (expectedRight > 0)
                {
                    var elapsed = TransportElapsed.Text; var total = TransportTotal.Text; var ai = AiModified.Visibility;
                    var state = mediaState;
                    try
                    {
                        TransportElapsed.Text = "9:59:59.9"; TransportTotal.Text = " / 9:59:59.9"; AiModified.Visibility = Visibility.Visible;
                        await Inspect(() => captions!.DebugFitStatesAsync(name => DebugRightColumnBoundsAsync(window, output, label + "-" + name,
                            name == "fine-tune" ? ColumnFitState.FineTune : ColumnFitState.Captions)));
                        foreach (var unavailable in new[] { EditorMediaState.Missing, EditorMediaState.Corrupt })
                        {
                            mediaState = unavailable; SizeStage();
                            await Inspect(() => DebugRightColumnBoundsAsync(window, output, label + "-" + unavailable));
                        }
                    }
                    finally { TransportElapsed.Text = elapsed; TransportTotal.Text = total; AiModified.Visibility = ai; mediaState = state; SizeStage(); }
                }
                await NativeImageAsync(window, output, label);
                if (item.Item1 == 760)
                {
                    await DebugClampedTimelineAsync();
                    checks.Add("760×600 missing media keeps a full lane viewport and the bottom lane reachable");
                }
            }
            await File.WriteAllTextAsync(Path.Combine(output, "layout-geometry.json"), JsonSerializer.Serialize(observations, new JsonSerializerOptions { WriteIndented = true }));
            rightContent?.Select(RightColumnTabs.Transcript);
            if (agentChat is { } reviewChat && chatView is { } thread && reviewChat.ReviewRows.FirstOrDefault() is { } review)
            {
                var bounds = (RightColumn.ActualWidth, TimelineHost.ActualHeight, TimelineShown);
                reviewChat.OpenReviewRow(review);
                await NativeWaitAsync(() => thread.ChangeCardHost.IsLoaded && thread.ChangeCardHost.ActualHeight > 0,
                    "Change card did not reach its reply.");
                NativeRequire(NativeDescendants(ChatHost).Count(item => AutomationProperties.GetAutomationId(item) == "Chat.ChangeCard") == 1
                    && bounds == (RightColumn.ActualWidth, TimelineHost.ActualHeight, TimelineShown), "Review moved the stage or duplicated the card.");
                NativeRequire(FocusManager.GetFocusedElement(XamlRoot) is DependencyObject focused && InputState.DescendsFrom(focused, thread.ChangeCardHost),
                    "Reply decision did not take focus.");
                reviewChat.CloseChangeCard();
                reviewChat.ShowChanges = false;
                checks.Add("One focused reply decision preserves stage bounds");
            }
            var chatFocus = chatView?.WorkspaceFocusTarget;
            NativeRequire(chatFocus?.Focus(FocusState.Programmatic) == true, "Chat must take focus before the layout change.");
            ApplyWorkspaceLayout(WorkspaceVariant.TwoPaneFocus);
            NativeRequire(canvasTab == WorkspaceCanvasTab.Transcript && TranscriptPane.Visibility == Visibility.Visible
                && ReferenceEquals(FocusManager.GetFocusedElement(XamlRoot), chatFocus), "Entering the canvas must retain Transcript and Chat focus.");
            var beforeNotes = (canvasTab, canvasViewerVisible, canvasTimelineVisible, ChatOn);
            OpenRecordingNotes(ViewModel.Project.Media.Source.ContentKey);
            NativeRequire(ViewModel.NotesMode is not null && PreviewPane.Visibility == Visibility.Visible,
                "Notes must show the raw Stage from the Transcript tab.");
            UpdateLayout();
            var notesBack = NativeDescendants(ChatHost).OfType<Button>().Single(button => Equals(button.Content, "‹ Back to your edit"));
            NativeRequire(notesBack.Focus(FocusState.Keyboard), "Back in Notes must take focus.");
            NativeGateInput.Key(0x20);
            await NativeWaitAsync(() => ViewModel.NotesMode is null, "Back did not close Notes.");
            NativeRequire(beforeNotes == (canvasTab, canvasViewerVisible, canvasTimelineVisible, ChatOn)
                && TranscriptPane.Visibility == Visibility.Visible, "Back must restore Transcript and the previous panes.");
            OpenRecordingNotes(ViewModel.Project.Media.Source.ContentKey);
            UpdateLayout();
            var escapeTarget = NativeDescendants(ChatHost).OfType<TextBox>().First();
            NativeRequire(escapeTarget.Focus(FocusState.Keyboard), "Notes input must take focus before Escape.");
            NativeGateInput.Key(0x1b);
            await NativeWaitAsync(() => ViewModel.NotesMode is null, "Escape did not close Notes.");
            NativeRequire(beforeNotes == (canvasTab, canvasViewerVisible, canvasTimelineVisible, ChatOn)
                && TranscriptPane.Visibility == Visibility.Visible, "Escape must restore Transcript and the previous panes.");
            SelectCanvasTab(WorkspaceCanvasTab.Viewer);
            UpdateLayout();
            var splitMaximized = timelineMaximized;
            var normalCanvasHeight = CanvasTimelineRow.Height.Value;
            ToggleTimelineMaximized();
            NativeRequire(CanvasTimelineRow.Height.Value > normalCanvasHeight && timelineMaximized == splitMaximized,
                "Maximizing must grow the canvas timeline without overwriting split-view sizing.");
            ToggleTimelineMaximized();
            foreach (var split in new[] { WorkspaceVariant.ChatCentre, WorkspaceVariant.StageCentre })
            {
                ToggleShellTimeline();
                NativeRequire(!TimelineShown, "The canvas timeline must be hidden before switching layouts.");
                ApplyWorkspaceLayout(split);
                UpdateLayout();
                NativeRequire(TimelineShown && Timeline.FocusTarget.Focus(FocusState.Keyboard), "The split timeline must take keyboard focus.");
                ToggleShellTimeline();
                OpenRecordingNotes(ViewModel.Project.Media.Source.ContentKey);
                var showTimeline = ShellCommands().Single(command => command.Id == "view.timeline");
                NativeRequire(showTimeline.Title == "Show timeline" && !showTimeline.TryExecute()
                    && showTimeline.Detail == "Notes mode shows the recording's own timeline", "View must explain why the split timeline stays hidden in Notes.");
                ToggleShellTimeline();
                NativeRequire(TimelineHost.Visibility == Visibility.Collapsed, "The direct timeline shortcut must also leave only the Notes timeline.");
                CloseRecordingNotes();
                NativeRequire(!TimelineShown, "Closing Notes must preserve the hidden split timeline.");
                ToggleShellTimeline();
                NativeRequire(Timeline.FocusTarget.Focus(FocusState.Keyboard), "The restored split timeline must take keyboard focus.");
                ApplyWorkspaceLayout(WorkspaceVariant.TwoPaneFocus);
                NativeRequire(canvasTab == WorkspaceCanvasTab.Viewer && TimelineHost.Visibility == Visibility.Visible,
                    "Entering Two-Pane Focus must reveal the focused timeline.");
                ShowViewer(false);
                NativeRequire(PreviewPane.Visibility == Visibility.Collapsed, "The canvas viewer must be hidden before switching layouts.");
                ApplyWorkspaceLayout(split);
                ShowViewer(true);
                UpdateLayout();
                NativeRequire(PreviewPane.Visibility == Visibility.Visible && PreviewBack.Focus(FocusState.Keyboard),
                    "The split viewer must take keyboard focus.");
                ApplyWorkspaceLayout(WorkspaceVariant.TwoPaneFocus);
                NativeRequire(canvasTab == WorkspaceCanvasTab.Viewer && PreviewPane.Visibility == Visibility.Visible,
                    "Entering Two-Pane Focus must reveal the focused viewer.");
            }
            SelectCanvasTab(WorkspaceCanvasTab.Transcript);
            NativeRequire(CanvasTranscript.Focus(FocusState.Programmatic), "The Transcript canvas tab must take focus.");
            ApplyWorkspaceLayout(WorkspaceVariant.StageCentre);
            NativeRequire(ReferenceEquals(FocusManager.GetFocusedElement(XamlRoot), Transcript), "Leaving the Transcript canvas tab must focus the transcript.");
            NativeRequire(rightContent?.Select(RightColumnTabs.Captions) == true, "The Captions panel must be selectable.");
            var chat = agentChat ?? throw new InvalidOperationException("Chat must be mounted for the layout matrix.");
            const string draft = "Trim the invented pause.";
            chat.Draft = draft;
            ViewModel.SourceTime = 1.25;
            var project = ViewModel.Project;
            var turns = chat.Turns.Select(row => row.Turn.Id).ToArray();
            var actions = ShellCommands().Select(command => command.Id).ToArray();
            foreach (var variant in Enum.GetValues<WorkspaceVariant>())
            {
                ApplyWorkspaceLayout(variant);
                foreach (var width in new[] { 960, 1280, 1440 })
                {
                    var scale = XamlRoot.RasterizationScale;
                    window.AppWindow.Resize(new((int)(width * scale), (int)(800 * scale)));
                    await Task.Delay(200);
                    UpdateLayout();
                    NativeRequire(ChatRegion.ActualWidth >= 419 && StageRegion.ActualWidth >= 299, $"{variant.Title()} did not fit at {width}.");
                    NativeRequire((Grid.GetColumn(StageRegion) < Grid.GetColumn(ChatRegion)) == variant.StageBeforeChat(), "Stage and Chat are out of reading order.");
                    NativeRequire(ReferenceEquals(TimelineHost.Parent, StageRegion) == variant.TimelineInCanvas(), "Timeline is not in the expected region.");
                    NativeRequire(ReferenceEquals(ViewModel.Project, project) && ReferenceEquals(agentChat, chat) && chat.Draft == draft
                        && ViewModel.SourceTime == 1.25 && chat.Turns.Select(row => row.Turn.Id).SequenceEqual(turns), "Switching layout must preserve the open project, playhead and Chat.");
                    NativeRequire(captions?.Visibility == Visibility.Visible && TranscriptPane.Visibility == Visibility.Collapsed,
                        "The selected Captions panel must not be covered by Transcript.");
                    var focusTargets = FocusRegions().Select(region => region.Target()).ToArray();
                    NativeRequire(focusTargets.Contains(chatFocus) && focusTargets.Contains(PreviewPlay)
                        && focusTargets.Contains(captions?.FocusTarget) && focusTargets.Contains(Timeline.FocusTarget)
                        && (!variant.TimelineInCanvas() || focusTargets.Contains(SelectedCanvasButton)), "F6 must reach the live actions in the rearranged regions.");
                    var commands = ShellCommands();
                    NativeRequire(commands.Select(command => command.Id).SequenceEqual(actions)
                        && commands.All(command => command.IsEnabled || !string.IsNullOrWhiteSpace(command.UnavailableReason)), "Every editor action must be reachable or explain why it is unavailable.");
                    if (variant.TimelineInCanvas())
                    {
                        ShowViewer(false);
                        NativeRequire(canvasTab == WorkspaceCanvasTab.Viewer && PreviewPane.Visibility == Visibility.Collapsed
                            && TimelineHost.Visibility == Visibility.Visible && captions?.Visibility == Visibility.Visible,
                            "Hide Viewer must leave Timeline and the selected panel in place.");
                        ShowViewer(true);
                        NativeRequire(PreviewPane.Visibility == Visibility.Visible, "Show Viewer must restore the live canvas viewer.");
                        ToggleShellTimeline();
                        NativeRequire(canvasTab == WorkspaceCanvasTab.Viewer && PreviewPane.Visibility == Visibility.Visible
                            && TimelineHost.Visibility == Visibility.Collapsed && captions?.Visibility == Visibility.Visible,
                            "Hide Timeline must leave Viewer and the selected panel in place.");
                        ToggleShellTimeline();
                        NativeRequire(TimelineHost.Visibility == Visibility.Visible, "Show Timeline must restore the live canvas timeline.");

                        CanvasTabClicked(CanvasTranscript, new());
                        UpdateLayout();
                        var transcriptTargets = FocusRegions().Select(region => region.Target()).ToArray();
                        NativeRequire(canvasTab == WorkspaceCanvasTab.Transcript && TranscriptPane.Visibility == Visibility.Visible
                            && transcriptTargets.Contains(CanvasTranscript) && transcriptTargets.Contains(Transcript)
                            && Transcript.Focus(FocusState.Keyboard) && ReferenceEquals(FocusManager.GetFocusedElement(XamlRoot), Transcript),
                            "F6 must reach the live Transcript from its canvas tab.");
                        var transcriptCommands = ShellCommands();
                        NativeRequire(transcriptCommands.Select(command => command.Id).SequenceEqual(actions)
                            && transcriptCommands.All(command => command.IsEnabled || !string.IsNullOrWhiteSpace(command.UnavailableReason)),
                            "The Transcript canvas must keep all editor commands reachable or explain why they are unavailable.");
                        var cutsShown = ShowCuts.IsChecked;
                        var cuts = transcriptCommands.Single(command => command.Id == "view.cuts");
                        NativeRequire(cuts.TryExecute() && ShowCuts.IsChecked != cutsShown && canvasTab == WorkspaceCanvasTab.Transcript,
                            "Show or hide cuts must work without leaving the Transcript canvas.");
                        cuts.TryExecute();
                        NativeRequire(transcriptCommands.Single(command => command.Id == "view.timeline").TryExecute()
                            && canvasTab == WorkspaceCanvasTab.Viewer && TimelineHost.Visibility == Visibility.Visible,
                            "Show Timeline must be reachable from the Transcript canvas.");
                        rightContent?.Select(RightColumnTabs.Captions);
                    }
                    checks.Add($"{variant.Title()} retains live actions, editor state and region minimums at {width}");
                }
            }
            if (failures.Count > 0) throw new AggregateException("Right-column matrix bounds failed.", failures);
            checks.Add("light/dark/1280/compact native geometry: command row, timeline and right column within 4 epx of mockup; compact viewer collapses first");
        }
        finally
        {
            if (agentChat is { } chat && savedDraft is not null) chat.Draft = savedDraft;
            ViewModel.SourceTime = savedPlayhead;
            ApplyWorkspaceLayout(window.Shell.WorkspaceVariant);
            root.RequestedTheme = theme;
            window.AppWindow.Resize(initial);
            await Task.Delay(100);
            ShowViewer(true);
        }
    }
    private async Task DebugClampedTimelineAsync()
    {
        var scroll = ((Grid)Timeline.Content).Children.OfType<ScrollViewer>().Single();
        var originalMaxHeight = TimelineHost.MaxHeight;
        var originalOffset = scroll.VerticalOffset;
        var originalState = mediaState;
        var originalNotice = ViewModel.Notice;
        var originalReadOnly = ViewModel.IsReadOnly;
        async Task ReachBottomAsync()
        {
            scroll.ChangeView(null, scroll.ScrollableHeight, null, disableAnimation: true);
            await Task.Delay(100);
            NativeRequire(scroll.VerticalOffset + scroll.ViewportHeight >= scroll.ExtentHeight - 1,
                "The bottom lane is unreachable in the clamped timeline.");
        }
        try
        {
            TimelineHost.MaxHeight = TimelineLayout.ToolbarHeight + 48;
            UpdateLayout();
            NativeRequire(scroll.ViewportHeight > 0 && scroll.ScrollableHeight > 0, "The clamped timeline has no lane scroll viewport.");
            await ReachBottomAsync();

            TimelineHost.MaxHeight = originalMaxHeight;
            mediaState = EditorMediaState.Missing;
            ViewModel.SetMediaUnavailable(true);
            ViewModel.Notice = EditorMediaPresentation.Notice(mediaState, EditorMediaPresentation.FileName(ViewModel.Project.Media.Source.AbsolutePath));
            SizeStage();
            await Task.Delay(100);
            UpdateLayout();
            NativeRequire(EditorNotice.IsOpen && EditorNotice.ActualHeight > 0, "The missing-media warning is not visible.");
            NativeRequire(scroll.ViewportHeight + 1 >= Timeline.MinimumLaneViewportHeight && scroll.ScrollableHeight > 0,
                "The missing-media warning leaves less than a full lane viewport.");
            await ReachBottomAsync();
        }
        finally
        {
            TimelineHost.MaxHeight = originalMaxHeight;
            mediaState = originalState;
            ViewModel.SetMediaUnavailable(originalReadOnly);
            ViewModel.Notice = originalNotice;
            SizeStage();
            UpdateLayout();
            scroll.ChangeView(null, originalOffset, null, disableAnimation: true);
        }
    }

    internal async Task DebugCaptionGateAsync(MainWindow window, string output, List<string> checks)
    {
        var hwnd = WinRT.Interop.WindowNative.GetWindowHandle(window);
        NativeGateInput.Key(0x1b); NativeGateInput.Key(0x12); NativeGateInput.SetForegroundWindow(hwnd);
        NativeRequire(NativeGateInput.GetForegroundWindow() == hwnd, "Caption pointer probe has no foreground ownership.");
        ViewModel.SetMediaUnavailable(false);
        ViewModel.Apply(new VoxClip.Core.Domain.Editing.EditOperation.SetActiveClip(null));
        ShowViewer(true);
        var attempt = 0;
        async Task Begin()
        {
            var snapshot = await SnapshotAsync(CancellationToken.None);
            CaptionDrag.Update(snapshot.Captions, 0);
            EditorRoot.UpdateLayout();
            await DebugSettleColumnAsync();
            var target = NativeDescendants(CaptionDrag).OfType<FrameworkElement>().Single(element => AutomationProperties.GetName(element) == "Caption position. Drag to move captions.");
            var point = target.TransformToVisual(window.Content).TransformPoint(new Point(target.ActualWidth / 2, target.ActualHeight / 2));
            var screen = new NativeGateInput.NativePoint();
            NativeRequire(NativeGateInput.ClientToScreen(hwnd, ref screen), "Caption client-to-screen failed.");
            var scale = XamlRoot.RasterizationScale;
            var hit = new Point(screen.X + (int)(point.X * scale), screen.Y + (int)(point.Y * scale));
            var top = target.TransformToVisual(window.Content).TransformPoint(default);
            await File.AppendAllTextAsync(Path.Combine(output, "caption-hits.jsonl"), JsonSerializer.Serialize(new
            {
                Attempt = ++attempt, At = DateTimeOffset.UtcNow, Screen = hit, Local = point, Scale = scale,
                Overlay = new Rect(top.X, top.Y, target.ActualWidth, target.ActualHeight),
                HitElements = VisualTreeHelper.FindElementsInHostCoordinates(point, (UIElement)window.Content)
                    .OfType<FrameworkElement>().Select(element => new { Type = element.GetType().Name,
                        Name = AutomationProperties.GetName(element), Id = AutomationProperties.GetAutomationId(element) }).Take(12).ToArray()
            }) + Environment.NewLine);
            NativeGateInput.SetCursorPos((int)hit.X, (int)hit.Y);
            var inputElapsed = System.Diagnostics.Stopwatch.StartNew();
            NativeGateInput.Mouse(2);
            while (!CaptionDrag.IsDragging && inputElapsed.Elapsed < TimeSpan.FromSeconds(2)) await Task.Delay(20);
            await File.AppendAllTextAsync(Path.Combine(output, "caption-input-ack.jsonl"), JsonSerializer.Serialize(new
                { Attempt = attempt, At = DateTimeOffset.UtcNow, Dragging = CaptionDrag.IsDragging, Milliseconds = inputElapsed.Elapsed.TotalMilliseconds }) + Environment.NewLine);
            NativeRequire(CaptionDrag.IsDragging, "Native left-down did not begin caption drag.");
            NativeGateInput.SetCursorPos(screen.X + (int)((point.X - 40) * scale), screen.Y + (int)((point.Y - 25) * scale));
            await Task.Delay(100);
        }
        async Task Release()
        {
            NativeGateInput.Mouse(4);
            var elapsed = System.Diagnostics.Stopwatch.StartNew();
            while (CaptionDrag.IsDragging && elapsed.Elapsed < TimeSpan.FromSeconds(2)) await Task.Delay(20);
            NativeRequire(!CaptionDrag.IsDragging, "Native left-up did not finish caption drag.");
            await Task.Delay(150);
        }
        var initial = CaptionFineTune.StoredPosition(ViewModel.Project);
        var initialAspect = ViewModel.Project.Export.Aspect;
        var originalPath = window.ProjectPath;
        try
        {
            await Begin();
            await NativeImageAsync(window, output, "caption-drag-guides");
            await Release();
            var moved = CaptionFineTune.StoredPosition(ViewModel.Project);
            NativeRequire(moved != initial, "Native drag did not commit a new position.");
            ViewModel.Undo(); NativeRequire(CaptionFineTune.StoredPosition(ViewModel.Project) == initial, "Caption drag did not undo in one step.");
            ViewModel.Redo(); NativeRequire(CaptionFineTune.StoredPosition(ViewModel.Project) == moved, "Caption drag redo did not restore its position.");
            await Begin(); ViewModel.Undo();
            NativeRequire(!CaptionDrag.IsDragging, "Undo left the native caption drag live.");
            await Release(); NativeRequire(CaptionFineTune.StoredPosition(ViewModel.Project) == initial, "Stale native release overwrote Undo.");
            await Begin(); ViewModel.Redo();
            NativeRequire(!CaptionDrag.IsDragging, "Redo left the native caption drag live.");
            await Release(); NativeRequire(CaptionFineTune.StoredPosition(ViewModel.Project) == moved, "Stale native release overwrote Redo.");
            await Begin(); ViewModel.SetExport(ViewModel.Project.Export with { Aspect = initialAspect == VoxClip.Core.Domain.Shared.ExportAspect.Portrait
                ? VoxClip.Core.Domain.Shared.ExportAspect.Landscape : VoxClip.Core.Domain.Shared.ExportAspect.Portrait });
            NativeRequire(!CaptionDrag.IsDragging, "Aspect switch left native caption drag live.");
            var switched = ViewModel.Project.Captions;
            await Release(); NativeRequire(ViewModel.Project.Captions == switched, "Stale native release wrote a different aspect.");
            ViewModel.SetExport(ViewModel.Project.Export with { Aspect = initialAspect });
            await Begin();
            ViewModel.SetTranscript(ViewModel.Project.Transcript!);
            NativeRequire(!CaptionDrag.IsDragging, "Transcript reload left the native caption drag live.");
            var reloaded = ViewModel.Project.Captions;
            await Release(); NativeRequire(ViewModel.Project.Captions == reloaded, "Stale native release changed reloaded captions.");
            var reloadPath = Path.Combine(output, "caption-reload.voxclip");
            await File.WriteAllTextAsync(reloadPath, VoxClip.Core.Domain.Shared.ProjectSerialization.Serialize(ViewModel.Project));
            await Begin();
            await window.OpenPathAsync(reloadPath, ShellPath.Launch);
            NativeRequire(!CaptionDrag.IsDragging && window.DebugEditor is { } replacement && !ReferenceEquals(replacement, this),
                "Actual project-file reload retained the old editor or its pointer drag. " + window.DebugOpenError);
            var loaded = window.DebugEditor!.ViewModel.Project.Captions;
            await Release();
            NativeRequire(window.DebugEditor.ViewModel.Project.Captions == loaded, "A stale native release changed the reloaded project's captions.");
            checks.Add("native caption pointer down/move/up: one-step drag Undo/Redo, live-drag Undo/Redo, aspect switch and transcript reload all reject stale release");
            checks.Add("actual project-file replacement during a native caption drag cancels it; stale mouse-up preserves the reloaded file's position");
        }
        finally
        {
            NativeGateInput.Mouse(4); CaptionDrag.Cancel();
            if (originalPath is not null && window.ProjectPath != originalPath) await window.OpenPathAsync(originalPath, ShellPath.Launch);
            window.DebugEditor?.ViewModel.SetMediaUnavailable(false);
        }
    }

    internal async Task DebugRewriteGateAsync(MainWindow window, string output, List<string> checks)
    {
        var originalTranscript = ViewModel.Project.Transcript!;
        var originalReadOnly = ViewModel.IsReadOnly;
        var enabled = App.Services.Get("voiceLab.enabled", false);
        var first = ViewModel.SelectionStart; var last = ViewModel.SelectionEnd;
        try
        {
            ViewModel.SetMediaUnavailable(false);
            var diffWords = originalTranscript.Words.ToArray();
            diffWords[4] = diffWords[4] with { Text = "[laughter]", Kind = VoxClip.Core.Domain.Shared.WordKind.Event };
            diffWords[5] = diffWords[5] with { Text = "[unlabeled speech]", Kind = VoxClip.Core.Domain.Shared.WordKind.UnlabeledSpeech };
            ViewModel.SetTranscript(originalTranscript with { Words = diffWords });
            await App.Services.SetAsync("voiceLab.enabled", true, CancellationToken.None);
            ViewModel.Select(3); ViewModel.Select(7, true);
            FocusTranscript();
            await NativeWaitAsync(() => Transcript.IsLoaded && Transcript.ActualWidth > 0 && Transcript.CanRewrite &&
                ReferenceEquals(FocusManager.GetFocusedElement(XamlRoot), Transcript), "The selected transcript did not become realized and focused.");
            await OpenRewriteAsync(false);
            await NativeWaitAsync(() => rewrite is { IsOpen: true } && NativeDescendants(this).OfType<RewritePanel>().Any(candidate =>
                candidate.IsLoaded && candidate.ActualWidth > 0 && ReferenceEquals(FocusManager.GetFocusedElement(XamlRoot), candidate.FocusTarget)),
                "Actual Rewrite did not become realized and focus its instruction field.");
            NativeRequire(rewrite is { IsOpen: true }, $"Actual Rewrite route did not open: readonly={ViewModel.IsReadOnly}, busy={ViewModel.Busy}, leaving={ViewModel.IsLeaving}, selection={ViewModel.HasSelection}, column={rightContent is not null}, disposed={disposed}.");
            var panel = NativeDescendants(this).OfType<RewritePanel>().Single();
            NativeRequire(Math.Abs(panel.ActualWidth - CaptionsHost.ActualWidth) <= 4, "Rewrite is not the right-column width within 4 epx.");
            NativeRequire(FocusManager.GetFocusedElement(XamlRoot) is FrameworkElement focused && AutomationProperties.GetName(focused) == "What should change?",
                "Opening Rewrite did not focus its instruction field.");
            rewrite!.Edit("Sunday");
            await NativeWaitAsync(() => rewrite is { NewWords: "Sunday", Review: not null } && panel.IsLoaded && panel.ActualHeight > 0,
                "The edited Rewrite review was not ready.");
            var rightWidth = RightColumn.Width;
            var originalSize = window.AppWindow.Size;
            var originalPaneOpen = window.DebugNavigationPaneOpen;
            try
            {
                foreach (var (windowWidth, windowHeight) in new[] { (1440, 900), (1280, 800) })
                {
                    window.AppWindow.Resize(new((int)(windowWidth * XamlRoot.RasterizationScale), (int)(windowHeight * XamlRoot.RasterizationScale)));
                    await DebugSettleColumnAsync();
                    foreach (var width in new[] { 300, 348, 388, 560 })
                    {
                        if (!EditorLayout.TranscriptFits(WorkArea.ActualWidth, ViewerSplitter.Width, width, Token("VcLayoutTranscriptMinWidth")))
                        {
                            window.CloseNavigationPane();
                            await DebugSettleColumnAsync();
                        }
                        RightColumn.Width = new(width);
                        await DebugRightColumnBoundsAsync(window, output, "rewrite-" + width + "-" + windowWidth + "x" + windowHeight, ColumnFitState.Rewrite);
                        await panel.DebugFitStatesAsync(async name =>
                        {
                            await DebugRightColumnBoundsAsync(window, output,
                                "rewrite-r11-" + name + "-" + width + "-" + windowWidth + "x" + windowHeight, ColumnFitState.Rewrite);
                            panel.DebugValidateTakeRows();
                        });
                        NativeRequire(viewerHost is not null && ReferenceEquals(TransportRow.Parent, viewerHost) &&
                            Grid.GetColumn(TransportRow) == 0 && Grid.GetRow(TransportRow) == 0 &&
                            Math.Abs(viewerHost.ActualHeight - viewerHost.ActualWidth * 9 / 16) <= 4,
                            "Rewrite transport left its single 16:9 viewer host or exceeded the 4 epx envelope.");
                    }
                }
            }
            finally
            {
                RightColumn.Width = rightWidth;
                window.AppWindow.Resize(originalSize);
                window.DebugNavigationPaneOpen = originalPaneOpen;
                await Task.Delay(200);
            }
        NativeRequire(rewrite.Review!.Diff.Hunks.SelectMany(hunk => hunk.AbsorbedItemIds).Count() == 2 &&
            rewrite.Review.Runs.Any(run => run.Text == "[laughter]" && run.Kind == RewriteDiffKind.Removed) &&
            rewrite.Review.Runs.Any(run => run.Text == "[unlabeled speech]" && run.Kind == RewriteDiffKind.Removed),
            "Native Rewrite did not show both absorbed labels in its Core diff.");
        var focus = new List<string>();
        for (var index = 0; index < FocusCycle.Regions(true).Count; index++)
        {
            NativeGateInput.Key(0x75);
            await Task.Delay(80);
            var current = FocusManager.GetFocusedElement(XamlRoot) as FrameworkElement;
            focus.Add(current is null ? "<none>" : AutomationProperties.GetName(current));
        }
        NativeRequire(focus.Contains("What should change?"), "F6 skipped the open Rewrite panel.");
        var geometry = new { Window = new { window.AppWindow.Size.Width, window.AppWindow.Size.Height },
            ClipBarHost = new { ClipBarHost.ActualWidth, ClipBarHost.ActualHeight }, Timeline = new { Timeline.ActualWidth, Timeline.ActualHeight },
            RightColumn = new { RightPane.ActualWidth, RightPane.ActualHeight }, Rewrite = new { panel.ActualWidth, panel.ActualHeight },
            focus, Diff = rewrite.Review?.AccessibleDescription, Absorbed = rewrite.Review?.Diff.Hunks.SelectMany(hunk => hunk.AbsorbedItemIds).ToArray() };
        await File.WriteAllTextAsync(Path.Combine(output, "rewrite-geometry.json"), JsonSerializer.Serialize(geometry, new JsonSerializerOptions { WriteIndented = true }));
        await NativeImageAsync(window, output, "rewrite-review");
        var diffLine = NativeDescendants(panel).OfType<RewriteDiffLine>().Single();
        diffLine.StartBringIntoView(new BringIntoViewOptions { AnimationDesired = false });
        await Task.Delay(200);
        await NativeImageAsync(window, output, "rewrite-diff-review");
        var instruction = NativeDescendants(panel).OfType<TextBox>().Single(element => AutomationProperties.GetName(element) == "What should change?");
        instruction.Focus(FocusState.Keyboard);
        NativeGateInput.Key(0x1b);
        await NativeWaitAsync(() => rewrite is not { IsOpen: true } && ReferenceEquals(FocusManager.GetFocusedElement(XamlRoot), Transcript),
            "Escape did not close Rewrite and restore transcript focus.");
        NativeRequire(rewrite is not { IsOpen: true } && ReferenceEquals(FocusManager.GetFocusedElement(XamlRoot), Transcript), "Escape did not close Rewrite and restore transcript focus.");
        checks.Add("native DEBUG Rewrite through actual opening route: instruction focus, right-column width within 4 epx, Core diff/absorbed metadata, F6 inclusion, Escape-to-transcript; no connector or generation");
        }
        finally
        {
            rewrite?.Dispose(); rightContent?.CloseRewrite();
            ViewModel.SetTranscript(originalTranscript);
            ViewModel.SetMediaUnavailable(originalReadOnly);
            if (first >= 0) { ViewModel.Select(first); if (last >= first) ViewModel.Select(last, true); }
            await App.Services.SetAsync("voiceLab.enabled", enabled, CancellationToken.None);
        }
    }
    private static async Task NativeWaitAsync(Func<bool> ready, string failure, TimeSpan? timeout = null)
    {
        var deadline = DateTime.UtcNow.Add(timeout ?? TimeSpan.FromSeconds(5));
        while (!ready())
        {
            NativeRequire(DateTime.UtcNow < deadline, failure);
            await Task.Delay(25);
        }
    }
    internal async Task DebugBusyGateAsync(MainWindow window, string output, List<string> checks)
    {
        foreach (var owner in new[] { "Rewrite", "Find Clips" })
        {
            using (var lease = ViewModel.LlmRuns.TryAcquire())
            {
                NativeRequire(lease is not null, "Native busy probe could not acquire the project lease.");
                await Task.Delay(100);
                var chip = agentChat?.Chips.Single(item => item.Id == "find-clips");
                NativeRequire(chip is { Enabled: false, Reason: not null }, owner + " did not disable the Find Clips chip with a reason.");
                NativeRequire(!RewriteCommand.IsEnabled, owner + " left Rewrite enabled.");
                var row = window.Shell.Rows.Single(row => row.Kind == SidebarKind.Action && row.Title == "Find clips with AI");
                NativeRequire(!row.IsEnabled && row.IsLlmBusy, owner + " left the sidebar Find Clips entry enabled or idle.");
                NativeRequire(NativeDescendants(window.Content).OfType<ProgressRing>().Any(ring => ring.IsActive &&
                    AutomationProperties.GetName(ring) == "Finish the current task first."), "The realized sidebar busy ring is absent.");
                await NativeImageAsync(window, output, "busy-" + owner.Replace(" ", "-"));
            }
            await Task.Delay(100);
            NativeRequire(ViewModel.CanFindClips, "Find Clips did not recover after " + owner + " released its lease.");
        }
        using var cancellation = new CancellationTokenSource();
        using var pending = new InlineApproval(new(Guid.NewGuid(), ViewModel.Project, "Use this connector?",
            "Native cancellation probe. No connector or request is created.", "", "Continue", false),
            () => !disposed && !ViewModel.IsLeaving, cancellation.Token, Environment.TickCount);
        using var confirmation = new InlineConfirmation(pending, () => Controls.RightColumn.RequestSourcePlayback(ViewModel));
        var job = new NativeApprovalJob(ViewModel, confirmation, pending);
        await job.ShowAsync();
        await Task.Delay(150);
        NativeRequire(NativeDescendants(window.Content).OfType<InlineConfirmation>().Contains(confirmation), "The real inline approval was not mounted.");
        await NativeImageAsync(window, output, "consent-pending");
        cancellation.Cancel();
        NativeRequire(!await pending.Completion.WaitAsync(TimeSpan.FromSeconds(2)), "Cancelled inline consent was approved.");
        NativeRequire(job.RequestClose(), "Cancelled inline consent refused to close.");
        await NativeWaitAsync(() => !NativeDescendants(window.Content).OfType<InlineConfirmation>().Contains(confirmation),
            "Cancelled inline consent remained mounted after two seconds.", TimeSpan.FromSeconds(2));
        checks.Add("sidebar busy ring and disabled Find Clips/Rewrite in both lease directions; mounted inline consent cancels and dismisses within two seconds without discovery or send");
    }
    private sealed class NativeApprovalJob : InlineEditorJob
    {
        internal NativeApprovalJob(EditorViewModel editor, InlineConfirmation confirmation, InlineApproval approval) : base(editor)
        {
            JobLabel = "Consent"; Title = "Use this connector?"; Content = confirmation;
            PrimaryButtonVisible = false; CloseButtonText = "Cancel";
            CloseButtonClick += (_, _) => approval.Cancel();
            Abandoned += (_, _) => approval.Cancel();
        }
    }
    private static IEnumerable<DependencyObject> NativeDescendants(DependencyObject root)
    {
        for (var index = 0; index < VisualTreeHelper.GetChildrenCount(root); index++)
        {
            var child = VisualTreeHelper.GetChild(root, index);
            yield return child;
            foreach (var descendant in NativeDescendants(child)) yield return descendant;
        }
    }
    private static async Task NativeImageAsync(MainWindow window, string output, string name)
    {
        var bitmap = new RenderTargetBitmap();
        await bitmap.RenderAsync(window.Content);
        using var stream = File.Create(Path.Combine(output, name + ".png"));
        var encoder = await Windows.Graphics.Imaging.BitmapEncoder.CreateAsync(Windows.Graphics.Imaging.BitmapEncoder.PngEncoderId, stream.AsRandomAccessStream());
        encoder.SetPixelData(Windows.Graphics.Imaging.BitmapPixelFormat.Bgra8, Windows.Graphics.Imaging.BitmapAlphaMode.Premultiplied,
            (uint)bitmap.PixelWidth, (uint)bitmap.PixelHeight, 96, 96, (await bitmap.GetPixelsAsync()).ToArray());
        await encoder.FlushAsync();
    }
    private static void NativeRequire(bool condition, string message) { if (!condition) throw new InvalidOperationException(message); }
    private static class NativeGateInput
    {
        [StructLayout(LayoutKind.Sequential)] internal struct NativePoint { internal int X, Y; }
        [DllImport("user32.dll")] internal static extern bool ClientToScreen(IntPtr window, ref NativePoint point);
        [DllImport("user32.dll")] internal static extern bool SetCursorPos(int x, int y);
        [DllImport("user32.dll")] internal static extern bool SetForegroundWindow(IntPtr window);
        [DllImport("user32.dll")] internal static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll")] private static extern void mouse_event(uint flags, uint x, uint y, uint data, UIntPtr extra);
        [DllImport("user32.dll")] private static extern void keybd_event(byte key, byte scan, uint flags, UIntPtr extra);
        internal static void Key(byte key) { keybd_event(key, 0, 0, UIntPtr.Zero); keybd_event(key, 0, 2, UIntPtr.Zero); }
        internal static void Mouse(uint flags) => mouse_event(flags, 0, 0, 0, UIntPtr.Zero);
    }
}
#endif

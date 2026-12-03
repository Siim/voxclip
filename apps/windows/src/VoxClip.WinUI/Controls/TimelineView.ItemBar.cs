using System.Globalization;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Music;
using VoxClip.Core.Domain.Shared;
using Windows.Foundation;
using Windows.System;

namespace VoxClip.App.Controls;

public sealed partial class TimelineView
{
    private sealed class ItemBarPanel : StackPanel
    {
        protected override AutomationPeer OnCreateAutomationPeer() => new ItemBarPeer(this);

        private sealed class ItemBarPeer(ItemBarPanel owner) : FrameworkElementAutomationPeer(owner)
        {
            protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Group;
        }
    }

    private sealed class ItemBarWrapPanel(double spacing) : Panel
    {
        protected override Size MeasureOverride(Size availableSize) => Layout(availableSize.Width, measure: true);
        protected override Size ArrangeOverride(Size finalSize) { Layout(finalSize.Width, measure: false); return finalSize; }

        private Size Layout(double width, bool measure)
        {
            double rowWidth = 0, rowHeight = 0, widest = 0, top = 0;
            var rowStart = 0;
            for (var index = 0; index < Children.Count; index++)
            {
                var child = Children[index];
                if (measure) child.Measure(new(width, double.PositiveInfinity));
                var size = child.DesiredSize;
                if (index > rowStart && rowWidth + spacing + size.Width > width)
                {
                    FinishRow(index);
                    top += spacing;
                }
                rowWidth += (index == rowStart ? 0 : spacing) + size.Width;
                rowHeight = Math.Max(rowHeight, size.Height);
            }
            FinishRow(Children.Count);
            return new(widest, top);

            void FinishRow(int end)
            {
                if (!measure)
                {
                    double left = 0;
                    for (var index = rowStart; index < end; index++)
                    {
                        var child = Children[index];
                        var size = child.DesiredSize;
                        child.Arrange(new Rect(left, top + (rowHeight - size.Height) / 2, size.Width, size.Height));
                        left += size.Width + spacing;
                    }
                }
                widest = Math.Max(widest, rowWidth);
                top += rowHeight;
                rowStart = end;
                rowWidth = rowHeight = 0;
            }
        }
    }

    private readonly ItemBarPanel itemBar = new() { Spacing = 3, Padding = new(8, 3, 8, 2), Visibility = Visibility.Collapsed };
    private readonly ItemBarWrapPanel itemFields = new(8);
    private readonly ItemBarWrapPanel itemActions = new(6);
    private readonly ItemBarPanel itemKeyframe = new() { Visibility = Visibility.Collapsed };
    private readonly ItemBarPanel itemDip = new() { Visibility = Visibility.Collapsed };
    private readonly TextBlock itemReason = new() { FontSize = 11, TextWrapping = TextWrapping.Wrap, Visibility = Visibility.Collapsed };
    private readonly List<(Button Button, Func<TimelineEdit?> Edit, string Unavailable)> barCommands = [];
    private Project? barProject;
    private TextBox? itemStartField;
    private TimelineItem? barItem;
    private TimelineItemDetails? barDetails;
    private GainPoint? barGainPoint;
    private Button? dipButton;
    private Project? dipBaseline;
    private TimelineItemId[] barSelection = [];
    private bool barEditable;
    private double barHead = double.NaN;
    private double itemBarHeight;

    private void InitializeItemBar(Grid layout)
    {
        AutomationProperties.SetName(itemBar, "Selected timeline items");
        AutomationProperties.SetAutomationId(itemBar, "Timeline.ItemBar");
        AutomationProperties.SetName(itemKeyframe, "Keyframe");
        AutomationProperties.SetAutomationId(itemKeyframe, "Timeline.ItemBar.Keyframe");
        AutomationProperties.SetName(itemDip, "Dip volume");
        AutomationProperties.SetAutomationId(itemDip, "Timeline.ItemBar.DipVolume");
        AutomationProperties.SetLiveSetting(itemReason, AutomationLiveSetting.Polite);
        itemBar.KeyDown += (_, args) =>
        {
            if (args.Key == VirtualKey.Escape && CancelDipVolume()) args.Handled = true;
        };
        // Focus leaving the dip editor discards its draft, as Esc and Cancel do; moving between its fields and buttons keeps it.
        itemDip.LosingFocus += (_, args) =>
        {
            if (dipBaseline is not { } baseline || (args.NewFocusedElement is DependencyObject next && InputState.DescendsFrom(next, itemDip))) return;
            DispatcherQueue.TryEnqueue(() =>
            {
                if (!ReferenceEquals(dipBaseline, baseline)) return;
                ResetDipVolume(); RefreshItemActions(true); MeasureItemBar(); UpdatePreferredPanelHeight();
            });
        };
        itemBar.Children.Add(itemFields);
        itemBar.Children.Add(itemKeyframe);
        itemBar.Children.Add(itemActions);
        itemBar.Children.Add(itemDip);
        itemBar.Children.Add(itemReason);
        layout.RowDefinitions.Add(new() { Height = GridLength.Auto });
        Grid.SetRow(itemBar, 2); layout.Children.Add(itemBar);
    }

    private void RefreshItemBar()
    {
        if (model is null || itemLayout is null || itemPlan is null || selectedItems.Count == 0)
        {
            // With no item selected the row holds the edit bar's range actions instead (issue #41).
            ResetDipVolume(); barItem = null; barDetails = null;
            itemBar.Visibility = Visibility.Collapsed; barSelection = []; barCommands.Clear(); itemStartField = null;
            itemBarHeight = RefreshEditBar() ? EditBarHeight : 0; return;
        }
        editBar.Visibility = Visibility.Collapsed;
        if (ReferenceEquals(model.Project, barProject) && barSelection.SequenceEqual(selectedItems) && barEditable == CanEditItems)
        {
            RefreshKeyframeFields(); RefreshItemActions(true); MeasureItemBar(); return;
        }
        ResetDipVolume();
        barProject = model.Project; barSelection = selectedItems.ToArray(); barEditable = CanEditItems; barHead = double.NaN;
        itemBar.Visibility = Visibility.Visible; itemFields.Children.Clear(); itemActions.Children.Clear(); barCommands.Clear(); itemStartField = null;
        var items = barSelection.Select(id => itemLayout.Items.FirstOrDefault(item => item.Id == id)).OfType<TimelineItem>().ToArray();
        var single = items.Length == 1 ? items[0] : null;
        var editable = CanEditItems && items.All(TimelineItemEditing.Editable);
        var barName = single is not null ? TimelineItemEditing.OpenTarget(single.Id.Type) switch
        {
            TimelineItemEditor.FootagePlacement => $"{TimelineItemEditing.Name(single.Kind)} placement",
            TimelineItemEditor.ZoomTiming => "Zoom timing",
            _ => null
        } : null;
        barItem = single;
        barDetails = single is null ? null : TimelineItemDetails.Read(model.Project, model.Project.Edits.ActiveClipId, single);
        itemKeyframe.Children.Clear(); itemKeyframe.Visibility = Visibility.Collapsed; barGainPoint = null;
        AutomationProperties.SetName(itemBar, barName ?? "Selected timeline items");
        itemFields.Children.Add(BarLabel(single is not null ? barName ?? barDetails!.Title : $"{items.Length} items"));
        if (single is { Hidden: false } item && item.EditedIntervals.Count > 0 && barDetails is { } details)
        {
            var id = item.Id;
            var start = item.SourceAnchor;
            var length = TimelineItemEditing.Length(item);
            var startEdited = item.EditedIntervals[0].Start;
            itemStartField = Exact("Start", start, "s", editable && TimelineItemEditing.Connected(item), value => new TimelineEdit.Move([id], value));
            if (barName is not null) AutomationProperties.SetName(itemStartField, $"{barName} start in seconds");
            itemFields.Children.Add(BarLabel(TimelineItemEditing.Word(model.Words, start)));
            Exact("Length", length, "s", editable, value => new TimelineEdit.Trim(id, TimelineEdge.End,
                EndSource(startEdited + value, itemPlan)));
            if (TimelineItemEditing.CanFade(item))
            {
                Exact("Fade in", details.FadeIn, "s", editable, value => new TimelineEdit.Fade(id, TimelineEdge.Start, value));
                Exact("Fade out", details.FadeOut, "s", editable, value => new TimelineEdit.Fade(id, TimelineEdge.End, value));
            }
            if (TimelineItemEditing.Audio(item))
                Exact("Volume", details.Level, "dB", editable, value => details.SetGain(id, value));
            if (TimelineItemEditing.CanSlip(item))
                Exact(item.Kind switch { "music" => "Song from", "sound" => "Sound from", _ => "Recording from" }, details.Offset, "s", editable,
                    value => new TimelineEdit.Slip(id, value - details.Offset));
            if (details.Track is { } track)
            {
                Exact("Dips under voice", track.Ducking ? track.DuckDb ?? MusicMix.DuckDb : 0, "dB", editable,
                    value => new TimelineEdit.SetDuck(track.Id, value));
                var loopEdit = new TimelineEdit.SetLoop(id, !details.Loop);
                var reason = editable ? new TimelineEditSession(model, model.Project.Edits.ActiveClipId).Probe([loopEdit], out _, out _) : "This item is read-only.";
                var loop = new CheckBox { Content = "Loop", IsChecked = details.Loop, IsEnabled = reason is null, MinWidth = 0 };
                ToolTipService.SetToolTip(loop, reason ?? "Loop the song when it ends.");
                if (reason is not null) itemFields.Children.Add(BarLabel(reason));
                loop.Click += (_, _) => { if (!CommitItems(loopEdit)) loop.IsChecked = details.Loop; };
                itemFields.Children.Add(loop);
            }
        }
        AddCommand("Split", () => new TimelineEdit.Split(barSelection, model.SourceTime), "Split at playhead (B)");
        AddCommand("Duplicate", () => new TimelineEdit.Duplicate(barSelection), "Duplicate item (Ctrl+D)");
        dipButton = null;
        if (single is not null)
            AddCommand("Add keyframe", () =>
            {
                if (!TimelineItemEditing.Audio(single) || single.EditedIntervals.Count == 0 || itemPlan is not { } placement) return null;
                var audio = TimelineItemDetails.Read(model.Project, model.Project.Edits.ActiveClipId, single);
                var local = placement.MapTime(model.SourceTime) - single.EditedIntervals[0].Start;
                return new TimelineEdit.AddGainPoint(single.Id, model.SourceTime, audio.Envelope(local));
            }, "Choose a sound or music item.");
        if (single is { } audioItem && TimelineItemEditing.Audio(audioItem))
        {
            var canDip = editable && TimelineItemEditing.Length(audioItem) > 0;
            dipButton = BarButton("Dip volume");
            dipButton.IsEnabled = canDip;
            dipButton.AccessKey = "DV";
            var help = canDip ? "Lower volume over a range inside this item." : "This item is read-only.";
            ToolTipService.SetToolTip(dipButton, help);
            AutomationProperties.SetHelpText(dipButton, help);
            dipButton.Click += (_, _) => OpenDipVolume(audioItem);
            itemActions.Children.Add(dipButton);
        }
        AddCommand("Delete", () => barGainPoint is { } point && single is not null ? new TimelineEdit.RemoveGainPoint(single.Id, point.T) : new TimelineEdit.Delete(barSelection), "Delete item (Delete)");
        if (single is not null)
        {
            var music = BarButton("Music…");
            music.IsEnabled = single.Id.Type == TimelineItemType.Music;
            ToolTipService.SetToolTip(music, music.IsEnabled ? "Open Music" : "Choose a music item.");
            music.Click += (_, _) => OpenItem(single); itemActions.Children.Add(music);
            if (single.Hidden && single.Reason is { } reason)
            {
                var restore = BarButton("Restore Words");
                restore.IsEnabled = CanEditItems;
                restore.Click += (_, _) => RestoreItemWords(single);
                itemActions.Children.Add(restore); itemFields.Children.Add(BarLabel(reason));
            }
        }
        RefreshKeyframeFields();
        RefreshItemActions(true);
        MeasureItemBar();
    }

    private static double EndSource(double at, EditPlan placementPlan)
    {
        var sample = 1 / placementPlan.SampleRate;
        return at <= 0 ? placementPlan.SourceTime(at) : placementPlan.SourceTime(at - sample) + sample;
    }

    private TextBlock BarLabel(string label) => new() { Text = label, FontSize = 11, VerticalAlignment = VerticalAlignment.Center,
        TextWrapping = TextWrapping.Wrap, Foreground = Brush("VcTextSecondaryBrush") };

    private TextBox BarField(Panel row, string label, double value, string unit, bool editable, string format = "0.###")
    {
        var field = new TextBox { Text = value.ToString(format, CultureInfo.InvariantCulture), IsReadOnly = !editable,
            Width = format == "0.######" ? 84 : 64, MinWidth = 0, MinHeight = 32, Padding = new(4, 2, 4, 2) };
        AutomationProperties.SetName(field, $"{label} in {(unit == "dB" ? "decibels" : "seconds")}");
        var group = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
        group.Children.Add(BarLabel(label)); group.Children.Add(field); group.Children.Add(BarLabel(unit));
        row.Children.Add(group);
        return field;
    }

    private TextBox Exact(string label, double value, string unit, bool editable, Func<double, TimelineEdit> edit) =>
        Exact(itemFields, label, value, unit, editable, number => CommitItems(edit(number)));

    private TextBox Exact(Panel row, string label, double value, string unit, bool editable, Func<double, bool> commit, string format = "0.###")
    {
        var field = BarField(row, label, value, unit, editable, format);
        var original = field.Text;
        var project = barProject;
        var selection = barSelection;
        var finishing = false;
        void CommitField()
        {
            if (finishing || !editable || field.Text == original || !ReferenceEquals(model?.Project, project) || !selection.SequenceEqual(selectedItems)) return;
            finishing = true;
            if (!TimelineItemEditing.TryBarNumber(field.Text, out var number))
            { ReportItemBarError(unit == "dB" ? "Enter a valid level." : "Enter a valid time."); field.Text = original; }
            else if (!commit(number)) field.Text = original;
            finishing = false;
        }
        field.KeyDown += (_, args) =>
        {
            if (args.Key == VirtualKey.Escape) { field.Text = original; slider.Focus(FocusState.Programmatic); args.Handled = true; }
            else if (args.Key == VirtualKey.Enter) { CommitField(); slider.Focus(FocusState.Programmatic); args.Handled = true; }
        };
        field.LostFocus += (_, _) => CommitField();
        return field;
    }

    private bool RefreshKeyframeFields()
    {
        var item = barItem;
        var details = barDetails;
        var point = item is { Hidden: false, EditedIntervals.Count: > 0 } && TimelineItemEditing.Audio(item) && details is not null
            ? TimelineItemEditing.GainPointAt(details, selectedGainPoint?.T) : null;
        if (point == barGainPoint) return false;
        barGainPoint = point;
        itemKeyframe.Children.Clear();
        itemKeyframe.Visibility = point.HasValue ? Visibility.Visible : Visibility.Collapsed;
        if (point is not { } keyframe || item is null || details is null) return true;

        var fields = new ItemBarWrapPanel(8);
        fields.Children.Add(BarLabel("Keyframe"));
        var editable = barEditable && TimelineItemEditing.Editable(item);
        var time = Exact(fields, "Time", keyframe.T, "s", editable, value =>
        {
            if (selectedGainPoint?.T != keyframe.T) return false;
            if (value < 0 || value > TimelineItemEditing.Length(item))
            { ReportItemBarError("Enter a keyframe time inside the item."); return false; }
            return CommitKeyframe(item, details, new(item.Id, keyframe.T, null, keyframe.Db, ToItemTime: value));
        }, "0.######");
        var level = Exact(fields, "Level", keyframe.Db, "dB", editable, value =>
        {
            if (selectedGainPoint?.T != keyframe.T) return false;
            if (value is < -60 or > 12) { ReportItemBarError("Enter a keyframe level from −60 to 12 dB."); return false; }
            return CommitKeyframe(item, details, TimelineItemEditing.SetKeyframeLevel(item, keyframe, value));
        });
        time.AccessKey = "KT";
        AutomationProperties.SetName(time, "Keyframe time in seconds from the start of the item");
        AutomationProperties.SetName(level, "Keyframe level in decibels");
        itemKeyframe.Children.Add(fields);
        return true;
    }

    private void OpenDipVolume(TimelineItem item)
    {
        if (!CanEditItems || model is null || dipBaseline is not null || selectedItems.Count != 1 || selectedItems[0] != item.Id) return;
        var baseline = dipBaseline = model.Project;
        itemMessage = null;
        var length = TimelineItemEditing.Length(item);
        var fields = new ItemBarWrapPanel(8);
        fields.Children.Add(BarLabel("Dip volume"));
        var start = BarField(fields, "Start", length / 4, "s", true, "0.######");
        var end = BarField(fields, "End", length * .75, "s", true, "0.######");
        var depth = BarField(fields, "Depth", -12, "dB", true);
        AutomationProperties.SetName(start, "Dip start in seconds from the start of the item");
        AutomationProperties.SetName(end, "Dip end in seconds from the start of the item");
        AutomationProperties.SetName(depth, "Dip depth in decibels");
        var apply = BarButton("Apply");
        var cancel = BarButton("Cancel");
        AutomationProperties.SetHelpText(apply, "Apply the volume dip.");
        AutomationProperties.SetHelpText(cancel, "Cancel without changing the item.");
        fields.Children.Add(apply); fields.Children.Add(cancel);
        apply.Click += (_, _) =>
        {
            if (!ReferenceEquals(baseline, dipBaseline) || !ReferenceEquals(baseline, model?.Project) || !CanEditItems ||
                selectedItems.Count != 1 || selectedItems[0] != item.Id || !itemDip.Children.Contains(fields)) return;
            var (edit, reason) = TimelineItemEditing.DipVolume(item, start.Text, end.Text, depth.Text);
            if (edit is null) ReportItemBarError(reason!);
            else if (CommitItems(edit)) dipButton?.Focus(FocusState.Programmatic);
            else if (itemMessage is null) ReportItemBarError("The dip does not change this item.");
        };
        cancel.Click += (_, _) => CancelDipVolume();

        itemDip.Children.Add(fields);
        itemActions.Visibility = Visibility.Collapsed;
        itemDip.Visibility = Visibility.Visible;
        RefreshItemActions(true); MeasureItemBar(); UpdatePreferredPanelHeight();
        if (!start.Focus(FocusState.Programmatic)) DispatcherQueue.TryEnqueue(() =>
        {
            if (ReferenceEquals(dipBaseline, baseline) && itemDip.Children.Contains(fields)) start.Focus(FocusState.Programmatic);
        });
    }

    private bool CancelDipVolume()
    {
        if (dipBaseline is null) return false;
        ResetDipVolume(); itemMessage = null;
        RefreshItemActions(true); MeasureItemBar(); UpdatePreferredPanelHeight();
        dipButton?.Focus(FocusState.Programmatic);
        return true;
    }

    private void ResetDipVolume()
    {
        if (dipBaseline is null) return;
        dipBaseline = null;
        itemMessage = null;
        itemDip.Visibility = Visibility.Collapsed;
        itemDip.Children.Clear();
        itemActions.Visibility = Visibility.Visible;
    }

    private void MeasureItemBar()
    {
        itemBar.Measure(new(ActualWidth > 0 ? ActualWidth : track.ActualWidth + TimelineLayout.HeaderWidth, double.PositiveInfinity));
        itemBarHeight = itemBar.DesiredSize.Height;
    }

    internal bool ItemBarHasFocus() => XamlRoot is not null && InputState.DescendsFrom(FocusManager.GetFocusedElement(XamlRoot) as DependencyObject, itemBar);

    private static Button BarButton(string label) => new() { Content = label, Padding = new(6, 2, 6, 2), MinWidth = 0, MinHeight = 32 };

    private void AddCommand(string label, Func<TimelineEdit?> edit, string help)
    {
        var action = BarButton(label);
        action.Click += (_, _) => { if (edit() is { } command) CommitItems(command); };
        itemActions.Children.Add(action);
        barCommands.Add((action, edit, help));
    }

    private bool RefreshItemActions(bool force = false)
    {
        if (model is null || barCommands.Count == 0 || !force && Math.Abs(barHead - model.SourceTime) < .1) return false;
        if (dipBaseline is not null) return SetItemBarReason(itemMessage);
        barHead = model.SourceTime;
        var session = CanEditItems ? new TimelineEditSession(model, model.Project.Edits.ActiveClipId) : null;
        var reasons = new List<string>();
        foreach (var (button, edit, help) in barCommands)
        {
            var command = edit();
            var reason = command is null ? help : session is null ? "This item is read-only." : session.Probe([command], out _, out _);
            button.IsEnabled = reason is null;
            ToolTipService.SetToolTip(button, reason ?? help);
            AutomationProperties.SetHelpText(button, reason ?? help);
            if (reason is not null && command is not null && !reasons.Contains(reason)) reasons.Add(reason);
        }
        return SetItemBarReason(itemMessage ?? string.Join(" · ", reasons));
    }

    private void ReportItemBarError(string reason)
    {
        itemMessage = reason;
        model?.Announce(reason);
        SetItemBarReason(reason); MeasureItemBar(); UpdatePreferredPanelHeight();
    }

    private bool SetItemBarReason(string? reason)
    {
        itemReason.Foreground = Brush("VcTextSecondaryBrush");
        if (itemReason.Text == (reason ?? "")) return false;
        itemReason.Text = reason ?? "";
        itemReason.Visibility = string.IsNullOrEmpty(reason) ? Visibility.Collapsed : Visibility.Visible;
        return true;
    }

    private void RestoreItemWords(TimelineItem item)
    {
        if (model?.State is not { } state || !CanEditItems || !item.Hidden) return;
        var end = item.Id.Type switch
        {
            TimelineItemType.Effect => ClipEffects.Rendered(model.Project, model.Project.Edits.ActiveClipId).FirstOrDefault(effect => effect.Id == item.Id.Value)?.End,
            TimelineItemType.Footage => model.Project.Media.Footage?.FirstOrDefault(footage => footage.Id == item.Id.Value)?.End,
            TimelineItemType.Motion => model.Project.MotionCues.FirstOrDefault(cue => cue.Id == item.Id.Value)?.SourceEnd,
            _ => null
        };
        if (end is not { } upper) return;
        var ids = model.Words.Where(word => word.End > item.SourceAnchor && word.Start < upper && state.CutWordIds.Contains(word.Id)).Select(word => word.Id)
            .Concat(state.Pauses.Where(pause => pause.End > item.SourceAnchor && pause.Start < upper && state.CutPauseIds.Contains(pause.Id)).Select(pause => pause.Id)).ToArray();
        if (ids.Length > 0) model.Apply(new EditOperation.RestoreSelection(ids));
    }

    private void PlaceItemPeers(ItemHit hit, bool selected)
    {
        var id = hit.Item.Id;
        if (!itemNodes.TryGetValue(id, out var nodes))
        {
            var control = new TimelineItemControl { Container = itemPeers, SelectItem = (value, extend) => SelectItem(id, value, extend) };
            var start = new TimelineRangeControl("Timeline item start"); var end = new TimelineRangeControl("Timeline item end");
            foreach (var (peer, edge) in new (TimelineRangeControl Peer, TimelineEdge? Edge)[] { (control, null), (start, TimelineEdge.Start), (end, TimelineEdge.End) })
            {
                AutomationProperties.SetAutomationId(peer, $"Timeline.Item.{id.Type}.{id.Value}{(edge is null ? "" : "." + edge)}");
                peer.Read = () => ReadItemRange(id, edge);
                peer.KeyDown += (_, args) =>
                {
                    if (args.Key is not (VirtualKey.Left or VirtualKey.Right) || peer.Set is null || InputState.Down(VirtualKey.Control) || InputState.Down(VirtualKey.Menu)) return;
                    var range = peer.Read(); peer.Set(Math.Clamp(range.Value + (args.Key == VirtualKey.Right ? 1 : -1), range.Minimum, range.Maximum));
                    args.Handled = true;
                };
                itemPeers.Children.Add(peer);
            }
            nodes = new(control, start, end);
            itemNodes.Add(id, nodes);
        }
        var name = TimelineItemEditing.Name(hit.Item.Kind);
        var full = TimelineItemEditing.Label(hit.Item, hit.Details, hit.Item.AxisIntervals.FirstOrDefault().Start, hit.Item.AxisIntervals.LastOrDefault().End, selected);
        var proposal = proposalGhosts.FirstOrDefault(ghost => ghost.Item == id && !ghost.Entry.Undone);
        AutomationProperties.SetName(nodes.Item, proposal is null ? full : $"{full}, {proposal.Entry.Hint}");
        AutomationProperties.SetName(nodes.Start, name + " start"); AutomationProperties.SetName(nodes.End, name + " end");
        AutomationProperties.SetHelpText(nodes.Item, TimelineItemEditing.Help + (hit.Details.Points is { Count: > 0 }
            ? " Tab selects a volume keyframe. Comma and period move it one frame. Ctrl+Shift+Equals and Ctrl+Shift+Minus adjust its level." : ""));
        AutomationProperties.SetHelpText(nodes.Start, "Trim start one word with Left or Right. Trim to playhead: Ctrl+Shift+[.");
        AutomationProperties.SetHelpText(nodes.End, "Trim end one word with Left or Right. Trim to playhead: Ctrl+Shift+].");
        var writable = CanEditItems && TimelineItemEditing.Editable(hit.Item) && model?.Words.Count > 0;
        nodes.Item.Set = writable && id.Type != TimelineItemType.Clip ? value => SetItemRange(id, null, value) : null;
        nodes.Start.Set = writable ? value => SetItemRange(id, TimelineEdge.Start, value) : null;
        nodes.End.Set = writable ? value => SetItemRange(id, TimelineEdge.End, value) : null;
        nodes.Start.Visibility = nodes.End.Visibility = hit.Item.Hidden ? Visibility.Collapsed : Visibility.Visible;
        nodes.Item.UpdateSelection(selected);
        Place(nodes.Item, hit.Rect.Left, hit.Rect.Width); Place(nodes.Start, hit.Rect.Left, Math.Min(6, hit.Rect.Width));
        Place(nodes.End, Math.Max(hit.Rect.Left, hit.Rect.Right - 6), Math.Min(6, hit.Rect.Width));
        void Place(TimelineRangeControl peer, double x, double width)
        {
            Canvas.SetLeft(peer, x); Canvas.SetTop(peer, hit.Rect.Top); peer.Width = width; peer.Height = hit.Rect.Height; peer.Refresh();
        }
    }

    private void PlaceKeyframePeers()
    {
        var visible = new HashSet<(TimelineItemId, int)>();
        if (model is not null && itemPlan is { } placement && selectedItems.Count == 1)
        {
            var id = selectedItems[0];
            var hits = itemHits.Where(hit => hit.Item.Id == id && !hit.Item.Hidden).ToArray();
            if (hits.FirstOrDefault() is { Details.Points: { Count: > 0 } points })
                for (var index = 0; index < points.Count; index++)
                {
                    var point = points[index];
                    var hit = hits.FirstOrDefault(hit =>
                    {
                        var x = AudioX(hit, point.T);
                        return hit.Rect.Left <= x && x <= hit.Rect.Right;
                    });
                    if (hit is null) continue;
                    var key = (id, index);
                    visible.Add(key);
                    if (!keyframeNodes.TryGetValue(key, out var nodes))
                    {
                        nodes = (KeyframeControl(id, index, "Time", "time in seconds"), KeyframeControl(id, index, "Level", "level in decibels"));
                        keyframeNodes.Add(key, nodes);
                    }
                    var left = AudioX(hit, point.T) - 4;
                    var top = VolumeY(hit, hit.Details.Level + point.Db) - 4;
                    var canSet = CanEditItems && TimelineItemEditing.Editable(hit.Item);
                    var fps = model.TimelineFrameRate;
                    Place(nodes.Time, left, new(0, TimelineItemEditing.Length(hit.Item), point.T, 1 / fps, $"{point.T:0.###} seconds"),
                        canSet ? time => Change(TimelineItemEditing.SetKeyframe(hit.Item, placement, point, time, point.Db)) : null);
                    Place(nodes.Level, left + 4, new(-60, 12, point.Db, 1, $"{point.Db:0.#} dB"),
                        canSet ? db => Change(TimelineItemEditing.SetKeyframeLevel(hit.Item, point, db)) : null);

                    void Change(TimelineEdit.MoveGainPoint edit)
                    {
                        selectedGainPoint = point;
                        CommitKeyframe(hit.Item, hit.Details, edit);
                    }

                    void Place(TimelineRangeControl control, double leftEdge, TimelineRange range, Action<double>? change)
                    {
                        control.Read = () => range;
                        control.Set = change;
                        Canvas.SetLeft(control, leftEdge); Canvas.SetTop(control, top);
                        control.Refresh();
                    }
                }
        }
        foreach (var key in keyframeNodes.Keys.Where(key => !visible.Contains(key)).ToArray())
        {
            var nodes = keyframeNodes[key];
            itemPeers.Children.Remove(nodes.Time); itemPeers.Children.Remove(nodes.Level);
            keyframeNodes.Remove(key);
        }
    }

    private TimelineRangeControl KeyframeControl(TimelineItemId id, int index, string dimension, string name)
    {
        var control = new TimelineRangeControl($"Volume keyframe {index + 1} {name}")
        {
            Width = 4, Height = 8, UseSystemFocusVisuals = false
        };
        AutomationProperties.SetAutomationId(control, $"Timeline.Item.{id.Type}.{id.Value}.Keyframe.{index}.{dimension}");
        control.GotFocus += (_, _) =>
        {
            var points = itemHits.FirstOrDefault(hit => hit.Item.Id == id)?.Details.Points;
            if (points is null || index >= points.Count || selectedGainPoint == points[index]) return;
            selectedGainPoint = points[index]; RedrawItems();
        };
        control.KeyDown += (_, args) =>
        {
            if (args.Key is not (VirtualKey.Left or VirtualKey.Right) || control.Set is null || InputState.Down(VirtualKey.Control) || InputState.Down(VirtualKey.Menu)) return;
            var range = control.Read();
            control.Set(Math.Clamp(range.Value + (args.Key == VirtualKey.Right ? range.SmallChange : -range.SmallChange), range.Minimum, range.Maximum));
            args.Handled = true;
        };
        itemPeers.Children.Add(control);
        return control;
    }

    private TimelineRange ReadItemRange(TimelineItemId id, TimelineEdge? edge)
    {
        if (model is null || itemPlan is null || itemLayout?.Items.FirstOrDefault(item => item.Id == id) is not { } item) return new(0, 0, 0, 1, "");
        var axisEnd = item.AxisIntervals.LastOrDefault().End;
        var source = edge == TimelineEdge.End ? (Edited ? EndSource(axisEnd, itemPlan) : axisEnd) : item.SourceAnchor;
        var index = TimelineItemEditing.WordStepValue(model.Words, source, edge);
        return new(0, Math.Max(0, model.Words.Count - 1), index, 1, TimelineItemEditing.Clock(source));
    }

    private void SetItemRange(TimelineItemId id, TimelineEdge? edge, double value)
    {
        if (model is not { Words.Count: > 0 } || itemPlan is null) return;
        var current = (int)ReadItemRange(id, edge).Value;
        var target = Math.Clamp((int)Math.Round(value), 0, model.Words.Count - 1);
        if (current == target) return;
        var word = model.Words[target];
        if (edge is { } boundary) CommitItems(new TimelineEdit.Trim(id, boundary, boundary == TimelineEdge.Start ? word.Start : word.End));
        else if (id.Type == TimelineItemType.Part) CommitItems(new TimelineEdit.Move([id], word.Start));
        else CommitItems(new TimelineEdit.Nudge([id], TimelineNudge.Words, target - current));
    }
}

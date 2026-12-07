using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using Windows.System;

namespace VoxClip.App.Controls;

/// <summary>While a blur, pixelate, arrow or circle is being adjusted, its box draws on the viewer, drags to move, resizes from
/// corners, and nudges with arrow keys when focused — one undo step per gesture (design §6.8 Adjust). The box maps through the open
/// clip's flip and quarter turns (<see cref="ClipControlsRendering.MapRect"/>) and the export's centred crop of the turned picture,
/// so it sits on the rendered effect; edits map back to the rect as filmed. Twin of the Mac <c>AskClaudeRectOverlay</c>.</summary>
public sealed class AskClaudeBoxOverlay : UserControl
{
    private readonly Canvas surface = new();
    private readonly Rectangle box = new() { StrokeThickness = 2, StrokeDashArray = [6, 3], Fill = new SolidColorBrush(Microsoft.UI.Colors.Transparent) };
    private readonly ContentControl boxHost = new() { IsTabStop = false };
    private readonly (AskClaudeRectGeometry.RectCorner Corner, Grid Handle, Ellipse Dot)[] handles;
    private EditorViewModel? model;
    private AgentChatViewModel? chat;
    private bool dragging;
    private AskClaudeRectGeometry.RectCorner? resizing;
    private Windows.Foundation.Point origin;
    private double offsetX, offsetY;

    public AskClaudeBoxOverlay()
    {
        IsTabStop = false;
        Content = surface;
        boxHost.Content = box;
        surface.Children.Add(boxHost);
        boxHost.Visibility = Visibility.Collapsed;
        AutomationProperties.SetName(boxHost, "Effect box; drag to move it");
        AutomationProperties.SetAutomationId(boxHost, "AskClaude.ViewerBox");
        ToolTipService.SetToolTip(boxHost, "Drag to move the effect's box");
        boxHost.PointerPressed += Pressed;
        boxHost.PointerMoved += Moved;
        boxHost.PointerReleased += Released;
        boxHost.PointerCanceled += (_, _) => Cancel();
        boxHost.PointerCaptureLost += (_, _) => { if (dragging) Cancel(); };
        boxHost.KeyDown += BoxKeyDown;

        handles =
        [
            CreateHandle(AskClaudeRectGeometry.RectCorner.TopLeft, "top left"),
            CreateHandle(AskClaudeRectGeometry.RectCorner.TopRight, "top right"),
            CreateHandle(AskClaudeRectGeometry.RectCorner.BottomLeft, "bottom left"),
            CreateHandle(AskClaudeRectGeometry.RectCorner.BottomRight, "bottom right"),
        ];
        SizeChanged += (_, _) => Refresh();
        ActualThemeChanged += (_, _) => Refresh();
    }

    private (AskClaudeRectGeometry.RectCorner Corner, Grid Handle, Ellipse Dot) CreateHandle(AskClaudeRectGeometry.RectCorner corner, string label)
    {
        var dot = new Ellipse { Width = 8, Height = 8, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
        var handle = new Grid { Width = 22, Height = 22, Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent), Visibility = Visibility.Collapsed };
        handle.Children.Add(dot);
        AutomationProperties.SetName(handle, $"Resize effect box from the {label}");
        handle.PointerPressed += (sender, args) => HandlePressed(corner, (UIElement)sender, args);
        handle.PointerMoved += (_, args) => HandleMoved(args);
        handle.PointerReleased += (sender, args) => HandleReleased(corner, (UIElement)sender, args);
        handle.PointerCanceled += (_, _) => Cancel();
        handle.PointerCaptureLost += (_, _) => { if (resizing == corner) Cancel(); };
        surface.Children.Add(handle);
        return (corner, handle, dot);
    }

    /// <summary>Follows <paramref name="value"/> and optional chat Adjust row, project and playhead.</summary>
    internal void Attach(EditorViewModel value, AgentChatViewModel? agentChat = null)
    {
        if (model is not null) { model.AskClaudeChanged -= ModelChanged; model.Changed -= ModelChanged; model.PropertyChanged -= Moved; }
        if (chat is not null) chat.Changed -= ModelChanged;
        model = value;
        chat = agentChat;
        model.AskClaudeChanged += ModelChanged;
        model.Changed += ModelChanged;
        model.PropertyChanged += Moved;
        if (chat is not null) chat.Changed += ModelChanged;
        Refresh();
    }

    private void ModelChanged(object? sender, EventArgs args) => DispatcherQueue.TryEnqueue(Refresh);
    private void Moved(object? sender, System.ComponentModel.PropertyChangedEventArgs args)
    {
        if (args.PropertyName == nameof(EditorViewModel.SourceTime) && !dragging && resizing is null) Refresh();
    }

    private AgentEffectCard? ActiveChatCard
    {
        get
        {
            if (model is null || chat?.AdjustingEffectCard is not { Effect: { UsesRect: true } effect } card) return null;
            if (chat.EffectAdjustmentReason(card) is not null) return null;
            if (effect.ClipId is not null && effect.ClipId != model.State?.ActiveClipId) return null;
            return card;
        }
    }

    private (ClipEffect Effect, AgentEffectCard? Card, string? AskRowId)? ActiveTarget()
    {
        if (ActiveChatCard is { Effect: { } chatEffect } card) return (chatEffect, card, null);
        if (model?.AskClaudeAdjustingRect is { } legacy) return (legacy.Effect, null, legacy.Id);
        return null;
    }

    /// <summary>The picture's area on this overlay: the clip's frame fitted and centred, as the preview image is.</summary>
    private (double X, double Y, double Width, double Height) Stage()
    {
        if (model is null) return (0, 0, 0, 0);
        var project = model.Project;
        var video = project.Media.Source.Video;
        var oriented = video is null ? new VoxClip.Core.Domain.Shared.PixelSize(1920, 1080)
            : video.RotationDegrees is 90 or 270 ? new(video.Height, video.Width) : new(video.Width, video.Height);
        var frame = ClipControlsRendering.OutputSize(oriented, project.Export.Aspect, AskClaudeRectGeometry.Controls(project));
        if (frame.Width <= 0 || frame.Height <= 0 || ActualWidth <= 0 || ActualHeight <= 0) return (0, 0, 0, 0);
        var scale = Math.Min(ActualWidth / frame.Width, ActualHeight / frame.Height);
        var width = frame.Width * scale; var height = frame.Height * scale;
        return ((ActualWidth - width) / 2, (ActualHeight - height) / 2, width, height);
    }

    private static ClipEffectRect? Shown(ClipEffect effect, double time) =>
        effect.Track.Count == 0 ? effect.Rect : effect.Track.MinBy(sample => Math.Abs(sample.T - time)).Rect;

    private void Refresh()
    {
        if (model is null || ActiveTarget() is not { } target || Shown(target.Effect, model.SourceTime) is not { } baseRect)
        {
            boxHost.Visibility = Visibility.Collapsed;
            foreach (var item in handles) item.Handle.Visibility = Visibility.Collapsed;
            return;
        }
        var stage = Stage();
        var rect = resizing is { } corner ? AskClaudeRectGeometry.Resized(baseRect, corner, offsetX, offsetY, model.Project, stage.Width, stage.Height) : baseRect;
        if (AskClaudeRectGeometry.Frame(rect, model.Project, stage.Width, stage.Height) is not { } frame)
        {
            boxHost.Visibility = Visibility.Collapsed;
            foreach (var item in handles) item.Handle.Visibility = Visibility.Collapsed;
            return;
        }
        var accent = Ui.ThemeBrush(this, "VcAccentTextBrush");
        box.Stroke = accent;
        boxHost.IsTabStop = target.Card is not null;
        AutomationProperties.SetAutomationId(boxHost, target.Card is null ? "AskClaude.ViewerBox" : "AgentChat.EffectBox");
        var moveX = dragging ? offsetX : 0;
        var moveY = dragging ? offsetY : 0;
        box.Width = Math.Max(4, frame.Width);
        box.Height = Math.Max(4, frame.Height);
        var left = stage.X + frame.X + moveX;
        var top = stage.Y + frame.Y + moveY;
        Canvas.SetLeft(boxHost, left);
        Canvas.SetTop(boxHost, top);
        boxHost.Visibility = Visibility.Visible;

        foreach (var (handleCorner, handle, dot) in handles)
        {
            if (target.Card is null) { handle.Visibility = Visibility.Collapsed; continue; }
            dot.Fill = accent;
            var isLeft = handleCorner is AskClaudeRectGeometry.RectCorner.TopLeft or AskClaudeRectGeometry.RectCorner.BottomLeft;
            var isTop = handleCorner is AskClaudeRectGeometry.RectCorner.TopLeft or AskClaudeRectGeometry.RectCorner.TopRight;
            Canvas.SetLeft(handle, (isLeft ? left : left + box.Width) - 11);
            Canvas.SetTop(handle, (isTop ? top : top + box.Height) - 11);
            handle.Visibility = Visibility.Visible;
        }
    }

    private void Pressed(object sender, PointerRoutedEventArgs args)
    {
        if (ActiveTarget() is not { } target || !args.GetCurrentPoint(this).Properties.IsLeftButtonPressed) return;
        if (target.Card is not null) boxHost.Focus(FocusState.Pointer);
        dragging = true; origin = args.GetCurrentPoint(this).Position; offsetX = offsetY = 0;
        boxHost.CapturePointer(args.Pointer); args.Handled = true;
    }

    private void Moved(object sender, PointerRoutedEventArgs args)
    {
        if (!dragging) return;
        var point = args.GetCurrentPoint(this).Position;
        offsetX = point.X - origin.X; offsetY = point.Y - origin.Y;
        Refresh(); args.Handled = true;
    }

    private void Released(object sender, PointerRoutedEventArgs args)
    {
        if (!dragging) return;
        var (dx, dy) = (offsetX, offsetY);
        dragging = false; offsetX = offsetY = 0;
        boxHost.ReleasePointerCapture(args.Pointer); args.Handled = true;
        if (model is not null && ActiveTarget() is { } target && Shown(target.Effect, model.SourceTime) is { } filmed && (dx != 0 || dy != 0))
        {
            var stage = Stage();
            var moved = AskClaudeRectGeometry.Dragged(filmed, dx, dy, model.Project, stage.Width, stage.Height);
            if (target.Card is not null) chat?.SetEffectBox(moved, "Move effect box");
            else if (target.AskRowId is { } rowId) model.SetAskClaudeBox(rowId, moved);
        }
        Refresh();
    }

    private void HandlePressed(AskClaudeRectGeometry.RectCorner corner, UIElement element, PointerRoutedEventArgs args)
    {
        if (ActiveChatCard is null || !args.GetCurrentPoint(this).Properties.IsLeftButtonPressed) return;
        boxHost.Focus(FocusState.Pointer);
        resizing = corner; origin = args.GetCurrentPoint(this).Position; offsetX = offsetY = 0;
        element.CapturePointer(args.Pointer); args.Handled = true;
    }

    private void HandleMoved(PointerRoutedEventArgs args)
    {
        if (resizing is null) return;
        var point = args.GetCurrentPoint(this).Position;
        offsetX = point.X - origin.X; offsetY = point.Y - origin.Y;
        Refresh(); args.Handled = true;
    }

    private void HandleReleased(AskClaudeRectGeometry.RectCorner corner, UIElement element, PointerRoutedEventArgs args)
    {
        if (resizing != corner) return;
        var (dx, dy) = (offsetX, offsetY);
        resizing = null; offsetX = offsetY = 0;
        element.ReleasePointerCapture(args.Pointer); args.Handled = true;
        if (model is not null && ActiveChatCard is { Effect: { } effect } && Shown(effect, model.SourceTime) is { } filmed && (dx != 0 || dy != 0))
        {
            var stage = Stage();
            var next = AskClaudeRectGeometry.Resized(filmed, corner, dx, dy, model.Project, stage.Width, stage.Height);
            chat?.SetEffectBox(next, "Resize effect box");
        }
        Refresh();
    }

    private void BoxKeyDown(object sender, KeyRoutedEventArgs args)
    {
        if (ActiveChatCard is null || chat is null) return;
        const double step = 0.02;
        var handled = args.Key switch
        {
            VirtualKey.Left => chat.MoveEffectBox(-step, 0),
            VirtualKey.Right => chat.MoveEffectBox(step, 0),
            VirtualKey.Up => chat.MoveEffectBox(0, -step),
            VirtualKey.Down => chat.MoveEffectBox(0, step),
            _ => false
        };
        if (handled) args.Handled = true;
    }

    private void Cancel() { dragging = false; resizing = null; offsetX = offsetY = 0; Refresh(); }
}

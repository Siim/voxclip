using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.App.ViewModels;

internal sealed partial class AgentChatViewModel
{
    private const string DeletedStyleKitReason = "Your style kit was deleted. Pick a kit to save to.";
    internal Action? StyleKitSaved { get; init; }

    internal string? StyleKitSaveReason(AgentEffectCard card)
    {
        if (card.ActionReason is { } reason) return reason;
        if (project().StyleKit is not { } snapshot) return null;
        try { return OpenStyleKits?.Invoke().Kit(snapshot.Id) is null ? DeletedStyleKitReason : null; }
        catch (Exception error) when (error is IOException or FormatException or UnauthorizedAccessException or VoxClipException) { return error.Message; }
    }

    internal string SaveToStyleKit(AgentEffectCard card)
    {
        StyleKit changed;
        try
        {
            if (card.ActionReason is { } reason) return reason;
            var library = OpenStyleKits?.Invoke();
            var snapshot = project().StyleKit;
            var id = snapshot?.Id ?? library?.DefaultId;
            if (library is null || id is null || library.Kit(id) is not { } kit)
                return snapshot is null ? "This style kit is no longer in the library." : DeletedStyleKitReason;
            changed = library.Update(kit.Saving(card));
        }
        catch (Exception error) when (error is IOException or FormatException or UnauthorizedAccessException or VoxClipException) { return error.Message; }
        StyleKitSaved?.Invoke();
        return $"Saved to {changed.Name}";
    }
    private AgentEffectCard? effectAdjustment;
    private IReadOnlyList<AskClaudeDetection> effectFaces = [];
    private CancellationTokenSource? effectDetectCts;
    private readonly HashSet<string> retargetedEffectKeys = new(StringComparer.Ordinal);

    internal IReadOnlyList<AskClaudeDetection> EffectFaces => effectFaces;
    internal bool HasRetargetedEffect(AgentEffectCard card) => retargetedEffectKeys.Contains($"{card.TurnId}:{card.Path}");
    internal event Action<AgentEffectCard>? EffectAdjustRevealRequested;
    internal event Action<AgentEffectCard>? EffectZoomEditRequested;

    internal AgentEffectCard? AdjustingEffectCard =>
        effectAdjustment is { } key ? AgentEffectCard.Actionable(project(), key) : null;

    internal AgentEffectCard? FindEffectCard(string effectId)
    {
        var current = project();
        if (current.AgentThread is not { } thread) return null;
        for (var i = thread.Turns.Count - 1; i >= 0; i--)
        {
            var card = AgentEffectCard.ForTurn(thread.Turns[i], current)
                .FirstOrDefault(candidate => candidate.ActionReason is null && candidate.Effect?.Id == effectId);
            if (card is not null) return card;
        }
        return null;
    }

    internal string? EffectAdjustmentReason(AgentEffectCard card) => card.ActionReason ?? EditReason;

    internal void BeginEffectAdjustment(AgentEffectCard card, IReadOnlyList<AskClaudeDetection>? detectedFaces = null)
    {
        if (EffectAdjustmentReason(card) is not null || AgentEffectCard.Actionable(project(), card) is not { } live) return;
        effectDetectCts?.Cancel();
        effectDetectCts = null;
        WorkspaceEditor?.CancelEffectRetrack();
        effectAdjustment = live;
        effectFaces = [];
        if (live.Effect?.UsesRect == true)
        {
            if (WorkspaceEditor is { } editor && editor.State?.ActiveClipId != live.ClipId)
                editor.SetScope(live.ClipId);
            EffectAdjustRevealRequested?.Invoke(live);
        }
        if (detectedFaces is not null)
        {
            UseEffectFaces(detectedFaces);
            Refresh();
            return;
        }
        Refresh();
        if (live.Effect?.Kind is not ("blur" or "pixelate") || WorkspaceEditor?.EffectVision is not { } vision ||
            project().Media.Source.Video is null) return;
        var cts = effectDetectCts = new CancellationTokenSource();
        _ = DetectEffectFacesAsync(live, vision, cts);
    }

    private async Task DetectEffectFacesAsync(AgentEffectCard card, IAskClaudeVision vision, CancellationTokenSource cts)
    {
        var token = cts.Token;
        try
        {
            var detected = await AskClaudeVision.DetectAsync(vision, card.Start, card.End, token);
            if (token.IsCancellationRequested || !ReferenceEquals(effectDetectCts, cts) ||
                AdjustingEffectCard is not { } active || active.TurnId != card.TurnId || active.Path != card.Path ||
                active.Start != card.Start || active.End != card.End) return;
            UseEffectFaces(detected);
            Refresh();
        }
        catch (Exception exception) when (exception is not OutOfMemoryException) { }
        finally
        {
            if (ReferenceEquals(effectDetectCts, cts)) effectDetectCts = null;
            cts.Dispose();
        }
    }

    private void UseEffectFaces(IReadOnlyList<AskClaudeDetection> detections) => effectFaces = detections
        .Where(detection => detection.Kind == AskClaudeDetectionKind.Face)
        .OrderBy(detection => detection.Rect.X + detection.Rect.Width / 2)
        .ToArray();

    private void ClearEffectAdjustmentState()
    {
        effectDetectCts?.Cancel();
        effectDetectCts = null;
        WorkspaceEditor?.CancelEffectRetrack();
        effectAdjustment = null;
        effectFaces = [];
    }

    internal void EndEffectAdjustment()
    {
        ClearEffectAdjustmentState();
        Refresh();
    }

    internal async Task<bool> ChooseEffectTargetAsync(string? label, CancellationToken ct = default)
    {
        if (AdjustingEffectCard is not { Effect: { } effect } card || EffectAdjustmentReason(card) is not null || WorkspaceEditor is not { } editor)
            return false;
        bool changed;
        if (label is not null)
        {
            var face = effectFaces.FirstOrDefault(candidate => candidate.Label == label);
            if (face is null) return false;
            changed = await editor.RetrackProjectEffectAsync(effect.Id, "face", face.Rect, card, ct);
        }
        else
        {
            var current = ShownRect(effect, editor.SourceTime);
            changed = await editor.RetrackProjectEffectAsync(effect.Id, "none", current, card, ct);
        }
        if (changed)
        {
            retargetedEffectKeys.Add($"{card.TurnId}:{card.Path}");
            Refresh();
        }
        return changed;
    }

    internal async Task<bool> SetEffectTrackingAsync(string tracking, CancellationToken ct = default)
    {
        if (AdjustingEffectCard is not { Effect: { } effect } card || EffectAdjustmentReason(card) is not null || WorkspaceEditor is not { } editor)
            return false;
        var changed = await editor.RetrackProjectEffectAsync(effect.Id, tracking, null, card, ct);
        if (changed) Refresh();
        return changed;
    }

    internal bool MoveEffectBox(double horizontal, double vertical, double factor = 1, string? name = null) => EditAdjustedEffect(node =>
    {
        if (AdjustingEffectCard is not { Effect: { } effect } || WorkspaceEditor is not { } editor) return;
        var current = ShownRect(effect, editor.SourceTime);
        if (current is not { } rect) return;
        var moved = horizontal != 0 || vertical != 0
            ? AskClaudeRectGeometry.Moved(rect, horizontal, vertical, editor.Project, effect.ClipId) : rect;
        if (factor != 1) moved = AskClaudeRectGeometry.Scaled(moved, factor);
        node["rect"] = new JsonObject { ["x"] = moved.X, ["y"] = moved.Y, ["width"] = moved.Width, ["height"] = moved.Height };
    }, name);

    internal bool SetEffectBox(ClipEffectRect filmed, string name = "Move effect box") => EditAdjustedEffect(node =>
        node["rect"] = new JsonObject { ["x"] = filmed.X, ["y"] = filmed.Y, ["width"] = filmed.Width, ["height"] = filmed.Height }, name);

    internal bool NudgeEffectBoundary(bool start, int steps)
    {
        if (AdjustingEffectCard is not { Effect: { } effect } || (!start && effect.Kind == "sound")) return false;
        var delta = steps * 0.1;
        return EditAdjustedEffect(node => node[start ? "start" : "end"] = node[start ? "start" : "end"]!.GetValue<double>() + delta);
    }

    internal bool ApplyEffectText(string text)
    {
        if (AdjustingEffectCard is not { Effect: { Kind: "title" or "lowerThird" } }) return false;
        var trimmed = AskClaudeValidator.Scalars(text.Trim(), ClipHookTitle.MaximumTitleScalars);
        return trimmed.Length > 0 && EditAdjustedEffect(node => node["text"] = trimmed);
    }

    internal bool SetEffectPlacement(string position) => AdjustingEffectCard is { Effect: { UsesPosition: true } } &&
        EditAdjustedEffect(node => node["position"] = position);

    internal bool SetEffectEmojiSize(double scale) => AdjustingEffectCard is { Effect: { Kind: "sticker" } } &&
        EditAdjustedEffect(node => node["scale"] = Math.Clamp(scale, 0.5, 3));

    internal bool ChooseBundledEffectSound(string id)
    {
        if (AdjustingEffectCard is not { Effect: { Kind: "sound" } } || AskClaudeValidator.BundledSound(id) is not { } sound) return false;
        return EditAdjustedEffect(node =>
        {
            node["sound"] = sound.DeepClone();
            node["end"] = node["start"]!.GetValue<double>() + sound["durationSeconds"]!.GetValue<double>();
        });
    }

    internal bool EditEffectZoom(AgentEffectCard card)
    {
        if (EffectAdjustmentReason(card) is not null || AgentEffectCard.Actionable(project(), card) is not { Motion: { } motion } live)
            return false;
        if (WorkspaceEditor is { } editor && editor.State?.ActiveClipId != motion.ClipID && !editor.SetScope(motion.ClipID))
            return false;
        EffectZoomEditRequested?.Invoke(live);
        EndEffectAdjustment();
        return true;
    }

    internal void AskAgainForTurn(string turnId)
    {
        if (project().AgentThread?.Turns.FirstOrDefault(turn => turn.Id == turnId) is not { } turn) return;
        if (turn.Request.Context.Count > 0) AttachSelection(turn.Request.Context, adding: false);
        ComposerFocusRequested?.Invoke();
    }

    private bool EditAdjustedEffect(Action<JsonObject> edit, string? name = null)
    {
        if (AdjustingEffectCard is not { Effect: { } effect } card || EffectAdjustmentReason(card) is not null || WorkspaceEditor is not { } editor)
            return false;
        var changed = editor.AdjustProjectEffect(effect.Id, edit, name, card);
        if (changed) Refresh();
        return changed;
    }

    private static ClipEffectRect? ShownRect(ClipEffect effect, double time) => effect.RectAt(time) ?? effect.Rect;

    internal static string[] EffectPositions(string kind) => kind switch
    {
        "title" => ["top", "center", "bottom"],
        "lowerThird" => ["bottom", "bottomLeft", "bottomRight"],
        "progress" => ["top", "bottom"],
        _ => ["topLeft", "topRight", "center", "bottomLeft", "bottomRight"]
    };

    internal static string EffectPositionName(string position) => position switch
    {
        "top" => "Top", "center" => "Centre", "bottom" => "Bottom", "topLeft" => "Top left", "topRight" => "Top right",
        "bottomLeft" => "Bottom left", _ => "Bottom right"
    };
}

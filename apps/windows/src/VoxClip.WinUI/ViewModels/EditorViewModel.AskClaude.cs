using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.VoiceLab;

namespace VoxClip.App.ViewModels;

/// <summary>✦ Ask Claude entry routing into Agent Chat, timeline range tracking, effect adjustments and FX lane labels (design §6.8),
/// twin of the Mac <c>EditorModel+AskClaude</c>.</summary>
public sealed partial class EditorViewModel
{
    /// <summary>The last range dragged on the timeline, in source seconds; the toolbar's ✦ Ask Claude asks about it.</summary>
    public (double Start, double End)? AskClaudeTimeRange { get; private set; }
    /// <summary>On-screen face observer used by inline effect Adjust and face tracking.</summary>
    internal IAskClaudeVision? EffectVision { get; set; }
    /// <summary>Asset client used by chat illustration offers and harness reviews.</summary>
    internal PlanAssetServices? EffectAssets { get; set; }
    /// <summary>Voice Lab price catalog used by harness rewrite reviews.</summary>
    internal VoiceLabPriceCatalog? EffectPrices { get; set; }
    /// <summary>In-flight face-tracking notice while retracking a blur or pixelate effect.</summary>
    internal string? EffectTrackingProgress { get; private set; }
    private CancellationTokenSource? effectRetrackCts;
    private long effectRetrackGeneration;
    internal Func<AskClaudeSelection, bool>? OpenAskClaudeInChat { get; set; }
    /// <summary>The timeline range or tracking progress changed.</summary>
    public event EventHandler? AskClaudeChanged;
    /// <summary>A timeline FX block was double-clicked.</summary>
    public event EventHandler<string>? TimelineEffectOpenRequested;

    private void AskClaudeNotify() => AskClaudeChanged?.Invoke(this, EventArgs.Empty);

    // MARK: Opening in Chat

    /// <summary>✦ Ask Claude is offered when Chat is wired and the project is transcribed and not leaving.
    /// Chat shows any AI setup, unsupported-connector, or read-only gate inline after opening.</summary>
    public bool CanAskClaude => OpenAskClaudeInChat is not null && HasTranscript && !isLeaving;

    /// <summary>The selected words, in the open clip's tab: what the selection flyout's ✦ Ask Claude asks about.</summary>
    public AskClaudeSelection? AskClaudeWordSelection =>
        HasSelection ? new(new AskClaudeSelection.Scope.Words(SelectionStart, SelectionEnd), state?.ActiveClipId) : null;

    internal string? AskClaudeWordSelectionReason => HasSeveralRecordings && HasSelection &&
        RecordingOf(SelectionStart)?.Key != RecordingOf(SelectionEnd)?.Key ? "Select words from one recording" : null;

    /// <summary>Attaches <paramref name="selection"/> to the chat composer and focuses Chat (no separate panel, no pop-up).</summary>
    public bool OpenAskClaude(AskClaudeSelection selection) => CanAskClaude && OpenAskClaudeInChat?.Invoke(selection) == true;

    /// <summary>The selection flyout's ✦ Ask Claude.</summary>
    public bool OpenAskClaudeOnSelection() => AskClaudeWordSelectionReason is null &&
        AskClaudeWordSelection is { } selection && OpenAskClaude(selection);
    /// <summary>A clip row's ⋯ "Ask Claude…": the whole clip.</summary>
    public bool OpenAskClaudeOnClip(string clipId) => OpenAskClaude(new(new AskClaudeSelection.Scope.Clip(clipId), clipId));
    /// <summary>The timeline toolbar's ✦ Ask Claude on the dragged range.</summary>
    public bool OpenAskClaudeOnTimeRange() =>
        AskClaudeTimeRange is { } range && OpenAskClaude(new(new AskClaudeSelection.Scope.Time(range.Start, range.End), state?.ActiveClipId));

    /// <summary>A drag across empty timeline time marks a range of at least one frame; null clears it.</summary>
    public void SetAskClaudeTimeRange((double Start, double End)? range)
    {
        AskClaudeTimeRange = range is { } value && double.IsFinite(value.Start) && double.IsFinite(value.End) &&
            value.End - Math.Max(0, value.Start) + 1e-9 >= 1 / TimelineFrameRate ? (Math.Max(0, value.Start), value.End) : null;
        AskClaudeNotify();
    }

    /// <summary>The toolbar's label for the range: "✦ Ask Claude · 0:12–0:15".</summary>
    public string? AskClaudeTimeRangeTitle => AskClaudeTimeRange is { } range && CanAskClaude ? "✦ Ask Claude · " + Clock(range.Start) + "–" + Clock(range.End) : null;

    /// <summary>m:ss, rounded down.</summary>
    public static string Clock(double seconds)
    {
        var whole = (long)Math.Floor(Math.Max(0, double.IsFinite(seconds) ? seconds : 0));
        return (whole / 60).ToString(CultureInfo.InvariantCulture) + ":" + (whole % 60).ToString("00", CultureInfo.InvariantCulture);
    }

    private static JsonElement Element(JsonObject node)
    {
        using var document = JsonDocument.Parse(node.ToJsonString());
        return document.RootElement.Clone();
    }

    // MARK: Effect labels and pricing

    /// <summary>"Bleep", "Blur, tracked", "Title", "Emoji", "Sound: Pop", "Zoom in", "Rewrite in your voice"…</summary>
    public static string AskClaudeRowTitle(ClipAutopilotOperation operation)
    {
        switch (operation.Action)
        {
            case ClipAutopilotAction.Effect { Value: var value }:
                var effect = ClipEffect.Parse(value);
                var still = effect.Tracking is null or "none";
                return effect.Kind switch
                {
                    "bleep" => "Bleep", "mute" => "Mute", "blur" => still ? "Blur" : "Blur, tracked", "pixelate" => still ? "Pixelate" : "Pixelate, tracked",
                    "title" => "Title", "lowerThird" => "Lower third", "sticker" => "Emoji", "arrow" => "Arrow", "circle" => "Circle",
                    "progress" => "Progress bar", "freeze" => "Freeze frame", "colourLook" => "Colour look", "speedForPart" => "Speed for this beat",
                    "sound" => "Sound: " + (value.TryGetProperty("sound", out var sound) && sound.TryGetProperty("title", out var name) ? name.GetString() : "effect"),
                    _ => effect.Kind
                };
            case ClipAutopilotAction.Asset asset: return asset.Kind == "soundEffect" ? "Sound effect" : "Illustration";
            case ClipAutopilotAction.Motion: return "Zoom in";
            case ClipAutopilotAction.Edit { Operation: EditOperation.Correct }: return "Fix a word";
            case ClipAutopilotAction.Edit { Operation: EditOperation.CutSelection }: return "Jump cut";
            case ClipAutopilotAction.Rewrite: return "Rewrite in your voice";
            case ClipAutopilotAction.Stretch stretch: return (stretch.Rate < 1 ? "Slow-mo " : "Speed up ") + Rate(stretch.Rate);
            case ClipAutopilotAction.TranslateCaptions translate: return "Captions in " + LanguageName(translate.Language);
            case ClipAutopilotAction.Music: return "Music change";
            case ClipAutopilotAction.MusicDucking: return "Duck the music";
            case ClipAutopilotAction.Timeline: return "Edit timeline";
            default:
                return operation.Decision.ToString();
        }
    }

    /// <summary>"1.25×", "0.5×", "2×".</summary>
    public static string Rate(double value) => MakeItController.SpeedLabel(ClipControlsProject.NormalizedSpeed(value));

    private static string LanguageName(string code)
    {
        try { return CultureInfo.GetCultureInfo(code.Split('-')[0]).EnglishName; }
        catch (CultureNotFoundException) { return code; }
    }

    /// <summary>"Voice it · about $0.04": the rewrite's text at the text-to-speech rate, which Rewrite confirms exactly; music's click
    /// reads "Find music · free library first". Empty when the row has no click.</summary>
    public string AskClaudePrice(ClipAutopilotOperation operation)
    {
        if (operation.Action is ClipAutopilotAction.Music) return "Find music · free library first";
        if (operation.Action is not ClipAutopilotAction.Rewrite rewrite) return "";
        if (EffectPrices is not { } prices) return "Voice it · priced next";
        try
        {
            var estimate = VoiceLabPricing.Estimate(VoiceLabPricedOperation.ElevenLabsTextToSpeech, "eleven_multilingual_v2", rewrite.Text.EnumerateRunes().Count(), 1, null, prices);
            return estimate.Usd is { } usd ? "Voice it · about $" + AskClaudePrompt.Number((double)Math.Max(usd, 0.01m)) : "Voice it · priced next";
        }
        catch (VoiceLabException) { return "Voice it · priced next"; }
    }

    // MARK: Adjust

    internal bool AdjustProjectEffect(string effectId, Action<JsonObject> change, string? name = null, AgentEffectCard? agentCard = null)
    {
        if (IsReadOnly || isLeaving) return false;
        if (agentCard is not null && (AgentChatPublishReason is not null || AgentEffectCard.Actionable(project, agentCard)?.Effect?.Id != effectId)) return false;
        JsonElement? found = null;
        foreach (var candidate in project.ClipEffects)
            if (candidate.GetProperty("id").GetString() == effectId) { found = candidate; break; }
        if (found is not { } entry) return false;
        var current = ClipEffect.Parse(entry);
        var node = JsonNode.Parse(entry.GetRawText())!.AsObject();
        change(node);
        var start = Math.Max(0, node["start"]!.GetValue<double>());
        var end = node["end"]!.GetValue<double>();
        if (end <= start + 0.05) end = start + 0.05;
        if (current.Kind == "freeze") end = Math.Min(end, start + 5);
        if (node["sound"] is JsonObject sound) end = start + sound["durationSeconds"]!.GetValue<double>();
        node["start"] = start;
        node["end"] = end;
        if (node["rect"] is JsonObject rect)
        {
            var clamped = AskClaudeValidator.Clamped(new(rect["x"]!.GetValue<double>(), rect["y"]!.GetValue<double>(), rect["width"]!.GetValue<double>(), rect["height"]!.GetValue<double>()));
            node["rect"] = new JsonObject { ["x"] = clamped.X, ["y"] = clamped.Y, ["width"] = clamped.Width, ["height"] = clamped.Height };
        }
        var next = Element(node);
        var moved = ClipEffect.Parse(next);
        // A moved or nudged tracked box holds still until it is traced again.
        if (current.Kind is "blur" or "pixelate" && moved.Track.Count > 0 && (moved.Rect != current.Rect || moved.Start != current.Start || moved.End != current.End) &&
            entry.TryGetProperty("track", out var oldTrack) && next.TryGetProperty("track", out var newTrack) && JsonElement.DeepEquals(oldTrack, newTrack))
        {
            node["tracking"] = "none";
            node["track"] = new JsonArray();
            next = Element(node);
        }
        if (JsonElement.DeepEquals(entry, next) || !ClipEffects.IsValidEntry(next, project.Id)) return false;
        var undoName = name ?? "Adjust " + AskClaudeRowTitle(new(effectId, ClipAutopilotDecision.Overlay, new ClipAutopilotAction.Effect(next), ""));
        try
        {
            return agentCard is not null
                ? ReplaceChatProject(AgentTurns.UpdateEffect(project, next, agentCard, AgentChatPinnedTurns), undoName)
                : ReplaceProject(ClipEffects.Adding([next], project), undoName);
        }
        catch (Exception exception) when (exception is VoxClipException or AgentTurnException) { return false; }
    }

    internal void CancelEffectRetrack()
    {
        effectRetrackGeneration++;
        if (effectRetrackCts is { } cts)
        {
            effectRetrackCts = null;
            try { cts.Cancel(); } catch (ObjectDisposedException) { }
            cts.Dispose();
        }
        if (EffectTrackingProgress is not null)
        {
            EffectTrackingProgress = null;
            AskClaudeNotify();
        }
    }

    internal async Task<bool> RetrackProjectEffectAsync(string effectId, string tracking, ClipEffectRect? rect = null, AgentEffectCard? agentCard = null, CancellationToken ct = default)
    {
        if (IsReadOnly || isLeaving) return false;
        if (agentCard is not null && (AgentChatPublishReason is not null || AgentEffectCard.Actionable(project, agentCard)?.Effect?.Id != effectId)) return false;
        JsonElement? found = null;
        foreach (var candidate in project.ClipEffects)
            if (candidate.GetProperty("id").GetString() == effectId) { found = candidate; break; }
        if (found is not { } entry) return false;
        var current = ClipEffect.Parse(entry);
        if (current.Kind is not ("blur" or "pixelate")) return false;
        CancelEffectRetrack();
        var target = rect ?? current.Rect;
        if (current.Tracking == tracking && current.Rect == target && (tracking == "none" || current.Track.Count > 0)) return false;
        static JsonObject RectNode(ClipEffectRect box) => new() { ["x"] = box.X, ["y"] = box.Y, ["width"] = box.Width, ["height"] = box.Height };
        if (!AskClaudeVision.Follows(tracking) || EffectVision is not { } vision || project.Media.Source.Video is null || target is not { } box)
            return AdjustProjectEffect(effectId, node =>
            {
                if (target is { } value) node["rect"] = RectNode(value);
                node["tracking"] = tracking;
                node["track"] = new JsonArray();
            }, tracking == "none" ? "Hold the blur still" : "Set the blur target", agentCard);
        var generation = effectRetrackGeneration;
        var linked = CancellationTokenSource.CreateLinkedTokenSource(ct);
        effectRetrackCts = linked;
        var token = linked.Token;
        EffectTrackingProgress = "Following what moves";
        AskClaudeNotify();
        try
        {
            var track = await AskClaudeVision.TrackAsync(vision, tracking, current.Start, current.End, box, token);
            if (token.IsCancellationRequested || generation != effectRetrackGeneration) return false;
            var live = project.ClipEffects.FirstOrDefault(item => item.GetProperty("id").GetString() == effectId);
            if (live.ValueKind == JsonValueKind.Undefined || !JsonElement.DeepEquals(live, entry)) return false;
            return AdjustProjectEffect(effectId, node =>
            {
                node["rect"] = RectNode(box);
                node["tracking"] = tracking;
                node["track"] = new JsonArray(track.Select(sample => (JsonNode)new JsonObject
                {
                    ["t"] = sample.T, ["x"] = sample.Rect.X, ["y"] = sample.Rect.Y, ["width"] = sample.Rect.Width, ["height"] = sample.Rect.Height
                }).ToArray());
            }, "Track the blur", agentCard);
        }
        catch (Exception exception) when (exception is not OutOfMemoryException) { return false; }
        finally
        {
            if (ReferenceEquals(effectRetrackCts, linked)) effectRetrackCts = null;
            linked.Dispose();
            if (generation == effectRetrackGeneration && EffectTrackingProgress is not null)
            {
                EffectTrackingProgress = null;
                AskClaudeNotify();
            }
        }
    }

    /// <summary>The Follow row's note on Windows, which follows faces only: "The moving subject" holds the box still.</summary>
    public static string? AskClaudeFollowNote(ClipEffect effect) => effect.Tracking switch
    {
        "saliency" => "Windows follows faces only, so this box holds still where Claude put it.",
        "face" when effect.Track.Count == 0 => "No face was traced on this PC, so this box holds still where Claude put it.",
        _ => null
    };

    /// <summary>A double-click on an effect in the FX lane opens its inline Adjust card in Chat when it belongs to a chat turn.</summary>
    public bool RequestTimelineEffectOpen(string effectId)
    {
        if (!project.ClipEffects.Any(item => item.GetProperty("id").GetString() == effectId)) return false;
        TimelineEffectOpenRequested?.Invoke(this, effectId);
        return true;
    }

    // MARK: Timeline

    /// <summary>The FX lane's effects in the open scope, in source seconds, with their row names: censors everywhere, others in their clip.</summary>
    public IReadOnlyList<(string Id, double Start, double End, string Label)> TimelineEffects()
    {
        var scope = state?.ActiveClipId is { } clip ? ClipControlsProject.SourceSpan(clip, project) : null;
        var lower = scope?.Start ?? 0;
        var upper = scope?.End ?? Math.Max(0, project.Media.Source.DurationSeconds);
        return ClipEffects.Rendered(project, state?.ActiveClipId).Select(effect =>
        {
            var entry = project.ClipEffects.First(item => item.GetProperty("id").GetString() == effect.Id);
            var label = AskClaudeRowTitle(new(effect.Id, ClipAutopilotDecision.Overlay, new ClipAutopilotAction.Effect(entry), ""));
            return (effect.Id, Math.Max(lower, effect.Start), Math.Min(upper, effect.End), label);
        }).Where(item => item.Item3 > item.Item2).ToArray();
    }
}

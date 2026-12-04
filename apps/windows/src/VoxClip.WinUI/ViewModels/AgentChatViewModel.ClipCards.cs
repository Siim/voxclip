using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Media;

namespace VoxClip.App.ViewModels;

internal sealed record AgentChatClipCard(string Id, string Title, string Meta, string? Verdict, IReadOnlyList<string> Outline,
    string SpokenLabel, string? ActionReason, string? KeepReason, string? UndoReason, string? PlayReason)
{
    internal bool Matches(AgentChatClipCard other) => this with { Outline = other.Outline } == other && Outline.SequenceEqual(other.Outline);
}

internal sealed partial class AgentChatViewModel
{
    internal event Action<string>? ClipPlayRequested;
    internal event Action? ComposerFocusRequested;

    private AgentChatClipCard[] ClipCardsFor(AgentTurn turn)
    {
        var current = project();
        var editor = WorkspaceEditor;
        return (turn.ProposedClips ?? []).Select(reference =>
        {
            var clip = current.Edits.Clips.FirstOrDefault(clip => clip.Id == reference.Id);
            if (clip is null)
            {
                var removedTitle = $"Clip {reference.Number} · {reference.Title}";
                const string reason = "This clip was removed.";
                return new AgentChatClipCard(reference.Id, removedTitle, "Removed", null, [], $"{removedTitle}, removed", reason, reason, reason, reason);
            }
            var row = editor?.Clips.FirstOrDefault(row => row.Id == clip.Id);
            var number = row?.Number ?? reference.Number;
            var clipTitle = clip.Title ?? "Untitled clip";
            var duration = row?.DurationSeconds ?? 0;
            var aspect = current.Export.Aspect switch { ExportAspect.Portrait => "9:16", ExportAspect.Square => "1:1", ExportAspect.Landscape => "16:9", _ => "Source" };
            var parts = clip.PlayParts.Count == 1 ? "1 continuous part" : $"{clip.PlayParts.Count} parts";
            var pending = (clip.Origin == ClipOrigin.Ai && !clip.Selected) || (turn.IsPending && !reference.WasKept);
            var state = clip.ListenThrough?.HasProblems == true ? "Not holding together" : pending ? "Pending"
                : editor?.ExportStatus(clip.Id).State == ClipExportState.Exported ? "Exported" : "Kept";
            var verdict = clip.ListenThrough is { } check ? check.Label + (check.HoldsTogether ? " ✓" : "") : "Not checked";
            List<string> outline = [];
            if (editor is not null && clip.Parts is { } story)
            {
                foreach (var (index, part) in story.Index())
                {
                    var start = editor.Index(part.StartWordId);
                    var end = editor.Index(part.EndWordId);
                    if (start < 0 || end < start) continue;
                    var words = editor.Words;
                    var excerpt = string.Join(' ', words.Skip(start).Take(Math.Min(end - start + 1, 8)).Select(word => word.Text));
                    outline.Add($"Part {index + 1} · {EditorViewModel.Duration(words[start].Start)}–{EditorViewModel.Duration(words[end].End)} · {part.TakeReason ?? excerpt}");
                }
            }
            var edit = EditReason ?? (editor is null ? "Open an editable transcript first." : null);
            var title = $"Clip {number} · {clipTitle}";
            var meta = $"{EditorViewModel.Duration(duration)} · {aspect} · {parts} · {state}";
            var spoken = $"Clip {number}, {clipTitle}, {EditorViewModel.Duration(duration)}, {aspect}, {parts}, {state}, {verdict}";
            return new AgentChatClipCard(clip.Id, title, meta, verdict, outline, spoken, null,
                edit ?? (pending ? null : "This clip is already kept."), edit, editor?.RecordingRenderReason(clip.Id) ?? PlaybackReason());
        }).ToArray();
    }

    private AgentChatClipCard? LiveClipCard(string id) => Turns.SelectMany(row => row.ClipCards).FirstOrDefault(card => card.Id == id);

    internal void KeepClip(string id)
    {
        if (LiveClipCard(id) is not { KeepReason: null } || WorkspaceEditor is not { } editor) return;
        var current = project();
        if (AgentClipReference.KeepingPendingClip(current, id) is { } kept) Edit("Keep clip", candidate => ReferenceEquals(candidate, current) ? kept : candidate);
        else editor.Keep(id);
    }

    internal void UndoClip(string id)
    {
        if (LiveClipCard(id) is not { UndoReason: null } || WorkspaceEditor is not { } editor) return;
        if (editor.SuggestedClips.Any(clip => clip.Id == id)) editor.Dismiss(id); else editor.Remove(id);
    }

    internal void PlayClip(string id)
    {
        if (LiveClipCard(id) is { PlayReason: null }) ClipPlayRequested?.Invoke(id);
    }

    internal async Task PlayClipAsync(string id, Action revealViewer, Action<string> selectScope, Func<Task> loadPreview, Func<bool> isCurrent,
        Func<Func<IPreviewEngine, CancellationToken, Task>, Task> transport)
    {
        if (ComparingBefore) SetBefore(false);
        if (id != project().Edits.ActiveClipId) selectScope(id);
        if (id != project().Edits.ActiveClipId || PlaybackReason() is not null) return;
        revealViewer();
        var proposed = project();
        bool StillProposed() => isCurrent() && !ComparingBefore && ReferenceEquals(proposed, project()) && PlaybackReason() is null;
        await loadPreview();
        await transport(async (engine, token) =>
        {
            if (!StillProposed()) return;
            await engine.SeekAsync(0, true, token);
            if (StillProposed()) await engine.PlayAsync(token);
        });
    }

    internal void AskAboutClip(string id)
    {
        if (LiveClipCard(id) is not { ActionReason: null }) return;
        Attach(new(AgentContextKind.Clip, ClipId: id));
        ComposerFocusRequested?.Invoke();
    }
}

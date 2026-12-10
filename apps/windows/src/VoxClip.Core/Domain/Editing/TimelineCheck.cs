#pragma warning disable CS1591
using VoxClip.Core.Domain.Captions;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Music;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;

namespace VoxClip.Core.Domain.Editing;

public static class TimelineCheck
{
    public sealed record Line(string Rule, string Severity, string Text, string? Fix = null);

    public sealed record Targets(IReadOnlyList<string>? Names = null,
        Func<PixelSize, CaptionStyle?>? ResolvedCaptionStyle = null, IReadOnlySet<string>? MissingMediaKeys = null);

    internal static IReadOnlyList<string> NamedPlatforms(string request) =>
        System.Text.RegularExpressions.Regex.IsMatch(request, @"\b(?:X|(?i:Twitter))\b") ? ["X"] : [];

    public static Line? PendingConflict(Project project) => project.AgentThread?.Turns.Any(turn => turn.IsPending && turn.Changes.Any(change =>
        change.State == AgentChangeState.Applied && HasUndoConflict(project, turn.Id, change.Id))) == true
        ? new("pending_conflict", "blocker", "A pending change conflicts with a later edit.", "Resolve the pending change") : null;

    public static IReadOnlyList<Line> Run(Project project, string clipId, Targets? targets = null)
    {
        targets ??= new();
        var empty = new Line("empty_clip", "blocker", "The clip has nothing to play.", "Keep part of the clip");
        if (project.Edits.Clips.FirstOrDefault(clip => clip.Id == clipId) is not { } clip) return [empty];
        List<Line> lines = [];
        void Add(string rule, string text, string fix, string severity = "blocker") => lines.Add(new(rule, severity, text, fix));

        var clock = ProjectClock.Build(project);
        HashSet<string> recordings = new(StringComparer.Ordinal);
        var crossing = false;
        var missingRecording = false;
        var unresolved = (project.Media.SpokenSources ?? []).Where(source => !clock.Regions.Any(region => region.Key == source.SourceKey))
            .Select(source => source.WordIdPrefix).ToArray();
        foreach (var part in clip.PlayParts)
        {
            var start = clock.RegionOf(part.StartWordId);
            var end = clock.RegionOf(part.EndWordId);
            if (start is not null) recordings.Add(start.Key);
            if (end is not null) recordings.Add(end.Key);
            crossing |= start is not null && end is not null && start.Key != end.Key;
            missingRecording |= unresolved.Any(prefix => part.StartWordId.StartsWith(prefix, StringComparison.Ordinal)
                || part.EndWordId.StartsWith(prefix, StringComparison.Ordinal));
        }
        if (crossing) Add("part_crosses_recordings", "A part crosses recordings.", "Split the part by recording");
        missingRecording |= targets.MissingMediaKeys?.Overlaps(recordings) == true;
        if (missingRecording) Add("missing_recording", "A recording file is missing.", "Relink the recording");
        var media = (project.Media.AdditionalSources ?? []).Prepend(project.Media.Source).ToArray();
        if ((project.Media.Footage ?? []).Any(item => item.ClipId == clipId && !media.Any(reference =>
            reference.FootageKey == item.Footage.SourceKey && targets.MissingMediaKeys?.Contains(reference.ContentKey) != true)))
            Add("missing_footage", "A footage file is missing.", "Relink the footage");
        if (PendingConflict(project) is { } conflict) lines.Add(conflict);

        if (crossing) return lines;
        RenderTimeline? timeline;
        try { timeline = RenderCallerInputs.Timeline(project, clipId); }
        catch (Exception exception) when (exception is VoxClipException or VoiceLabProjectException or ArgumentException) { timeline = null; }
        if (timeline is not { OutputSamples: > 0 })
        {
            if (!missingRecording) lines.Add(empty);
            return lines;
        }
        EditPlan? plan;
        try { plan = timeline is RenderTimeline.Legacy legacy ? legacy.Plan : RenderCallerInputs.PlacementPlan(project, clipId); }
        catch (Exception exception) when (exception is VoxClipException or VoiceLabProjectException or ArgumentException) { plan = null; }
        if (plan is not null && CutsThroughWord(plan, clock.Words)) Add("cut_inside_word", "A cut lands inside a word.", "Move the cut between words");
        if (plan is not null && !missingRecording)
        {
            foreach (var join in StoryJoins.Resolve(clip, clock, plan))
                if (join.Warning(plan.SampleRate) is { } warning) Add("shortened_transition", warning, "Shorten the transition", "note");
            foreach (var join in StoryJoins.ResolveAudio(clip, clock, plan, project.Edits))
                if (join.Warning(plan.SampleRate) is { } warning) Add("shortened_audio_join", warning, "Shorten the audio offset", "note");
        }
        var speed = ClipControlsProject.Controls(clipId, project)?.Speed ?? 1;
        var timing = ClipSpeedTiming.ForEffects(speed, timeline.MapTime, ClipEffects.Rendered(project, clipId), timeline.MapEndTime);
        var duration = timing.Rendered(timeline.Duration);
        if (project.ClipStyle is { } style && duration > style.MaxLengthSec)
            Add("style_length", FormattableString.Invariant($"The edited clip is longer than the {style.MaxLengthSec}-second clip style limit."), "Shorten the clip", "note");
        if (targets.Names?.Any(name => name.Equals("X", StringComparison.OrdinalIgnoreCase) || name.Equals("Twitter", StringComparison.OrdinalIgnoreCase)) == true && duration > 140)
            Add("platform_length", "The edited clip is longer than X's 2:20 limit.", "Shorten the clip");
        if (MusicProject.Entry(clipId, project) is { } music)
        {
            var voice = clock.Regions.Where(region => recordings.Contains(region.Key)).Select(region => region.GainDb).DefaultIfEmpty().Min();
            var peak = music.Segments?.Select(segment => segment.GainDb + Math.Max(0, segment.GainPoints?.Select(point => point.Db).DefaultIfEmpty().Max() ?? 0))
                .DefaultIfEmpty().Max() ?? 0;
            var headroom = music.Ducking ? Math.Abs(music.DuckDb ?? MusicMix.DuckDb) : 0;
            if (music.GainDb + peak > voice - headroom) Add("music_duck", "Music is too close to the voice level.", "Lower the music", "note");
        }
        if (plan is not null) lines.AddRange(Placement(project, clipId, targets, plan, clock.Words));
        return lines;
    }

    private static bool HasUndoConflict(Project project, string turnId, string changeId)
    {
        try { return AgentTurns.PlanUndo(project, turnId, changeId).ConflictingPaths.Count > 0; }
        catch (AgentTurnException) { return false; }
    }

    private static bool CutsThroughWord(EditPlan plan, IReadOnlyList<TimedWord> words)
    {
        var edges = plan.Kept.SelectMany(interval => new[] { interval.StartSample, interval.EndSample }).Order().ToArray();
        var index = 0;
        foreach (var word in words)
        {
            if (word.Kind != WordKind.Word) continue;
            var start = Math.Floor(word.Start * plan.SampleRate + 0.5);
            var end = Math.Floor(word.End * plan.SampleRate + 0.5);
            while (index < edges.Length && edges[index] <= start) index++;
            if (index < edges.Length && edges[index] < end) return true;
        }
        return false;
    }

    private static IEnumerable<Line> Placement(Project project, string clipId, Targets targets, EditPlan plan, IReadOnlyList<TimedWord> words)
    {
        var settings = project.CaptionsFor(clipId);
        var kept = plan.Kept.OrderBy(interval => interval.StartSample).ToArray();
        var interval = 0;
        var wordCount = 0;
        foreach (var word in words)
        {
            var sample = Math.Floor(word.Start * plan.SampleRate + 0.5);
            while (interval < kept.Length && kept[interval].EndSample <= sample) interval++;
            if (word.Kind == WordKind.Word && word.Text.Length > 0 && interval < kept.Length && kept[interval].StartSample <= sample) wordCount++;
        }
        var titles = ClipEffects.Rendered(project, clipId).Where(effect => effect.Kind == "title" && !string.IsNullOrEmpty(effect.Text)).ToArray();
        var shapes = (targets.Names ?? []).Where(IsShape).ToArray();
        var defaults = project.ClipStyle?.Shapes ?? [];
        var requested = shapes.Length > 0 ? shapes : defaults.Count > 0 ? defaults : new[] { Name(project.Export.Aspect) };
        foreach (var shape in requested.Distinct(StringComparer.Ordinal))
        {
            var frame = Frame(shape, project);
            var bands = CaptionSafeZones.Bands(frame);
            if (wordCount > 0 && settings.StyleId != "off" && targets.ResolvedCaptionStyle?.Invoke(frame) is { } style)
            {
                var rect = CaptionRect(style, frame, wordCount);
                foreach (var band in bands.Where(band => CaptionSafeZones.Reaches(band, rect)))
                    yield return new("caption_band", "blocker", $"Captions reach into the {shape} {CaptionSafeZones.Name(band.Edge)} band.", "Centre captions");
            }
            var titleHeight = (double)Math.Min(frame.Width, frame.Height) / frame.Height * 0.075 * 1.81;
            foreach (var band in bands)
            {
                if (!titles.Any(effect =>
                {
                    var center = effect.Position == "center" ? 0.5 : effect.Position == "bottom" ? 0.76 : 0.14;
                    return CaptionSafeZones.Reaches(band, new(0, center - titleHeight / 2, 1, titleHeight));
                })) continue;
                yield return new("title_band", "blocker", $"A title reaches into the {shape} {CaptionSafeZones.Name(band.Edge)} band.", "Centre the title");
            }
        }
    }

    private static RectD CaptionRect(CaptionStyle style, PixelSize frame, int wordCount)
    {
        var reference = style.Font.SizeRef switch
        {
            CaptionFontSizeRefValue.ShortEdge => Math.Min(frame.Width, frame.Height),
            CaptionFontSizeRefValue.Height => frame.Height,
            _ => frame.Width,
        };
        var font = style.Font.SizeSh * style.Font.SizeScale * reference / frame.Height;
        var lines = Math.Max(1, Math.Min(wordCount, Math.Min(style.Layout.MaxWords, style.Layout.MaxLines)));
        var padding = style.Box is { Scope: not CaptionBoxScopeValue.Word } box ? box.PaddingYEm * 2 : 0;
        var envelope = font * (lines * style.Font.LineHeightEm + (lines - 1) * style.Layout.LineGapEm + padding);
        var offset = style.Position.AnchorY switch
        {
            CaptionStylePositionAnchorYValue.Center => envelope / 2,
            CaptionStylePositionAnchorYValue.Bottom => envelope,
            _ => 0,
        };
        var (_, _, top, bottomInset) = CaptionStyleResolver.SafeInsets(frame);
        var bottom = 1 - bottomInset;
        var placed = envelope > bottom - top ? (top + bottom - envelope) / 2 : Math.Clamp(style.Position.Y - offset, top, bottom - envelope);
        return new(0, placed, 1, envelope);
    }

    private static bool IsShape(string name) => name is "source" or "16:9" or "9:16" or "1:1";

    private static string Name(ExportAspect aspect) => aspect switch
    {
        ExportAspect.Portrait => "9:16", ExportAspect.Square => "1:1", ExportAspect.Landscape => "16:9", _ => "source",
    };

    private static PixelSize Frame(string shape, Project project) => shape switch
    {
        "9:16" => new(1080, 1920), "1:1" => new(1080, 1080),
        "source" when project.Media.Source.Video is { Width: > 0, Height: > 0 } video =>
            video.RotationDegrees % 180 != 0 ? new(video.Height, video.Width) : new(video.Width, video.Height),
        _ => new(1920, 1080),
    };
}

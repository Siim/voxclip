#pragma warning disable CS1591
using System.Globalization;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.Core.Domain.Editing;

/// <summary>Resolves joins on the edited sample clock without changing the clip length.</summary>
public static class StoryJoins
{
    private static ClipPart? PartAt(int index, IReadOnlyList<ClipPart> parts, EditPlan plan)
    {
        if (plan.JoinPartIds.Count == 0 && parts.Count - 1 == plan.PartSeams.Count) return parts[index + 1];
        return index < plan.JoinPartIds.Count && plan.JoinPartIds[index] is { } id
            ? parts.FirstOrDefault(part => part.Id == id) : null;
    }

    public sealed record Audio(long Seam, long Offset, long RequestedOffset, MediaInterval Handle)
    {
        public long Start => Seam + Math.Min(0, Offset);
        public long End => Seam + Math.Max(0, Offset);

        public (float Base, float Handle) Gains(long sample, double rate)
        {
            if (sample < Start || sample >= End) return (1, 0);
            var fade = Math.Min(Math.Abs(Offset), Math.Max(1L, (long)(rate * 0.01)));
            var distance = Offset < 0 ? sample - Start : End - 1 - sample;
            var angle = Math.Clamp((distance + 0.5) / fade, 0, 1) * Math.PI / 2;
            return ((float)Math.Cos(angle), (float)Math.Sin(angle));
        }

        public string? Warning(double rate)
        {
            if (Offset == RequestedOffset) return null;
            var time = (long)(Seam / rate);
            return FormattableString.Invariant($"Not enough quiet audio for a {(RequestedOffset < 0 ? "J" : "L")} cut at {time / 60}:{time % 60:00}; used {Math.Abs(Offset) / rate:0.00} s");
        }
    }

    public static IReadOnlyList<Audio> ResolveAudio(ClipRange clip, ProjectClock clock, EditPlan plan, ProjectEdits edits)
    {
        if (clip.Parts is not { } parts ||
            !parts.Skip(1).Any(part => (part.AudioOffsetSeconds ?? 0) != 0)) return [];
        var rate = plan.SampleRate;
        var words = clock.Words;
        var seats = new List<(long Sample, bool CutFollows)>();
        var cut = edits.CutWordIds.ToHashSet();
        foreach (var (previous, next) in words.Zip(words.Skip(1)))
            if (cut.Contains(previous.Id) != cut.Contains(next.Id) && edits.CutEdges?.TryGetValue(next.Id, out var local) == true &&
                clock.RegionOf(next.Id) is { } region && region == clock.RegionOf(previous.Id))
                seats.Add((region.OffsetSamples + (long)EditingMath.Round(local * rate), cut.Contains(next.Id)));
        var result = new List<Audio>();
        var joinIndex = 0;
        long seam = 0;
        for (var index = 1; index < plan.Kept.Count && joinIndex < plan.PartSeams.Count; index++)
        {
            var outgoing = plan.Kept[index - 1];
            var incoming = plan.Kept[index];
            seam += outgoing.EndSample - outgoing.StartSample;
            if (seam != plan.PartSeams[joinIndex]) continue;
            var desired = (long)((PartAt(joinIndex++, parts, plan)?.AudioOffsetSeconds ?? 0) * rate);
            if (desired == 0 || clock.RegionAt(outgoing.EndSample - 1) is not { } tail || clock.RegionAt(incoming.StartSample) is not { } head) continue;
            var earlier = desired < 0;
            var available = earlier
                ? Math.Min(Quiet(outgoing.EndSample, true, outgoing.StartSample, words, seats, rate),
                           Quiet(incoming.StartSample, true, head.OffsetSamples, words, seats, rate))
                : Math.Min(Quiet(outgoing.EndSample, false, tail.EndSample, words, seats, rate),
                           Quiet(incoming.StartSample, false, incoming.EndSample, words, seats, rate));
            var length = Math.Min(Math.Min(Math.Abs(desired), available),
                (earlier ? outgoing.EndSample - outgoing.StartSample : incoming.EndSample - incoming.StartSample) / 2);
            var edge = earlier ? incoming.StartSample : outgoing.EndSample;
            result.Add(new(seam, earlier ? -length : length, desired, new(earlier ? edge - length : edge, earlier ? edge : edge + length)));
        }
        return result;
    }

    private static long Quiet(long edge, bool earlier, long limit, IReadOnlyList<TimedWord> words, IReadOnlyList<(long Sample, bool CutFollows)> seats, double rate)
    {
        var boundary = limit;
        foreach (var word in words)
        {
            var start = (long)Math.Floor(word.Start * rate);
            var end = (long)Math.Ceiling(word.End * rate);
            if (earlier && start < edge) boundary = Math.Max(boundary, Math.Min(edge, end));
            if (!earlier && end > edge) boundary = Math.Min(boundary, Math.Max(edge, start));
        }
        foreach (var (seat, cutFollows) in seats)
        {
            if (seat == edge && earlier != cutFollows) return 0;
            if (earlier && seat < edge) boundary = Math.Max(boundary, seat);
            if (!earlier && seat > edge) boundary = Math.Min(boundary, seat);
        }
        return Math.Abs(edge - boundary);
    }

    /// <summary>A picture join with handle footage on both sides of the edit point.</summary>
    public sealed record Picture(JoinTransition Kind, long Seam, long HalfLength, long RequestedHalfLength,
        MediaInterval Outgoing, MediaInterval Incoming)
    {
        internal string? Warning(double rate)
        {
            if (HalfLength >= RequestedHalfLength) return null;
            var time = (long)(Seam / rate);
            var kind = Kind switch { JoinTransition.DipBlack => "dip to black", JoinTransition.DipWhite => "dip to white", _ => Kind.ToString().ToLowerInvariant() };
            return string.Create(CultureInfo.InvariantCulture, $"Not enough footage for a {kind} at {time / 60}:{time % 60:00}; used {2 * HalfLength / rate:0.###} s");
        }
    }

    /// <summary>Uses the spans actually played, not the clip's outer source hull.</summary>
    public static IReadOnlyList<Picture> Resolve(ClipRange clip, ProjectClock clock, EditPlan plan)
    {
        if (clip.Parts is not { } parts ||
            !parts.Skip(1).Any(part => part.Transition is not (null or JoinTransition.Cut))) return [];
        var result = new List<Picture>();
        var joinIndex = 0;
        long offset = 0;
        for (var index = 1; index < plan.Kept.Count && joinIndex < plan.PartSeams.Count; index++)
        {
            var outgoing = plan.Kept[index - 1];
            var incoming = plan.Kept[index];
            var previousLength = outgoing.EndSample - outgoing.StartSample;
            offset += previousLength;
            if (offset != plan.PartSeams[joinIndex]) continue;
            var part = PartAt(joinIndex++, parts, plan);
            if (part?.Transition is not { } kind || kind == JoinTransition.Cut ||
                clock.RegionAt(outgoing.EndSample - 1) is not { } tail || clock.RegionAt(incoming.StartSample) is not { } head) continue;
            var desired = (long)Math.Floor((part.TransitionSeconds ?? 0.4) * plan.SampleRate / 2);
            var available = Math.Min(Math.Min(tail.EndSample - outgoing.EndSample, incoming.StartSample - head.OffsetSamples),
                Math.Min(previousLength, incoming.EndSample - incoming.StartSample));
            var half = Math.Min(desired, available);
            result.Add(new(kind, offset, 2 * half / plan.SampleRate >= 0.1 ? half : 0, desired, outgoing, incoming));
        }
        for (var index = 1; index < result.Count; index++)
        {
            var left = result[index - 1];
            var right = result[index];
            var gap = right.Seam - left.Seam;
            if (left.HalfLength + right.HalfLength <= gap) continue;
            var leftHalf = Math.Min(left.HalfLength, Math.Max(gap / 2, gap - right.HalfLength));
            var rightHalf = gap - leftHalf;
            result[index - 1] = left with { HalfLength = 2 * leftHalf / plan.SampleRate >= 0.1 ? leftHalf : 0 };
            result[index] = right with { HalfLength = 2 * rightHalf / plan.SampleRate >= 0.1 ? rightHalf : 0 };
        }
        return result;
    }
}

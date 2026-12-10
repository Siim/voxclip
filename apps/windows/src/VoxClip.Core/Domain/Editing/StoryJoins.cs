using System.Globalization;

namespace VoxClip.Core.Domain.Editing;

/// <summary>Resolves joins on the edited sample clock without changing the clip length.</summary>
public static class StoryJoins
{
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
        if (clip.Parts is not { Count: > 1 } parts || parts.Count - 1 != plan.PartSeams.Count ||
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
            var part = parts[++joinIndex];
            if (part.Transition is not { } kind || kind == JoinTransition.Cut ||
                clock.RegionAt(outgoing.EndSample - 1) is not { } tail || clock.RegionAt(incoming.StartSample) is not { } head) continue;
            var desired = (long)Math.Floor((part.TransitionSeconds ?? 0.4) * plan.SampleRate / 2);
            var available = Math.Min(Math.Min(tail.EndSample - outgoing.EndSample, incoming.StartSample - head.OffsetSamples),
                Math.Min(previousLength, incoming.EndSample - incoming.StartSample));
            var half = Math.Min(desired, available);
            result.Add(new(kind, offset, 2 * half / plan.SampleRate >= 0.1 ? half : 0, desired, outgoing, incoming));
        }
        return result;
    }
}

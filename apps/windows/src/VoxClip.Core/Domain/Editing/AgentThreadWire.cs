using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.RegularExpressions;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.Core.Domain.Editing;

internal static class AgentThreadWire
{
    internal const int MaxTurns = 200;
    internal const int MaxKeptCheckpoints = 30;
    internal const int MaxBytes = 2 * 1024 * 1024;
    private static readonly ProjectJsonContext Compact = new(new JsonSerializerOptions(ProjectJsonContext.Default.Options)
        { WriteIndented = false, Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping });

    internal static int Size(AgentThread thread) => JsonSerializer.SerializeToUtf8Bytes(thread, Compact.AgentThread).Length;

    /// <summary>A link's Context demo fields (Mac AgentTurn.Link.isValid): only on contextDemo, an address of 1 to 2,048 Unicode scalars,
    /// as the Mac and the schema count them (never with a picture), a range of at most 30 seconds from 0 with both ends or neither, and a webPage or picture source.</summary>
    internal static bool ValidLink(AgentLink link) =>
        !link.HasContextDemoFields || (link.Panel == "contextDemo" &&
            (link.Url is null || link.Url.EnumerateRunes().Count() is > 0 and <= 2048) &&
            (link.Source is null or "webPage" or "picture") && (link.Source != "picture" || link.Url is null) &&
            (link.Start is null) == (link.End is null) &&
            (link.Start is not { } start || link.End is not { } end ||
                (double.IsFinite(start) && double.IsFinite(end) && start >= 0 && end > start && end - start <= 30)));

    internal static void Validate(AgentThread thread)
    {
        static void Require(bool valid, string reason)
        {
            if (!valid) throw new VoxClipException(VoxClipErrorCode.ProjectUnreadable, $"agentThread: {reason}");
        }
        static bool Ids(IEnumerable<string> values) => values.All(value => !string.IsNullOrEmpty(value)) &&
            values.Distinct(StringComparer.Ordinal).Count() == values.Count();
        Require(!string.IsNullOrEmpty(thread.Id) && thread.Turns.Count <= MaxTurns && thread.Turns.All(turn => turn is not null) &&
            Ids(thread.Turns.Select(turn => turn.Id)), "Invalid thread id or turns.");
        foreach (var turn in thread.Turns)
        {
            Require(turn.Summary.EnumerateRunes().Count() <= 600 && turn.Steps.Count <= 24 &&
                turn.Steps.All(step => step is not null && step.Ms >= 0), "Invalid summary or steps.");
            Require(turn.Changes.All(change => change is not null) && Ids(turn.Changes.Select(change => change.Id)) &&
                turn.Offers.All(offer => offer is not null) && Ids(turn.Offers.Select(offer => offer.Id)), "Invalid change or offer id.");
            turn.Request.StyleKit?.Validate();
            Require(turn.Changes.All(change => (change.Version ?? 1) > 0 && (change.Check is null || AgentChange.IsValidCheck(change.Check))),
                "Invalid change review metadata.");
            Require(turn.Links?.All(link => link is not null && ValidLink(link)) ?? true, "Invalid link.");
            var offerIds = turn.Offers.Select(offer => offer.Id).ToHashSet(StringComparer.Ordinal);
            foreach (var change in turn.Changes)
            {
                if (change.Alternates is null)
                {
                    Require(change.ChosenAlternate is null, "Invalid change alternates.");
                    continue;
                }
                Require(change.Alternates.Count is >= 2 and <= 3, "Invalid change alternates.");
                string[] expectedIds = change.Alternates.Count == 2 ? ["A", "B"] : ["A", "B", "C"];
                Require(change.Alternates.All(alt => alt is not null && !string.IsNullOrEmpty(alt.Label) &&
                    (alt.Check is null || AgentChange.IsValidCheck(alt.Check))) &&
                    change.Alternates.Select(alt => alt.Id).SequenceEqual(expectedIds, StringComparer.Ordinal) &&
                    change.ChosenAlternate is not null && expectedIds.Contains(change.ChosenAlternate, StringComparer.Ordinal),
                    "Invalid change alternates.");
                foreach (var alt in change.Alternates)
                {
                    Require(alt.Patch is not null && alt.Patch.All(item => item is not null && AgentPatchPath.IsValid(item)) &&
                        alt.Patch.Select(item => item.Path).Distinct(StringComparer.Ordinal).Count() == alt.Patch.Count,
                        "Invalid alternate checkpoint patch.");
                    if (alt.OfferId is null)
                        Require(alt.Patch!.Count > 0, "Invalid alternate checkpoint patch.");
                    else
                        Require(alt.OfferId.Length > 0 && offerIds.Contains(alt.OfferId), "Invalid alternate offer.");
                }
            }
            Require(turn.Request.Context.All(item => item is not null && (item.Part ?? 1) > 0 && (item.Line ?? 1) > 0 &&
                (item.ItemId is null || item.ItemId.Length > 0) && (item.ItemKind is null || item.ItemKind.Length > 0) &&
                ((item.StartSeconds is null && item.EndSeconds is null) ||
                 (item.StartSeconds is { } s && item.EndSeconds is { } e && double.IsFinite(s) && double.IsFinite(e) && s >= 0 && e > s))), "Invalid context.");
            if (turn.ProposedClips is { } clips)
                Require(clips.All(clip => clip is { Number: > 0, Title: not null }) && Ids(clips.Select(clip => clip.Id)), "Invalid proposed clip references.");
            Require(turn.Offers.All(offer => Regex.IsMatch(offer.QuoteUSD, @"\A[0-9]+\.[0-9]{2}\z") &&
                (offer.Words is null || (offer.Words.Count <= 500 && offer.Words.All(word => word is not null)))), "Invalid offer.");
            Require(turn.Check is null || turn.Check.Lines.All(line => line is not null), "Invalid check lines.");
            Require(turn.Events.All(item => item is not null && (item.Kind == AgentEventKind.Hand || item.Patch is null)), "Invalid events.");
            foreach (var patch in turn.Changes.Select(change => change.Patch).Concat(turn.Events.Select(item => item.Patch).OfType<IReadOnlyList<AgentPatch>>()))
                Require(patch.All(item => item is not null && AgentPatchPath.IsValid(item)) &&
                    patch.Select(item => item.Path).Distinct(StringComparer.Ordinal).Count() == patch.Count, "Invalid checkpoint patch.");
        }
        Require(Size(thread) <= MaxBytes, "Thread exceeds the 2 MiB limit.");
    }
}

#pragma warning disable CS1591
using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Services.Project;
using ClipProject = VoxClip.Core.Domain.Shared.Project;

namespace VoxClip.Core.Services.LLM;

/// <summary>Routes an explicit offer click to the host's existing approved purchase flow, which returns an already stored asset ID.</summary>
public sealed class AgentOffers(Func<ClipProject> project, Action<ClipProject> update, string sharedRoot,
    Func<decimal?> capLeft, Func<AgentOffer, decimal, CancellationToken, Task<string?>> purchase,
    Action<AgentOffer>? openRewrite = null, Func<DateTimeOffset>? now = null)
{
    private int buying;

    public sealed record Receipt(string? AssetId, decimal ChargeUSD);

    public static decimal Spent(ClipProject project) => (project.AgentThread?.Turns ?? [])
        .SelectMany(turn => turn.Events).Where(entry => entry.Kind == AgentEventKind.Bought)
        .Sum(entry => entry.UndoName.LastIndexOf('$') is var dollar && dollar >= 0 &&
            AgentOfferCatalog.Amount(entry.UndoName[(dollar + 1)..]) is { } amount ? amount : 0m);

    /// <summary>
    /// A paid learning request (#113), recorded when it is sent as a purchase on the turn that offered the rule (or the last turn), so a
    /// reopened editor counts it against the video's cap through <see cref="Spent"/>.
    /// </summary>
    public static ClipProject RecordCharge(ClipProject project, string turnId, string label, decimal charge, DateTimeOffset at)
    {
        if (project.AgentThread is not { } thread || thread.Turns.Count == 0 || charge < 0) return project;
        var turns = thread.Turns.ToList();
        var index = turns.FindLastIndex(turn => turn.Id == turnId);
        if (index < 0) index = turns.Count - 1;
        var amount = charge.ToString("0.00##########################", CultureInfo.InvariantCulture);
        turns[index] = turns[index] with { Events = [.. turns[index].Events, new(AgentEventKind.Bought, $"Bought: {label} · ${amount}", turnId, at)] };
        return project with { AgentThread = thread with { Turns = turns } };
    }

    public static ClipProject RecordPurchase(ClipProject project, AgentOffer offer, Receipt receipt, DateTimeOffset at, bool continuingRewrite = false)
    {
        if (project.AgentThread is not { } thread || receipt.ChargeUSD < 0 ||
            (receipt.AssetId is { } asset && string.IsNullOrWhiteSpace(asset))) return project;
        var turns = thread.Turns.ToList();
        // The receipt is matched by the offer's stable ID, not the record the purchase started from: a purchase still running
        // when its version was withdrawn (its offer declined) keeps its receipt. The spend is recorded and the asset kept,
        // and the withdrawn version stays withdrawn (#114 S8).
        var index = turns.FindLastIndex(turn => turn.Offers.Any(item => item.Id == offer.Id));
        if (index < 0) return project;
        var turn = turns[index];
        var live = turn.Offers.First(item => item.Id == offer.Id);
        if (live.State is not (AgentOfferState.Offered or AgentOfferState.Declined) &&
            !(continuingRewrite && live.State == AgentOfferState.Bought)) return project;
        var charge = receipt.ChargeUSD.ToString("0.00##########################", CultureInfo.InvariantCulture);
        var fulfilled = continuingRewrite && receipt.AssetId is null ? live : live with { State = AgentOfferState.Bought, AssetId = receipt.AssetId };
        turns[index] = turn with
        {
            Offers = turn.Offers.Select(item => item.Id == offer.Id ? fulfilled : item).ToArray(),
            Events = [.. turn.Events, new(AgentEventKind.Bought, $"Bought: {offer.Label} · ${charge}", offer.Id, at)]
        };
        return project with { AgentThread = thread with { Turns = turns } };
    }

    public abstract record Result
    {
        public sealed record Unavailable : Result;
        public sealed record Busy : Result;
        public sealed record OverCap(decimal TopUpUSD) : Result;
        public sealed record PriceChanged : Result;
        public sealed record OpenedRewrite : Result;
        public sealed record Bought(string AssetId) : Result;
        public sealed record Cancelled : Result;
        public sealed record Failed : Result;
    }

    public async Task<Result> BuyAsync(string offerId, CancellationToken ct = default)
    {
        if (Interlocked.CompareExchange(ref buying, 1, 0) != 0) return new Result.Busy();
        try
        {
            var snapshot = project();
            if (snapshot.AgentThread is not { } thread) return new Result.Unavailable();
            var turn = thread.Turns.LastOrDefault(turn => turn.Offers.Any(offer => offer.Id == offerId));
            if (turn?.Offers.First(offer => offer.Id == offerId) is not { State: AgentOfferState.Offered, Target: not null } offer ||
                AgentOfferCatalog.Amount(offer.QuoteUSD) is not { } approved || capLeft() is not { } left)
                return new Result.Unavailable();
            if (approved > left) return new Result.OverCap(approved - left);

            try
            {
                ct.ThrowIfCancellationRequested();
                var args = new JsonObject { ["kind"] = JsonNamingPolicy.CamelCase.ConvertName(offer.Kind.ToString()), ["target"] = offer.Target };
                if (offer.Brief is not null) args["brief"] = offer.Brief;
                if (offer.Words is not null) args["words"] = new JsonArray(offer.Words.Select(word => JsonValue.Create(word)).ToArray());
                var quote = HarnessChatTools.Offer(JsonSerializer.SerializeToElement(args, AgentChatJsonContext.Default.JsonObject), snapshot, sharedRoot, left);
                var current = AgentOfferCatalog.Make(offerId, quote.Fields, snapshot);
                if (current.QuoteUSD != offer.QuoteUSD)
                {
                    UpdateOffer(snapshot, thread.Id, turn.Id, current);
                    return new Result.PriceChanged();
                }
                if (offer.Kind is AgentOfferKind.Revoice or AgentOfferKind.LipSync)
                {
                    if (openRewrite is null) return new Result.Unavailable();
                    openRewrite(current);
                    return new Result.OpenedRewrite();
                }
                if (await purchase(current, approved, ct) is not { } assetId) return new Result.Cancelled();
                var live = project();
                if (live.Id == snapshot.Id && live.AgentThread?.Id == thread.Id)
                    update(RecordPurchase(live, offer, new(assetId, approved), now?.Invoke() ?? DateTimeOffset.UtcNow));
                return new Result.Bought(assetId);
            }
            catch (OperationCanceledException) { return new Result.Cancelled(); }
            catch (Exception)
            {
                UpdateOffer(snapshot, thread.Id, turn.Id, offer with { State = AgentOfferState.Failed });
                return new Result.Failed();
            }
        }
        finally { Volatile.Write(ref buying, 0); }
    }

    private void UpdateOffer(ClipProject snapshot, string threadId, string turnId, AgentOffer offer)
    {
        var live = project();
        if (live.Id != snapshot.Id || live.AgentThread is not { } thread || thread.Id != threadId) return;
        var turns = thread.Turns.ToList();
        var index = turns.FindIndex(turn => turn.Id == turnId);
        if (index < 0) return;
        var turn = turns[index];
        var offers = turn.Offers.ToList();
        var offerIndex = offers.FindIndex(existing => existing.Id == offer.Id);
        if (offerIndex < 0) return;
        offers[offerIndex] = offer;
        turns[index] = turn with { Offers = offers };
        update(live with { AgentThread = thread with { Turns = turns } });
    }
}

using System.Globalization;
using VoxClip.App.Controls;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Music;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.LLM;
using Project = VoxClip.Core.Domain.Shared.Project;

namespace VoxClip.App.ViewModels;

/// <summary>Generates one paid voice or music version on the change card (#129). One click, inside the cap, never a panel.</summary>
internal sealed class PaidVersionService(AgentChatViewModel chat)
{
    internal VoiceTakeService Takes { get; } = new();
    internal MusicBedService Music { get; } = new();
    internal Func<bool> HasElevenKey { get; set; } = () => false;
    internal Func<bool> VoiceLabRewriteEnabled { get; set; } = () => false;
    internal Func<bool> HasVerifiedVoice { get; set; } = () => true;
    internal string? SharedRoot { get; set; }
    internal string? GeneratingOfferId { get; private set; }
    internal string? Notice { get; private set; }

    internal bool IsGenerating(string? offerId) => offerId is not null && GeneratingOfferId == offerId;

    internal async Task GenerateVersionAsync(string offerId, CancellationToken ct)
    {
        var editor = chat.WorkspaceEditor;
        if (editor is null || GeneratingOfferId is not null) return;
        if (Find(editor.Project, offerId) is not { } located) return;
        var (turn, change, alternate, offer) = located;
        if (alternate.HasBoundPatch || offer.State != AgentOfferState.Offered) return;
        if (chat.OfferBlockedReason(turn.Id, change.Id, offer) is { } blocked)
        {
            Notice = blocked;
            chat.SetNotice(blocked);
            return;
        }
        if (!decimal.TryParse(offer.QuoteUSD, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out var quote) || quote < 0) return;
        if (offer.Kind == AgentOfferKind.GenerateMusic && MusicBedService.QuotedUsd(editor.Project, offer.Target ?? "", SharedRoot) is { } updated && updated > quote)
        {
            CommitQuote(editor, offerId, updated);
            Notice = ChangeCardPresentation.PriceUpdatedNotice(updated);
            chat.SetNotice(Notice);
            return;
        }

        GeneratingOfferId = offerId;
        Notice = null;
        chat.Refresh();
        Project? placed = null;
        string? assetId = null;
        decimal spent = quote;
        try
        {
            var basis = AgentTurns.AlternateBasis(editor.Project, offerId, PublishingTurn());
            var recorded = await chat.PurchaseOfferAsync(basis.Offer, quote, async (token, bill) =>
            {
                try
                {
                    if (basis.Offer.Kind == AgentOfferKind.Revoice)
                    {
                        var result = await Takes.GenerateInlineAsync(basis.Basis, basis.Offer.Target ?? "", basis.Offer.Words ?? [],
                            basis.Offer.Brief ?? alternate.Label, quote, bill, id => assetId = id, token);
                        placed = result.Placed;
                        assetId = result.AssetId;
                        spent = result.SpentUsd;
                        return new AgentOffers.Receipt(result.AssetId, result.SpentUsd);
                    }
                    if (basis.Offer.Kind != AgentOfferKind.GenerateMusic || editor.Music.Services is not { Compose: { } compose } services)
                        throw new InvalidOperationException("Add an ElevenLabs key to generate this version.");
                    var music = await Music.GenerateInlineAsync(basis.Basis, editor.Project, basis.Offer.Target ?? "",
                        basis.Offer.Brief ?? alternate.Label, basis.Offer.MusicShape, quote, editor.Project.Id, services.DataRoot, SharedRoot,
                        compose, services.Duration, bill, id => assetId = id, token);
                    placed = music.Placed;
                    assetId = music.AssetId;
                    spent = music.SpentUsd;
                    return new AgentOffers.Receipt(music.AssetId, music.SpentUsd);
                }
                catch (VoiceTakeInterrupted interrupted)
                {
                    spent = quote;
                    assetId = interrupted.Payload?.AssetId ?? assetId;
                    return new AgentOffers.Receipt(assetId, spent);
                }
                catch (MusicBedInterrupted interrupted)
                {
                    spent = interrupted.Spent;
                    assetId = interrupted.AssetId ?? assetId;
                    Notice = interrupted.Message;
                    return new AgentOffers.Receipt(assetId, spent);
                }
                catch (PaidPriceUpdated price)
                {
                    throw new PaidPriceUpdated(price.Usd);
                }
            }, ct);
            if (!recorded) return;
            if (placed is null)
            {
                Notice ??= assetId is null ? "The paid file is saved but isn't ready to place." : null;
                chat.UpdateProject();
                return;
            }
            try
            {
                var bound = AgentTurns.BindAlternateByOffer(editor.Project, basis.Basis, placed, offerId, PublishingTurn());
                if (!ReferenceEquals(bound, editor.Project)) editor.ReplaceChatProject(bound, "Chat update");
                await editor.SaveProjectWorkAsync();
                chat.UpdateProject();
                if (chat.OpenChange is { } row && chat.ActiveAlternate(row)?.OfferId == offerId && chat.ActiveAlternateId(row) is { } altId)
                    chat.SelectChangeAlternate(row, altId);
            }
            catch (AgentTurnException exception) when (exception.Message == AgentTurns.WithdrawnTake)
            {
                Notice = exception.Message;
                chat.SetNotice(exception.Message);
                chat.UpdateProject();
            }
        }
        catch (PaidPriceUpdated price)
        {
            CommitQuote(editor, offerId, price.Usd);
            Notice = ChangeCardPresentation.PriceUpdatedNotice(price.Usd);
            chat.SetNotice(Notice);
        }
        finally
        {
            GeneratingOfferId = null;
            chat.Refresh();
        }
    }

    internal async Task PlacePaidAsync(string offerId, CancellationToken ct)
    {
        var editor = chat.WorkspaceEditor;
        if (editor is null || GeneratingOfferId is not null) return;
        if (Find(editor.Project, offerId) is not { } located) return;
        var (_, _, alternate, offer) = located;
        if (alternate.HasBoundPatch || offer.State != AgentOfferState.Bought || offer.AssetId is not { Length: > 0 } assetId) return;
        GeneratingOfferId = offerId;
        chat.Refresh();
        try
        {
            var basis = AgentTurns.AlternateBasis(editor.Project, offerId, PublishingTurn());
            Project placed;
            if (offer.Kind == AgentOfferKind.Revoice)
            {
                if (Takes.Saved(assetId) is not { } payload) { Notice = "The paid take is saved but isn't ready to place."; chat.SetNotice(Notice); return; }
                var scope = (offer.Target ?? "").Length > 0 ? VoiceLabOutputScope.Clip(offer.Target!) : VoiceLabOutputScope.Full;
                var words = Math.Max(1, offer.Words?.Count ?? 1);
                var action = string.IsNullOrEmpty(offer.Target) ? "Rewrite full take" : $"Rewrite {words} words";
                placed = VoiceLabPlacement.Apply(basis.Basis, payload.Segments, payload.Assets, payload.Voice, scope, action, DateTimeOffset.UtcNow)
                    with { ModifiedAt = basis.Basis.ModifiedAt };
            }
            else if (offer.Kind == AgentOfferKind.GenerateMusic && editor.Music.Services is { } services)
            {
                placed = await Music.PlaceStoredAsync(basis.Basis, editor.Project, assetId, services.Duration, ct);
            }
            else
            {
                Notice = "The paid file is saved but isn't ready to place.";
                chat.SetNotice(Notice);
                return;
            }
            var bound = AgentTurns.BindAlternateByOffer(editor.Project, basis.Basis, placed, offerId, PublishingTurn());
            if (!ReferenceEquals(bound, editor.Project)) editor.ReplaceChatProject(bound, "Chat update");
            await editor.SaveProjectWorkAsync();
            chat.UpdateProject();
            Notice = null;
            if (chat.OpenChange is { } row && chat.ActiveAlternateId(row) is { } altId)
                chat.SelectChangeAlternate(row, altId);
        }
        catch (AgentTurnException exception) when (exception.Message == AgentTurns.WithdrawnTake)
        {
            Notice = exception.Message;
            chat.SetNotice(exception.Message);
        }
        finally
        {
            GeneratingOfferId = null;
            chat.Refresh();
        }
    }

    internal async Task RaiseCapAndGenerateAsync(string offerId, decimal topUp, CancellationToken ct)
    {
        if (!AgentPaidVersions.GenerationEnabled)
        {
            chat.SetNotice(AgentPaidVersions.LaterReason);
            return;
        }
        if (!chat.TryRaiseCap(topUp))
        {
            chat.SetNotice("Finish the current paid step before approving more.");
            return;
        }
        await GenerateVersionAsync(offerId, ct);
    }

    private string? PublishingTurn() =>
        !chat.TurnCanPublish ? null
        : chat.Session?.Project.AgentThread?.Turns.LastOrDefault(turn => turn.State == AgentTurnState.Running)?.Id;

    private void CommitQuote(EditorViewModel editor, string offerId, decimal usd)
    {
        var next = WithQuote(editor.Project, offerId, usd);
        if (!ReferenceEquals(next, editor.Project)) editor.ReplaceChatProject(next, "Chat purchase");
        chat.UpdateProject();
    }

    private static Project WithQuote(Project project, string offerId, decimal usd)
    {
        if (project.AgentThread is not { } thread) return project;
        var turns = thread.Turns.ToArray();
        var text = usd.ToString("0.00", CultureInfo.InvariantCulture);
        for (var index = 0; index < turns.Length; index++)
        {
            if (turns[index].Offers.All(item => item.Id != offerId)) continue;
            turns[index] = turns[index] with
            {
                Offers = turns[index].Offers.Select(item => item.Id == offerId ? item with { QuoteUSD = text } : item).ToArray(),
            };
            return project with { AgentThread = thread with { Turns = turns } };
        }
        return project;
    }

    internal static (AgentTurn Turn, AgentChange Change, AgentChangeAlternate Alternate, AgentOffer Offer)? Find(Project project, string offerId)
    {
        if (project.AgentThread is not { } thread) return null;
        foreach (var turn in thread.Turns)
        {
            foreach (var change in turn.Changes)
            {
                if (change.State != AgentChangeState.Applied || change.Alternates is not { } alternates) continue;
                if (alternates.FirstOrDefault(item => item.OfferId == offerId) is not { } alternate) continue;
                if (turn.Offers.FirstOrDefault(item => item.Id == offerId) is not { } offer) continue;
                return (turn, change, alternate, offer);
            }
        }
        return null;
    }
}

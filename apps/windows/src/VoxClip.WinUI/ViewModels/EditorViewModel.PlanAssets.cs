using System.Text.Json;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;

namespace VoxClip.App.ViewModels;

internal sealed record PlanAssetServices(
    decimal? Price,
    Func<CancellationToken, Task<string?>> Key,
    Func<ClipAutopilotAction.Asset, string, JsonElement?> Saved,
    Func<ClipAutopilotAction.Asset, string, CancellationToken, Task<JsonElement?>> Sound,
    Func<ClipAutopilotAction.Asset, string, string, Action, CancellationToken, Task<JsonElement>> Illustrate)
{
    internal async Task<JsonElement?> CollectAsync(ClipAutopilotAction.Asset asset, string project, Func<decimal, bool> approve, CancellationToken ct,
        Action<decimal>? accepted = null)
    {
        ct.ThrowIfCancellationRequested();
        if (asset.Kind == "soundEffect") return await Sound(asset, project, ct);
        if (asset.Kind != "illustration") return null;
        if (Saved(asset, project) is { } saved) return saved;
        if (Price is not { } price || await Key(ct) is not { Length: > 0 } key) return null;
        ct.ThrowIfCancellationRequested();
        if (!approve(price)) return null;
        var billed = false;
        return await Illustrate(asset, project, key, () =>
        {
            if (billed) return;
            billed = true;
            accepted?.Invoke(price);
        }, ct);
    }
}

public sealed partial class EditorViewModel
{
    private async Task<MakeItRow> MakeItAssetAsync(ClipAutopilotOperation operation, ClipAutopilotAction.Asset asset, PlanAssetServices assets, MakeItRun run)
    {
        var snapshot = project;
        var illustration = asset.Kind == "illustration";
        var title = illustration ? "Illustration" : "Sound effect";
        if (illustration && assets.Saved(asset, snapshot.Id) is null)
        {
            if (assets.Price is not { } quote) return new(operation.Id, "Kept the picture: illustration pricing isn't available");
            if ((run.Remaining ?? 0) < quote) return new(operation.Id, "Kept the picture: an illustration is over the spend cap");
        }
        run.Line(illustration ? "Making an illustration…" : "Finding a sound effect…");
        MakeItNotify();
        decimal charged = 0;
        MakeItRun.Spend? spend = null;
        try
        {
            var result = await assets.CollectAsync(asset, snapshot.Id, quote =>
            {
                if (MakeItStopped(run) || !ReferenceEquals(snapshot, project) || run.ReserveSpend(quote) is not { } hold) return false;
                spend = hold;
                charged = quote;
                return true;
            }, run.Cancellation.Token, price => spend?.Settle(price));
            if (result is not { } value)
                return new(operation.Id, illustration ? "No illustration was placed" : "No licensed sound fit this beat")
                    { Detail = illustration && charged == 0 ? "Add a fal.ai key in Settings to generate an illustration." : "" };
            spend?.AttachAsset(IllustrationAssetId(value, asset.Id));
            if (MakeItStopped(run) || !ReferenceEquals(snapshot, project) || !ReplaceProject(ClipEffects.Adding([value], project), "Make it postable"))
                return new(operation.Id, title + " saved, not placed");
            var previous = snapshot.ClipEffects.FirstOrDefault(item => item.GetProperty("id").GetString() == asset.Id);
            run.Inverses[operation.Id] = new MakeItInverse.Effect(asset.Id, previous.ValueKind == JsonValueKind.Undefined ? null : previous);
            var detail = charged > 0 ? operation.Reason + " · Up to " + AssetPrice(charged) : operation.Reason;
            return new(operation.Id, title) { Detail = detail, Play = Math.Max(0, asset.Start - 0.5), Undoable = true };
        }
        catch (Exception)
        {
            return new(operation.Id, title + " wasn't placed");
        }
        finally { spend?.Dispose(); }
    }

    private static string AssetPrice(decimal usd) => MakeItController.Dollars(decimal.Ceiling(usd * 100) / 100);

    internal async Task<bool> BuyChatIllustrationAsync(AgentOffer offer, ClipAutopilotAction.Asset request, AgentChatViewModel chat, CancellationToken ct)
    {
        var snapshot = project;
        bool Current() => !ct.IsCancellationRequested && ReferenceEquals(snapshot, project) && HarnessKeepBlocked is null;
        if (!Current() || offer.Kind != AgentOfferKind.Illustration || request.Kind != "illustration" ||
            request.Id != offer.Id || request.ClipId != offer.Target || AskClaudeServices?.Assets is not { Price: { } amount } assets) return false;
        using var hold = TryHoldProjectWork();
        if (hold is null) return false;

        JsonElement? effect = null;
        var canPlace = false;
        var recorded = false;
        var operationFailed = false;
        bool placed;
        try
        {
            var settled = await chat.PurchaseOfferAsync(offer, amount, async (token, bill) =>
            {
                decimal charged = 0;
                effect = await assets.CollectAsync(request, snapshot.Id, quote =>
                {
                    if (quote != amount || !Current()) return false;
                    charged = quote;
                    return true;
                }, token, bill);
                canPlace = Current();
                if (effect is not { } saved)
                {
                    if (canPlace) chat.SetNotice("No illustration was generated. Check your fal.ai key in Settings.");
                    return null;
                }
                return new(IllustrationAssetId(saved, request.Id), charged);
            }, ct, onRecorded: () => recorded = true);

            if (!settled) return false;
            placed = canPlace && !ct.IsCancellationRequested && HarnessKeepBlocked is null && ReferenceEquals(snapshot.Edits, project.Edits) &&
                effect is { } value && ReplaceProject(ClipEffects.Adding([value], project), "Place timeline asset");
        }
        catch
        {
            operationFailed = true;
            throw;
        }
        finally
        {
            if (recorded)
            {
                try { await SaveProjectWorkAsync(); }
                catch (Exception) when (operationFailed)
                {
                    Notice = "Couldn't save this project. Your edits are still open. Check the folder or use Save project as…, then try again.";
                }
            }
        }
        if (placed) return true;
        chat.SetNotice("No illustration was placed. Your project and paid output are intact.");
        return false;
    }

    private static string IllustrationAssetId(JsonElement saved, string fallback) =>
        saved.TryGetProperty("imageFile", out var file) && file.ValueKind == JsonValueKind.String ? file.GetString() ?? fallback : fallback;

    private async Task CheckAskIllustrationAsync(AskClaudeRun run)
    {
        var ready = false;
        try { ready = AskClaudeServices?.Assets is { Price: not null } assets && await assets.Key(CancellationToken.None) is { Length: > 0 }; }
        catch (Exception) { }
        if (!ReferenceEquals(AskClaude.Run, run)) return;
        AskClaude.IllustrationReady = ready;
        AskClaudeNotify();
    }

    internal (string Title, string? Blocked) AskAssetAction(ClipAutopilotAction.Asset asset)
    {
        var assets = AskClaudeServices?.Assets;
        var title = asset.Kind == "soundEffect" ? "Find sound · free" : "Generate illustration";
        if (assets is null) return (title, "This asset source isn't available.");
        string? disabled = AskClaude.AssetWorking is not null ? "An asset is being prepared…" : null;
        if (asset.Kind == "soundEffect") return (title, disabled);
        if (assets.Saved(asset, project.Id) is not null) return ("Place saved illustration", disabled);
        if (assets.Price is not { } price) return (title, "Illustration pricing isn't available.");
        return (title + " · up to " + AssetPrice(price), disabled ?? (AskClaude.IllustrationReady switch
        {
            true => null, false => "Add a fal.ai key in Settings to generate an illustration.", null => "Checking for a fal.ai key…"
        }));
    }

    internal async Task ApplyAskAssetAsync(string id)
    {
        if (AskClaude.Run is not { } run || AskClaudeServices?.Assets is not { } assets ||
            run.Rows.FirstOrDefault(row => row.Id == id) is not { Status: AskClaudeRowStatus.Asset, Operation.Action: ClipAutopilotAction.Asset asset } row ||
            AskAssetAction(asset).Blocked is not null || isLeaving || IsReadOnly) return;
        using var hold = TryHoldProjectWork();
        if (hold is null) return;
        var snapshot = project;
        AskClaude.AssetWorking = id;
        using var cancellation = new CancellationTokenSource();
        AskClaude.AssetCancellation = cancellation;
        AskClaudeNotify();
        bool Current() => !isLeaving && ReferenceEquals(snapshot, project) && ReferenceEquals(run, AskClaude.Run);
        try
        {
            var effect = await assets.CollectAsync(asset, snapshot.Id, _ => Current(), cancellation.Token);
            if (effect is { } value && Current() && ReplaceProject(ClipEffects.Adding([value], project), "Ask Claude"))
            {
                row.Status = AskClaudeRowStatus.Applied;
                await SaveProjectWorkAsync();
                Announcement?.Invoke(this, "Placed the " + row.Title.ToLowerInvariant());
            }
            else row.Detail = effect is not null ? "Saved, but the clip changed. Ask again to place it." :
                asset.Kind == "soundEffect" ? "No licensed sound fit this beat." : "No illustration was returned.";
        }
        catch (OperationCanceledException) when (cancellation.IsCancellationRequested) { }
        catch (Exception) { row.Detail = "Couldn't prepare the asset. Nothing was placed."; }
        finally { AskClaude.AssetCancellation = null; AskClaude.AssetWorking = null; AskClaudeNotify(); }
    }
}

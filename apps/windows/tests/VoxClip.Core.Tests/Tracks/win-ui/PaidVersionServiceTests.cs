#if WIN_UI_TESTS
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.App.Controls;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Music;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Music;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Tests.Tracks.WinAi;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests;

public sealed class PaidVersionServiceTests : IDisposable
{
    private readonly string data = Directory.CreateTempSubdirectory("voxclip-paid-version-").FullName;

    private readonly PaidVersionsScope paidVersions = new(true);

    public void Dispose()
    {
        paidVersions.Dispose();
        Directory.Delete(data, true);
    }

    /// <summary>Paid versions are off in 0.1.0: a saved project that holds unbought ones opens, saves and keeps every field.
    /// The card says why they can't be generated, and the turn doesn't offer them a second time (#183).</summary>
    [Theory, InlineData("paidVoiceABSameSlot"), InlineData("paidMusicABSameSlot")]
    public async Task WithPaidVersionsOffAnUnboughtVersionStaysButIsNotGenerated(string name)
    {
        var card = await Open(Section(name));
        var saved = ProjectSerialization.Serialize(card.Editor.Project);
        Assert.Equal(2, card.Chat.Turns.Single(row => row.Turn.Changes.Count > 0).Offers.Count);
        using var off = new PaidVersionsScope(false);
        Assert.Equal(saved, ProjectSerialization.Serialize(ProjectSerialization.Deserialize(saved)));
        var attempts = 0;
        card.Chat.PaidVersions.Takes.Produce = (_, _, _, _, _, _) => { attempts++; throw new OperationCanceledException(); };
        card.Editor.Music.Services = card.Editor.Music.Services! with { Compose = (_, _, _) => { attempts++; throw new OperationCanceledException(); } };
        card.Chat.Refresh();
        Assert.Empty(card.Chat.Turns.Single(row => row.Turn.Changes.Count > 0).Offers);
        card.Chat.OpenChangeCard(Row(card.Chat).Entry, AgentChatViewModel.ChangeCardSource.Changes);
        foreach (var letter in new[] { "A", "B" })
        {
            card.Chat.SelectChangeAlternate(Row(card.Chat), letter);
            var row = Row(card.Chat);
            var offer = Offer(row, letter);
            var action = card.Chat.CardOffer(row)!;
            Assert.StartsWith("Generate to hear · ", action.Title, StringComparison.Ordinal);
            Assert.Equal("Paid versions come later. Use Rewrite or Music for now.", action.Reason);
            Assert.Null(action.TopUpTitle);
            Assert.Equal(action.Reason, card.Chat.KeepCardReason(row));
            Assert.Equal(action.Reason, card.Chat.ChangeCompareReason(row));
            await card.Chat.PaidVersions.GenerateVersionAsync(offer.Id, TestContext.Current.CancellationToken);
            await card.Chat.PaidVersions.RaiseCapAndGenerateAsync(offer.Id, 1m, TestContext.Current.CancellationToken);
            await card.Chat.BuyAsync(offer, TestContext.Current.CancellationToken);
        }
        Assert.Equal(0, attempts);
        Assert.Equal(saved, ProjectSerialization.Serialize(card.Editor.Project));
    }

    /// <summary>One bought while they were on is still placed for free, and nothing about it is hidden.</summary>
    [Fact]
    public async Task WithPaidVersionsOffABoughtVersionIsStillPlacedForFree()
    {
        var section = Section("paidVoiceLifecycle");
        var card = await Open(section);
        var payload = Payload(section["placedTakeB"]!);
        card.Chat.PaidVersions.Takes.Produce = (_, _, _, _, _, _) => Task.FromException<VoiceTakePayload>(new VoiceTakeInterrupted(payload));
        var offerId = Offer(Row(card.Chat), "B").Id;
        card.Chat.OpenChangeCard(Row(card.Chat).Entry, AgentChatViewModel.ChangeCardSource.Changes);
        card.Chat.SelectChangeAlternate(Row(card.Chat), "B");
        await card.Chat.PaidVersions.GenerateVersionAsync(offerId, TestContext.Current.CancellationToken);
        var spent = AgentOffers.Spent(card.Editor.Project);

        using var off = new PaidVersionsScope(false);
        card.Chat.Refresh();
        Assert.Equal([offerId], card.Chat.Turns.Single(row => row.Turn.Changes.Count > 0).Offers.Select(offer => offer.Offer.Id));
        var action = card.Chat.CardOffer(Row(card.Chat))!;
        Assert.Equal(ChangeCardPresentation.PlaceTakeTitle, action.Title);
        Assert.Null(action.Reason);
        await card.Chat.PaidVersions.PlacePaidAsync(offerId, TestContext.Current.CancellationToken);
        Assert.True(Row(card.Chat).Change.Alternates!.Single(item => item.Id == "B").HasBoundPatch);
        Assert.Null(card.Chat.KeepCardReason(Row(card.Chat)));
        Assert.Equal(spent, AgentOffers.Spent(card.Editor.Project));
        Assert.Equal(1, Bought(card.Editor.Project));
    }

    [Fact]
    public void OfferActionsSitBetweenVersionsAndTheLinesAndWrapAt220()
    {
        var keys = ChangeCardPresentation.SectionKeys(true, true, false, false, true);
        Assert.Equal(["header", "versions", "offerActions", "before", "after", "check", "controls"], keys);
        Assert.Equal(["header", "versions", "before", "after", "controls"],
            ChangeCardPresentation.SectionKeys(true, false, false, false));

        var ready = ChangeCardPresentation.OfferAction(true, false, false, true, 0.05m, null, 1m, 5m, true, false, null);
        Assert.Equal("Generate to hear · about $0.05", ready!.Title);
        Assert.Null(ready.Reason);
        var music = ChangeCardPresentation.OfferAction(true, false, false, false, 0.02m, null, 1m, 5m, true, false, null);
        Assert.Equal("Generate to hear · $0.02", music!.Title);
        var over = ChangeCardPresentation.OfferAction(true, false, false, true, 0.05m, null, 0.01m, 1m, true, false, null);
        Assert.Equal("Generate to hear · about $0.05", over!.Title);
        Assert.Equal(ChangeCardPresentation.CapReason(0.01m, 1m), over.Reason);
        Assert.Equal("Raise cap by $0.04 & Generate", over.TopUpTitle);
        var generating = ChangeCardPresentation.OfferAction(true, false, true, true, 0.05m, null, 1m, 5m, true, false, null);
        Assert.Equal(ChangeCardPresentation.GeneratingTitle, generating!.Title);
        Assert.Equal(ChangeCardPresentation.GeneratingTitle, generating.Reason);
        var blocked = ChangeCardPresentation.OfferAction(true, false, false, true, 0.05m,
            "Add an ElevenLabs key to generate this version.", 1m, 5m, true, false, null);
        Assert.Equal("Generate to hear · about $0.05", blocked!.Title);
        Assert.Equal("Add an ElevenLabs key to generate this version.", blocked.Reason);
        Assert.Null(blocked.TopUpTitle);
        var place = ChangeCardPresentation.OfferAction(true, true, false, true, 0.05m, null, null, null, false, true,
            ChangeCardPresentation.PriceUpdatedNotice(0.06m));
        Assert.Equal(ChangeCardPresentation.PlaceTakeTitle, place!.Title);
        Assert.Null(place.Reason);
        Assert.True(place.Recovery);
        Assert.Equal("Price updated to $0.06. Click Generate to hear again.", place.Notice);
        var track = ChangeCardPresentation.OfferAction(true, true, false, false, 0.02m, null, null, null, false, true, null);
        Assert.Equal(ChangeCardPresentation.PlaceTrackTitle, track!.Title);
        Assert.Null(ChangeCardPresentation.OfferAction(false, false, false, true, 0.05m, null, 1m, 5m, true, false, null));

        (double Width, double Height)[] items = [(240, 32), (210, 32)];
        var wrapped = ChangeCardPresentation.WrapControls(items, 204, spacing: 6);
        Assert.True(wrapped.Width <= 204.01);
        Assert.Equal(2, wrapped.Rects.Select(rect => rect.Y).Distinct().Count());
        Assert.True(wrapped.Rects[0].X + wrapped.Rects[0].Width <= 204.01);
        Assert.True(wrapped.Rects[1].Y > wrapped.Rects[0].Y);

        var enabled = new Dictionary<string, bool>(StringComparer.Ordinal)
        {
            [ChangeCardPresentation.GenerateAutomationId] = false,
            [ChangeCardPresentation.VersionRowAutomationId("B")] = true,
            [ChangeCardPresentation.NextVersionAutomationId] = true,
        };
        Assert.Equal(ChangeCardPresentation.VersionRowAutomationId("B"),
            ChangeCardPresentation.ResolveFocusTarget(ChangeCardPresentation.GenerateAutomationId, enabled, "B"));
    }

    [Fact]
    public async Task VoiceInlineCheckoutPreviewsKeepsAndUndoesWithoutOpeningRewrite()
    {
        var section = Section("paidVoiceLifecycle");
        var card = await Open(section);
        var payload = Payload(section["placedTakeB"]!);
        card.Chat.PaidVersions.Takes.Produce = (_, _, _, _, _, _) => Task.FromResult(payload);
        var row = Row(card.Chat);
        var offer = Offer(row, "B");
        card.Chat.OpenChangeCard(row.Entry, AgentChatViewModel.ChangeCardSource.Changes);
        card.Chat.SelectChangeAlternate(Row(card.Chat), "B");
        Assert.Equal(ChangeCardPresentation.GenerateFirstReason, card.Chat.ChangeCompareReason(Row(card.Chat)));
        Assert.Equal(ChangeCardPresentation.KeepFirstReason, card.Chat.KeepCardReason(Row(card.Chat)));
        Assert.Equal(MusicPanelPhase.Idle, card.Editor.Music.Phase);

        await card.Chat.PaidVersions.GenerateVersionAsync(offer.Id, TestContext.Current.CancellationToken);

        var bound = Row(card.Chat);
        Assert.True(bound.Change.Alternates!.Single(item => item.Id == "B").HasBoundPatch);
        Assert.False(bound.Change.Alternates!.Single(item => item.Id == "A").HasBoundPatch);
        Assert.DoesNotContain(card.Editor.Project.VoiceLab.Segments, segment => segment.Id == "vl-alt-b");
        Assert.Equal(1, Bought(card.Editor.Project));
        var preview = card.Chat.PreviewProject();
        Assert.Equal(["vl-alt-b"], preview.VoiceLab.Segments.Select(segment => segment.Id).ToArray());
        Assert.Null(card.Chat.KeepCardReason(Row(card.Chat)));
        card.Chat.KeepChangeCard(Row(card.Chat));
        Assert.Equal(["vl-alt-b"], card.Editor.Project.VoiceLab.Segments.Select(segment => segment.Id).ToArray());
        Assert.Equal("Keep version B", card.Editor.UndoActionName);
        Assert.NotEqual("Add music", card.Editor.UndoActionName);
        card.Editor.Undo();
        Assert.Empty(card.Editor.Project.VoiceLab.Segments);
        Assert.Equal(1, Bought(card.Editor.Project));
        Assert.Equal(MusicPanelPhase.Idle, card.Editor.Music.Phase);
    }

    [Fact]
    public async Task MusicInlineCheckoutPreviewsKeepsAndUndoesWithoutOpeningThePanel()
    {
        var section = Section("paidMusicLifecycle");
        var card = await Open(section);
        var row = Row(card.Chat);
        var offer = Offer(row, "B");
        Assert.Equal(-12, offer.MusicShape?.DuckDb);
        card.Chat.OpenChangeCard(row.Entry, AgentChatViewModel.ChangeCardSource.Changes);
        card.Chat.SelectChangeAlternate(Row(card.Chat), "B");
        Assert.Equal(ChangeCardPresentation.GenerateFirstReason, card.Chat.ChangeCompareReason(Row(card.Chat)));

        await card.Chat.PaidVersions.GenerateVersionAsync(offer.Id, TestContext.Current.CancellationToken);

        Assert.True(Row(card.Chat).Change.Alternates!.Single(item => item.Id == "B").HasBoundPatch, card.Chat.PaidVersions.Notice ?? "no notice");
        Assert.Equal(MusicPanelPhase.Idle, card.Editor.Music.Phase);
        Assert.NotEqual("Add music", card.Editor.UndoActionName);
        Assert.Contains(card.Editor.Project.Music, track => track.Id == "track-warm");
        Assert.Equal(1, Bought(card.Editor.Project));
        var preview = card.Chat.PreviewProject();
        var bed = preview.Music.Single(track => track.ClipId == "clip-main");
        Assert.True(bed.Source == MusicSource.Generated && bed.Title == "Soft piano bed" && bed.DuckDb == -12,
            $"{bed.Source} {bed.Title} {bed.Id} duck={bed.DuckDb} preview={card.Chat.UsesTemporaryPreview}");
        Assert.Equal("Warm acoustic", MusicProject.Entry("clip-main", card.Editor.Project)?.Title);
        card.Chat.KeepChangeCard(Row(card.Chat));
        var kept = MusicProject.Entry("clip-main", card.Editor.Project);
        Assert.Equal("Soft piano bed", kept?.Title);
        Assert.Equal(-12, kept?.DuckDb);
        card.Editor.Undo();
        var restored = MusicProject.Entry("clip-main", card.Editor.Project);
        Assert.Equal("Warm acoustic", restored?.Title);
        Assert.Equal(MusicSource.Library, restored?.Source);
    }

    [Fact]
    public async Task VoiceAndMusicVersionsInTheSameSlotStayOnTheirOwnBasis()
    {
        var voice = Section("paidVoiceABSameSlot");
        var voiceCard = await Open(voice);
        var takes = new Queue<VoiceTakePayload>([Payload(voice["placedTakeA"]!), Payload(voice["placedTakeB"]!)]);
        voiceCard.Chat.PaidVersions.Takes.Produce = (_, _, _, _, _, _) => Task.FromResult(takes.Dequeue());
        var voiceRow = Row(voiceCard.Chat);
        await voiceCard.Chat.PaidVersions.GenerateVersionAsync(Offer(voiceRow, "A").Id, TestContext.Current.CancellationToken);
        Assert.Contains(voiceCard.Editor.Project.VoiceLab.Segments, segment => segment.Id == "vl-alt-a");
        voiceCard.Chat.OpenChangeCard(Row(voiceCard.Chat).Entry, AgentChatViewModel.ChangeCardSource.Changes);
        voiceCard.Chat.SelectChangeAlternate(Row(voiceCard.Chat), "B");
        await voiceCard.Chat.PaidVersions.GenerateVersionAsync(Offer(Row(voiceCard.Chat), "B").Id, TestContext.Current.CancellationToken);
        Assert.Contains(voiceCard.Editor.Project.VoiceLab.Segments, segment => segment.Id == "vl-alt-a");
        Assert.DoesNotContain(voiceCard.Editor.Project.VoiceLab.Segments, segment => segment.Id == "vl-alt-b");
        Assert.Equal(["vl-alt-b"], voiceCard.Chat.PreviewProject().VoiceLab.Segments.Select(segment => segment.Id).ToArray());
        var assets = voiceCard.Editor.Project.VoiceLab.Assets ?? [];
        Assert.Contains(assets, asset => asset.Id == "asset-alt-a");
        Assert.Contains(assets, asset => asset.Id == "asset-alt-b");
        voiceCard.Chat.KeepChangeCard(Row(voiceCard.Chat));
        Assert.Equal(["vl-alt-b"], voiceCard.Editor.Project.VoiceLab.Segments.Select(segment => segment.Id).ToArray());

        var music = Section("paidMusicABSameSlot");
        var musicCard = await Open(music);
        var musicRow = Row(musicCard.Chat);
        musicCard.Chat.OpenChangeCard(musicRow.Entry, AgentChatViewModel.ChangeCardSource.Changes);
        await musicCard.Chat.PaidVersions.GenerateVersionAsync(Offer(musicRow, "A").Id, TestContext.Current.CancellationToken);
        musicCard.Chat.SelectChangeAlternate(Row(musicCard.Chat), "B");
        await musicCard.Chat.PaidVersions.GenerateVersionAsync(Offer(Row(musicCard.Chat), "B").Id, TestContext.Current.CancellationToken);
        var live = musicCard.Editor.Project.Music.Single(track => track.ClipId == "clip-main");
        var preview = musicCard.Chat.PreviewProject().Music.Single(track => track.ClipId == "clip-main");
        Assert.NotEqual(live.Id, preview.Id);
        musicCard.Chat.KeepChangeCard(Row(musicCard.Chat));
        Assert.Equal(preview.Id, musicCard.Editor.Project.Music.Single(track => track.ClipId == "clip-main").Id);
        Assert.Equal(2, Bought(musicCard.Editor.Project));
    }

    [Fact]
    public async Task ReceiptWithoutABoundPatchKeepsPreviewAndKeepDisabledAndRecoveryDoesNotChargeAgain()
    {
        var section = Section("paidVoiceLifecycle");
        var card = await Open(section);
        var payload = Payload(section["placedTakeB"]!);
        card.Chat.PaidVersions.Takes.Produce = (_, _, _, _, _, _) => Task.FromException<VoiceTakePayload>(new VoiceTakeInterrupted(payload));
        var row = Row(card.Chat);
        var offerId = Offer(row, "B").Id;
        card.Chat.OpenChangeCard(row.Entry, AgentChatViewModel.ChangeCardSource.Changes);
        card.Chat.SelectChangeAlternate(Row(card.Chat), "B");
        await card.Chat.PaidVersions.GenerateVersionAsync(offerId, TestContext.Current.CancellationToken);

        var after = Row(card.Chat);
        Assert.False(after.Change.Alternates!.Single(item => item.Id == "B").HasBoundPatch);
        Assert.Equal(AgentOfferState.Bought, Offer(after, "B").State);
        Assert.Equal(1, Bought(card.Editor.Project));
        Assert.Equal(ChangeCardPresentation.GenerateFirstReason, card.Chat.ChangeCompareReason(after));
        Assert.Equal(ChangeCardPresentation.KeepFirstReason, card.Chat.KeepCardReason(after));
        Assert.Equal(ChangeCardPresentation.PlaceTakeTitle, card.Chat.CardOffer(after)!.Title);
        var spent = AgentOffers.Spent(card.Editor.Project);
        await card.Chat.PaidVersions.PlacePaidAsync(offerId, TestContext.Current.CancellationToken);
        Assert.Equal(spent, AgentOffers.Spent(card.Editor.Project));
        Assert.Equal(1, Bought(card.Editor.Project));
        Assert.True(Row(card.Chat).Change.Alternates!.Single(item => item.Id == "B").HasBoundPatch);
        Assert.Null(card.Chat.KeepCardReason(Row(card.Chat)));
    }

    [Fact]
    public async Task LateBindAfterReviseReusesLettersAttachesToTheOldOffer()
    {
        var section = Section("reviseReusingLettersAndLateBind");
        var replies = new JsonArray(section["initialReplies"]!.AsArray().Concat(section["reviseReplies"]!.AsArray()).Select(item => item!.DeepClone()).ToArray());
        var card = await Open(section, replies, section["initialRequest"]!.GetValue<string>());
        var payload = Payload(section["oldTakeB"]!);
        var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        card.Chat.PaidVersions.Takes.Produce = async (_, _, _, _, _, _) =>
        {
            started.TrySetResult();
            await release.Task;
            return payload;
        };
        var offerId = Offer(Row(card.Chat), "B").Id;
        var generating = card.Chat.PaidVersions.GenerateVersionAsync(offerId, TestContext.Current.CancellationToken);
        await started.Task;
        var turnId = card.Session.Project.AgentThread!.Turns[0].Id;
        var changeId = card.Session.Project.AgentThread.Turns[0].Changes[0].Id;
        var refusal = await card.Session.SendAsync(new AgentRequest(section["reviseRequest"]!.GetValue<string>(), [],
            Aim: AgentAim.Change(turnId, changeId)), TestContext.Current.CancellationToken);
        Assert.Null(refusal);
        Assert.Equal(AgentOfferState.Declined, card.Session.Project.AgentThread!.Turns[0].Offers.Single(item => item.Id == offerId).State);
        if (!ReferenceEquals(card.Session.Project, card.Editor.Project))
            Assert.True(card.Editor.ReplaceChatProject(card.Session.Project, "Chat update"));
        release.TrySetResult();
        await generating;

        var turn = card.Editor.Project.AgentThread!.Turns[0];
        Assert.Equal(AgentOfferState.Bought, turn.Offers.Single(item => item.Id == offerId).State);
        Assert.Equal(AgentTurns.WithdrawnTake, card.Chat.PaidVersions.Notice);
        var revised = Assert.Single(turn.Changes);
        var alternates = revised.Alternates!;
        Assert.False(alternates.Single(item => item.Id == "B").HasBoundPatch);
        Assert.NotEqual(offerId, alternates.Single(item => item.Id == "B").OfferId);
        Assert.Equal(ChangeCardPresentation.KeepFirstReason, card.Chat.KeepCardReason(Row(card.Chat)));
    }

    private async Task<Card> Open(JsonNode section, JsonArray? replies = null, string? request = null)
    {
        var session = new AgentChatSession(Basis(), FixtureLoader.SharedRoot,
            new ScriptedConnector(replies ?? section["replies"]!.AsArray()), "fixture");
        await session.SendAsync(new AgentRequest(request ?? section["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        var editor = new EditorViewModel(session.Project);
        editor.Music.Services = new MusicPanelServices(
            (_, _, _) => Task.FromResult(MusicSuggestionResult.Empty),
            (_, _) => Task.FromResult<byte[]>([9, 8, 7]),
            () => null,
            (_, _) => Task.FromResult(12.0),
            data)
        {
            Compose = (_, accepted, _) =>
            {
                accepted();
                return Task.FromResult<byte[]>([9, 8, 7, 6]);
            },
        };
        var budget = new MakeItBudget(5m);
        var chat = new AgentChatViewModel(() => editor.Project, (next, name) =>
        {
            var ok = editor.ReplaceChatProject(next, name);
            if (ok) session.UpdateProject(editor.Project);
            return ok;
        }, cap: () => budget, approveTopUp: _ => true)
        { WorkspaceEditor = editor };
        chat.AttachSession(session);
        chat.PaidVersions.HasElevenKey = () => true;
        chat.PaidVersions.VoiceLabRewriteEnabled = () => true;
        chat.PaidVersions.HasVerifiedVoice = () => true;
        chat.PaidVersions.SharedRoot = FixtureLoader.SharedRoot;
        editor.Changed += (_, _) => chat.UpdateProject();
        return new(editor, chat, session);
    }

    private static JsonNode Section(string name) =>
        JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))![name]!;

    private static Project Basis() =>
        ProjectSerialization.Deserialize(JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!["project"]!.ToJsonString());

    private static AgentChatViewModel.ReviewRow Row(AgentChatViewModel chat) =>
        Assert.Single(chat.ReviewRows, row => row.Change.Alternates is { Count: > 1 });

    private static AgentOffer Offer(AgentChatViewModel.ReviewRow row, string alternate) =>
        row.Entry.Turn.Offers.Single(item => item.Id == row.Change.Alternates!.Single(alt => alt.Id == alternate).OfferId);

    private static VoiceTakePayload Payload(JsonNode node)
    {
        var asset = JsonSerializer.Deserialize(node["asset"]!.ToJsonString(), ProjectJsonContext.Default.VoiceLabAsset)!;
        var segment = JsonSerializer.Deserialize(node["segment"]!.ToJsonString(), ProjectJsonContext.Default.VoiceLabSegment)!;
        return new([segment], [asset], null, asset.Id, 0);
    }

    private static int Bought(Project project) =>
        (project.AgentThread?.Turns ?? []).Sum(turn => turn.Events.Count(item => item.Kind == AgentEventKind.Bought));

    private sealed record Card(EditorViewModel Editor, AgentChatViewModel Chat, AgentChatSession Session);
}
#endif

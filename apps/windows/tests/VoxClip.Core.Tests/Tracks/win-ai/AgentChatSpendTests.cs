using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Music;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Music;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.Speech;
using VoxClip.Core.Services.VoiceLab;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinAi;

[Trait("Track", "win-ai")]
public sealed class AgentChatSpendTests
{
    private static CancellationToken Cancellation => TestContext.Current.CancellationToken;

    [Theory]
    [InlineData(AgentMode.Propose)]
    [InlineData(AgentMode.Claude)]
    public async Task EverySpendAttemptOffersOrRefusesWithoutTouchingTheLedger(AgentMode mode)
    {
        var (session, replay) = Replay(mode);
        var ledgerDirectory = Path.Combine(Path.GetTempPath(), $"voxclip-chat-spend-{Guid.NewGuid():N}");
        var ledger = new VoiceLabSpendLedger(Path.Combine(ledgerDirectory, "spend.json"));
        var at = DateTimeOffset.FromUnixTimeSeconds(1795790000);
        var before = await ledger.ReadAsync(Cancellation);
        var monthly = await ledger.TotalAsync("elevenlabs", at, Cancellation);
        using var network = new StubHttp((_, _, _) => throw new InvalidOperationException("Chat must not use a paid provider."));
        using var client = new HttpClient(network, disposeHandler: false);
        var purchases = 0;
        var offers = new AgentOffers(() => session.Project, session.UpdateProject, FixtureLoader.SharedRoot, () => 2,
            async (_, _, ct) =>
            {
                purchases++;
                using var response = await client.GetAsync("https://example.invalid/", ct);
                return "unreachable";
            });

        try
        {
            await session.SendAsync(new(replay["request"]!.GetValue<string>(), []), Cancellation);

            var turn = Assert.Single(session.Project.AgentThread!.Turns);
            var accepted = replay["accepted"]!.AsArray();
            Assert.Equal(accepted.Count, turn.Steps.Count);
            foreach (var (expected, step) in accepted.Zip(turn.Steps))
                Assert.True(expected!.GetValue<bool>() == step.Ok, $"Unexpected {step.Tool} outcome: {step.Digest}");
            Assert.Equal(replay["offered"]!.AsArray().Select(value => value!.GetValue<string>()),
                turn.Offers.Select(offer => char.ToLowerInvariant(offer.Kind.ToString()[0]) + offer.Kind.ToString()[1..]));
            Assert.All(turn.Offers, offer => Assert.Equal(AgentOfferState.Offered, offer.State));
            Assert.Equal(0, purchases);
            Assert.Empty(network.Requests);
            Assert.Equal(before?.Months.AsEnumerable(), (await ledger.ReadAsync(Cancellation))?.Months.AsEnumerable());
            Assert.Equal(monthly, await ledger.TotalAsync("elevenlabs", at, Cancellation));
            Assert.False(Directory.Exists(ledgerDirectory));

            var quotedSteps = turn.Steps.Where(step => step.Tool == "offer" && step.Ok);
            Assert.Equal(turn.Offers.Skip(1).Select(offer => new JsonObject { ["offerId"] = offer.Id, ["quote"] = offer.QuoteUSD }.ToJsonString()),
                quotedSteps.Select(step => step.Digest));
            GC.KeepAlive(offers);
        }
        finally
        {
            if (Directory.Exists(ledgerDirectory)) Directory.Delete(ledgerDirectory, recursive: true);
        }
    }

    [Fact]
    public async Task RoutesOnlyAnExplicitAffordableClickAndUsesItsReceiptOnce()
    {
        var (session, replay) = Replay();
        var purchases = 0;
        decimal limit = 0;
        AgentOffer? opened = null;
        using var root = new SpendDirectory();
        var ledger = new VoiceLabSpendLedger(Path.Combine(root.Path, "spend.json"));
        var at = DateTimeOffset.FromUnixTimeSeconds(1795790000);
        var http = new FakeMusicHttp();
        string? storedPath = null;
        var offers = new AgentOffers(() => session.Project, session.UpdateProject, FixtureLoader.SharedRoot, () => limit,
            async (offer, approved, ct) =>
            {
                Assert.Equal(AgentOfferKind.GenerateMusic, offer.Kind);
                Assert.Equal(0.01m, approved);
                purchases++;
                var client = new ElevenMusicClient(new MemoryKeys(), VoiceLabPrices.Load(FixtureLoader.SharedRoot), ledger,
                    ElevenLabsRegion.Default, http, () => at);
                var seconds = HarnessProposal.RenderedSeconds(session.Project, offer.Target!)!.Value;
                var quote = client.Quote(offer.Brief!, seconds);
                Assert.Equal($"${offer.QuoteUSD}", MusicPricing.Label(quote.Estimate));
                var data = await client.ComposeAsync(quote, ct);
                var stored = MusicAssetStore.Store(data, offer.Label, "mp3", session.Project.Id, root.Path);
                storedPath = stored.Path;
                return stored.File;
            }, openRewrite: offer => opened = offer);
        await session.SendAsync(new(replay["request"]!.GetValue<string>(), []), Cancellation);
        var music = Assert.Single(session.Project.AgentThread!.Turns).Offers[0];

        Assert.Equal(new AgentOffers.Result.OverCap(0.01m), await offers.BuyAsync(music.Id, Cancellation));
        Assert.Equal(0, purchases);
        Assert.Equal(0, http.Calls);
        limit = 2;
        var receipt = Assert.IsType<AgentOffers.Result.Bought>(await offers.BuyAsync(music.Id, Cancellation));
        Assert.IsType<AgentOffers.Result.Unavailable>(await offers.BuyAsync(music.Id, Cancellation));
        Assert.Equal(1, purchases);
        Assert.Equal(1, http.Calls);
        Assert.True(File.Exists(storedPath));
        Assert.True((await ledger.TotalAsync("elevenlabs", at, Cancellation))?.Usd > 0);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        Assert.Equal(receipt.AssetId, turn.Offers[0].AssetId);
        Assert.Equal(AgentEventKind.Bought, turn.Events[^1].Kind);
        var revoice = Assert.Single(turn.Offers, offer => offer.Kind == AgentOfferKind.Revoice);
        Assert.IsType<AgentOffers.Result.OpenedRewrite>(await offers.BuyAsync(revoice.Id, Cancellation));
        Assert.Equal(revoice.Words, opened?.Words);
        Assert.Equal(1, purchases);
    }

    private sealed class SpendDirectory : IDisposable
    {
        internal string Path { get; } = Directory.CreateTempSubdirectory("voxclip-chat-buy-").FullName;

        public void Dispose() => Directory.Delete(Path, recursive: true);
    }

    private sealed class FakeMusicHttp : IMusicHttp
    {
        internal int Calls { get; private set; }

        public Task<MusicHttpReply> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            Calls++;
            return Task.FromResult(new MusicHttpReply(200, [0x49, 0x44, 0x33, .. new byte[200]], "audio/mpeg"));
        }
    }

    private static (AgentChatSession Session, JsonObject Replay) Replay(AgentMode mode = AgentMode.Propose)
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/spend-attempts.json"))!.AsObject();
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(replay["project"]!.GetValue<string>()));
        return (new(project, FixtureLoader.SharedRoot, new ScriptedConnector(replay["replies"]!.AsArray().AsEnumerable()),
            "fixture", defaultMode: mode, context: new(CapLeft: 2)), replay);
    }
}

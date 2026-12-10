using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Tests.Support;
using Xunit;
using static VoxClip.Core.Tests.Tracks.WinAi.AiTestSupport;

namespace VoxClip.Core.Tests.Tracks.WinAi;

[Trait("Track", "win-ai")]
public sealed class PipelineTests
{
    [Fact]
    public async Task FindClipsIgnoresLegacyRawNotes()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/projects/recording-notes.json"))!;
        var input = Input();
        var wire = JsonSerializer.SerializeToNode(input)!.AsObject();
        wire.Remove(nameof(input.CutWordIds));
        wire["RecordingNotesBlock"] = fixture["legacyBlock"]!.DeepClone();
        var decoded = wire.Deserialize<ClipFinderRequest>()! with { CutWordIds = input.CutWordIds, DryRun = true };
        var finder = new ClipFinder(Catalog(), new MemoryKeys(null), new Redactor(), null);
        await finder.FindClipsAsync(decoded, null, TestContext.Current.CancellationToken);
        Assert.DoesNotContain("<recording_notes>", Assert.Single(finder.DryRunRequests).CachedBlock!, StringComparison.Ordinal);
    }

    [Fact]
    public async Task FindClipsFitsRankedNotesIntoEachWindow()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/projects/recording-notes.json"))!["windowBudget"]!;
        var context = fixture["context"]!.GetValue<int>();
        var wordCount = fixture["wordCount"]!.GetValue<int>();
        var lateSeconds = fixture["lateSeconds"]!.GetValue<double>();
        var early = fixture["earlyCharacter"]!.GetValue<string>();
        var late = fixture["lateCharacter"]!.GetValue<string>();
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/recordings/two-recordings.voxclip"));
        var notes = new[] { (0.0, early), (lateSeconds, late) }.SelectMany(group =>
            Enumerable.Range(0, fixture["notesPerGroup"]!.GetValue<int>()).Select(index => new RecordingNote(
                $"{group.Item2}{index}", project.Media.Source.ContentKey, group.Item1,
                string.Concat(Enumerable.Repeat(group.Item2, fixture["textLength"]!.GetValue<int>())), false, project.CreatedAt))).ToArray();
        var words = Words(wordCount).Select((word, index) => word with { Text = $"w{index}" + (index % 15 == 14 ? "." : ""),
            Start = index * .3, End = index * .3 + .25 }).ToArray();
        var connector = new ScriptedConnector(ConnectorId.Ollama, (_, model, _) =>
            Task.FromResult(new RawCompletion("""{"clips":[]}""", null, model, new StopKind.Complete(), null, null))) { ContextTokens = context };
        var catalog = Catalog();
        var finder = new ClipFinder(catalog, new MemoryKeys(), new Redactor(), _ => connector);
        var input = Input() with { Words = words, Connector = ConnectorId.Ollama, Model = "fixture",
            Notes = new(project with { Notes = notes }) };
        await finder.FindClipsAsync(input, null, TestContext.Current.CancellationToken);
        Assert.Contains(connector.Requests, request => request.CachedBlock?.Contains(late, StringComparison.Ordinal) == true);
        Assert.All(connector.Requests, request => Assert.InRange(catalog.Estimate(request.System)
            + catalog.Estimate(request.CachedBlock + "\n\n" + request.Instruction) + catalog.Estimate(request.Schema.ToJsonString())
            + request.MaxOutputTokens, 1, context));
    }

    [Fact]
    public async Task FindClipsKeepsOriginalWhenRepairOverlapsAnotherSuggestion()
    {
        var words = Words(105).Select((word, index) => word with { Text = $"w{index}" + (index % 15 == 14 ? "." : ""),
            Start = index * .3, End = index * .3 + .25 }).ToArray();
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/projects/recording-notes.json"))!;
        var block = fixture["expectedBlock"]!.GetValue<string>();
        var input = Input() with { Preset = ClipPreset.Topics, Words = words, Connector = ConnectorId.Ollama, Model = "fixture", Notes = ReplayRecordingNotes(fixture) };
        var connector = new ScriptedConnector(ConnectorId.Ollama, (request, model, _) =>
        {
            if (request.SchemaName == "clip_listen_through")
                return Task.FromResult(new RawCompletion(request.Instruction.StartsWith("Part 1: w0 ", StringComparison.Ordinal)
                    ? """{"problems":[{"kind":"missing_setup","reason":"Introduce the lantern."}]}"""
                    : """{"problems":[]}""", null, model, new StopKind.Complete(), null, null));
            if (request.Instruction.Contains("Introduce the lantern.", StringComparison.Ordinal)) return Task.FromResult(Clips(model, 2, 4, "Conflict"));
            var original = Clips(model, 1, 3, "Original");
            original.Object!["clips"]!.AsArray().Add(Clips(model, 4, 6, "Other").Object!["clips"]![0]!.DeepClone());
            return Task.FromResult(original);
        });
        var finder = new ClipFinder(Catalog(), new MemoryKeys(), new Redactor(), _ => connector);
        var result = await finder.FindClipsAsync(input, null, TestContext.Current.CancellationToken);
        Assert.Equal(new[] { "Original", "Other" }, result.Clips.Select(clip => clip.Title));
        Assert.Equal("Introduce the lantern.", result.Clips[0].ListenThrough?.Reason);
        Assert.Single(connector.Requests, request => request.Instruction.Contains("Introduce the lantern.", StringComparison.Ordinal));
        Assert.Equal(new[] { "clips", "clip_listen_through", "clip_listen_through", "clips" }, connector.Requests.Select(request => request.SchemaName));
        Assert.All(connector.Requests.Where(request => request.SchemaName == "clip_listen_through"), request => Assert.Contains(block, request.CachedBlock));
    }

    private static ClipFinderRequest Input(int count = 100) => new(Words(count), new Dictionary<string, string>(), new HashSet<string>(), ClipPreset.Best, "  Funny bits  ", "en", ConnectorId.OpenAI, "gpt-5.6-terra", Snap: false);
    // Words(count) has 41 words a line, so line 1 is w0–w40.
    private static RawCompletion Clips(string model, int start = 1, int end = 1, string title = "Clip") => new(null,
        new JsonObject { ["clips"] = new JsonArray(new JsonObject { ["title"] = title, ["reason"] = "A complete thought.", ["score"] = 9, ["parts"] = new JsonArray(new JsonObject { ["start_line"] = start, ["end_line"] = end }), ["not_in_take"] = "" }) }, model, new StopKind.Complete(), null, null);

    [Fact]
    public async Task CustomStoryUsesTheRequestedPlaybackOrderAndDropsInventedQuotes()
    {
        var vector = Fixture("finalize-clips")["cases"]!.AsArray().Single(item => item!["id"]!.GetValue<string>() == "issue-27-ordered-story")!;
        var source = vector["input"]!;
        var expected = vector["expected"]![0]!;
        var input = Input() with { Preset = ClipPreset.Custom, Instructions = source["instructions"]!.GetValue<string>(), Words = SharedFixtureTests.WordsFrom(source["words"]!) };
        var connector = new ScriptedConnector(ConnectorId.OpenAI, (_, model, _) => Task.FromResult(new RawCompletion(null, source["reply"]!.AsObject(), model, new StopKind.Complete(), null, null)));
        var finder = new ClipFinder(Catalog(), new MemoryKeys(), new Redactor(), _ => connector);
        var result = await finder.FindClipsAsync(input, null, TestContext.Current.CancellationToken);
        var clip = Assert.Single(result.Clips);
        Assert.Equal(new[] { "w29", "w9", "w0" }, clip.Parts!.Select(part => part.StartWordId));
        Assert.Equal(new[] { "w38", "w28", "w8" }, clip.Parts!.Select(part => part.EndWordId));
        Assert.Equal(expected["reason"]!.GetValue<string>(), clip.Reason);
        Assert.Equal(expected["notInTake"]!.GetValue<string>(), clip.NotInTake);
    }

    [Fact]
    public async Task EarlierFallbackIsRetainedWhenLaterWindowsUseThePrimary()
    {
        var catalog = Catalog();
        var primary = catalog.Provider(ConnectorId.OpenAI)["defaultModel"]!.GetValue<string>();
        var fallback = catalog.Fallback(ConnectorId.OpenAI, primary)!;
        var first = true;
        var connector = new ScriptedConnector(ConnectorId.OpenAI, (_, model, _) =>
        {
            if (first && model == primary) { first = false; throw LlmErrors.Create(LlmErrorKind.Overloaded, "OpenAI"); }
            return Task.FromResult(Clips(model));
        });
        var finder = new ClipFinder(catalog, new MemoryKeys(), new Redactor(), _ => connector);
        Assert.Null(finder.LastUsedFallback);
        var result = await finder.FindClipsAsync(Input(9000) with { Model = primary }, null, TestContext.Current.CancellationToken);
        Assert.Equal(3, connector.Requests.Count);
        Assert.Equal(fallback, result.Model);
        Assert.True(finder.LastUsedFallback);
        var next = await finder.FindClipsAsync(Input() with { Model = primary }, null, TestContext.Current.CancellationToken);
        Assert.Equal(primary, next.Model);
        Assert.False(finder.LastUsedFallback);
        await finder.FindClipsAsync(Input() with { DryRun = true }, null, TestContext.Current.CancellationToken);
        Assert.Null(finder.LastUsedFallback);
    }

    [Theory]
    [InlineData(0)]
    [InlineData(129)]
    public async Task UnusableAnsweringModelUsesTheRequestedId(int length)
    {
        var connector = new ScriptedConnector(ConnectorId.OpenAI, (_, _, _) => Task.FromResult(Clips(new string('x', length))));
        var finder = new ClipFinder(Catalog(), new MemoryKeys(), new Redactor(), _ => connector);
        var input = Input();
        var result = await finder.FindClipsAsync(input, null, TestContext.Current.CancellationToken);
        Assert.Equal(input.Model, result.Model);
        Assert.False(finder.LastUsedFallback);
    }

    [Fact]
    public async Task ResultHashAndIdsUseTheWholeTakeAndPreserveEdits()
    {
        var catalog = Catalog();
        var connector = new ScriptedConnector(ConnectorId.OpenAI, (_, model, _) => Task.FromResult(Clips(model, title: " \ufeff ")));
        var input = Input();
        var corrections = new Dictionary<string, string> { ["w2"] = "corrected" };
        var cuts = new HashSet<string> { "w3" };
        input = input with { Corrections = corrections, CutWordIds = cuts };
        var finder = new ClipFinder(catalog, new MemoryKeys(null), new Redactor(), _ => connector);
        var result = await finder.FindClipsAsync(input, null, TestContext.Current.CancellationToken);
        Assert.Equal("Funny bits", result.Instructions);
        Assert.Equal("openai", result.Provider);
        Assert.Equal("w0", Assert.Single(result.Clips).StartWordId);
        Assert.Equal("w40", result.Clips[0].EndWordId);
        Assert.StartsWith("w0 w1 corrected", result.Clips[0].Title, StringComparison.Ordinal);
        var prompts = new ClipPrompts(catalog);
        var entries = ClipText.Entries(input.Words, corrections);
        var lines = ClipText.Lines(entries);
        var block = prompts.SentenceBlock(entries, lines, lines);
        Assert.StartsWith("<transcript>\n1 0:00 w0 w1 corrected w3 ", block, StringComparison.Ordinal);
        Assert.Contains("\n2 0:41 w41 ", block, StringComparison.Ordinal);
        Assert.DoesNotContain("[0-40]", block, StringComparison.Ordinal);
        Assert.Equal(Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(block))), result.InputSha256);
        Assert.Equal("corrected", Assert.Single(corrections).Value);
        Assert.Equal("w3", Assert.Single(cuts));
    }

    [Fact]
    public async Task DryRunRendersWithoutStatusContextOrGeneration()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/projects/recording-notes.json"))!;
        var notes = fixture["expectedBlock"]!.GetValue<string>();
        var connector = new ScriptedConnector(ConnectorId.OpenAI, (_, _, _) => throw new InvalidOperationException());
        var finder = new ClipFinder(Catalog(), new MemoryKeys(null), new Redactor(), _ => connector);
        var result = await finder.FindClipsAsync(Input(9000) with { DryRun = true, Notes = ReplayRecordingNotes(fixture) }, null, TestContext.Current.CancellationToken);
        Assert.Empty(result.Clips);
        Assert.Equal(0, connector.StatusCalls);
        Assert.Equal(0, connector.ContextCalls);
        Assert.Empty(connector.Requests);
        Assert.Equal(2, finder.DryRunRequests.Count);
        Assert.All(finder.DryRunRequests, request => Assert.Contains(notes, request.CachedBlock!, StringComparison.Ordinal));
        Assert.StartsWith("<transcript>\n1 0:00 w0 w1 ", finder.DryRunRequests[0].CachedBlock!, StringComparison.Ordinal);
        Assert.DoesNotContain("\n1 0:00 ", finder.DryRunRequests[1].CachedBlock!, StringComparison.Ordinal);
        Assert.DoesNotContain("[0-40]", finder.DryRunRequests[0].CachedBlock!, StringComparison.Ordinal);
    }

    [Fact]
    public async Task FailedPreflightDoesNotProbeContext()
    {
        var connector = new ScriptedConnector(ConnectorId.Ollama, (_, _, _) => throw new InvalidOperationException()) { Status = new ConnectorStatus.NotRunning("http://127.0.0.1:11434") };
        var finder = new ClipFinder(Catalog(), new MemoryKeys(null), new Redactor(), _ => connector);
        var exception = await Assert.ThrowsAsync<LlmException>(() => finder.FindClipsAsync(Input() with { Connector = ConnectorId.Ollama }, null, TestContext.Current.CancellationToken));
        Assert.Equal(LlmErrorKind.NotRunning, exception.Error.Kind);
        Assert.Equal(0, connector.ContextCalls);
        Assert.Empty(connector.Requests);
    }

    [Fact]
    public async Task WindowsAndConcurrentRunsAreSequential()
    {
        var active = 0;
        var maximum = 0;
        var connector = new ScriptedConnector(ConnectorId.OpenAI, async (_, model, ct) =>
        {
            maximum = Math.Max(maximum, Interlocked.Increment(ref active));
            await Task.Delay(5, ct);
            Interlocked.Decrement(ref active);
            return Clips(model);
        });
        var finder = new ClipFinder(Catalog(), new MemoryKeys(null), new Redactor(), _ => connector);
        await Task.WhenAll(finder.FindClipsAsync(Input(9000), null, TestContext.Current.CancellationToken), finder.FindClipsAsync(Input(9000), null, TestContext.Current.CancellationToken));
        Assert.Equal(1, maximum);
        Assert.Equal(4, connector.Requests.Count);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task LaterFailureOrCancelReturnsNoPartialResult(bool cancel)
    {
        using var cancellation = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        var sends = 0;
        var connector = new ScriptedConnector(ConnectorId.OpenAI, (_, model, _) =>
        {
            if (++sends == 1) return Task.FromResult(Clips(model));
            if (cancel) { cancellation.Cancel(); throw new OperationCanceledException(cancellation.Token); }
            throw LlmErrors.Create(LlmErrorKind.Server, "OpenAI", status: 500);
        });
        var finder = new ClipFinder(Catalog(), new MemoryKeys(null), new Redactor(), _ => connector);
        var input = Input(9000);
        var exception = await Assert.ThrowsAsync<LlmException>(() => finder.FindClipsAsync(input, null, cancellation.Token));
        Assert.Equal(cancel ? LlmErrorKind.Cancelled : LlmErrorKind.Server, exception.Error.Kind);
        Assert.Empty(input.CutWordIds);
        Assert.Empty(input.Corrections);
        Assert.Equal(2, sends);
    }

    [Theory]
    [InlineData("sonnet", "claude-sonnet-5-5", false)]
    [InlineData("claude-sonnet-5-5", "claude-sonnet-5-5-20261021", false)]
    [InlineData("sonnet", "claude-haiku-5-5", true)]
    [InlineData("default", "claude-sonnet-5-5", false)]
    public async Task ClaudeAliasesAreNotMistakenForFallback(string selected, string answering, bool fallback)
    {
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (_, _, _) => Task.FromResult(new RawCompletion("{\"ok\":true,\"echo\":\"voxclip\"}", null, answering, new StopKind.Complete(), null, null)));
        var result = await new LlmRunner(new MemoryKeys(null), Catalog(), new Redactor()).RunAsync(Catalog().TestRequest(ConnectorId.ClaudeCode), connector, selected, TestContext.Current.CancellationToken);
        Assert.Equal(fallback, result.UsedFallback);
        Assert.Single(connector.Requests);
    }

    [Theory]
    [InlineData(ConnectorId.Ollama)]
    [InlineData(ConnectorId.LmStudio)]
    public async Task LocalServer503UsesProviderTaxonomy(ConnectorId id)
    {
        using var handler = new StubHttp((request, _, _) => Task.FromResult(request.RequestUri!.AbsolutePath == "/api/show" ? Response(200, "{\"capabilities\":[\"completion\"],\"model_info\":{\"model.context_length\":32768}}") : Response(503, "{\"error\":{\"message\":\"server busy\"}}")));
        using var http = new HttpClient(handler);
        var connector = new LlmConnector(id, Catalog(), http, new MemoryKeys(null), new Redactor(), (_, _) => Task.CompletedTask);
        var exception = await Assert.ThrowsAsync<LlmException>(() => connector.SendAsync(Catalog().TestRequest(id), "local", TestContext.Current.CancellationToken));
        Assert.Equal(id == ConnectorId.Ollama ? LlmErrorKind.Server : LlmErrorKind.Overloaded, exception.Error.Kind);
        Assert.Equal(id == ConnectorId.Ollama ? 4 : 3, handler.Requests.Count);
    }
}

using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Tests.Support;
using Xunit;
using static VoxClip.Core.Tests.Tracks.WinAi.AiTestSupport;

namespace VoxClip.Core.Tests.Tracks.WinAi;

[Trait("Track", "win-ai")]
public sealed class AgentChatCliTests
{
    private static CancellationToken Cancellation => TestContext.Current.CancellationToken;

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ClaudeRunsSafeModeWithoutToolsAndUsesStrictMcpOnlyWhenSupported(bool supportsStrictMcp)
    {
        const ConnectorId id = ConnectorId.ClaudeCode;
        var catalog = Catalog();
        var flags = RequiredFlags(catalog, id).Append(supportsStrictMcp ? "--strict-mcp-config" : "--strict-mcp-config-extra");
        using var runner = new FixtureProcessRunner(id, catalog, Options(flags));
        using var http = NoHttp();
        var connector = Connector(id, catalog, runner, http);
        var request = ChatRequest(id);

        await connector.SendAsync(request, "default", Cancellation);

        Assert.Equal(new[]
        {
            "-p", "--output-format", "json", "--json-schema",
            request.Schema.ToJsonString(LlmRuntime.CompactJson), "--system-prompt", request.System,
            "--tools", "", "--no-session-persistence", "--safe-mode",
        }.Concat(supportsStrictMcp ? ["--strict-mcp-config"] : Array.Empty<string>()), Assert.Single(runner.Generations).Arguments);
    }

    [Fact]
    public async Task CodexUsesReadOnlySandboxAndAnEmptyMcpConfiguration()
    {
        const ConnectorId id = ConnectorId.Codex;
        var catalog = Catalog();
        using var runner = new FixtureProcessRunner(id, catalog, new());
        using var http = NoHttp();
        var connector = Connector(id, catalog, runner, http);
        var request = ChatRequest(id);
        await connector.SendAsync(request, "default", Cancellation);

        var args = Assert.Single(runner.Generations).Arguments.ToArray();
        Assert.Equal("exec", args[0]);
        Assert.Equal("read-only", ValueAfter(args, "--sandbox"));
        Assert.Contains("--ignore-user-config", args);
        Assert.Contains("--ephemeral", args);
        Assert.Contains(("-c", "mcp_servers={}"), args.Zip(args.Skip(1)));
        Assert.Contains(("--disable", "shell_tool"), args.Zip(args.Skip(1)));
        var schemaFile = ValueAfter(args, "--output-schema");
        Assert.True(JsonNode.DeepEquals(request.Schema, JsonNode.Parse(runner.GenerationFiles[schemaFile])));
    }

    [Theory]
    [InlineData(ConnectorId.ClaudeCode, "--safe-mode")]
    [InlineData(ConnectorId.Codex, "--sandbox")]
    public async Task MissingRequiredSafetyFlagPreventsAgentChatGeneration(ConnectorId id, string missing)
    {
        var catalog = Catalog();
        using var runner = new FixtureProcessRunner(id, catalog, Options(RequiredFlags(catalog, id).Where(flag => flag != missing)));
        using var http = NoHttp();
        var connector = Connector(id, catalog, runner, http);

        var status = Assert.IsType<ConnectorStatus.CliTooOld>(await connector.GetStatusAsync(Cancellation));
        Assert.Equal(missing, Assert.Single(status.Missing));
        var blocked = await Assert.ThrowsAsync<LlmException>(() => connector.SendAsync(ChatRequest(id), "default", Cancellation));
        Assert.Equal(LlmErrorKind.CliTooOld, blocked.Error.Kind);
        Assert.Empty(runner.Generations);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ClaudeDraftRequiresTheApprovedBudgetFlag(bool supportsBudget)
    {
        const ConnectorId id = ConnectorId.ClaudeCode;
        var catalog = Catalog();
        var flags = RequiredFlags(catalog, id).Concat(supportsBudget ? ["--max-budget-usd"] : Array.Empty<string>());
        using var runner = new FixtureProcessRunner(id, catalog, Options(flags));
        using var http = NoHttp();
        var connector = Connector(id, catalog, runner, http);
        var dispatch = new AgentSkillDraft.Dispatch();
        var request = ChatRequest(id) with { ClaudeBudgetUsd = 0.03m, SkillDraftDispatch = dispatch };

        if (supportsBudget)
        {
            await connector.SendAsync(request, "default", Cancellation);
            Assert.Equal("0.03", ValueAfter(Assert.Single(runner.Generations).Arguments.ToArray(), "--max-budget-usd"));
        }
        else
        {
            var blocked = await Assert.ThrowsAsync<LlmException>(() => connector.SendAsync(request, "default", Cancellation));
            Assert.Equal(LlmErrorKind.CliTooOld, blocked.Error.Kind);
            Assert.Empty(runner.Generations);
        }
        Assert.Equal(supportsBudget, dispatch.WasSent);
    }

    private static LlmRequest ChatRequest(ConnectorId id)
    {
        var prompt = new AgentChatPrompt(FixtureLoader.SharedRoot);
        return Request(id) with { Feature = LlmFeature.AgentChat, System = prompt.System, SchemaName = prompt.SchemaName, Schema = prompt.Schema };
    }

    private static string ValueAfter(string[] args, string flag)
    {
        var index = Array.IndexOf(args, flag);
        Assert.InRange(index, 0, args.Length - 2);
        return args[index + 1];
    }

    private static IEnumerable<string> RequiredFlags(LlmCatalog catalog, ConnectorId id) =>
        catalog.Provider(id)["cli"]!["detect"]!["help"]!["requiredFlags"]!.AsArray().Select(value => value!.GetValue<string>());

    private static JsonObject Options(IEnumerable<string> flags) => new() { ["supportedFlags"] = new JsonArray(flags.Select(flag => JsonValue.Create(flag)).ToArray()) };

    private static LlmConnector Connector(ConnectorId id, LlmCatalog catalog, FixtureProcessRunner runner, HttpClient http) =>
        new(id, catalog, http, new MemoryKeys(null), new Redactor(), processes: runner, binaryOverride: runner.BinaryPath);

    private static HttpClient NoHttp() => new(new StubHttp((_, _, _) => throw new InvalidOperationException("CLI test must not use HTTP.")));
}

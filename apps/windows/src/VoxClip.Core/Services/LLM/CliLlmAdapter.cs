using System.Globalization;
using System.Text;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Process;
using VoxClip.Core.Services.Project;

namespace VoxClip.Core.Services.LLM;

internal sealed class CliLlmAdapter(ConnectorId id, LlmCatalog catalog, IProcessRunner processes, IRedactor redactor, Action<string>? onDiagnostic, string? pathOverride)
{
    // Non-harness sends stay one at a time per connector; live agent-chat harness sessions run up to DefaultMaxConcurrent in parallel (#112).
    private readonly SemaphoreSlim gate = new(1, 1);
    private readonly SemaphoreSlim harnessGate = new(AgentChatScheduler.DefaultMaxConcurrent, AgentChatScheduler.DefaultMaxConcurrent);
    private readonly SemaphoreSlim detectGate = new(1, 1);
    private static readonly SemaphoreSlim PathGate = new(1, 1);
    private static string? loginPath;
    private readonly JsonObject provider = catalog.Provider(id);
    private readonly JsonObject settings = catalog.Provider(id)["cli"]!.AsObject();
    private Detection? detected;
    private IReadOnlyList<LlmModel>? cachedModels;
    private readonly Dictionary<string, HashSet<string>> efforts = new(StringComparer.Ordinal);
    /// <summary>The <c>isDefault</c> model's supportedReasoningEfforts from the last model/list; null when it reported none.</summary>
    private HashSet<string>? defaultEfforts;
    private string Label => provider["label"]!.GetValue<string>();
    internal bool IsApiKeyAuth { get; private set; }
    internal string? AuthMethod { get; private set; }
    internal CliDetectionInfo? DetectionInfo => detected is null ? null : new(detected.Path, detected.Version, AuthMethod, IsApiKeyAuth);
    internal DateTimeOffset? ModelsFetchedAt { get; private set; }
    internal string? LastRefreshError { get; private set; }
    internal void SetRedactor(IRedactor value) => redactor = value;
    private sealed record Detection(string Path, string Executable, IReadOnlyList<string> Prefix, string Stamp, string Version, string Help, HashSet<string> Features);
    private sealed class CliTooOldException(string version, string[] missing) : Exception
    {
        internal ConnectorStatus.CliTooOld Status { get; } = new(version, missing);
    }

    internal async Task<ConnectorStatus> StatusAsync(CancellationToken ct)
    {
        if (provider["enabled"]?.GetValue<bool>() != true) return new ConnectorStatus.Unavailable($"{Label} is not enabled.");
        try
        {
            var detection = await DetectAsync(ct).ConfigureAwait(false);
            if (detection is null) return new ConnectorStatus.CliMissing();
            var authSettings = settings["detect"]!["auth"]!;
            var result = await CommandAsync(detection, Strings(authSettings["args"]), null, catalog.Timeout("cliDetect"), ct).ConfigureAwait(false);
            CheckOutput(result);
            AuthMethod = null;
            IsApiKeyAuth = false;
            var authText = result.StandardOutput + "\n" + result.StandardError;
            if (result.ExitCode == authSettings["signedOutExitCode"]!.GetValue<int>() ||
                authSettings["signedOutText"]?.GetValue<string>() is { Length: > 0 } signedOutText && authText.Contains(signedOutText, StringComparison.OrdinalIgnoreCase))
                return new ConnectorStatus.CliSignedOut();
            if (id == ConnectorId.ClaudeCode)
            {
                var auth = LlmOutput.Envelope(result.StandardOutput) as JsonObject;
                if (auth?["loggedIn"] is not JsonValue loggedInValue || !loggedInValue.TryGetValue<bool>(out var loggedIn)) throw ProbeFailure();
                if (!loggedIn) return new ConnectorStatus.CliSignedOut();
                if (result.ExitCode != 0) throw ProbeFailure();
                AuthMethod = Text(auth?["authMethod"]);
                IsApiKeyAuth = AuthMethod?.Contains("api", StringComparison.OrdinalIgnoreCase) == true;
                return new ConnectorStatus.Ready();
            }
            if (result.ExitCode != 0) throw ProbeFailure();
            AuthMethod = authSettings["apiKeyText"]?.GetValue<string>() is { Length: > 0 } apiKeyText &&
                authText.Contains(apiKeyText, StringComparison.OrdinalIgnoreCase) ? "apiKey" :
                authText.Contains("ChatGPT", StringComparison.OrdinalIgnoreCase) ? "chatgpt" : throw ProbeFailure();
            IsApiKeyAuth = AuthMethod == "apiKey";
            return new ConnectorStatus.Ready();
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw Failure(LlmErrorKind.Cancelled, "", LlmFeature.Test); }
        catch (CliTooOldException exception) { return exception.Status; }
        catch (LlmException exception) when (exception.Error.Kind == LlmErrorKind.Cancelled && ct.IsCancellationRequested) { throw; }
        catch (Exception) { return StatusFailure(ProbeFailure()); }
    }

    private static ConnectorStatus.Unavailable StatusFailure(LlmException failure) =>
        new(failure.Error.UserMessage.Replace(" Your edits are saved.", "", StringComparison.Ordinal));
    private LlmException ProbeFailure() => Failure(LlmErrorKind.CliFailed, "", LlmFeature.Test, "The CLI could not be started or its output could not be read.");
    private void CheckOutput(ProcessResult result)
    {
        if (result.OutputTruncated) throw ProbeFailure();
    }

    private static bool Supports(string help, string flag) => Regex.IsMatch(help, "(?<![a-zA-Z0-9_-])" + Regex.Escape(flag) + "(?![a-zA-Z0-9_-])", RegexOptions.CultureInvariant);
    private static string[] Strings(JsonNode? node) => node!.AsArray().Select(item => item!.GetValue<string>()).ToArray();

    private async Task<Detection?> DetectAsync(CancellationToken ct)
    {
        var path = await LocateAsync(ct).ConfigureAwait(false);
        if (path is null) return null;
        var file = new FileInfo(path);
        var stamp = path + ":" + file.Length.ToString(CultureInfo.InvariantCulture) + ":" + file.LastWriteTimeUtc.Ticks.ToString(CultureInfo.InvariantCulture);
        if (detected?.Stamp == stamp) return detected;
        var executable = path;
        IReadOnlyList<string> prefix = [];
        if (OperatingSystem.IsWindows() && Path.GetExtension(path).Equals(".cmd", StringComparison.OrdinalIgnoreCase))
        {
            var relativeScript = id == ConnectorId.ClaudeCode ? new[] { "node_modules", "@anthropic-ai", "claude-code", "cli.js" } : new[] { "node_modules", "@openai", "codex", "bin", "codex.js" };
            var script = Path.Combine(new[] { Path.GetDirectoryName(path)! }.Concat(relativeScript).ToArray());
            if (!File.Exists(script)) script = Environment.ExpandEnvironmentVariables(settings["npmShimScript"]!.GetValue<string>());
            if (!File.Exists(script)) return null;
            var node = Path.Combine(Path.GetDirectoryName(path)!, "node.exe");
            if (!File.Exists(node))
            {
                var found = await RawCommandAsync(Path.Combine(Environment.SystemDirectory, "where.exe"), new[] { "node" }, ct).ConfigureAwait(false);
                node = found.StandardOutput.Split('\n', StringSplitOptions.RemoveEmptyEntries).Select(line => line.Trim()).FirstOrDefault(candidate => Path.IsPathFullyQualified(candidate) && Path.GetExtension(candidate).Equals(".exe", StringComparison.OrdinalIgnoreCase) && File.Exists(candidate)) ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "nodejs", "node.exe");
            }
            if (!File.Exists(node)) return null;
            executable = node; prefix = new[] { script };
        }
        var provisional = new Detection(path, executable, prefix, stamp, "unknown", "", new(StringComparer.Ordinal));
        var version = await CommandAsync(provisional, Strings(settings["detect"]!["version"]!["args"]), null, catalog.Timeout("cliDetect"), ct).ConfigureAwait(false);
        CheckOutput(version);
        var match = Regex.Match(version.StandardOutput.Trim(), settings["detect"]!["version"]!["regex"]!.GetValue<string>(), RegexOptions.CultureInvariant);
        if (version.ExitCode != 0 || !match.Success) throw new CliTooOldException("unknown", ["version"]);
        var help = await CommandAsync(provisional, Strings(settings["detect"]!["help"]!["args"]), null, catalog.Timeout("cliDetect"), ct).ConfigureAwait(false);
        CheckOutput(help);
        var helpText = help.StandardOutput + "\n" + help.StandardError;
        var missing = settings["detect"]!["help"]!["requiredFlags"]!.AsArray().Select(flag => flag!.GetValue<string>()).Where(flag => !Supports(helpText, flag)).ToArray();
        if (help.ExitCode != 0 || missing.Length > 0) throw new CliTooOldException(match.Groups[1].Value, missing.Length > 0 ? missing : ["help"]);
        var features = new HashSet<string>(StringComparer.Ordinal);
        if (id == ConnectorId.Codex)
        {
            var listed = await CommandAsync(provisional, Strings(settings["detect"]!["features"]!["args"]), null, catalog.Timeout("cliDetect"), ct).ConfigureAwait(false);
            CheckOutput(listed);
            if (listed.ExitCode != 0) throw new CliTooOldException(match.Groups[1].Value, ["features list"]);
            foreach (var line in listed.StandardOutput.Split('\n'))
            {
                var feature = Regex.Match(line.Trim(), settings["detect"]!["features"]!["lineRegex"]!.GetValue<string>(), RegexOptions.CultureInvariant);
                if (feature.Success && feature.Groups[2].Value.Trim() != "removed") features.Add(feature.Groups[1].Value);
            }
        }
        return detected = provisional with { Version = match.Groups[1].Value, Help = helpText, Features = features };
    }

    private async Task<string?> LocateAsync(CancellationToken ct)
    {
        if (!string.IsNullOrWhiteSpace(pathOverride) && File.Exists(pathOverride)) return Candidate(pathOverride);
        var platform = OperatingSystem.IsWindows() ? "windows" : "macos";
        foreach (var value in Strings(settings["searchPaths"]![platform]))
        {
            var path = Expand(value);
            if (Candidate(path) is { } candidate) return candidate;
        }
        var lookup = Strings(settings["shellLookup"]![platform]);
        var result = await RawCommandAsync(OperatingSystem.IsWindows() ? Path.Combine(Environment.SystemDirectory, "where.exe") : lookup[0], lookup.Skip(1).ToArray(), ct).ConfigureAwait(false);
        foreach (var line in result.StandardOutput.Split('\n', StringSplitOptions.RemoveEmptyEntries))
        {
            var path = line.Trim();
            if (OperatingSystem.IsWindows() && !new[] { ".exe", ".cmd" }.Contains(Path.GetExtension(path), StringComparer.OrdinalIgnoreCase)) continue;
            if (Candidate(path) is { } candidate) return candidate;
        }
        return null;
    }
    private static string? Candidate(string path)
    {
        if (!Path.IsPathFullyQualified(path) || !File.Exists(path)) return null;
        if (!OperatingSystem.IsWindows()) return path;
        var extension = Path.GetExtension(path);
        if (extension.Equals(".exe", StringComparison.OrdinalIgnoreCase) || extension.Equals(".cmd", StringComparison.OrdinalIgnoreCase)) return path;
        return extension.Length == 0 && File.Exists(path + ".cmd") ? path + ".cmd" : null;
    }
    private static string Expand(string value) => value.StartsWith("~/", StringComparison.Ordinal) ? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), value[2..]) : Environment.ExpandEnvironmentVariables(value);

    private async Task<IReadOnlyDictionary<string, string?>?> EnvironmentAsync(CancellationToken ct)
    {
        if (!OperatingSystem.IsMacOS()) return null;
        await PathGate.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            if (loginPath is null)
            {
                using var workspace = new CliWorkspace(onDiagnostic);
                var result = await processes.RunAsync(new("/bin/zsh", new[] { "-lc", "printf %s \"$PATH\"" }, workspace.Cwd, null, catalog.Timeout("cliDetect")), null, ct).ConfigureAwait(false);
                if (result.ExitCode != 0 || string.IsNullOrWhiteSpace(result.StandardOutput)) throw new IOException("Could not resolve the login-shell PATH.");
                loginPath = result.StandardOutput.Trim();
            }
            return new Dictionary<string, string?> { ["PATH"] = loginPath };
        }
        finally { PathGate.Release(); }
    }

    private async Task<ProcessResult> RawCommandAsync(string executable, IReadOnlyList<string> args, CancellationToken ct)
    {
        using var workspace = new CliWorkspace(onDiagnostic);
        return await processes.RunAsync(new(executable, args, workspace.Cwd, null, catalog.Timeout("cliDetect"), await EnvironmentAsync(ct).ConfigureAwait(false)), null, ct).ConfigureAwait(false);
    }
    private async Task<ProcessResult> CommandAsync(Detection detection, IReadOnlyList<string> args, string? input, TimeSpan timeout, CancellationToken ct)
    {
        using var workspace = new CliWorkspace(onDiagnostic);
        return await processes.RunAsync(new(detection.Executable, detection.Prefix.Concat(args).ToArray(), workspace.Cwd, input, timeout, await EnvironmentAsync(ct).ConfigureAwait(false)), null, ct).ConfigureAwait(false);
    }

    internal async Task<RawCompletion> SendAsync(LlmRequest request, string model, CancellationToken ct)
    {
        var sendGate = request.HarnessConnection is not null ? harnessGate : gate;
        try { await sendGate.WaitAsync(ct).ConfigureAwait(false); }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw Failure(LlmErrorKind.Cancelled, model, request.Feature); }
        var stopwatch = System.Diagnostics.Stopwatch.StartNew();
        var attempted = false;
        var outcome = "failed";
        RawCompletion? completion = null;
        try
        {
            Detection detection;
            await detectGate.WaitAsync(ct).ConfigureAwait(false);
            try
            {
                var status = await StatusAsync(ct).ConfigureAwait(false);
                if (status is not ConnectorStatus.Ready) throw Failure(status switch { ConnectorStatus.CliSignedOut => LlmErrorKind.CliSignedOut, ConnectorStatus.CliTooOld => LlmErrorKind.CliTooOld, ConnectorStatus.CliMissing => LlmErrorKind.CliMissing, _ => LlmErrorKind.Unavailable }, model, request.Feature,
                    status is ConnectorStatus.CliTooOld old ? old.Version : status is ConnectorStatus.Unavailable unavailable ? unavailable.Reason : status is ConnectorStatus.CliMissing ? settings["installHint"]?.GetValue<string>() : null);
                if (request.Feature == LlmFeature.AgentChat)
                {
                    var usesKey = AgentChatApproval.UsesKey(AuthMethod, id);
                    if (usesKey is null || (usesKey.Value && !request.AgentChatKeyApproved))
                        throw Failure(LlmErrorKind.Unavailable, model, request.Feature, "Confirm how this connector is billed before sending an agent chat request.");
                }
                detection = detected!;
            }
            finally { detectGate.Release(); }
            if (request.ClaudeBudgetUsd is not null && (id != ConnectorId.ClaudeCode || !Supports(detection.Help, "--max-budget-usd")))
                throw Failure(LlmErrorKind.CliTooOld, model, request.Feature);
            if (id == ConnectorId.ClaudeCode && request.HarnessConnection is not null)
            {
                string[] required = ["--mcp-config", "--allowedTools", "--setting-sources", "--strict-mcp-config", "--disable-slash-commands", "--verbose"];
                var missing = required.Where(flag => !Supports(detection.Help, flag)).ToArray();
                if (missing.Length > 0) throw Failure(LlmErrorKind.CliTooOld, model, request.Feature, $"{detection.Version}: {string.Join(", ", missing)}");
            }
            using var workspace = new CliWorkspace(onDiagnostic);
            var schemaFile = Path.Combine(workspace.Io, "schema.json");
            var outputFile = Path.Combine(workspace.Io, "last.json");
            var args = new List<string>();
            var harnessBearerVariable = id == ConnectorId.Codex && request.HarnessConnection is not null
                ? $"VOXCLIP_HARNESS_BEARER_{Guid.NewGuid():N}"
                : null;
            var images = SendableImages(request, detection);
            var text = LlmConnector.UserContent(request);
            var stdin = text;
            var streamsThought = request.HarnessConnection is not null || request.OnThought is not null && (id == ConnectorId.Codex || Supports(detection.Help, "--verbose"));
            if (id == ConnectorId.ClaudeCode)
            {
                // ai.md §19.3: images go as one stream-json user message, which the CLI takes only with stream-json output and
                // --verbose; its last `result` event is the json output's object.
                args.Add("-p");
                if (images.Count > 0) args.AddRange(["--input-format", "stream-json"]);
                args.AddRange(images.Count > 0 || streamsThought ? ["--output-format", "stream-json", "--verbose"] : ["--output-format", "json"]);
                if (images.Count > 0) stdin = ClaudeImageMessage(text, images);
                args.AddRange(new[] { "--json-schema", request.Schema.ToJsonString(LlmRuntime.CompactJson), "--system-prompt", request.System, "--tools", "", "--no-session-persistence" });
                if (model != "default") args.AddRange(new[] { "--model", model });
                if (request.ClaudeBudgetUsd is { } budget) args.AddRange(["--max-budget-usd", budget.ToString(CultureInfo.InvariantCulture)]);
                if (request.Feature != LlmFeature.VoiceRewrite && !request.ExactSingleSend && catalog.Fallback(id, model) is { } fallback && Supports(detection.Help, "--fallback-model")) args.AddRange(new[] { "--fallback-model", fallback });
                if (Supports(detection.Help, "--effort") && EffortLevel.Resolve(request.Effort, catalog.EffortLevels(id)) is { } claudeEffort) args.AddRange(new[] { "--effort", claudeEffort.Wire() });
                // Safe mode also disables --mcp-config servers, so a live session relies on empty setting sources and the
                // strict MCP config instead (ADR-R58).
                if (request.HarnessConnection is null) args.Add("--safe-mode");
                foreach (var optional in new[] { "--strict-mcp-config", "--disable-slash-commands" }) if (Supports(detection.Help, optional)) args.Add(optional);
                if (request.HarnessConnection is { } connection)
                {
                    var config = Path.Combine(workspace.Io, "mcp.json");
                    await File.WriteAllTextAsync(config, connection.Config.ToJsonString(), ct).ConfigureAwait(false);
                    var allowed = string.Join(",", HarnessToolDefinition.AgentTools.Keys.Select(name => $"mcp__voxclip__{name}"));
                    args.AddRange(["--setting-sources", "", "--mcp-config", config, "--allowedTools", allowed]);
                    if (Supports(detection.Help, "--include-partial-messages")) args.Add("--include-partial-messages");
                }
            }
            else
            {
                await File.WriteAllTextAsync(schemaFile, LlmConnector.HttpStructuredSchema(request.Schema).ToJsonString(LlmRuntime.CompactJson) + "\n", new UTF8Encoding(false), ct).ConfigureAwait(false);
                args.AddRange(new[] { "exec", "--json", "--ephemeral", "--skip-git-repo-check", "--ignore-user-config" });
                if (Supports(detection.Help, "--ignore-rules")) args.Add("--ignore-rules");
                args.AddRange(new[] { "--sandbox", "read-only", "--cd", workspace.Cwd });
                if (model != "default") args.AddRange(new[] { "--model", model });
                // A named model sends only a level its supportedReasoningEfforts lists; the CLI default uses the isDefault model's list,
                // or the catalog's levels when model/list reported none (AI §6.9).
                IEnumerable<string> supported = model == "default" ? defaultEfforts ?? (IEnumerable<string>)catalog.EffortLevels(id) : efforts.GetValueOrDefault(model) ?? [];
                if (EffortLevel.Resolve(request.Effort, supported) is { } codexEffort) args.AddRange(new[] { "-c", "model_reasoning_effort=" + Toml(codexEffort.Wire()) });
                var servers = request.HarnessConnection is { } connection && harnessBearerVariable is not null
                    ? $"{{voxclip={{url={Toml(connection.Url.AbsoluteUri)},bearer_token_env_var={Toml(harnessBearerVariable)},default_tools_approval_mode=\"approve\"}}}}"
                    : "{}";
                args.AddRange(new[] { "-c", "web_search=\"disabled\"", "-c", "approval_policy=\"never\"", "-c", "mcp_servers=" + servers, "-c", "developer_instructions=" + Toml(request.System) });
                foreach (var feature in Strings(settings["disableFeatures"]).Where(detection.Features.Contains)) args.AddRange(new[] { "--disable", feature });
                // ai.md §19.3: `--image` takes one or more files; a flag follows the last one, so none is read as the prompt.
                if (images.Count > 0)
                {
                    args.Add("--image");
                    args.AddRange(await WriteImagesAsync(images, workspace.Io, ct).ConfigureAwait(false));
                    stdin = CodexImagePrompt(text, images);
                }
                args.AddRange(new[] { "--output-schema", schemaFile, "--output-last-message", outputFile, "-" });
            }
            attempted = true;
            stopwatch.Restart();
            var thoughtStream = streamsThought && request.OnThought is not null ? new CliThoughtStream(id) : null;
            var environment = await EnvironmentAsync(ct).ConfigureAwait(false);
            if (request.HarnessConnection is { } harnessConnection)
            {
                var inherited = Environment.GetEnvironmentVariable("no_proxy") ?? Environment.GetEnvironmentVariable("NO_PROXY");
                var bypass = string.IsNullOrEmpty(inherited) ? "127.0.0.1" : $"{inherited},127.0.0.1";
                var overrides = environment?.ToDictionary(pair => pair.Key, pair => pair.Value) ?? new();
                overrides["NO_PROXY"] = bypass;
                if (!OperatingSystem.IsWindows()) overrides["no_proxy"] = bypass;
                if (harnessBearerVariable is not null) overrides[harnessBearerVariable] = harnessConnection.Secret;
                else
                {
                    // Without safe mode, plugin folders named here would load their hooks into the session (ADR-R58).
                    overrides["CLAUDE_CODE_PLUGIN_DIRS"] = null;
                    overrides["CLAUDE_CODE_USE_COWORK_PLUGINS"] = null;
                    // Memory paths from the environment are honoured even with empty setting sources.
                    overrides["CLAUDE_CODE_DISABLE_AUTO_MEMORY"] = "1";
                }
                environment = overrides;
            }
            var result = await processes.RunAsync(new(detection.Executable, detection.Prefix.Concat(args).ToArray(), workspace.Cwd,
                stdin, request.Timeout, environment)
            {
                CaptureTimeoutOutput = true,
                SkillDraftDispatch = request.SkillDraftDispatch,
                OnOutputLine = thoughtStream is null ? null : line => thoughtStream.Consume(line) is { } summary ? request.OnThought!(summary) : ValueTask.CompletedTask,
            }, null, ct).ConfigureAwait(false);
            if (id == ConnectorId.ClaudeCode && (images.Count > 0 || streamsThought)) result = ClaudeStreamResult(result);
            outcome = result.ExitCode.ToString(CultureInfo.InvariantCulture);
            if (result.OutputTruncated) throw Failure(LlmErrorKind.CliFailed, model, request.Feature, "CLI output exceeded the 16 MB limit.");
            if ((result.StandardOutput + result.StandardError).Contains("unknown option", StringComparison.OrdinalIgnoreCase)) detected = null;
            completion = id == ConnectorId.ClaudeCode ? ParseClaude(result, request, model) : await ParseCodexAsync(result, outputFile, request, model, ct).ConfigureAwait(false);
            return completion;
        }
        catch (CliProcessTimeoutException timeout)
        {
            outcome = "timeout";
            if (ct.IsCancellationRequested) throw Failure(LlmErrorKind.Cancelled, model, request.Feature);
            var output = TimeoutClassificationText(timeout);
            if (NetworkFailure(output)) throw Classify(output, model, request.Feature);
            throw Failure(LlmErrorKind.Timeout, model, request.Feature);
        }
        catch (TimeoutException) { outcome = "timeout"; throw Failure(LlmErrorKind.Timeout, model, request.Feature); }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { outcome = "cancelled"; throw Failure(LlmErrorKind.Cancelled, model, request.Feature); }
        catch (IOException) { throw Failure(LlmErrorKind.CliFailed, model, request.Feature, "The CLI could not be started or its output could not be read."); }
        finally
        {
            if (attempted) WriteDiagnostic($"llm connector={LlmCatalog.WireId(id)} model={completion?.Model ?? model} feature={LlmCatalog.FeatureId(request.Feature)} tag=\"{request.Tag}\" attempt=1 status={outcome} ms={(long)stopwatch.Elapsed.TotalMilliseconds} in={completion?.Usage?.Input} out={completion?.Usage?.Output} cacheRead={completion?.Usage?.CacheRead} cacheWrite={completion?.Usage?.CacheWrite} requestId={completion?.RequestId}");
            sendGate.Release();
        }
    }

    /// <summary>The images a send passes on (ai.md §19.3): the catalogue's, and for Claude Code only when the CLI lists the stream-json
    /// input flags (<c>images.requiredFlags</c>). Otherwise none, and the request goes as text.</summary>
    private IReadOnlyList<LlmImage> SendableImages(LlmRequest request, Detection detection)
    {
        var images = catalog.Images(request, id);
        if (images.Count == 0) return [];
        return catalog.ImageRequiredFlags(id).All(flag => Supports(detection.Help, flag)) ? images : [];
    }

    /// <summary>Claude Code's one stream-json user message: each image after its label, then the request's text. Keys sorted and slashes
    /// unescaped, as the Mac encodes it.</summary>
    internal static string ClaudeImageMessage(string text, IReadOnlyList<LlmImage> images)
    {
        var content = new JsonArray();
        foreach (var image in images)
        {
            content.Add((JsonNode)new JsonObject { ["text"] = image.Label, ["type"] = "text" });
            content.Add((JsonNode)new JsonObject
            {
                ["source"] = new JsonObject { ["data"] = Convert.ToBase64String(image.Data), ["media_type"] = image.MediaType, ["type"] = "base64" },
                ["type"] = "image"
            });
        }
        content.Add((JsonNode)new JsonObject { ["text"] = text, ["type"] = "text" });
        var message = new JsonObject { ["message"] = new JsonObject { ["content"] = content, ["role"] = "user" }, ["type"] = "user" };
        return message.ToJsonString(LlmRuntime.CompactJson) + "\n";
    }

    /// <summary>The stream-json output's last <c>result</c> event as the <c>json</c> output's single object, so one parser reads both.</summary>
    private static ProcessResult ClaudeStreamResult(ProcessResult result)
    {
        var last = result.StandardOutput.Split('\n').LastOrDefault(line => LlmOutput.Envelope(line) is JsonObject item && Text(item["type"]) == "result");
        return result with { StandardOutput = last ?? "" };
    }

    /// <summary>Codex reads each image from a file in the private io folder, named by its order.</summary>
    private static async Task<IReadOnlyList<string>> WriteImagesAsync(IReadOnlyList<LlmImage> images, string directory, CancellationToken ct)
    {
        var paths = new List<string>();
        for (var index = 0; index < images.Count; index++)
        {
            var path = Path.Combine(directory, string.Create(CultureInfo.InvariantCulture, $"frame-{index + 1:00}.{(images[index].MediaType == "image/png" ? "png" : "jpg")}"));
            await File.WriteAllBytesAsync(path, images[index].Data, ct).ConfigureAwait(false);
            paths.Add(path);
        }
        return paths;
    }

    /// <summary>Codex attaches the images in order before the prompt, so the prompt names them first: "Image 1: Frame 1 at 3.20 s".</summary>
    internal static string CodexImagePrompt(string text, IReadOnlyList<LlmImage> images) =>
        "The attached images, in order:\n" + string.Join("\n", images.Select((image, index) => $"Image {index + 1}: {image.Label}")) + "\n\n" + text;

    private RawCompletion ParseClaude(ProcessResult result, LlmRequest request, string model)
    {
        var root = LlmOutput.Envelope(result.StandardOutput) as JsonObject;
        if (root?["type"] is not JsonValue typeValue || !typeValue.TryGetValue<string>(out var type) || type != "result" ||
            root["is_error"] is not JsonValue errorValue || !errorValue.TryGetValue<bool>(out var isError))
        {
            throw ClassifyStderr(result.StandardError, model, request.Feature);
        }
        var message = root["result"] is JsonValue resultValue && resultValue.TryGetValue<string>(out var resultText) ? resultText : FirstLine(result.StandardError);
        if (!isError && result.ExitCode != 0) throw ClassifyStderr(result.StandardError, model, request.Feature);
        if (isError) throw Classify(message, model, request.Feature, Count(root, "api_error_status"));
        var answering = (root["modelUsage"] as JsonObject)?.OrderByDescending(pair => Count(pair.Value, "outputTokens") ?? Count(pair.Value, "output_tokens") ?? 0)
            .ThenBy(pair => System.Text.Encoding.UTF8.GetBytes(pair.Key), Utf8KeyComparer.Instance).FirstOrDefault().Key ?? model;
        var usage = root["usage"];
        // ai.md §6.8: the stop reason, before the reply is read.
        var stopReason = root["stop_reason"] is JsonValue stopValue && stopValue.TryGetValue<string>(out var stopText) ? stopText : null;
        StopKind stop = stopReason switch { "max_tokens" => new StopKind.Truncated(), "refusal" => new StopKind.Refused(null), _ => new StopKind.Complete() };
        return new(message, root["structured_output"] is JsonObject structured ? structured.DeepClone() : null, answering, stop,
            new(Count(usage, "input_tokens"), Count(usage, "output_tokens"), Count(usage, "cache_read_input_tokens"), Count(usage, "cache_creation_input_tokens")), null);
    }

    private async Task<RawCompletion> ParseCodexAsync(ProcessResult result, string outputFile, LlmRequest request, string model, CancellationToken ct)
    {
        JsonObject? completed = null;
        string? message = null;
        string? failed = null;
        var sawFailure = false;
        string? lastAgent = null;
        foreach (var line in result.StandardOutput.Split('\n'))
        {
            if (LlmOutput.Envelope(line) is not JsonObject item) continue;
            switch (Text(item["type"]))
            {
                case "turn.completed": completed = item; break;
                case "turn.failed":
                    sawFailure = true;
                    failed = Text((item["error"] as JsonObject)?["message"]);
                    break;
                case "error":
                    var error = Text(item["message"]);
                    if (error is not null && !error.StartsWith("Reconnecting...", StringComparison.Ordinal)) message = error;
                    break;
                case "item.completed":
                    if (item["item"] is JsonObject agent && Text(agent["type"]) == "agent_message") lastAgent = Text(agent["text"]);
                    break;
            }
        }
        if (result.ExitCode != 0 || completed is null || sawFailure)
        {
            if ((failed ?? message) is { } diagnostic) throw Classify(diagnostic, model, request.Feature);
            throw ClassifyStderr(result.StandardError, model, request.Feature);
        }
        if (File.Exists(outputFile) && new FileInfo(outputFile).Length > 16 * 1024 * 1024) throw Failure(LlmErrorKind.CliFailed, model, request.Feature, "CLI output exceeded the 16 MB limit.");
        var text = File.Exists(outputFile) ? await File.ReadAllTextAsync(outputFile, ct).ConfigureAwait(false) : null;
        if (string.IsNullOrWhiteSpace(text)) text = lastAgent;
        var usage = completed["usage"];
        return new(text, null, model, new StopKind.Complete(), new(Count(usage, "input_tokens"), Count(usage, "output_tokens"), Count(usage, "cached_input_tokens"), null), null);
    }

    internal async Task<IReadOnlyList<LlmModel>> ModelsAsync(bool refresh, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        if (provider["enabled"]?.GetValue<bool>() != true) throw Failure(LlmErrorKind.Unavailable, "", LlmFeature.Test, $"{Label} is not enabled.");
        if (id == ConnectorId.ClaudeCode || !refresh) return cachedModels ?? catalog.Models(id);
        try
        {
            var detection = await DetectAsync(ct).ConfigureAwait(false);
            if (detection is null) throw Failure(LlmErrorKind.CliMissing, "", LlmFeature.Test, settings["installHint"]?.GetValue<string>());
            using var workspace = new CliWorkspace(onDiagnostic);
            var sequence = settings["modelListViaAppServer"]!["sequence"]!.DeepClone().AsArray();
            sequence[0]!["params"]!["clientInfo"]!["version"] = LlmRuntime.Version;
            var command = new ProcessRequest(detection.Executable, detection.Prefix.Concat(Strings(settings["modelListViaAppServer"]!["args"])).ToArray(), workspace.Cwd,
                string.Join("\n", sequence.Select(item => item!.ToJsonString())) + "\n", catalog.Timeout("modelList"), await EnvironmentAsync(ct).ConfigureAwait(false));
            var result = processes is IAppServerRunner rpc ? await rpc.RunAppServerAsync(command, ct).ConfigureAwait(false) : await processes.RunAsync(command, null, ct).ConfigureAwait(false);
            foreach (var line in result.StandardOutput.Split('\n'))
            {
                var response = LlmOutput.Envelope(line);
                if (Count(response, "id") != 2) continue;
                if ((response?["result"] as JsonObject)?["data"] is not JsonArray data)
                    throw new IOException("The app server returned no model list.");
                var models = new List<LlmModel> { new("default", "CLI default", null, null, ModelSource.Curated) };
                HashSet<string>? listedDefault = null;
                foreach (var item in data)
                {
                    if (item is not JsonObject entry || entry["hidden"] is JsonValue hidden && hidden.TryGetValue<bool>(out var isHidden) && isHidden ||
                        Text(entry["id"]) is not { } model) continue;
                    efforts[model] = (entry["supportedReasoningEfforts"] as JsonArray ?? []).Select(effort => Text((effort as JsonObject)?["reasoningEffort"]))
                        .OfType<string>().ToHashSet(StringComparer.Ordinal);
                    if (listedDefault is null && entry["isDefault"] is JsonValue isDefault && isDefault.TryGetValue<bool>(out var flagged) && flagged && efforts[model].Count > 0)
                        listedDefault = efforts[model];
                    models.Add(new(model, Text(entry["displayName"]) ?? model, null, null, ModelSource.Discovered));
                }
                defaultEfforts = listedDefault;
                LastRefreshError = null;
                ModelsFetchedAt = DateTimeOffset.UtcNow;
                return cachedModels = models;
            }
            throw new IOException("The app server returned no model list.");
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw Failure(LlmErrorKind.Cancelled, "", LlmFeature.Test); }
        catch (LlmException exception) when (exception.Error.Kind == LlmErrorKind.Cancelled && ct.IsCancellationRequested) { throw; }
        catch (CliTooOldException exception)
        { LastRefreshError = "Couldn't refresh: " + Failure(LlmErrorKind.CliTooOld, "", LlmFeature.Test, exception.Status.Version).Message; }
        catch (Exception exception)
        { LastRefreshError = "Couldn't refresh: " + (exception is LlmException failure ? failure.Message : ProbeFailure().Message); }
        return cachedModels ?? catalog.Models(id);
    }

    private void WriteDiagnostic(string message)
    {
        if (onDiagnostic is null) return;
        try { onDiagnostic(redactor.Redact(message)); }
        catch (Exception) { }
    }


    internal static string Toml(string value)
    {
        var builder = new StringBuilder("\"");
        foreach (var rune in value.EnumerateRunes())
            builder.Append(rune.Value switch
            {
                0x5c => "\\\\", 0x22 => "\\\"", 8 => "\\b", 9 => "\\t", 10 => "\\n", 12 => "\\f", 13 => "\\r",
                < 0x20 or 0x7f => "\\u" + rune.Value.ToString("X4", CultureInfo.InvariantCulture), _ => rune.ToString()
            });
        return builder.Append('"').ToString();
    }
    private sealed class Utf8KeyComparer : IComparer<byte[]>
    {
        internal static readonly Utf8KeyComparer Instance = new();
        public int Compare(byte[]? left, byte[]? right) => left.AsSpan().SequenceCompareTo(right);
    }
    private static string? Text(JsonNode? node) => node is JsonValue scalar && scalar.TryGetValue<string>(out var text) ? text : null;
    private static long? Count(JsonNode? node, string key) => node is JsonObject objectValue ? LlmOutput.CliInteger(objectValue[key]) : null;
    private static string FirstLine(string value) => value.Split('\n').Select(EditingAlgorithms.JsTrim).FirstOrDefault(line => line.Length != 0) ?? "The CLI exited without a result.";
    // JSONL model prose, IDs and usage are never timeout-classification evidence.
    private string TimeoutClassificationText(CliProcessTimeoutException timeout)
    {
        var messages = new List<string> { timeout.StandardError };
        if (id == ConnectorId.Codex)
        {
            foreach (var line in timeout.StandardOutput.Split('\n'))
            {
                var entry = LlmOutput.Envelope(line);
                var message = Text(entry?["type"]) switch
                {
                    "error" => Text(entry?["message"]), // Includes "Reconnecting..." and its reason.
                    "turn.failed" => Text((entry?["error"] as JsonObject)?["message"]),
                    _ => null
                };
                if (message is not null) messages.Add(message);
            }
        }
        return string.Join("\n", messages);
    }

    private LlmException ClassifyStderr(string stderr, string model, LlmFeature feature)
    {
        var first = FirstLine(stderr);
        var error = Classify(first, model, feature);
        if (error.Error.Kind == LlmErrorKind.CliFailed && stderr.Split('\n').Select(EditingAlgorithms.JsTrim).FirstOrDefault(NetworkFailure) is { } networkLine)
            return Classify(networkLine, model, feature);
        return error;
    }

    private LlmException Classify(string message, string model, LlmFeature feature, long? status = null)
    {
        bool Matches(string list) => (settings[list] as JsonArray ?? []).Any(marker => message.Contains(marker!.GetValue<string>(), StringComparison.OrdinalIgnoreCase));
        bool Contains(params string[] markers) => markers.Any(marker => message.Contains(marker, StringComparison.OrdinalIgnoreCase));
        if (Matches("authErrorMarkers") || id == ConnectorId.ClaudeCode && status is 401 or 403)
            return Failure(LlmErrorKind.CliSignedOut, model, feature, message);
        // A full disk or a Windows resource quota is not a usage limit.
        if (Contains("disk quota", "disc quota", "EDQUOT", "not enough quota"))
            return Failure(LlmErrorKind.CliFailed, model, feature, message);
        if (Contains("usage limit", "quota", "hit your limit"))
            return Failure(LlmErrorKind.PlanLimit, model, feature, message);
        if (id == ConnectorId.ClaudeCode && status == 429 || Contains("rate limit", "429", "too many requests", "try again in"))
            return Failure(LlmErrorKind.RateLimited, model, feature, message);
        if (Matches("limitMarkers")) return Failure(LlmErrorKind.PlanLimit, model, feature, message);
        if (id == ConnectorId.ClaudeCode)
        {
            var claudeKind = Matches("overloadMarkers") || status == 529 ? LlmErrorKind.Overloaded :
                message.Contains("prompt is too long", StringComparison.OrdinalIgnoreCase) ? LlmErrorKind.ContextTooLong :
                NetworkFailure(message) ? LlmErrorKind.CliNetworkUnreachable : LlmErrorKind.CliFailed;
            return Failure(claudeKind, model, feature, claudeKind == LlmErrorKind.CliNetworkUnreachable ? FirstLine(message) : message);
        }
        var kind = Matches("overloadMarkers") ? LlmErrorKind.Overloaded :
            Matches("modelErrorMarkers") ? LlmErrorKind.ModelNotFound :
            message.Contains("context", StringComparison.OrdinalIgnoreCase) && (message.Contains("length", StringComparison.OrdinalIgnoreCase) || message.Contains("window", StringComparison.OrdinalIgnoreCase)) ? LlmErrorKind.ContextTooLong :
            NetworkFailure(message) ? LlmErrorKind.CliNetworkUnreachable : LlmErrorKind.CliFailed;
        return Failure(kind, model, feature, kind == LlmErrorKind.CliNetworkUnreachable ? FirstLine(message) : message);
    }
    internal static readonly string[] DefaultNetworkErrorMarkers =
        ["ECONNREFUSED", "ENETUNREACH", "EHOSTUNREACH", "Connection refused", "connect ETIMEDOUT", "getaddrinfo ENOTFOUND", "fetch failed",
         "error sending request for url", "dns error", "failed to lookup address information",
         "No route to host", "Network is unreachable", "os error 61", "os error 65", "tcp connect error"];
    private bool NetworkFailure(string message) =>
        (settings["networkErrorMarkers"] is JsonArray configured ? Strings(configured) : DefaultNetworkErrorMarkers)
            .Any(marker => message.Contains(marker, StringComparison.OrdinalIgnoreCase));
    private LlmException Failure(LlmErrorKind kind, string model, LlmFeature feature, string? detail = null) => LlmErrors.Create(kind, Label, model, feature, detail: detail, redactor: redactor);
}

internal sealed class CliWorkspace : IDisposable
{
    private readonly Action<string>? onDiagnostic;
    private readonly string root;
    internal string Cwd { get; }
    internal string Io { get; }
    internal CliWorkspace(Action<string>? onDiagnostic)
    {
        this.onDiagnostic = onDiagnostic;
        root = Path.Combine(Path.GetTempPath(), "VoxClip", "cli", Guid.NewGuid().ToString("N"));
        Cwd = Path.Combine(root, "cwd"); Io = Path.Combine(root, "io");
        if (OperatingSystem.IsWindows()) { Directory.CreateDirectory(Cwd); Directory.CreateDirectory(Io); }
        else { Directory.CreateDirectory(root, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute); Directory.CreateDirectory(Cwd, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute); Directory.CreateDirectory(Io, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute); }
    }
    public void Dispose()
    {
        try { if (Directory.EnumerateFileSystemEntries(Cwd).Any()) Warn("warning cli-wrote-files"); Directory.Delete(root, true); }
        catch (IOException) { Warn("warning cli-temp-cleanup-failed"); }
        catch (UnauthorizedAccessException) { Warn("warning cli-temp-cleanup-failed"); }
    }
    private void Warn(string message)
    {
        try { onDiagnostic?.Invoke(message); }
        catch (Exception) { }
    }
}

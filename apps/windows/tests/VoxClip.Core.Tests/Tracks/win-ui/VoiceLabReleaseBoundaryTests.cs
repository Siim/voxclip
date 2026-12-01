#if WIN_UI_TESTS
using System.Diagnostics;
using System.Text;
using VoxClip.ReleaseBoundary;
using VoxClip.App.Services;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Logging;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.Speech;
using VoxClip.Core.Services.VoiceLab;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinUi;

public sealed class VoiceLabReleaseBoundaryTests
{
    private static string Root => Path.GetDirectoryName(SharedResources.ResolveRoot())!;
    private static string AppDirectory => Path.Combine(Root, "apps/windows/src/VoxClip.WinUI");
    private static string Source(string path) => File.ReadAllText(Path.Combine(AppDirectory, path));
    public static IEnumerable<object[]> Flags()
    {
        foreach (var enabled in new[] { false, true })
            foreach (var accepted in new[] { false, true })
                foreach (var internalBuild in new[] { false, true })
                    yield return [enabled, accepted, internalBuild];
    }
    private static bool Expected(bool enabled, bool accepted, bool internalBuild) =>
#if VOXCLIP_DEVELOPMENT
        enabled && (accepted || internalBuild);
#else
        enabled && accepted;
#endif

    [Theory]
    [MemberData(nameof(Flags))]
    public void EveryEntryUsesBothFlagsAndTheCorePredicate(bool enabled, bool accepted, bool internalBuild)
    {
        var available = Expected(enabled, accepted, internalBuild);
        Assert.Equal(available, VoiceLabBeta.IsAvailable(enabled, accepted, internalBuild));
        Assert.True(VoiceLabSettingsState.PaneVisible);
        foreach (var entry in Enum.GetValues<RewriteEntry>())
            foreach (var editable in new[] { false, true })
                foreach (var selected in new[] { false, true })
                    Assert.Equal(editable && selected && entry != RewriteEntry.InsertWords
                            ? RewriteEntryAction.OpenPassage : RewriteEntryAction.Unavailable,
                        RewriteEntryPolicy.Resolve(entry, enabled, accepted, editable, selected, true, internalBuild));
        Assert.Equal(Expected(enabled, accepted, RewriteEntryPolicy.InternalBuild), RewriteEntryPolicy.Available(enabled, accepted));
        Assert.Contains("Ctrl+R  Rewrite", KeyboardHelp.Text(enabled, accepted));
    }

    [Theory]
    [MemberData(nameof(Flags))]
    public async Task PaneKeyInventoryReadsOnlyWithTheGateOpenAndClearsOnClose(bool enabled, bool accepted, bool internalBuild)
    {
        var open = VoiceLabBeta.IsAvailable(enabled, accepted, internalBuild);
        var keys = new MemoryKeys();
        using var inventory = new VoiceLabKeyInventory(keys, () => open, CancellationToken.None);
        await inventory.RefreshAsync();
        var expectedReads = Expected(enabled, accepted, internalBuild) ? 3 : 0;
        Assert.Equal(expectedReads, keys.Reads);
        Assert.Equal(expectedReads, inventory.Rows.Count);
        open = false;
        await inventory.RefreshAsync();
        Assert.Empty(inventory.Rows);
        Assert.Equal(expectedReads, keys.Reads);
    }

    [Theory]
    [MemberData(nameof(Flags))]
    public async Task BetaNeverBypassesA8OrReadsAKeyDuringBlockedDiscovery(bool enabled, bool accepted, bool internalBuild)
    {
        var root = Path.Combine(Path.GetTempPath(), "voxclip-release-boundary-" + Guid.NewGuid().ToString("N"));
        var data = new DataLocations(root, Path.Combine(root, "settings.json"), Path.Combine(root, "models"),
            Path.Combine(root, "cache"), Path.Combine(root, "autosave"), Path.Combine(root, "keys"), Path.Combine(root, "logs"));
        var keys = new ForbiddenKeys();
        await using var log = new SilentLog();
        using var backend = new RewriteGenerationBackend(data, keys, log, VoiceLabPrices.Load(), ElevenLabsRegion.Default,
            "isolated-test", () => VoiceLabBeta.IsAvailable(enabled, accepted, internalBuild), action => { action(); return Task.CompletedTask; });
        Assert.False(VoiceSpeakerCheck.WindowsNativeParityVerified);
        Assert.False(VoiceSpeakerCheck.Unavailable.Available);
        if (Expected(enabled, accepted, internalBuild))
        {
            var error = await Assert.ThrowsAsync<VoiceConsentException>(() => backend.DiscoverAsync("en", CancellationToken.None));
            Assert.Equal(VoiceConsentError.SpeakerUnavailable, error.Kind);
        }
        else
        {
            var error = await Assert.ThrowsAsync<VoiceLabException>(() => backend.DiscoverAsync("en", CancellationToken.None));
            Assert.Equal(VoiceLabErrorKind.ConsentRequired, error.Kind);
        }
        Assert.Equal(0, keys.Reads);
        Assert.False(Directory.Exists(root));
    }

    /// <summary>voice-lab.md §8.5 "Timing recovery": Rewrite's take runs fall back to on-device timing from the installed, verified
    /// Whisper models (Core's <c>LocalTiming</c>), never a download, a prompt or a key read.</summary>
    [Fact]
    public async Task RewriteTakeRunsUseOnDeviceTimingFromTheInstalledWhisperModels()
    {
        var root = Path.Combine(Path.GetTempPath(), "voxclip-local-timing-" + Guid.NewGuid().ToString("N"));
        var data = new DataLocations(root, Path.Combine(root, "settings.json"), Path.Combine(root, "models"),
            Path.Combine(root, "cache"), Path.Combine(root, "autosave"), Path.Combine(root, "keys"), Path.Combine(root, "logs"));
        var keys = new ForbiddenKeys();
        await using var log = new SilentLog();
        VoxClip.Media.VoiceLab.VoiceLabLocalTiming timing = (_, _, _, _) => Task.FromResult<IReadOnlyList<VoiceLabWord>>([]);
        using (var backend = new RewriteGenerationBackend(data, keys, log, VoiceLabPrices.Load(), ElevenLabsRegion.Default,
            "isolated-test", () => false, action => { action(); return Task.CompletedTask; }, timing))
            Assert.Same(timing, backend.Runner.LocalTiming);
        Assert.Equal(0, keys.Reads);
        Assert.Contains("VoiceLabPrices.Load(), region, session.Project.Id, Current, OnUi, App.Services.LocalTiming);", Source("Pages/EditorPage.xaml.cs"));
        var services = Source("Services/AppServices.cs");
        Assert.Contains("VoiceLabLocalTimingSource.OnDevice(speech, InstalledWhisperModelsAsync,", services);
        Assert.Contains("(await Downloads.ListInstalledAsync(ct)).Where(model => model.Verified)", services);
    }

    [Fact]
    public void ShippingToggleIsOffByDefaultAndUsesMacCopyWithCancelDefault()
    {
        var settings = new VoxClip.Core.Services.Settings.AppSettings("voxclip-settings/1");
        Assert.NotEqual(true, settings.GetBool("voiceLab.enabled"));
        Assert.NotEqual(true, settings.GetBool("voiceLab.betaNoticeAccepted"));
        Assert.False(RewriteEntryPolicy.Available(settings.GetBool("voiceLab.enabled") == true, settings.GetBool("voiceLab.betaNoticeAccepted") == true));
        var pane = Source("Controls/VoiceLabSettingsPane.cs");
        Assert.Contains("Show Voice Lab (beta)", pane);
        Assert.Contains("enabled.IsOn = App.Services.VoiceLabEnabled", pane);
        Assert.Contains("enabledContent.Visibility = App.Services.VoiceLabEnabled", pane);
        Assert.Contains("() => App.Services.VoiceLabEnabled", pane);
        Assert.Equal("Voice Lab is optional. Import, cut, captions, clips and export work without it.", VoiceLabCopy.ToggleCaption);
        Assert.Contains("Ui.ConfirmAsync(root, \"Turn on Voice Lab?\"", Source("Controls/VoiceLabDialogs.cs"));
        Assert.Contains("CloseButtonText = \"Cancel\", DefaultButton = ContentDialogButton.Close", Source("Controls/Ui.cs"));
        Assert.Empty(VoiceLabSettingsState.TurnOn(false).WritesAfterNotice(false));
    }

    [Fact]
    public void RealEntriesAndPanelCheckTheGateBeforeAnyProviderOrKeyAccess()
    {
        var page = ReleaseSource(Source("Pages/EditorPage.xaml.cs"));
        Assert.Contains("RewriteCommand.Visibility = Visibility.Visible", page);
        Assert.Contains("RewriteCommand.IsEnabled = ShellJobAvailable(ShellJob.Rewrite)", page);
        Assert.Contains("RewriteCommand.IsEnabled = ShellEditable && ViewModel.HasTranscript", page);
        Assert.Contains("rewrite?.SettingsChanged(App.Services.VoiceLabEnabled)", page);
        Assert.Contains("connectorIsCurrent: () => App.Services.Get(\"llm.connector\", \"\") == connectorWireId", page);
        var opening = page[page.IndexOf("private async Task OpenRewriteAsync", StringComparison.Ordinal)..page.IndexOf("private static async Task RediscoverRewriteAsync", StringComparison.Ordinal)];
        Assert.DoesNotContain("if (!App.Services.VoiceLabEnabled", opening);
        Assert.Contains("if (App.Services.VoiceLabEnabled) ConfigureRewriteGeneration(session);", opening);
        Assert.Equal(3, opening.Split("if (!CurrentOpening()) return;", StringSplitOptions.None).Length - 1);
        Assert.Equal(1, opening.Split("ConfigureRewriteGeneration(", StringSplitOptions.None).Length - 1);
        Assert.DoesNotContain("TurnOnAsync", opening);
        Assert.DoesNotContain("ProviderCatalog.ConsentAsync", opening);
        Assert.Contains("session.ConfigureInlineConsent", Source("Controls/RewritePanel.cs"));
        var transcript = ReleaseSource(Source("Controls/TranscriptView.cs"));
        Assert.Contains("RewriteRequested is not null && model is { IsReadOnly: false, Busy: false, IsLeaving: false, HasSelection: true, IsStoryClip: false }", transcript);
        Assert.Contains("cut, RewriteRequested is not null, CanRewrite", transcript);
        Assert.DoesNotContain("Insert Words…", transcript);
        Assert.DoesNotContain("voiceLab.betaNoticeAccepted", transcript);
        Assert.Contains("KeyboardHelp.Text(", Source("MainWindow.xaml.cs"));
        Assert.Contains("RewriteEntryPolicy.Available", Source("Services/AppServices.cs"));
        var backend = ReleaseSource(Source("Services/RewriteGenerationBackend.cs"));
        Assert.True(backend.IndexOf("RequireCurrent(ct);", StringComparison.Ordinal) < backend.IndexOf("client.DiscoverModelsAsync", StringComparison.Ordinal));
        Assert.Contains("store.ActiveVoices()", backend);
        Assert.Contains("VoiceSpeakerCheck.Unavailable.ValidateAvailability()", backend);
        Assert.Contains("VoiceLabCopy.SpeakerUnavailable", Source("ViewModels/VoiceLabSession.cs"));
        Assert.Contains("speakerAvailable ?? (() => VoiceSpeakerCheck.Unavailable.Available)", Source("Services/VoiceStatementBackend.cs"));
    }

    [Fact]
    public void NativeReleaseHandoffCoversAllFlagPairsOnBothArchitectures()
    {
        var directory = Path.Combine(Root, "apps/windows/tests/VoxClip.Core.Tests/Tracks/win-ui");
        var walk = File.ReadAllText(Path.Combine(directory, "native-voicelab-walk.ps1"));
        var driver = File.ReadAllText(Path.Combine(directory, "verify-windows.sh"));
        Assert.DoesNotContain("Release exposes Voice Lab while disabled", walk);
        Assert.Contains("A closed Release gate exposes a pane action", walk);
        Assert.Contains("A closed Release gate must display the opt-in switch as off", walk);
        Assert.Contains("Release:win-arm64 Release:win-x64", driver);
        Assert.Contains("steps=\"release-off release-enabled-no-notice release-notice-only release-on release-smoke\"", driver);
        Assert.DoesNotContain("elif [ \"$rid\" = win-arm64 ]", driver);
        Assert.All(walk, character => Assert.InRange((int)character, 0, 127));
    }

    [Fact]
    public void ReleaseSourceContainsProductGenerationButNoDebugVoiceLabHarness()
    {
        // A fast name-marker scan of the Release-compiled App source. The guarantee is inventory-based: Windows CI inspects
        // the real shipping App for both RIDs (ReleaseAssemblyInspectionTests covers the checker itself).
        foreach (var relative in new[] { "ViewModels/RewriteGeneration.cs", "ViewModels/RewriteGeneration.Takes.cs", "Services/RewriteGenerationBackend.cs", "Controls/RewritePanel.Takes.cs" })
            Assert.Contains("namespace VoxClip.App", ReleaseSource(Source(relative)));
        var forbidden = new[] { "VOXCLIP_DEBUG_", "DebugRewrite", "DebugConsent", "DebugAvailableSpeaker", "DebugVoice", "DebugFit", "DebugValidateTakeRows", "VoiceLabNativeProbe", "ShellNativeProbe", "TimelineNativeProbe", "TranscriptNativeProbe", "RestartNativeProbe" };
        foreach (var path in Directory.EnumerateFiles(AppDirectory, "*.cs", SearchOption.AllDirectories)
                     .Where(path => !Path.GetRelativePath(AppDirectory, path).Split(Path.DirectorySeparatorChar).Any(part => part is "bin" or "obj")))
        {
            var compiled = ReleaseSource(File.ReadAllText(path));
            Assert.DoesNotMatch(@"\bDebug[A-Z]\w*\b", compiled);
            foreach (var marker in forbidden) Assert.DoesNotContain(marker, compiled, StringComparison.Ordinal);
        }
    }

    [Fact]
    public void ReleaseSourceNeverReadsUnsetVoiceLabSettingsAsOn()
    {
        var policy = ReleaseSource(Source("ViewModels/RewriteEntryPolicy.cs"));
        Assert.Contains("internal static bool InternalBuild => false;", policy);
        Assert.DoesNotContain("InternalBuild => true", policy);
        Assert.Contains("internal static bool DevelopmentDefaults(IReadOnlyList<string> arguments) => InternalBuild && !HarnessLaunch(arguments);", policy);
        Assert.Contains("new SettingsStore { UnsetDefaults = VoiceLabBeta.DevelopmentDefaults(RewriteEntryPolicy.DevelopmentDefaults(Program.Arguments)) }", ReleaseSource(Source("Services/AppServices.cs")));
        var beta = ReleaseSource(File.ReadAllText(Path.Combine(Root, "apps/windows/src/VoxClip.Core/Domain/VoiceLab/VoiceLabBeta.cs")));
        Assert.Contains("return enabled && betaNoticeAccepted;", beta);
        Assert.DoesNotContain("betaNoticeAccepted || internalBuild", beta);
        Assert.DoesNotContain("voiceLab.enabled", beta);
    }

    [Fact]
    public void ReleasePipelinesNeverPassTheDevelopmentBuildProperty()
    {
        var windows = Path.Combine(Root, "apps/windows");
        string[] text = [".ps1", ".psm1", ".sh", ".py", ".cs", ".json", ".md", ".yml", ".yaml", ".csproj", ".props", ".targets", ".cmd", ".bat"];
        bool Generated(string path) => Path.GetRelativePath(Root, path).Split(Path.DirectorySeparatorChar)
            .Any(part => part is "bin" or "obj" or ".artifacts" or ".cache" or "verification");
        var pipeline = Directory.EnumerateFiles(Path.Combine(windows, "build"), "*", SearchOption.AllDirectories)
            .Concat(Directory.EnumerateFiles(Path.Combine(Root, ".github"), "*", SearchOption.AllDirectories))
            .Concat(new[] { "verify-windows.sh", "build-windows.ps1" }.Select(name => Path.Combine(windows, "tests/VoxClip.Core.Tests/Tracks/win-ui", name)))
            .Where(path => !Generated(path) && text.Contains(Path.GetExtension(path), StringComparer.OrdinalIgnoreCase)).ToArray();
        foreach (var name in new[] { "vm-release.ps1", "release-windows.sh", "Release-Common.ps1", "ci.yml", "verify-windows.sh" })
            Assert.Contains(pipeline, path => Path.GetFileName(path) == name);
        foreach (var path in pipeline)
        {
            var content = File.ReadAllText(path);
            Assert.False(content.Contains("VoxClipDevelopmentBuild", StringComparison.OrdinalIgnoreCase), path);
            Assert.False(content.Contains("VOXCLIP_DEVELOPMENT", StringComparison.OrdinalIgnoreCase), path);
        }
        var definitions = Directory.EnumerateFiles(windows, "*", SearchOption.AllDirectories)
            .Where(path => !Generated(path) && Path.GetExtension(path) is ".csproj" or ".props" or ".targets")
            .Where(path => File.ReadAllText(path).Contains("VoxClipDevelopmentBuild", StringComparison.OrdinalIgnoreCase) ||
                File.ReadAllText(path).Contains("VOXCLIP_DEVELOPMENT", StringComparison.OrdinalIgnoreCase))
            .Select(path => Path.GetRelativePath(windows, path));
        Assert.Equal(new[] { "Directory.Build.targets" }, definitions);
    }

    [Theory]
    [InlineData("Release", null, false, false)]
    [InlineData("Release", null, true, false)]
    [InlineData("Release", "true", false, true)]
    [InlineData("Debug", null, false, true)]
    [InlineData("Debug", "false", false, false)]
    public async Task OnlyDebugOrAnExplicitPropertyDefinesTheDevelopmentConstant(string configuration, string? property, bool environment, bool expected)
    {
        string[] arguments = ["src/VoxClip.Core/VoxClip.Core.csproj", "-p:Configuration=" + configuration];
        if (property is not null) arguments = [.. arguments, "-p:VoxClipDevelopmentBuild=" + property];
        var constants = await DefineConstants(arguments, environment);
        Assert.Contains(configuration.ToUpperInvariant(), constants);
        Assert.Equal(expected, constants.Contains("VOXCLIP_DEVELOPMENT"));
    }

    [Theory]
    [InlineData("src/VoxClip.WinUI/VoxClip.App.csproj", "win-x64", "x64")]
    [InlineData("src/VoxClip.WinUI/VoxClip.App.csproj", "win-arm64", "ARM64")]
    [InlineData("src/VoxClip.Cli/VoxClip.Cli.csproj", "win-x64", null)]
    [InlineData("src/VoxClip.Cli/VoxClip.Cli.csproj", "win-arm64", null)]
    public async Task ReleasePublishOfTheShippedProjectsNeverDefinesTheDevelopmentConstant(string projectPath, string runtime, string? platform)
    {
        // vm-release.ps1 publishes each shipped project like this. dotnet publish passes -c, -r and --self-contained to MSBuild as the
        // properties below and sets _IsPublishing; EnableWindowsTargeting lets the App evaluate off Windows.
        var release = File.ReadAllText(Path.Combine(Root, "apps/windows/build/vm-release.ps1"));
        Assert.Contains($"'{projectPath.Replace('/', '\\')}'", release);
        Assert.Contains("@('publish', (Join-Path $windows $projectPath), '-c', 'Release', '-r', $rid, '--self-contained', ", release);
        Assert.Contains("$arguments += \"-p:Platform=$platform\"", release);
        string[] arguments = [projectPath, "-p:Configuration=Release", "-p:RuntimeIdentifier=" + runtime,
            "-p:_CommandLineDefinedRuntimeIdentifier=true", "-p:SelfContained=true", "-p:_CommandLineDefinedSelfContained=true",
            "-p:_IsPublishing=true", "-p:UseSharedCompilation=false", "-p:EnableWindowsTargeting=true"];
        if (platform is not null) arguments = [.. arguments, "-p:Platform=" + platform];
        foreach (var environment in new[] { false, true })
        {
            var constants = await DefineConstants(arguments, environment);
            Assert.Contains("RELEASE", constants);
            Assert.DoesNotContain("DEBUG", constants);
            Assert.DoesNotContain("VOXCLIP_DEVELOPMENT", constants);
        }
    }

    private static async Task<string[]> DefineConstants(IEnumerable<string> arguments, bool environment)
    {
        var host = Environment.GetEnvironmentVariable("DOTNET_HOST_PATH");
        var start = new ProcessStartInfo(string.IsNullOrEmpty(host) ? "dotnet" : host)
        {
            UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true, WorkingDirectory = Path.Combine(Root, "apps/windows")
        };
        foreach (var argument in new[] { "msbuild", "-nologo", "-nodeReuse:false", "-getProperty:DefineConstants" }.Concat(arguments))
            start.ArgumentList.Add(argument);
        start.Environment.Remove("VoxClipDevelopmentBuild");
        // MSBuild reads environment variables as properties; Directory.Build.targets ignores this one (by exact name off Windows).
        if (environment) start.Environment["VoxClipDevelopmentBuild"] = "true";
        start.Environment["DOTNET_CLI_TELEMETRY_OPTOUT"] = "1";
        start.Environment["MSBUILDDISABLENODEREUSE"] = "1";
        using var process = Process.Start(start)!;
        var output = process.StandardOutput.ReadToEndAsync(TestContext.Current.CancellationToken);
        var error = process.StandardError.ReadToEndAsync(TestContext.Current.CancellationToken);
        await process.WaitForExitAsync(TestContext.Current.CancellationToken);
        Assert.True(process.ExitCode == 0, await error + await output);
        return (await output).Trim().Split(';', StringSplitOptions.TrimEntries);
    }

#if !DEBUG
    [Fact]
    public void ShippingMediaHasNoSyntheticEnrollmentSpeaker()
    {
        var media = AssemblyInspector.Read(typeof(VoxClip.Media.VoiceLab.VoiceTrainingAudio).Assembly.Location, Root);
        foreach (var marker in new[] { "TestSpeaker", "SpeakerForTests", "VoxClip.Tests.Enrollment" })
            Assert.DoesNotContain(media.Entries, entry => entry.Key.Contains(marker, StringComparison.Ordinal));
    }

    [Fact]
    public void ReleaseSurrogateMatchesTheShippingAllowlistsExactly()
    {
        // Fast macOS precheck only: the typecheck surrogate (VoxClip.WinCheck.dll, UseWinUI=false), the Core and Media assemblies
        // beside it and the portable Release CLI must match the checked-in Release allowlists exactly. The guarantee is the
        // shipping inspection after each real Windows CI Release App build and RID-specific Release CLI build.
        var surrogate = Path.Combine(Root, ReleaseCheck.SurrogatePath);
        var cli = Path.Combine(Root, ReleaseCheck.CliPrecheckPath);
        Assert.True(File.Exists(surrogate), "The fast surrogate precheck is a mandatory UI build prerequisite; Windows CI separately inspects both shipping RIDs.");
        Assert.True(File.Exists(cli), "BuildReleaseAppForInspection builds the portable Release CLI for the precheck: " + cli);
        var output = new StringWriter();
        var error = new StringWriter();
        var code = ReleaseCheck.Precheck(surrogate, cli, Path.Combine(Root, ReleaseCheck.AllowlistDirectory), Root, null, output, error);
        Assert.True(code == 0, output + "\n" + error);
        Assert.Contains("Release boundary precheck (typecheck surrogate): 4 assemblies passed.", output.ToString());
        var app = AssemblyInspector.Read(surrogate, Root);
        Assert.Equal("Release", app.Identity.Configuration);
        Assert.True(app.Identity.Optimized);
        foreach (var product in new[] { "VoxClip.App.ViewModels.RewriteGeneration", "VoxClip.App.Services.RewriteGenerationBackend", "VoxClip.App.Controls.RewritePanel", "VoxClip.App.ViewModels.RewriteSession", "VoxClip.App.ViewModels.RewriteTakeAccess" })
            Assert.Contains("type " + product, app.AllowlistLines);
        Assert.Empty(app.Forbidden);
        foreach (var marker in new[] { "VOXCLIP_DEBUG_", "rewrite-r11-", "--voice-lab-probe", "--native-editor-probe", "fixtures:" })
            Assert.DoesNotContain(app.Entries, entry => entry.Key.StartsWith("literal ", StringComparison.Ordinal) && entry.Key.Contains(marker, StringComparison.Ordinal));
    }
#endif

    private static string ReleaseSource(string source)
    {
        var active = true;
        var branches = new Stack<(bool Parent, bool Condition)>();
        var result = new StringBuilder();
        foreach (var line in source.Split('\n'))
        {
            var directive = line.Trim();
            if (directive.StartsWith("#if ", StringComparison.Ordinal))
            {
                var condition = directive[4..].Split("||", StringSplitOptions.TrimEntries).Any(term => term switch
                {
                    "DEBUG" or "WIN_UI_TESTS" or "VOXCLIP_DEVELOPMENT" or "VOXCLIP_REWRITE_FIXTURE_RUNNER" => false,
                    "!DEBUG" or "!VOXCLIP_DEVELOPMENT" or "DISABLE_XAML_GENERATED_MAIN" => true,
                    _ => throw new InvalidOperationException("Unrecognized Release condition: " + term)
                });
                branches.Push((active, condition)); active &= condition;
            }
            else if (directive == "#else") active = branches.Peek().Parent && !branches.Peek().Condition;
            else if (directive == "#endif") active = branches.Pop().Parent;
            else if (active) result.AppendLine(line);
        }
        Assert.Empty(branches);
        return result.ToString();
    }
    private sealed class ForbiddenKeys : IKeyProvider
    {
        internal int Reads;
        public Task<string?> GetKeyAsync(string account, CancellationToken ct)
        { Reads++; throw new InvalidOperationException("A blocked Voice Lab path must not read keys."); }
    }
    private sealed class MemoryKeys : IKeyProvider
    {
        internal int Reads;
        public Task<string?> GetKeyAsync(string account, CancellationToken ct)
        { Reads++; return Task.FromResult<string?>(null); }
    }
    private sealed class SilentLog : ILog
    {
        public void RegisterSecret(string secret) => throw new InvalidOperationException("No keys are used.");
        public void Write(LogLevel level, string category, string message) { }
        public Task<IReadOnlyList<string>> ReadRecentAsync(int count, CancellationToken ct) => Task.FromResult<IReadOnlyList<string>>([]);
        public Task FlushAsync(CancellationToken ct) => Task.CompletedTask;
        public ValueTask DisposeAsync() => ValueTask.CompletedTask;
    }
}
#endif

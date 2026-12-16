using System.Reflection;
using System.Text.Json;
using Microsoft.UI.Xaml;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Captions;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Logging;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.Settings;
using VoxClip.Core.Services.Share;
using VoxClip.Core.Services.Media;
using VoxClip.Core.Services.Models;
using VoxClip.Core.Services.Speech;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Updates;
using VoxClip.Core.Services.VoiceLab;
using VoxClip.Core.Domain.Frames;
using VoxClip.Media.Frames;
using VoxClip.Media.Pipeline;
using VoxClip.Media.Speech;
using Microsoft.UI.Dispatching;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Domain.Clips;

namespace VoxClip.App.Services;

internal sealed class AppServices : IAsyncDisposable
{
    internal DataLocations Data { get; } = DataLocations.Resolve();
    internal ILog Log { get; }
    internal SecretStore Keys { get; }
    internal FalCleanupNotice FalCleanup { get; } = new();
    internal ProjectStore Projects { get; } = new();
    /// <summary>The user's settings file. A development build outside the harness reads an unset Voice Lab switch and beta notice as
    /// on and never saves that overlay; an explicit value wins (doc/spec/voice-lab.md §5).</summary>
    internal ISettingsStore SettingsStore { get; } = new SettingsStore { UnsetDefaults = VoiceLabBeta.DevelopmentDefaults(RewriteEntryPolicy.DevelopmentDefaults(Program.Arguments)) };
    internal AppSettings Settings => settingsWrites.Current;
    internal IMediaProbe Probe { get; } = new FfmpegMediaProbe();
    internal IAudioExtractor Audio { get; } = new FfmpegAudioExtractor();
    internal IExporter Exporter { get; } = new Exporter();
    internal ExportLedger ExportLedger { get; }
    private readonly ProjectSummaryFile summaryFile;
    private Task summaryWrite = Task.CompletedTask;
    internal ProjectSummaryStore ProjectSummaries { get; private set; } = new();

    internal void RecordSummary(ProjectSummary summary, bool opened)
    {
        if (!opened && ProjectSummaries.Projects.GetValueOrDefault(summary.ProjectId) == summary) return;
        var now = DateTimeOffset.UtcNow;
        void Change(ProjectSummaryStore store)
        {
            store.RecordSave(summary);
            if (opened) store.RecordOpen(summary, now);
        }
        Change(ProjectSummaries);
        summaryWrite = WriteAsync(summaryWrite);
        async Task WriteAsync(Task previous)
        {
            await previous;
            try { await summaryFile.UpdateAsync(Change, CancellationToken.None); }
            catch (Exception) { Log.Write(LogLevel.Warn, "project", "Could not save local project summary"); }
        }
    }
    internal IModelCatalog Models { get; } = new ModelCatalog();
    internal IModelDownloader Downloads { get; }
    internal ITranscriptionService Transcription { get; private set; } = null!;
    internal LocalRuntimeGuard LocalRuntime { get; } = new(LocalRuntimeFiles.ReadVersion);
    internal IClipFinder ClipFinder { get; private set; } = null!;
    internal IEncoderProbe Encoders { get; } = new EncoderProbe();
    private readonly Lazy<OnnxFrameFaces?> frameFaces = new(() => OnnxFrameFaces.Installed(), LazyThreadSafetyMode.ExecutionAndPublication);
    /// <summary>The face source (ADR-R48 Windows): the bundled models once they verify and the catalogue is enabled, else null, which
    /// is faces unavailable. Loaded on first use. W6 builds the frame analyzer from it and hides the rows that need faces when it is
    /// null.</summary>
    internal IFrameFaces? FrameFaces => frameFaces.Value;
    internal IUpdateChecker Updates { get; }
    /// <summary>Home and sidebar poster frames in each source's content-key cache entry (design §5.4.7).</summary>
    internal Thumbnails Thumbnails { get; }
    internal Waveform Waveform { get; }
    /// <summary>The data folder's cache entries (architecture §8.2), shared by extraction, editors and eviction.</summary>
    internal CacheIndex Cache { get; }
    /// <summary>The content keys in use in the cache, across every window: open projects, extraction, transcription and
    /// language detection, waveform reads and thumbnail posters (architecture §8.2).</summary>
    internal CacheKeyRegistry CacheKeys => Cache.Keys;
    /// <summary>Background eviction under the cache size limit, Clear cache and Clear everything (architecture §8.2).</summary>
    internal CacheUpkeep CacheUpkeep { get; }
    /// <summary>Caption cards for media with no frame (design §5.4); null when the caption resources are missing.</summary>
    internal CaptionCards? Cards { get; private set; }
    internal string? SharedRoot { get; private set; }
    /// <summary>shared/looks/clip-looks.json (looks spec §4.1); null when it is missing or broken, which the startup notice reports.</summary>
    internal ClipLookLibrary? Looks { get; private set; }
    internal string StartupNotice { get; private set; } = "";
    internal bool IsBusy => BusyOperations > 0;
    private int busyOperations;
    internal int BusyOperations { get => busyOperations; set { busyOperations = Math.Max(0, value); BusyChanged?.Invoke(this, EventArgs.Empty); } }
    internal event EventHandler? BusyChanged;
    internal static string Version => Assembly.GetEntryAssembly()?.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion.Split('+')[0] ?? "unknown";
    internal event EventHandler? SettingsChanged;
    internal event EventHandler? WorkspaceLayoutChanged;
    private readonly SettingsWriteQueue settingsWrites;
#if DEBUG
    internal SettingsWriteQueue DebugSettingsWrites => settingsWrites;
#endif
    private WhisperNetTranscriber? localSpeech;
    private readonly List<ElevenLabsTranscriber> cloudSpeechInstances = [];
    private VoiceLabSession? voiceLab;
    private CreateVoiceSession? voiceEnrollment;
#if DEBUG
    private DebugVoiceLabBackend? debugVoiceLab;
    internal int? DebugVoiceLabHttpCalls => debugVoiceLab?.HttpCalls;
#endif
    private readonly DispatcherQueue dispatcher = DispatcherQueue.GetForCurrentThread();
    internal bool VoiceLabEnabled => RewriteEntryPolicy.Available(Settings.GetBool("voiceLab.enabled") == true,
        Settings.GetBool("voiceLab.betaNoticeAccepted") == true);
    private RateCalibrations? rateCalibrations;
    /// <summary>Each voice's speaking-rate calibration across projects (ADR-R43), loaded in the background on first use. A harness launch
    /// (self-checks, probes, demo captures) keeps it in memory only: it never reads or writes the store.</summary>
    internal RateCalibrations RateCalibrations
    {
        get
        {
            if (rateCalibrations is not null) return rateCalibrations;
            rateCalibrations = new(RewriteEntryPolicy.HarnessLaunch(Program.Arguments) ? null : new VoxClip.Core.Services.VoiceLab.VoiceLabRateCalibrationStore(Data),
                message => Log.Write(LogLevel.Warn, "voice-lab", message));
            _ = rateCalibrations.LoadAsync();
            return rateCalibrations;
        }
    }
    internal VoiceLabSession VoiceLab
    {
        get
        {
            if (voiceLab is not null) return voiceLab;
            async Task Consent(CancellationToken ct)
            {
                Task? save = null;
                await OnUiAsync(() => save = SetAsync("voiceLab.providerConsent.elevenlabs", true, ct));
                await save!;
            }
            IVoiceLabBackend backend = new VoiceLabBackend(Data, Keys, Log, () => VoiceLabEnabled,
                () => ElevenLabsRegions.FromSettings(Settings, Log), Consent,
                learningProjects: () => VoiceLabSession.LearningProjects(Get<string[]>("general.recentProjects", []),
                    Get("export.folder", Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyVideos), "VoxClip"))),
                readProject: ReadVoiceLabProjectAsync,
                setRewriteVoice: async (recordId, ct) =>
                {
                    Task? save = null;
                    await OnUiAsync(() => save = SetAsync(VoiceRebuild.RewriteVoiceKey, recordId, ct));
                    await save!;
                },
                rewriteVoice: () => Settings.GetString(VoiceRebuild.RewriteVoiceKey),
                play: VoxClip.Media.Audio.PhraseCueOutput.PlayAsync,
                matchEachVideo: () => Settings.GetBool(VoicePerVideo.SettingKey),
                setMatchEachVideo: async (value, ct) =>
                {
                    Task? save = null;
                    await OnUiAsync(() => save = SetAsync(VoicePerVideo.SettingKey, value, ct));
                    await save!;
                },
                seedCalibration: (from, to) => RateCalibrations.Seed(from, to));
#if DEBUG
            var fixtures = Environment.GetEnvironmentVariable("VOXCLIP_DEBUG_VOICELAB");
            if (fixtures?.StartsWith("fixtures:", StringComparison.Ordinal) == true)
                backend = debugVoiceLab = DebugVoiceLabBackend.FromFixtures(fixtures[9..], () => VoiceLabEnabled, Consent);
#endif
            voiceLab = new(backend, OnUiAsync);
            return voiceLab;
        }
    }
    /// <summary>A project file and its resolved source media for Voice Lab's free local steps (learning, the rebuild); null when either
    /// can't be read.</summary>
    private async Task<VoiceLabProjectSource?> ReadVoiceLabProjectAsync(string path, CancellationToken ct)
    {
        try
        {
            var opened = await Projects.LoadAsync(path, ct).ConfigureAwait(false);
            return opened.ResolvedMediaPath is { } media ? new(opened.Project, media) : null;
        }
        catch (Exception error) when (error is not OperationCanceledException and not OutOfMemoryException) { return null; }
    }
    internal async Task<CreateVoiceSession> CreateVoiceEnrollmentAsync(CancellationToken ct)
    {
        async Task Consent(CancellationToken cancellation)
        {
            Task? save = null;
            await OnUiAsync(() => save = SetAsync("voiceLab.providerConsent.elevenlabs", true, cancellation));
            await save!;
        }
        var selectedRegion = ElevenLabsRegions.FromSettings(Settings, Log);
        Func<bool>? speaker = null;
        Func<VoiceConsentStatement, VoxClip.Core.Domain.Transcript.TranscriptionRequest, CancellationToken, Task<VoxClip.Core.Domain.Transcript.RawTranscript>>? scribe = null;
#if DEBUG
        var fixtures = Environment.GetEnvironmentVariable("VOXCLIP_DEBUG_VOICELAB");
        if (fixtures?.StartsWith("fixtures:", StringComparison.Ordinal) == true)
        {
            speaker = () => DebugAvailableSpeakerCheck.Available;
            var fake = new DebugConsentScribe(fixtures[9..]);
            scribe = async (statement, request, cancellation) =>
            {
                var result = await fake.TranscribeAsync(statement, request, cancellation);
                Directory.CreateDirectory(Data.Cache);
                await File.WriteAllTextAsync(Path.Combine(Data.Cache, "consent-scribe-result.json"),
                    System.Text.Json.JsonSerializer.Serialize(new { fixture = "consent-scribe.json", calls = fake.Calls, httpCalls = 0 }), cancellation);
                return result;
            };
        }
#endif
        var backend = await Task.Run(() => new VoiceStatementBackend(Data, Keys, Log, selectedRegion,
            () => VoiceLabEnabled, () => VoiceLab.PlanMessage, Consent, speakerAvailable: speaker, transcribe: scribe), ct);
        if (ct.IsCancellationRequested) { backend.Dispose(); ct.ThrowIfCancellationRequested(); }
        IVoiceStatementBackend selected = backend;
#if DEBUG
        if (fixtures?.StartsWith("fixtures:", StringComparison.Ordinal) == true && debugVoiceLab is not null)
            selected = new DebugVoiceCreationBackend(backend, debugVoiceLab, Data, fixtures[9..]);
#endif
        return voiceEnrollment = new(selected, new VoiceStatementCapture(new VoxClip.Media.Audio.VoiceMicrophoneRecorder(Log)), OnUiAsync);
    }
#if DEBUG
    internal string? DebugMicrophoneSettingsUri { get; set; }
#endif
    private Task OnUiAsync(Action action)
    {
        if (dispatcher.HasThreadAccess) { action(); return Task.CompletedTask; }
        var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        if (!dispatcher.TryEnqueue(() =>
        {
            try { action(); completion.SetResult(); }
            catch (Exception exception) { completion.SetException(exception); }
        })) completion.SetException(new InvalidOperationException("The UI dispatcher is closed."));
        return completion.Task;
    }

    internal AppServices()
    {
        Log = StartupDiagnostics.Log;
        settingsWrites = new(SettingsStore);
        settingsWrites.Changed += key =>
        {
            if (key == "transcription.elevenlabs.region" && localSpeech is not null) ConfigureCloudSpeech();
            // Window layout (ui.*, such as the splitter's width) changes nothing the listeners show.
            if (key == WorkspaceLayouts.SettingKey) WorkspaceLayoutChanged?.Invoke(this, EventArgs.Empty);
            if (key is ProjectGroups.Key or ProjectGroups.ImportsKey || key.StartsWith("ui.explorer.", StringComparison.Ordinal) || !key.StartsWith("ui.", StringComparison.Ordinal)) SettingsChanged?.Invoke(this, EventArgs.Empty);
            if (key is "voiceLab.enabled" or "voiceLab.betaNoticeAccepted")
                _ = VoiceLab.RefreshEnabledStateAsync();
        };
        Keys = new(Data.Secrets, Log);
        Downloads = new ModelStore(Models, Data.Root);
        Updates = new UpdateChecker(new VelopackUpdates(this));
        Thumbnails = new(Data.Cache, message => Log.Write(LogLevel.Warn, "thumbnails", message));
        Waveform = new(Audio, Data.Cache);
        Cache = new(Data.Cache);
        CacheUpkeep = new(new CacheEvictionScheduler(Cache, () => CacheUpkeep.LimitBytes(Settings), message => Log.Write(LogLevel.Warn, "cache", message)),
            () => Settings);
        // A lower cache limit is enforced at once (architecture §8.2).
        settingsWrites.Changed += key => CacheUpkeep.SettingChanged(key);
        ExportLedger = new(Path.Combine(Data.Root, "exports.json"));
        summaryFile = new(Data.Root);
    }

    internal async Task InitializeAsync(CancellationToken ct)
    {
        try { ProjectSummaries = await summaryFile.LoadAsync(ct); }
        catch (IOException) { Log.Write(LogLevel.Warn, "project", "Could not load local project summaries"); }
        catch (UnauthorizedAccessException) { Log.Write(LogLevel.Warn, "project", "Cannot access local project summaries"); }
        try { await ExportLedger.LoadAsync(ct); }
        catch (Exception exception) { StartupNotice = UiError.Message(exception, "Export history"); }
        // Share-text rules load now, so an invalid shared/data/share-text.json fails at launch, not in the Export dialog.
        try { SharedRoot = SharedResources.ResolveRoot(); SharePostText.Preflight(); }
        catch (Exception exception) { StartupNotice = UiError.Message(exception, "Startup"); }
        if (SharedRoot is not null) Cards = new(SharedRoot);
        try { Looks = SharedRoot is null ? null : ClipLookLibrary.Load(SharedRoot); }
        catch (Exception exception) { StartupNotice = UiError.Message(exception, "Looks"); }
        try { settingsWrites.Initialize(await SettingsStore.LoadAsync(ct)); }
        catch (Exception exception) { StartupNotice = UiError.Message(exception, "Settings"); }
        // The cache size limit is kept in the background, first 30 s after launch (architecture §8.2).
        CacheUpkeep.Started();
        localSpeech = new WhisperNetTranscriber(Models, Downloads, Data.Root, Log);
        ConfigureCloudSpeech();
        ClipFinder = new ClipFinder(new LlmCatalog(), Keys, new Redactor(), id => Connector(id));
        await Task.Run(() => VoiceLabBackend.ReconcileLocalStatements(Data), ct);
        await VoiceLab.ReconcileStartupAsync();
        // Every project's take journal keeps its unused takes 60 days, opened or not (Mac VoiceLabAssetRetention at launch).
        await Task.Run(() =>
        {
            var paidRoot = Path.Combine(Data.Root, "VoiceLab");
            var now = DateTimeOffset.UtcNow;
            VoxClip.Media.VoiceLab.VoiceLabTakeJournalSettlement.SweepStale(paidRoot, now);
            SavedRewriteProposalStore.SweepStale(paidRoot, now);
        }, ct);
    }

    internal LlmConnector Connector(ConnectorId id)
    {
        var wireId = id switch { ConnectorId.OpenAI => "openai", ConnectorId.LmStudio => "lmstudio", ConnectorId.ClaudeCode => "claude-code", _ => id.ToString().ToLowerInvariant() };
        return new(id, Keys, new LlmCatalog(), new Redactor(),
            Get("llm.baseUrl." + wireId, ""), Get("llm.cliPath." + wireId, ""));
    }

    /// <summary>On-device word timing for a take's own audio (voice-lab.md §8.5 "Timing recovery", Mac <c>VoiceLabLocalTiming</c>):
    /// the installed, verified Whisper models only, never a download or a prompt. Null before local speech is ready.
    /// Windows.Media.SpeechRecognition gives no word timings, so it is not a source.</summary>
    internal VoxClip.Media.VoiceLab.VoiceLabLocalTiming? LocalTiming => localSpeech is { } speech
        ? VoxClip.Media.VoiceLab.VoiceLabLocalTimingSource.OnDevice(speech, InstalledWhisperModelsAsync, Path.Combine(Data.Root, "VoiceLabScratch", "timing"))
        : null;
    /// <summary>Say it myself's on-device recognizer: the installed, verified Whisper models. Null before local speech is ready.</summary>
    internal VoxClip.Media.VoiceLab.IMicrophoneTakeTranscriber? TakeTranscriber => localSpeech is { } speech
        ? new VoxClip.Media.VoiceLab.OnDeviceTakeTranscriber(speech, InstalledWhisperModelsAsync, Path.Combine(Data.Root, "VoiceLabScratch", "heard"))
        : null;
    /// <summary>The verified installed transcription models, by id.</summary>
    internal async Task<IReadOnlyList<string>> InstalledWhisperModelsAsync(CancellationToken ct) =>
        (await Downloads.ListInstalledAsync(ct)).Where(model => model.Verified).Select(model => model.Id).ToArray();

    internal IModelDownloader Installer(Func<TranscriptionModel, IReadOnlyList<TranscriptionModel>, CancellationToken, Task<bool>> confirm) =>
        new ModelStore(Models, Data.Root, confirmDownload: confirm);

    /// <summary>Raised on the UI thread after a model is installed or removed, so open model lists (the Transcribe dialog) follow.</summary>
    internal event EventHandler? ModelsChanged;
    internal void NotifyModelsChanged() => ModelsChanged?.Invoke(this, EventArgs.Empty);

    /// <summary>Detect the spoken language with an installed multilingual model before routing; transcription §9.8 and §11.2.</summary>
    internal async Task<(string Language, double Probability)> DetectLanguageAsync(VoxClip.Core.Domain.Transcript.TranscriptionRequest request, CancellationToken ct)
    {
        var speech = localSpeech ?? throw new InvalidOperationException("Local transcription is not ready.");
        // Detection reads the source's cache entry, so eviction leaves it alone meanwhile (architecture §8.2).
        using var lease = await CacheKeys.LeaseAsync(request.ContentKey, ct);
        return await speech.DetectLanguageAsync(request, ct);
    }

    internal T Get<T>(string key, T fallback)
    {
        if (!Settings.Values.TryGetValue(key, out var value)) return fallback;
        try { return value.Deserialize<T>() ?? fallback; }
        catch (JsonException) { return fallback; }
    }

    internal Task SetAsync<T>(string key, T value, CancellationToken ct = default) => settingsWrites.SetAsync(key, value, ct);
    internal Task EditShelfAsync(Func<AppSettings, AppSettings> edit, CancellationToken ct) => settingsWrites.EditAsync(ProjectGroups.Key, edit, ct);

    /// <summary>Settings → General → "Show transcript words on placeholders" (design §5.4.2), from the Core settings with
    /// their schema default.</summary>
    internal bool ShowPlaceholderWords => Settings.GetBool("general.showPlaceholderWords") ?? true;

    internal void FreezeSettings() => settingsWrites.Freeze();
    internal Task DrainSettingsAsync(CancellationToken ct) => settingsWrites.DrainAsync(ct);
    internal Task FlushSettingsAsync(CancellationToken ct) => settingsWrites.FlushAsync(ct);
    internal void ResumeSettings() => settingsWrites.Resume();

    internal void ApplyTheme(FrameworkElement root) => root.RequestedTheme = Get("general.appearance", "system") switch
    {
        "light" => ElementTheme.Light, "dark" => ElementTheme.Dark, _ => ElementTheme.Default
    };

    private void ConfigureCloudSpeech()
    {
        var cloudSpeech = ElevenLabsTranscriber.FromSettings(Keys, Settings, Log, Models as ModelCatalog);
        cloudSpeechInstances.Add(cloudSpeech);
        Transcription = new TranscriptionService([localSpeech!, cloudSpeech], Models, Data.Root);
    }

    internal Task<IReadOnlyList<CaptionStyle>> ReadStylesAsync(CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        if (SharedRoot is null) return Task.FromResult<IReadOnlyList<CaptionStyle>>([]);
        return Task.FromResult(CaptionStyleLibrary.Load(SharedRoot).Styles);
    }

    internal RecentOpenHistory ReadRecentOpenHistory() =>
        RecentOpenHistory.Parse(Settings.Values.TryGetValue(RecentOpenHistory.SettingsKey, out var value) ? value : null);

    internal DateTimeOffset? LastOpenedAt(string path) => ReadRecentOpenHistory().OpenedAt(path);

    internal async Task RememberAsync(string path, CancellationToken ct)
    {
        var recent = Get<string[]>("general.recentProjects", []);
        await SetAsync("general.recentProjects", new[] { path }.Concat(recent.Where(item => !item.Equals(path, StringComparison.OrdinalIgnoreCase))).Take(20).ToArray(), ct);
    }

    internal async Task RememberOpenedAsync(string path, CancellationToken ct)
    {
        await RememberAsync(path, ct);
        var history = ReadRecentOpenHistory();
        history.Record(path, DateTimeOffset.UtcNow);
        await SetAsync(RecentOpenHistory.SettingsKey, history.Serialize(), ct);
    }

    internal async Task ForgetRecentOpenedAtAsync(string path, CancellationToken ct = default)
    {
        var history = ReadRecentOpenHistory();
        history.Remove(path);
        await SetAsync(RecentOpenHistory.SettingsKey, history.Serialize(), ct);
    }

    public async ValueTask DisposeAsync()
    {
        await summaryWrite;
        summaryFile.Dispose();
        if (voiceEnrollment is not null) await voiceEnrollment.DisposeAsync();
        voiceLab?.Dispose();
        try { await SettingsStore.FlushAsync(CancellationToken.None); }
        catch (Exception) { Log.Write(LogLevel.Warn, "settings", "flush failed"); }
        if (localSpeech is not null) await localSpeech.DisposeAsync();
        if (frameFaces.IsValueCreated) frameFaces.Value?.Dispose();
        foreach (var instance in cloudSpeechInstances) instance.Dispose();
        await Log.DisposeAsync();
    }
}

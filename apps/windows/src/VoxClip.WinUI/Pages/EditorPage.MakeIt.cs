using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using VoxClip.App.Controls;
using VoxClip.App.Services;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Frames;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Music;
using VoxClip.Core.Services.Settings;
using VoxClip.Core.Services.VoiceLab;
using VoxClip.Media.Frames;
using VoxClip.Media.Pipeline;

namespace VoxClip.App.Pages;

/// <summary>✦ Make it postable's live services and its panel (design §6.7): the planner through the chosen AI (a first or billed send
/// asks inline in the panel, as Find clips does), the voice through Rewrite's own session (<see cref="MakeItRewriteDriver"/>), and a
/// one-click export in the clip style's shapes.</summary>
public sealed partial class EditorPage
{
    private MakeItPanel? makeItPanel;
    /// <summary>A voiced rewrite's session with paid takes the driver could not use: Change on its row shows it in Rewrite.</summary>
    private readonly Dictionary<(int First, int Last), RewriteSession> makeItSessions = [];

    private void InitializeMakeIt()
    {
        var root = App.Services.SharedRoot;
        RewriteToneCatalog? tones = null;
        VoiceLabPriceCatalog? prices = null;
        if (root is not null)
        {
            try { tones = RewriteToneCatalog.Load(root); } catch (Exception exception) when (exception is IOException or VoxClipException) { }
            try { prices = VoiceLabPrices.Load(root); } catch (VoxClipException) { }
        }
        // The picture (ADR-R48) only where this PC can measure faces: without the face models there is no pass, no picture row and
        // no send line, and plans go as text only.
        var faces = App.Services.FrameFaces;
        ViewModel.MakeIt.Services = new MakeItServices(MakeItPlanAsync, MakeItVoiceAsync, MakeItVoiceAvailable, MakeItExportAsync, ShareHelpers.Copy)
        {
            SharedRoot = root, Prices = prices, Tones = tones, Assets = PlanAssets(root), Looks = App.Services.Looks, PictureTab = true,
            FindStory = count => FindClips.MakeStoryPostable(count, Commands),
            SavedTones = MyRewriteTones.Decode(App.Services.Settings.Values.TryGetValue(RewriteToneCatalog.SettingsKey, out var saved) ? saved : null),
            FramePass = faces is null ? null : project => MakeItFramePass(faces, project)
        };
        ViewModel.CaptionStyleNames = id => captions?.Styles.FirstOrDefault(style => style.Id == id)?.Name;
        ViewModel.MakeItShown += (_, _) => ShowMakeItPanel();
        ViewModel.MakeItPlayRequested += (_, time) => _ = RunAsync(() => PlayMakeItAsync(time), "Preview");
        ViewModel.MakeItChangeRequested += (_, change) => MakeItChange(change.Run, change.Row);
        ViewModel.MakeItChanged += (_, _) => DispatcherQueue.TryEnqueue(UpdateMakeItCommand);
        InitializeClaudeMode();
        InitializeRewriteTones();
        ViewModel.EffectPrices = prices;
        ViewModel.EffectAssets = ViewModel.MakeIt.Services?.Assets;
        ViewModel.EffectVision = new WindowsAskClaudeVision(() => !demo && media is { Video: not null } info && MediaPath is { } path ? (path, info.Video.RotationDegrees, info.OrientedSize) : null);
        InitializeMusic();
    }

    private PlanAssetServices PlanAssets(string? shared)
    {
        ClipIllustrationQuote? quote = null;
        if (shared is not null)
            try { quote = ClipIllustrationQuote.Load(shared); }
            catch (Exception exception) when (exception is IOException or InvalidDataException or System.Text.Json.JsonException) { }
        var root = App.Services.Data.Root;
        var client = new ClipPlanAssets(new HttpClientMusicHttp(TimeSpan.FromMinutes(2)));
        return new(quote?.UsdPerImage, ct => App.Services.Keys.GetKeyAsync("fal-api-key", ct),
            (asset, project) => quote is null ? null : client.SavedIllustration(asset, project, root, quote),
            (asset, project, ct) => client.SoundAsync(asset, project, root, ct),
            (asset, project, key, accepted, ct) => client.IllustrationAsync(asset, project, root, quote!, key, ct, () => OnUi(accepted)));
    }

    /// <summary>"✦ Claude does it all" (design §6.7): the remembered choice in Settings, Find Clips started by Claude when it needs
    /// no approval, and the run once the find task has ended.</summary>
    private void InitializeClaudeMode()
    {
        ViewModel.ClaudeMode.Services = new ClaudeModeServices(
            () => App.Services.Settings.GetClipsAutopilot(),
            async value =>
            {
                await App.Services.SetAsync(ClipsMode.CountKey, value.Count);
                await App.Services.SetAsync(ClipsMode.CapKey, value.CapUsd);
                if (value.Mode is { } mode) await App.Services.SetAsync(ClipsMode.Key, mode);
            },
            () => FindClips.Running is not null,
            () => FindClips.FailureText ?? FindClips.NoneFound,
            FindClips.FindIfFreeAsync,
            blocker =>
            {
                if (blocker is ClaudeModeBlocker.SetUp or ClaudeModeBlocker.AiSettings) App.OpenSettings(SettingsSections.ProvidersAndKeys);
                else if (blocker is ClaudeModeBlocker.ThinTranscript) _ = PromptTranscriptionAsync();
                else _ = RunAsync(() => FindClips.ShowAsync(Commands, claudeStory: true), "Find clips");
            })
        {
            FindErrorKind = () => FindClips.FailureKind,
            FindNeedsApproval = () => FindClips.NeedsApproval,
            Log = line => App.Services.Log.Write(Core.Services.Logging.LogLevel.Info, "claude-mode", line)
        };
        FindClips.Started += (_, find) => ViewModel.ClaudeModeFindStarted(find);
        ViewModel.Transcribed += (_, _) => DispatcherQueue.TryEnqueue(() => _ = ViewModel.ClaudeModeContinueAsync());
        // A video just transcribed teaches each active voice in its language, quietly and on this PC (ADR-R41); nothing where the speaker
        // check isn't ready.
        ViewModel.Transcribed += (_, _) => DispatcherQueue.TryEnqueue(() =>
        {
            if (App.Services.VoiceLabEnabled && !demo && media?.Path is { Length: > 0 } path) _ = App.Services.VoiceLab.LearnFromTranscribedAsync(ViewModel.Project, path);
        });
    }

    /// <summary>The clip bar's verb: "✦ Make it postable · up to $x" on the open clip, or "✦ Review" once its run has finished.</summary>
    private void UpdateMakeItCommand()
    {
        var active = ViewModel.State?.ActiveClipId;
        var finished = active is not null && ViewModel.MakeIt.Run(active) is { Running: false };
        MakeItCommand.Label = finished ? "✦ Review" : active is null ? "✦ Make it postable" : ViewModel.MakeItTitle(active);
        MakeItCommand.IsEnabled = ShellReady && active is not null && (finished || ViewModel.CanMakeItPostable(active));
        var reason = active is not null && !finished ? ViewModel.MakeItRecordingReason(active) : null;
        ToolTipService.SetToolTip(MakeItCommand, reason ?? MakeItCommand.Label);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetHelpText(MakeItCommand, reason ?? "");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(MakeItCommand, MakeItCommand.Label);
    }

    /// <summary>The clip bar's verb: the review of a finished run, else a new run on the open clip.</summary>
    private void OpenMakeItFromClipBar()
    {
        if (ViewModel.State?.ActiveClipId is not { } active) return;
        if (ViewModel.MakeIt.Run(active) is { Running: false })
        {
            ViewModel.MakeIt.ShownClipId = active;
            ShowMakeItPanel(reveal: true);
            return;
        }
        MakeItPostable(active);
    }

    /// <summary>The row ✦, its menu, the clip bar and the palette: starts the run on <paramref name="clipId"/>.</summary>
    internal bool MakeItPostable(string clipId)
    {
        if (!ShellReady || !ViewModel.MakeItPostable(clipId)) return false;
        Tabs.PinActive();
        return true;
    }

    /// <summary>"✦ Make top 3 postable" under Suggested.</summary>
    internal bool MakeTopPostable() => ShellReady && ViewModel.MakeTopPostable();

    private void ShowMakeItPanel(bool reveal = false)
    {
        if (makeItPanel is null)
        {
            var panel = new MakeItPanel(ViewModel);
            panel.Dismissed += (_, _) => { if (ReferenceEquals(makeItPanel, panel)) makeItPanel = null; };
            if (!Controls.RightColumn.TryShow(ViewModel, panel)) return;
            makeItPanel = panel;
        }
        else if (!reveal) return;
        SetViewerVisible(true);
        SizeStage();
        if (reveal)
        {
            makeItPanel.RefreshReview();
            Controls.RightColumn.RevealJob(ViewModel, makeItPanel);
        }
    }

    private async Task PlayMakeItAsync(double time)
    {
        if (preview is not { } engine || ViewModel.IsReadOnly || RecordingPlaybackHold is not null) return;
        await SourceTransportAsync(token => PlaybackToggle.PlayWhenReadyAsync(
            () => ReferenceEquals(preview, engine) && !ViewModel.IsReadOnly && RecordingPlaybackHold is null,
            () => { ViewModel.SourceTime = time; return SeekSourceCoreAsync(time, token); },
            () => engine.PlayAsync(token)));
    }

    /// <summary>Change on a row the page owns: the captions panel, Rename, or Rewrite on the phrase's words.</summary>
    private void MakeItChange(MakeItRun run, MakeItRow row)
    {
        switch (row.Change)
        {
            case ViewModels.MakeItChange.Captions: makeItPanel?.RequestClose(); ShowCaptions(); break;
            // Music sits under Captions; Change searches again with the plan's mood.
            case ViewModels.MakeItChange.Music:
                makeItPanel?.RequestClose(); ShowCaptions();
                if (run.Plan?.PickedMusic is { } picked) _ = ViewModel.Music.SuggestAsync(VoxClip.Core.Domain.Music.MusicBrief.From(picked));
                break;
            case ViewModels.MakeItChange.Rename: _ = owner.RenameClipFromPageAsync(run.ClipId); break;
            case ViewModels.MakeItChange.Phrase when row.Words is { } words:
                makeItPanel?.RequestClose();
                if (makeItSessions.Remove(words, out var kept) && kept.IsOpen) { ShowRewriteSession(kept, null); break; }
                ViewModel.Select(words.First);
                ViewModel.Select(words.Last, extend: true);
                // Rewrite opens on the phrase with Claude's planned words as its reply, ready to voice (nothing is sent to the AI).
                _ = RunAsync(async () =>
                {
                    await OpenShellJobAsync(ShellJob.Rewrite);
                    if (row.Planned is { } planned && rewrite is { IsOpen: true } open) open.Edit(planned);
                }, "Rewrite");
                break;
        }
    }

    // MARK: Live services

    private bool MakeItVoiceAvailable() => !demo && App.Services.VoiceLabEnabled && VoiceSpeakerCheck.WindowsNativeParityVerified;

    /// <summary>The whole video's frame pass on this PC (ADR-R48): the bundled face models, Windows OCR for text and screens, the shipped
    /// FFmpeg, cached under the video's content key. Null for a demo, a video that isn't found, audio only or a transcript without words.</summary>
    private VideoFramePass? MakeItFramePass(IFrameFaces faces, Project project)
    {
        if (demo || MediaPath is not { Length: > 0 } path || project.Media.Source.Video is null ||
            project.Transcript?.Words is not { } words || !words.Any(word => word.Kind == WordKind.Word)) return null;
        frameText ??= new WindowsFrameText();
        var clock = ProjectClock.Build(project);
        var recordings = clock.Regions.Count > 1 ? new RecordingFrameDecoder(project, clock, App.Services.Projects, owner.ProjectPath ?? path) : null;
        IFrameDecoding decoder = (IFrameDecoding?)recordings ?? (ViewModel.ImportPreviewFor(project) is { } preview
            ? new ImportPreviewDecoder(preview.Path) : new FfmpegFrameDecoder());
        var analyzer = new FrameAnalyzer(faces, FrameAnalyzer.ScreensWith(frameText), decoder, new FrameAnalysisCache(),
            App.Services.Looks?.Measure);
        return new VideoFramePass(analyzer, path, recordings?.ContentKey ?? project.Media.Source.ContentKey, recordings is null ? words : clock.Words,
            line => App.Services.Log.Write(Core.Services.Logging.LogLevel.Info, "frames", line), clock);
    }

    private sealed class ImportPreviewDecoder(string previewPath) : IFrameDecoding
    {
        public IFrameReader Open(string source, int maximumEdge, double tolerance, CancellationToken ct) => new Reader(source, previewPath, maximumEdge, tolerance);

        private sealed class Reader(string source, string preview, int edge, double tolerance) : IFrameReader
        {
            private readonly FfmpegFrameDecoder decoder = new();
            private IFrameReader? sidecar;
            private IFrameReader? original;
            private bool useSidecar = true;

            public DecodedFrame Read(double time, CancellationToken ct)
            {
                if (useSidecar)
                {
                    try { return (sidecar ??= decoder.Open(preview, edge, tolerance, ct)).Read(time, ct); }
                    catch (Exception error) when (error is VoxClipException or IOException or UnauthorizedAccessException)
                    {
                        sidecar?.Dispose();
                        sidecar = null;
                        useSidecar = false;
                    }
                }
                return (original ??= decoder.Open(source, edge, tolerance, ct)).Read(time, ct);
            }

            public void Dispose() { sidecar?.Dispose(); original?.Dispose(); }
        }
    }

    /// <summary>One OCR engine for every pass this page starts; it serialises its own recognitions.</summary>
    private WindowsFrameText? frameText;

    /// <summary>Who the frames go to: the AI's name, whether its connector takes images, and who pays (a CLI on the creator's plan, an API
    /// key, or a local server).</summary>
    private static MakeItFrameAi FrameAi(ProviderEntry chosen, LlmConnector connector, VoiceLabCostPresentationKind billing)
    {
        var name = chosen.Id switch
        {
            ConnectorId.ClaudeCode or ConnectorId.Anthropic => "Claude",
            ConnectorId.Codex or ConnectorId.OpenAI => "ChatGPT",
            ConnectorId.Gemini => "Gemini",
            ConnectorId.Xai => "Grok",
            _ => chosen.ShortName
        };
        MakeItFrameBilling who = billing == VoiceLabCostPresentationKind.Confirm ? new MakeItFrameBilling.Key()
            : chosen.Cli ? new MakeItFrameBilling.Plan(chosen.Id == ConnectorId.ClaudeCode ? "Claude" : "ChatGPT") : new MakeItFrameBilling.Free();
        return new(name, connector.SupportsImages, who);
    }

    private async Task<ClipAutopilotSeries> MakeItPlanAsync(ClipAutopilotRequest request, IProgress<ClipAutopilotProgress> progress, MakeItFrameSources? frames,
        CancellationToken ct)
    {
        if (App.Services.SharedRoot is not { } root) throw new VoxClipException(VoxClipErrorCode.SharedResourcesMissing, "VoxClip is missing some of its files. Reinstall VoxClip.");
        var selected = App.Services.Get("llm.connector", "");
        var chosen = selected.Length == 0 ? null : ClipCallouts.Chosen(selected, await ProviderCatalog.ReadAsync(ct), item => item.WireId);
        if (chosen is null) throw new InvalidOperationException("Choose an AI in Settings first. Nothing was sent.");
        var connector = App.Services.Connector(chosen.Id);
        var status = await ProviderCatalog.ProbeAsync(chosen, connector, ct);
        if (status is not ConnectorStatus.Ready) throw new InvalidOperationException(ProviderCatalog.Status(status));
        using var lease = ViewModel.LlmRuns.TryAcquire() ?? throw new InvalidOperationException("Another AI request on this project is still running. Try again when it finishes.");
        if (!await ApproveMakeItSendAsync(chosen, connector, request, ct)) throw new OperationCanceledException(ct);
        var model = App.Services.Get("llm.model." + chosen.WireId, chosen.DefaultModel);
        var catalog = LlmCatalog.Load(root);
        var service = new ClipAutopilotService(new LlmRunner(App.Services.Keys, catalog, new Redactor()), catalog, root, App.Services.Data);
        IReadOnlyList<ILlmConnector> lanes = [];
        if ((chosen.Id is ConnectorId.ClaudeCode or ConnectorId.Codex) && request.Mode is (ClipAutopilotMode.Clips or ClipAutopilotMode.Series))
        {
            var more = new[] { App.Services.Connector(chosen.Id), App.Services.Connector(chosen.Id) };
            if (more.All(lane => !ReferenceEquals(lane, connector)) && !ReferenceEquals(more[0], more[1])) lanes = more;
        }
        // Each clip's frames, from the whole video's pass, as its plan is sent (none without faces).
        var source = frames?.Invoke(FrameAi(chosen, connector, MakeItBilling(chosen, connector)));
        var described = request with { FootageDescriptions = await MakeItFootageDescriptionsAsync(request.FootageSources, ct) };
        var result = await service.PlanAsync(described, connector, model, lanes, progress.Report, ct, source);
        foreach (var (name, text) in result.SkillNotices) progress.Report(new ClipAutopilotProgress.SkillNotice(new(name, text)));
        return result.Series;
    }

    private async Task<IReadOnlyDictionary<string, string>> MakeItFootageDescriptionsAsync(IReadOnlyList<MediaReference> sources, CancellationToken ct)
    {
        var descriptions = new Dictionary<string, string>(StringComparer.Ordinal);
        if (sources.Count == 0) return descriptions;
        frameText ??= new WindowsFrameText();
        var analyzer = new FrameAnalyzer(App.Services.FrameFaces, FrameAnalyzer.ScreensWith(frameText), new FfmpegFrameDecoder(), new FrameAnalysisCache());
        foreach (var source in sources.Where(item => item.Video is not null).Take(32))
        {
            ct.ThrowIfCancellationRequested();
            if (!double.IsFinite(source.DurationSeconds) || source.DurationSeconds <= 0 || !File.Exists(source.AbsolutePath)) continue;
            double[] times = [0.15 * source.DurationSeconds, 0.5 * source.DurationSeconds, 0.85 * source.DurationSeconds];
            try
            {
                var found = await analyzer.ObservationsAsync(source.AbsolutePath, source.ContentKey, times, FrameScanKind.Sentence, ct);
                if (found.Frames.Count > 0)
                    descriptions[source.FootageKey] = string.Join("; ", found.Frames.Select(frame => FormattableString.Invariant(
                        $"{frame.Time:F1}s: {frame.FaceCount} faces, {frame.Screens.Count} screen-like regions, {frame.TextRects.Count} text boxes")));
            }
            catch (Exception exception) when (exception is IOException or VoxClipException or UnauthorizedAccessException) { }
        }
        ct.ThrowIfCancellationRequested();
        return descriptions;
    }

    /// <summary>How a send to <paramref name="chosen"/> is billed: confirmed on an API key, inline on a plan or a local server.</summary>
    private static VoiceLabCostPresentationKind MakeItBilling(ProviderEntry chosen, LlmConnector connector) =>
        VoiceLabCostPresentation.KindForLlmSend(chosen.Id, RewriteSession.SignIn(connector.CliDetection),
            chosen.Cli ? chosen.Id == ConnectorId.ClaudeCode ? "Anthropic" : "OpenAI" : chosen.ShortName).Kind;

    /// <summary>A first send to a cloud or CLI connector, or one billed to an API key, asks inline in the Make it postable panel.</summary>
    private async Task<bool> ApproveMakeItSendAsync(ProviderEntry chosen, LlmConnector connector, ClipAutopilotRequest request, CancellationToken ct)
    {
        var signIn = RewriteSession.SignIn(connector.CliDetection);
        if (chosen.Cli && signIn is null) throw new InvalidOperationException("Check the connector's sign-in method before sending.");
        var firstUse = (chosen.Cloud || chosen.Cli) && !ProviderCatalog.HasConsent(chosen);
        var billing = VoiceLabCostPresentation.KindForLlmSend(chosen.Id, signIn,
            chosen.Cli ? chosen.Id == ConnectorId.ClaudeCode ? "Anthropic" : "OpenAI" : chosen.ShortName);
        var paid = billing.Kind == VoiceLabCostPresentationKind.Confirm;
        if (!firstUse && !paid) return true;
        var words = request.Transcript.Words.Count(word => word.Kind == WordKind.Word);
        var disclosure = ConnectorConsent.Text(ConnectorConsentAction.FindClips, chosen.Id, chosen.Label, words, connector.CliDetection)
            ?? (chosen.Cloud || chosen.Cli ? throw new InvalidOperationException("Check the connector's sign-in method before sending.") : "Runs on this PC. Nothing leaves it.");
        if (makeItPanel is not { } panel) return false;
        var snapshot = ViewModel.Project;
        bool Current() => ReferenceEquals(snapshot.Edits, ViewModel.Project.Edits) && !ViewModel.IsLeaving && App.Services.Get("llm.connector", "") == chosen.WireId;
        using var pending = new InlineApproval(new(Guid.NewGuid(), snapshot, "Make it postable with this connector?", disclosure, billing.Text,
            firstUse ? "Allow and Send" : "Send", paid), Current, ct, Environment.TickCount);
        if (!await panel.AskAsync(pending) || !Current()) return false;
        if (firstUse) await App.Services.SetAsync("llm.cloudConsent." + chosen.WireId, true, ct);
        return true;
    }

    private async Task<MakeItRewriteOutcome> MakeItVoiceAsync(MakeItRewriteRequest request, CancellationToken ct)
    {
        if (!MakeItVoiceAvailable())
            return new(new MakeItRewriteResult.Unavailable("Turn on Voice Lab and make your voice to voice rewrites. Nothing was sent."));
        if (!App.Services.Get("voiceLab.providerConsent.elevenlabs", false))
            return new(new MakeItRewriteResult.NeedsYou("Allow ElevenLabs in Rewrite to voice this fix. Nothing was sent."));
        if (rewrite is { IsOpen: true, HoldsPaidWork: true })
            return new(new MakeItRewriteResult.NeedsYou("Finish the open Rewrite first; its paid takes are kept."));
        RewriteSession? open = null;
        var driver = new MakeItRewriteDriver(ViewModel, request, async plan => open = await OpenMakeItRewriteAsync(plan),
            ReadMakeItVoiceCapAsync, session => makeItSessions[(request.First, request.Last)] = session);
        try { return await driver.RunAsync(ct); }
        finally { if (open is not null) open.PostablePurchaseSaved = null; }
    }

    /// <summary>Rewrite's own session on the planned words, with the page's take windows and no AI connector: the planner's words are
    /// the reply, so nothing is sent to the AI again.</summary>
    private async Task<RewriteSession?> OpenMakeItRewriteAsync(MakeItRewriteRequest request)
    {
        if (rightContent is null || ViewModel.IsReadOnly || ViewModel.IsLeaving || disposed) return null;
        RetireRewrite();
        var project = ViewModel.Project;
        var envelope = !demo && media is not null ? await App.Services.Waveform.GetEnvelopeAsync(media, project.Media.Source.ContentKey, lifetime.Token) : null;
        if (disposed || ViewModel.IsLeaving) return null;
        var session = new RewriteSession(ViewModel, request.First, request.Last, envelope, null, prices: VoiceLabPrices.Load(), forClipId: request.ClipId);
        session.PostablePurchaseSaved = request.PurchaseSaved;
        if (!demo) session.ConfigureSavedProposal(Path.Combine(App.Services.Data.Root, "VoiceLab"), restore: false);
        ConfigureRewriteGeneration(session);
        return session;
    }

    private static async Task<VoiceLabMonthlyCap?> ReadMakeItVoiceCapAsync(CancellationToken token)
    {
        await WorkflowSpendCache.RefreshAsync(App.Services.Data);
        token.ThrowIfCancellationRequested();
        var limit = App.Services.Settings.GetVoiceLabMonthlyCap("elevenlabs");
        if (limit is null) return null;
        if (WorkflowSpendCache.Monthly is not { } total) throw new RewriteGenerationException("Monthly spend is unavailable. Nothing has been sent.");
        return new(limit.Value, total.Usd);
    }

    /// <summary>Export in the clip style's shapes, one file each, with no dialog; the view model writes the post text beside each.</summary>
    private async Task<IReadOnlyList<string>> MakeItExportAsync(string clipId, IReadOnlyList<ExportAspect> shapes, CancellationToken ct)
    {
        if (demo || MediaPath is null || media is null) throw new InvalidOperationException("Find the original video before exporting. Your edits are saved.");
        var folder = ViewModel.Project.Export.Folder ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyVideos), "VoxClip");
        var pattern = App.Services.Get("export.fileNamePattern", "{project}-{clip}-{aspect}");
        List<string> files = [];
        ExportTarget? current = null;
        using var exportCancellation = CancellationTokenSource.CreateLinkedTokenSource(ct);
        ct = exportCancellation.Token;
        ViewModel.CancelShelfExport = exportCancellation.Cancel;
        ViewModel.Busy = true;
        App.Services.BusyOperations++;
        try
        {
            Directory.CreateDirectory(folder);
            foreach (var route in ExportDialogRouting.ForAspects(ViewModel, shapes, clipId, 0, (int)ViewModel.Project.Export.Quality,
                ViewModel.Project.Export.Srt, folder, pattern))
            {
                var target = route.Targets.Single();
                current = target;
                ViewModel.SetExportActivity(target, ClipExportState.Exporting, 0);
                var job = await route.JobAsync(target, (project, state, token) => SnapshotAsync(token, state, project), ct);
                using var sourceReads = await route.OpenSourcesAsync(job.Snapshot, App.Services.Projects, ct);
                var result = await App.Services.Exporter.ExportAsync(job, new Progress<ExportProgress>(value => ViewModel.SetExportActivity(target, ClipExportState.Exporting, value.Fraction)), ct);
                await route.RecordAsync(App.Services.ExportLedger, target, result.Output, CancellationToken.None,
                    job.Snapshot.VoiceLab?.Prepared.Disclosure.Position ?? VoiceLabSettingsState.LabelPosition(App.Services.Settings.GetString("voiceLab.labelPosition")));
                ViewModel.SetExportRecords(App.Services.ExportLedger.Records);
                ViewModel.SetExportActivity(target, ClipExportState.None);
                current = null;
                files.Add(result.Output);
            }
            owner.RecordSummary(ViewModel, export: ProjectJobState.Succeeded);
            return files;
        }
        catch (OperationCanceledException)
        {
            if (current is not null) ViewModel.SetExportActivity(current, ClipExportState.None);
            throw;
        }
        catch
        {
            owner.RecordSummary(ViewModel, export: ProjectJobState.Failed);
            if (current is not null) ViewModel.SetExportActivity(current, ClipExportState.Failed);
            throw;
        }
        finally
        {
            ViewModel.CancelShelfExport = null;
            ViewModel.Busy = false;
            App.Services.BusyOperations--;
        }
    }
}

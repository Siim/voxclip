using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using VoxClip.App.Services;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using Windows.System;

namespace VoxClip.App.Controls;

internal sealed class FindClipsJob
{
    private readonly EditorViewModel model;
    private readonly CancellationToken ct;
    private readonly StackPanel body = Ui.Stack(12);
    private readonly StackPanel confirmation = Ui.Stack(8);
    private InlineFindJob? host;
    private InlineApproval? approval;
    private bool retired;
    private long inputRevision;
    private long presentationRevision;
    private readonly TextBlock connector = Ui.Text("");
    private readonly HyperlinkButton change = new() { Content = "Change…", Padding = new(6, 0, 6, 0), Height = 32 };
    private bool compareVersions;
    private readonly TextBox instructions = new() { Header = "Anything specific? (optional)", TextWrapping = TextWrapping.Wrap };
    private readonly TextBlock footnote = Ui.Text("", "HelperText");
    private readonly TextBlock problem = Ui.Text("", "HelperText");
    private readonly TextBlock skillNotice = Ui.Text("", "HelperText");
    private SkillRunNotices findNotices = new();
    private readonly Button find = new() { Content = "Find clips", HorizontalAlignment = HorizontalAlignment.Right };
    private readonly ProgressRing busy = new() { Width = 16, Height = 16, Visibility = Visibility.Collapsed };
    private ProviderEntry? entry;
    private CancellationTokenSource? search;
    /// <summary>A Find is past its first check: set before the awaited preflight, so a second click or Enter can't start
    /// another run.</summary>
    private bool starting;
    private FrameworkElement? anchor;
    private (int Count, FrameworkElement Target)? retryStoryPostable;
    private int? retryClaudeStory;
    private Func<Task>? pendingThinFind;

    internal FindClipsJob(EditorViewModel model, CancellationToken ct)
    {
        this.model = model; this.ct = ct;
        model.PropertyChanged += BusyChanged;
        find.Style = (Style)Application.Current.Resources["AccentButtonStyle"];
        var title = Ui.Text("Find clips in this take", "BodyStrongTextBlockStyle");
        var line = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
        connector.VerticalAlignment = VerticalAlignment.Center;
        line.Children.Add(connector);
        line.Children.Add(change);
        AutomationProperties.SetName(change, "Change connector");
        AutomationProperties.SetName(busy, "AI request in progress");
        change.Click += (_, _) => { host?.RequestClose(); App.OpenSettings("Providers & Keys"); };
        instructions.TextChanged += (_, _) =>
        {
            if (instructions.Text.Length > EditorViewModel.FindClipsNoteLimit)
            {
                instructions.Text = EditorViewModel.NormalizeFindClipsNote(instructions.Text);
                return;
            }
            InputsChanged();
        };
        instructions.KeyDown += (_, args) =>
        {
            if (host?.OwnsComposition == true || args.Handled || args.KeyStatus.WasKeyDown) return;
            if (args.Key != VirtualKey.Enter) return;
            args.Handled = true;
            _ = Start();
        };
        problem.Foreground = Ui.ThemeBrush(problem, "VcStatusWarningBrush");
        problem.Visibility = Visibility.Collapsed;
        find.Click += (_, _) => _ = Start();
        foreach (var child in new UIElement[] { title, line, instructions, footnote, skillNotice, problem, busy, find, confirmation }) body.Children.Add(child);
        skillNotice.Visibility = Visibility.Collapsed;
    }

    /// <summary>The connector line while a search runs: "{connector} · reading {m:ss} of transcript"; null otherwise.</summary>
    internal string? Running { get; private set; }
    /// <summary>The callout under the sidebar actions, or null.</summary>
    internal SidebarCallout? Callout { get; private set; }
    /// <summary>The last run found nothing: the prompt file's message for the row under Suggested; null otherwise.</summary>
    internal string? NoneFound { get; private set; }
    internal event EventHandler? Changed;
    internal event EventHandler<string>? Announcement;
    /// <summary>Results arrived: the first new suggestion's clip id, which takes focus without being selected.</summary>
    internal event EventHandler<string>? Found;
    /// <summary>A Find clips action ended in a callout; the window makes it visible from the control that asked.</summary>
    internal event EventHandler<FrameworkElement?>? CalloutShown;

    /// <summary>Mount the inline job requested by <paramref name="target"/>. Missing connectors use the existing sidebar callout.</summary>
    internal string? BestVersionsDisabledReason => App.Services.Get("llm.connector", "").Length == 0
        ? $"Choose an AI connector in Settings › {SettingsSections.ProvidersAndKeys}. Start from a recording works without one."
        : !model.HasSeveralRecordings ? "Add another recording of the same idea to compare versions."
        : !model.CanFindClips || starting || Running is not null ? "Wait for the current work to finish." : null;

    internal async Task ShowAsync(FrameworkElement target, bool hooks = false, bool bestVersions = false, bool claudeStory = false)
    {
        if (Running is not null || model.Busy || model.IsLeaving || !model.HasTranscript) return;
        anchor = target;
        if (claudeStory)
        {
            await StartStory(model.ClipsAutopilot.Count);
            return;
        }
        if (bestVersions && BestVersionsDisabledReason is not null) return;
        compareVersions = bestVersions;
        instructions.Text = hooks ? "Hooks only" : "";
        host?.RequestClose();
        host?.ReleaseBody();
        var presentation = ++presentationRevision;
        host = new(model, body, Cancel);
        await host.ShowAsync();
        if (presentation != presentationRevision) return;
        entry = await ChosenAsync();
        if (presentation != presentationRevision) return;
        if (entry is not { } chosen)
        {
            Show(ClipCallouts.NoConnector);
            return;
        }
        Set(null);
        connector.Text = $"{chosen.ShortName} · checking…";
        var address = App.Services.Get("llm.baseUrl." + chosen.WireId, "");
        footnote.Text = chosen.Group == "local" && Uri.TryCreate(address, UriKind.Absolute, out var server) && !server.IsLoopback
            ? $"Sends transcript text with word numbers to {server.Authority}. No audio or video."
            : chosen.Group == "local" ? "Runs on this PC. Nothing leaves it." : "Sends transcript text with word numbers. No audio or video.";
        problem.Visibility = Visibility.Collapsed;
        if (bestVersions)
        {
            connector.Text = chosen.ShortName;
            await Start();
            return;
        }
        instructions.Focus(FocusState.Programmatic);
        try
        {
            var status = await ProviderCatalog.ProbeAsync(chosen, App.Services.Connector(chosen.Id), ct);
            if (presentation != presentationRevision || App.Services.Get("llm.connector", "") != chosen.WireId) return;
            connector.Text = $"{chosen.ShortName} · {ProviderCatalog.ShortStatus(status)}";
        }
        catch (OperationCanceledException) { }
        catch (Exception exception) when (exception is not OutOfMemoryException)
        {
            if (presentation == presentationRevision) connector.Text = $"{chosen.ShortName} · {ProviderCatalog.ShortStatus(new ConnectorStatus.Unavailable(exception.GetType().Name))}";
        }
    }

    /// <summary>Run the last search again from the callout's Retry.</summary>
    internal Task RetryAsync() => retryStoryPostable is { } retry ? RunStoryPostableAsync(retry.Count, retry.Target, retrying: true)
        : retryClaudeStory is { } count ? StartStory(count, retrying: true) : Start(retrying: true);
    /// <summary>A find began: Claude mode goes on once this task has ended (design §6.7), never inside it.</summary>
    internal event EventHandler<Task>? Started;
    private Task Start(bool allowThinTranscript = false, bool retrying = false)
    {
        if (starting || Running is not null || model.Busy || model.IsLeaving || model.State is null) return Task.CompletedTask;
        if (!allowThinTranscript && ShowThinTranscript(() => Start(allowThinTranscript: true, retrying: retrying))) return Task.CompletedTask;
        FailureKind = null;
        NeedsApproval = false;
        var task = FindAsync(retrying: retrying);
        Started?.Invoke(this, task);
        return task;
    }

    private Task<(IReadOnlyList<(string Id, ClipAutopilotMoment Moment)>? Story, IReadOnlyList<string>? FallbackClipIds)> StartStory(
        int count, FrameworkElement? postableAnchor = null, bool allowThinTranscript = false, bool retrying = false)
    {
        (IReadOnlyList<(string Id, ClipAutopilotMoment Moment)>? Story, IReadOnlyList<string>? FallbackClipIds) selection = ([], null);
        if (starting || Running is not null || model.Busy || model.IsLeaving || model.State is null)
            return Task.FromResult(selection);
        if (postableAnchor is null)
        {
            if (!allowThinTranscript && !model.ClaudeModeAllowsThinTranscript &&
                ShowThinTranscript(() => StartStory(count, allowThinTranscript: true, retrying: retrying))) return Task.FromResult(selection);
            if (allowThinTranscript) model.AllowThinTranscriptForClaudeMode();
        }
        retryStoryPostable = postableAnchor is null ? null : (count, postableAnchor);
        retryClaudeStory = postableAnchor is null ? count : null;
        if (postableAnchor is not null) anchor = postableAnchor;
        problem.Visibility = Visibility.Collapsed;
        FailureKind = null;
        NeedsApproval = false;
        async Task<(IReadOnlyList<(string Id, ClipAutopilotMoment Moment)>? Story, IReadOnlyList<string>? FallbackClipIds)> PickAsync()
        {
            await FindAsync(count, (story, fallbackClipIds) => selection = (story, fallbackClipIds), postableAnchor is not null, retrying);
            return selection;
        }
        var task = PickAsync();
        if (postableAnchor is null) Started?.Invoke(this, task);
        return task;
    }

    internal bool MakeStoryPostable(int count, FrameworkElement target)
    {
        if (starting || Running is not null || model.Busy || model.IsLeaving || model.State is null) return false;
        _ = RunStoryPostableAsync(count, target);
        return true;
    }

    private async Task RunStoryPostableAsync(int count, FrameworkElement target, bool allowThinTranscript = false, bool retrying = false)
    {
        anchor = target;
        if (!allowThinTranscript && ShowThinTranscript(() => RunStoryPostableAsync(count, target, allowThinTranscript: true, retrying: retrying))) return;
        var (story, fallbackClipIds) = await StartStory(count, target, retrying: retrying);
        if (retired || model.IsLeaving || ct.IsCancellationRequested) return;
        if (fallbackClipIds is { Count: > 0 }) model.MakeFoundClipsPostable(count, fallbackClipIds, findNotices);
        else if (story is not null) model.MakeStoryPostable(story, notices: findNotices);
    }

    /// <summary>What the last find said when it failed; null otherwise.</summary>
    internal string? FailureText => Callout is { } failure ? $"{failure.Title} {failure.Message}".Trim() : null;
    internal LlmErrorKind? FailureKind { get; private set; }
    internal bool NeedsApproval { get; private set; }

    /// <summary>Claude mode: starts a find with the job's defaults when the chosen AI needs no approval (a local server, or a CLI or
    /// key already allowed and not billed per send), and returns null; otherwise what blocks it, with its one fix.</summary>
    internal async Task<VoxClip.App.ViewModels.ClaudeModeBlocker?> FindIfFreeAsync()
    {
        if (Running is not null || starting) return null;
        if (model.HasThinTranscript && !model.ClaudeModeAllowsThinTranscript) return new ClaudeModeBlocker.ThinTranscript();
        ProviderEntry? chosen;
        try { chosen = await ChosenAsync(); }
        catch (Exception exception) when (exception is not OutOfMemoryException) { return new VoxClip.App.ViewModels.ClaudeModeBlocker.SetUp(UiError.Message(exception, "Find clips")); }
        if (chosen is null)
            return new VoxClip.App.ViewModels.ClaudeModeBlocker.SetUp("Claude isn't set up yet. Choose Claude Code in Settings › Providers & Keys, then Claude starts on its own.");
        var connector = App.Services.Connector(chosen.Id);
        ConnectorStatus status;
        try { status = await ProviderCatalog.ProbeAsync(chosen, connector, ct); }
        catch (Exception exception) when (exception is not OutOfMemoryException) { return new VoxClip.App.ViewModels.ClaudeModeBlocker.SetUp(UiError.Message(exception, "Find clips")); }
        if (status is not ConnectorStatus.Ready)
            return new VoxClip.App.ViewModels.ClaudeModeBlocker.SetUp($"{chosen.ShortName} isn't installed or signed in. Set it up in Settings › Providers & Keys.");
        var (firstUse, paid) = SendNeeds(chosen, connector);
        if (paid) return new VoxClip.App.ViewModels.ClaudeModeBlocker.ApproveSend($"{chosen.ShortName} bills each send to your key, so Claude waits for your OK to find clips.");
        if (firstUse) return new VoxClip.App.ViewModels.ClaudeModeBlocker.ApproveSend("Claude waits for your OK to read the transcript and find clips.");
        _ = StartStory(model.ClipsAutopilot.Count);
        return null;
    }

    /// <summary>Whether a send to <paramref name="chosen"/> asks first: a first use of a cloud or CLI connector (or a remote server), or
    /// a send billed to a key.</summary>
    private static (bool FirstUse, bool Paid) SendNeeds(ProviderEntry chosen, LlmConnector selected)
    {
        var signIn = RewriteSession.SignIn(selected.CliDetection);
        var address = App.Services.Get("llm.baseUrl." + chosen.WireId, "");
        var remote = chosen.Group == "local" && Uri.TryCreate(address, UriKind.Absolute, out var server) && !server.IsLoopback;
        var firstUse = remote || (chosen.Cloud || chosen.Cli) && !App.Services.Get("llm.cloudConsent." + chosen.WireId, false) || chosen.Cli && signIn is null;
        var billing = VoxClip.Core.Domain.VoiceLab.VoiceLabCostPresentation.KindForLlmSend(chosen.Id, signIn,
            chosen.Cli ? chosen.Id == ConnectorId.ClaudeCode ? "Anthropic" : "OpenAI" : chosen.ShortName);
        return (firstUse, billing.Kind == VoxClip.Core.Domain.VoiceLab.VoiceLabCostPresentationKind.Confirm);
    }
    private void InputsChanged() { inputRevision++; approval?.Cancel(); search?.Cancel(); }
    internal void Cancel() { presentationRevision++; approval?.Cancel(); search?.Cancel(); }
    internal void Close() { retired = true; model.PropertyChanged -= BusyChanged; host?.RequestClose(); Cancel(); }
    private void BusyChanged(object? sender, System.ComponentModel.PropertyChangedEventArgs args)
    {
        find.IsEnabled = !model.Busy && !model.IsLeaving;
        if (approval is { IsPending: false } stale) stale.Cancel();
        busy.IsActive = model.LlmRuns.IsBusy;
        busy.Visibility = busy.IsActive ? Visibility.Visible : Visibility.Collapsed;
    }
    internal void Dismiss() => Set(null);
    internal Task ContinueDespiteThinTranscriptAsync()
    {
        if (pendingThinFind is not { } resume) return Task.CompletedTask;
        Dismiss();
        return resume();
    }
#if DEBUG
    /// <summary>The shell probe shows the "Finding clips…" row without a connector.</summary>
    internal void DebugShowFinding(string? running) { Running = running; Changed?.Invoke(this, EventArgs.Empty); }
#endif

    private async Task FindAsync(int? storyCount = null,
        Action<IReadOnlyList<(string Id, ClipAutopilotMoment Moment)>?, IReadOnlyList<string>?>? story = null, bool postable = false,
        bool retrying = false)
    {
        if (storyCount is null)
        {
            retryStoryPostable = null;
            retryClaudeStory = null;
        }
        if (storyCount is null && compareVersions && !model.HasSeveralRecordings)
        {
            Problem("Add another recording of the same idea to compare versions.");
            return;
        }
        using var run = model.LlmRuns.TryAcquire();
        if (run is null) return;
        starting = true;
        try
        {
            // Find and the callout's Retry run with the connector chosen now, not when the job last opened: Settings may
            // have changed or cleared it since (AI spec §11 gate 4).
            try { entry = await ChosenAsync(); }
            catch (OperationCanceledException) { return; }
            catch (Exception exception) when (exception is not OutOfMemoryException)
            {
                Fail(exception);
                return;
            }
            if (entry is not { } chosen)
            {
                Show(ClipCallouts.NoConnector);
                return;
            }
            var notices = storyCount is not null && !postable ? model.ClaudeMode.Notices : retrying ? findNotices : new SkillRunNotices();
            findNotices = notices;
            await FindWithAsync(chosen, storyCount, story, postable, notices);
        }
        finally { starting = false; }
    }

    /// <summary>The connector llm.connector names now, or null for none.</summary>
    private async Task<ProviderEntry?> ChosenAsync()
    {
        var selected = App.Services.Get("llm.connector", "");
        return selected.Length == 0 ? null : ClipCallouts.Chosen(selected, await ProviderCatalog.ReadAsync(ct), item => item.WireId);
    }

    private async Task FindWithAsync(ProviderEntry chosen, int? storyCount,
        Action<IReadOnlyList<(string Id, ClipAutopilotMoment Moment)>?, IReadOnlyList<string>?>? story, bool postable, SkillRunNotices notices)
    {
        Func<CancellationToken, Task<bool>> authorize;
        if (model.State is not { } state || model.IsReadOnly) return;
        var captured = model.Project;
        var inputs = inputRevision;
        var presentation = presentationRevision;
        var chosenModel = App.Services.Get("llm.model." + chosen.WireId, chosen.DefaultModel);
        var address = App.Services.Get("llm.baseUrl." + chosen.WireId, "");
        var selectedPreset = storyCount is null && compareVersions ? ClipPreset.BestTakes : ClipPreset.Best;
        var instruction = storyCount is null ? EditorViewModel.NormalizeFindClipsNote(instructions.Text) : null;
        var discoveryRun = storyCount is not null && !postable ? SkillLibrary.ClaudeMode : SkillLibrary.FindClips;
        var discoverySkill = discoveryRun == SkillLibrary.ClaudeMode ? model.ClipsAutopilot.ClaudeSkill : null;
        LlmConnector? requestConnector = null;
        CliSignIn? requestSignIn = null;
        bool Current() => !retired && !model.IsLeaving && !model.IsReadOnly && ReferenceEquals(captured, model.Project) &&
            inputs == inputRevision && presentation == presentationRevision && App.Services.Get("llm.connector", "") == chosen.WireId &&
            App.Services.Get("llm.model." + chosen.WireId, chosen.DefaultModel) == chosenModel &&
            App.Services.Get("llm.baseUrl." + chosen.WireId, "") == address &&
            (!chosen.Cli || requestConnector is not null && RewriteSession.SignIn(requestConnector.CliDetection) == requestSignIn);
        void RenderSkillNotices()
        {
            if (retired || presentation != presentationRevision || !ReferenceEquals(findNotices, notices)) return;
            skillNotice.Text = string.Join("\n", notices.Snapshot.OrderBy(pair => pair.Key, StringComparer.Ordinal).Select(pair => pair.Value));
            skillNotice.Visibility = skillNotice.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        }
        void ReportSkillNotice(SkillLibrary.FallbackNotice notice)
        {
            notices.Merge(notice.Name, notice.Text);
            skillNotice.DispatcherQueue.TryEnqueue(RenderSkillNotices);
        }
        RenderSkillNotices();
        try
        {
            var selectedConnector = App.Services.Connector(chosen.Id);
            requestConnector = selectedConnector;
            var status = await ProviderCatalog.ProbeAsync(chosen, selectedConnector, ct);
            requestSignIn = RewriteSession.SignIn(selectedConnector.CliDetection);
            if (!Current()) return;
            if (status is not ConnectorStatus.Ready)
            {
                if (status is ConnectorStatus.CliSignedOut) FailureKind = LlmErrorKind.CliSignedOut;
                Show(ClipCallouts.NotReady(chosen.Id, chosen.Label, status, CliHint(chosen, "installHint"), CliHint(chosen, "signInHint")));
                return;
            }
            authorize = token => ApproveSendAsync(chosen, selectedConnector, captured, Current, token, postable);
        }
        catch (OperationCanceledException) { return; }
        catch (Exception exception) when (exception is not OutOfMemoryException)
        {
            Fail(exception);
            return;
        }
        if (!Current()) return;
        search?.Dispose();
        search = CancellationTokenSource.CreateLinkedTokenSource(ct);
        App.Services.BusyOperations++;
        Running = $"{chosen.ShortName} · reading {EditorViewModel.Duration(model.Project.Media.Source.DurationSeconds)} of transcript";
        NoneFound = null;
        Set(null);
        Announcement?.Invoke(this, "Finding clips");
        try
        {
            if (selectedPreset != ClipPreset.BestTakes)
            {
                if (!await authorize(search.Token).WaitAsync(search.Token))
                {
                    NeedsApproval = !search.IsCancellationRequested;
                    return;
                }
                search.Token.ThrowIfCancellationRequested();
                if (App.Services.SharedRoot is not { } root) throw new InvalidOperationException("VoxClip is missing some of its files. Reinstall VoxClip.");
                var catalog = LlmCatalog.Load(root);
                var service = new ClipAutopilotService(new LlmRunner(App.Services.Keys, catalog, new Redactor()), catalog, root, App.Services.Data);
                try
                {
                    var selection = await service.PickMomentsAsync(model.MakeStoryRequest(state.Transcript, instruction,
                        claudeRun: storyCount is not null && !postable), requestConnector!, chosenModel, search.Token, ReportSkillNotice);
                    search.Token.ThrowIfCancellationRequested();
                    if (!Current()) return;
                    var moments = selection.Result.Series.Moments;
                    var picked = model.InstallStoryMoments(selection.Result, storyCount, chosen.WireId, selection.InputSha256, notices);
                    RenderSkillNotices();
                    NoneFound = picked.Count == 0 ? ClipAnnouncements.NoResults : null;
                    Announcement?.Invoke(this, ClipAnnouncements.Found(picked.Count, NoneFound));
                    if (picked.Count > 0) Found?.Invoke(this, picked[0].Id);
                    story?.Invoke(picked, null);
                    return;
                }
                catch (ClipAutopilotRequestBuilder.StorySelectionTooLongException)
                {
                    authorize = _ => Task.FromResult(Current());
                    Running = "Long take: finding clips in parts";
                    Changed?.Invoke(this, EventArgs.Empty);
                    Announcement?.Invoke(this, Running);
                }
            }
            var request = new ClipFinderRequest(state.Transcript.Words, state.Corrections, state.CutWordIds, selectedPreset,
                instruction, state.Transcript.Language, chosen.Id, chosenModel,
                Recordings: selectedPreset == ClipPreset.BestTakes && state.ProjectClock is { } clock ? RecordingProposalContext.Create(clock) : null)
            {
                SkillRun = discoveryRun, PreferredSkill = discoverySkill, Notes = new RecordingNotes.RequestContext(model.Project)
            };
            var progress = new Progress<ClipFinderProgress>(update => { if (update.SkillNotice is { } notice) ReportSkillNotice(notice); });
            var result = await ConnectorPreflight.FindAsync(App.Services.ClipFinder, request, authorize, search.Token, progress);
            if (!Current()) return;
            if (result is null)
            {
                NeedsApproval = !search.IsCancellationRequested;
                return;
            }
            notices.Merge(result.SkillNotices);
            RenderSkillNotices();
            // None found reads the prompt file's message (design §13), under Suggested.
            var noneFound = result.Clips.Count == 0 ? await ProviderCatalog.ClipMessageAsync("noResults", search.Token) ?? ClipAnnouncements.NoResults : null;
            if (!Current()) return;
            var added = model.AddAiResult(result with { SkillNotices = result.SkillNotices.Clear() });
            NoneFound = noneFound;
            Announcement?.Invoke(this, ClipAnnouncements.Found(result.Clips.Count, NoneFound));
            if (added.Count > 0) Found?.Invoke(this, added[0]);
            story?.Invoke(null, added);
        }
        catch (OperationCanceledException) { }
        catch (Exception exception) when (exception is not OutOfMemoryException) { if (Current()) Fail(exception); }
        finally
        {
            App.Services.BusyOperations--;
            Running = null;
            Changed?.Invoke(this, EventArgs.Empty);
        }
    }

    private async Task<bool> ApproveSendAsync(ProviderEntry chosen, LlmConnector selected, object snapshot, Func<bool> current, CancellationToken token,
        bool postable)
    {
        if (!current()) return false;
        var signIn = RewriteSession.SignIn(selected.CliDetection);
        if (chosen.Cli && signIn is null) { Problem("Check the connector's sign-in method before sending."); return false; }
        var privacy = chosen.Cloud || chosen.Cli;
        var address = App.Services.Get("llm.baseUrl." + chosen.WireId, "");
        var remote = chosen.Group == "local" && Uri.TryCreate(address, UriKind.Absolute, out var server) && !server.IsLoopback ? server : null;
        var firstUse = remote is not null || privacy && !App.Services.Get("llm.cloudConsent." + chosen.WireId, false);
        var billing = VoxClip.Core.Domain.VoiceLab.VoiceLabCostPresentation.KindForLlmSend(chosen.Id, signIn,
            chosen.Cli ? chosen.Id == ConnectorId.ClaudeCode ? "Anthropic" : "OpenAI" : chosen.ShortName);
        var paid = billing.Kind == VoxClip.Core.Domain.VoiceLab.VoiceLabCostPresentationKind.Confirm;
        if (!firstUse && !paid) return current();
        if (body.XamlRoot is null)
        {
            connector.Text = chosen.ShortName;
            host?.ReleaseBody();
            host = new(model, body, Cancel);
            await host.ShowAsync();
            if (!current()) return false;
        }
        var disclosure = ConnectorConsent.Text(ConnectorConsentAction.FindClips, chosen.Id, chosen.Label,
            model.Words.Count(word => word.Kind == VoxClip.Core.Domain.Shared.WordKind.Word), selected.CliDetection);
        if (privacy && disclosure is null) return false;
        using var pending = new InlineApproval(new(Guid.NewGuid(), snapshot, postable ? "Make it postable with this connector?" : "Find clips with this connector?",
            remote is not null ? $"Sends transcript text with word numbers to {remote.Authority}. No audio or video." : disclosure ?? "Runs on this PC. Nothing leaves it.",
            billing.Text, firstUse ? "Allow and Find" : "Send", paid), current, token, Environment.TickCount);
        approval = pending;
        using var row = new InlineConfirmation(pending, () => RightColumn.RequestSourcePlayback(model));
        confirmation.Children.Clear(); confirmation.Children.Add(row); row.FocusTarget.Focus(FocusState.Programmatic);
        try
        {
            if (!await pending.Completion || !current() || signIn != RewriteSession.SignIn(selected.CliDetection)) return false;
            if (firstUse && remote is null) await App.Services.SetAsync("llm.cloudConsent." + chosen.WireId, true, token);
            return current();
        }
        finally { if (ReferenceEquals(approval, pending)) { approval = null; confirmation.Children.Clear(); } }
    }

    private sealed class InlineFindJob : InlineEditorJob
    {
        internal InlineFindJob(EditorViewModel model, StackPanel content, Action cancel) : base(model)
        {
            JobLabel = "Find clips"; Title = "Find clips in this take";
            Content = new ScrollViewer { Content = content, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled };
            PrimaryButtonVisible = false; CloseButtonText = "Close";
            CloseButtonClick += (_, _) => cancel();
            Abandoned += (_, _) => cancel();
        }
        internal void ReleaseBody() { if (Content is ScrollViewer scroll) scroll.Content = null; Content = null; }
    }

    private static string? CliHint(ProviderEntry chosen, string key) =>
        chosen.Metadata.TryGetProperty("cli", out var cli) && cli.TryGetProperty(key, out var hint) ? hint.GetString() : null;

    /// <summary>Any other failure (design §13). A cancelled run has no message and shows nothing.</summary>
    private void Fail(Exception exception)
    {
        if (exception is LlmException failure) FailureKind = failure.Error.Kind;
        if (UiError.Message(exception, "Find clips") is { Length: > 0 } message) Show(ClipCallouts.Failed(message));
    }

    /// <summary>Show a callout and say it: the window brings it into view and points at it from the control that asked.</summary>
    private bool ShowThinTranscript(Func<Task> resume)
    {
        if (!model.HasThinTranscript) return false;
        host?.RequestClose();
        var transcript = model.Project.Transcript;
        pendingThinFind = () => ReferenceEquals(transcript, model.Project.Transcript) ? resume() : Task.CompletedTask;
        Show(ClipCallouts.ThinTranscript);
        return true;
    }

    private void Show(SidebarCallout callout)
    {
        Set(callout);
        Announcement?.Invoke(this, $"{callout.Title} {callout.Message}".Trim());
        CalloutShown?.Invoke(this, anchor);
    }

    private void Problem(string text)
    {
        problem.Text = text;
        problem.Visibility = Visibility.Visible;
    }

    private void Set(SidebarCallout? callout)
    {
        if (callout?.Action != ClipCallouts.TranscribeAgain) pendingThinFind = null;
        Callout = callout;
        Changed?.Invoke(this, EventArgs.Empty);
    }
}

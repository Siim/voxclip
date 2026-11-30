#if WIN_UI_TESTS
using System.Text.Json.Nodes;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Captions;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.Media;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.VoiceLab;
using VoxClip.Media.Pipeline;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Ui.Tests;

/// <summary>Clip semantics for the clips-first pane (ADR-R29): numbering, suggestions, one-step AI results and the summary
/// line; design §2, §3.5 and §6.2. The core reducer is unchanged.</summary>
public sealed class ClipSemanticsTests
{
    private static Project Fixture(string name, string group = "projects")
    {
        for (var directory = new DirectoryInfo(AppContext.BaseDirectory); directory is not null; directory = directory.Parent)
        {
            var path = Path.Combine(directory.FullName, "shared", "fixtures", group, name);
            if (File.Exists(path)) return ProjectSerialization.Deserialize(File.ReadAllText(path));
        }
        throw new FileNotFoundException("Shared project fixture not found.", name);
    }

    internal static EditorViewModel Story() => new(Fixture("story-project.voxclip", "story-clips"));
    internal static EditorViewModel RecordingStory() => new(Fixture("two-recordings.voxclip", "recordings"));
    internal static EditorViewModel RecordingReference() => new(Fixture("reference-recordings.voxclip", "recordings"));

    [Theory]
    [InlineData("missing")]
    [InlineData("deleted")]
    [InlineData("relative")]
    [InlineData("beside primary")]
    public async Task ReplacedRecordingUsesTheOriginalOrOffersLocate(string location)
    {
        var ct = TestContext.Current.CancellationToken;
        var directory = Directory.CreateTempSubdirectory("voxclip-recording-identity-");
        try
        {
            var media = directory.CreateSubdirectory("media");
            var oldDirectory = directory.CreateSubdirectory("old");
            var old = Path.Combine(oldDirectory.FullName, "0010.mp4");
            var sibling = Path.Combine(media.FullName, "0010.mp4");
            var relative = Path.Combine(directory.FullName, "relative.mp4");
            var copy = location == "relative" ? relative : sibling;
            var relocated = location is "relative" or "beside primary";
            var original = "original"u8.ToArray();
            await File.WriteAllBytesAsync(old, original, ct);
            var store = new ProjectStore();
            var key = await store.ComputeContentKeyAsync(old, null, ct);
            if (location == "deleted") File.Delete(old);
            else
            {
                await File.WriteAllBytesAsync(old, "replaced"u8.ToArray(), ct);
                await File.WriteAllBytesAsync(relative, "replaced"u8.ToArray(), ct);
            }
            if (relocated) await File.WriteAllBytesAsync(copy, original, ct);
            var oldPrimary = Path.Combine(oldDirectory.FullName, "0007.mp4");
            var primaryPath = Path.Combine(media.FullName, "0007.mp4");
            await File.WriteAllBytesAsync(oldPrimary, "replaced"u8.ToArray(), ct);
            await File.WriteAllBytesAsync(primaryPath, "primary!"u8.ToArray(), ct);

            var project = RecordingOpening().Project;
            var source = project.Media.AdditionalSources!.First() with { AbsolutePath = old, RelativePath = "relative.mp4",
                ContentKey = key, SizeBytes = original.Length };
            var primary = project.Media.Source with { AbsolutePath = oldPrimary, RelativePath = "media/0007.mp4",
                ContentKey = await store.ComputeContentKeyAsync(primaryPath, null, ct), SizeBytes = original.Length };
            project = project with { Media = project.Media with
            {
                Source = primary,
                AdditionalSources = [source], SpokenSources = [project.Media.SpokenSources!.Single() with { SourceKey = key }],
            } };
            var path = Path.Combine(directory.FullName, "story.voxclip");
            var model = new EditorViewModel(project);
            var verified = await model.RefreshRecordingMediaAsync(store, path, oldPrimary, ct);
            Assert.Equal(!relocated, model.RecordingOffersLocate(key));
            var available = await RecordingRendering.AvailableAsync(project, store, path, ct);
            var clock = ProjectClock.Build(project);
            var region = clock.Regions.Single(region => region.Key == key);
            var plan = new EditPlan(clock.SampleRate, clock.TotalSamples, [], [new(region.OffsetSamples, region.EndSample)], region.DurationSamples, []);
            var render = new ComposeSnapshot(MediaInfo.FromReference(primary), plan, null, new(new(320, 180), 30, 500_000));
            if (relocated)
            {
                Assert.Null(model.RecordingUnavailable(key));
                Assert.Equal(copy, model.ResolvedRecordingPath(source));
                Assert.Equal(copy, available[key].AbsolutePath);
                Assert.Equal(copy, Assert.Single((await RecordingRendering.BindAsync(project, render, store, path, ct)).SpanSources).Path);
                Assert.Equal(copy, Assert.Single((await RecordingRendering.BindAsync(project, render, store, path, ct, verified)).SpanSources).Path);
            }
            else
            {
                var reason = location == "deleted" ? "0010 is missing. Locate it to use its words."
                    : "0010 changed on disk. Locate the original to use its words.";
                Assert.Equal(reason, model.RecordingUnavailable(key));
                Assert.DoesNotContain(key, available.Keys);
                var failure = await Assert.ThrowsAsync<RecordingSourceMissingException>(
                    () => RecordingRendering.BindAsync(project, render, store, path, ct, verified));
                Assert.True(model.TryReportMissingPreviewRecording(failure));
                Assert.False(model.IsReadOnly);
                Assert.True(model.RecordingOffersLocate(key));
                Assert.Equal(reason, model.Notice);
                var part = Assert.Single(model.ClipParts);
                var version = Assert.Single(model.RecordingVersions(part));
                Assert.False(model.UseRecordingVersion(part.Id, version));
                Assert.Null(model.RecordingVersionPreview(part.Id, version));
                Assert.False(await model.LocateRecordingAsync(store, source, old, path, project.Media.Source.AbsolutePath, ct));
                Assert.Equal("Choose the original file for 0010. Your edits are safe.", model.Notice);
                var chosen = Path.Combine(directory.FullName, "original.mp4");
                await File.WriteAllBytesAsync(chosen, original, ct);
                Assert.True(await model.LocateRecordingAsync(store, source, chosen, path, project.Media.Source.AbsolutePath, ct));
                Assert.Null(model.RecordingUnavailable(key));
                Assert.False(model.RecordingOffersLocate(key));
                Assert.Equal(project.Edits, model.Project.Edits);
                var recovered = await model.RefreshRecordingMediaAsync(store, path, oldPrimary, ct, model.Project);
                Assert.Equal(chosen, Assert.Single((await RecordingRendering.BindAsync(model.Project, render, store, path, ct, recovered)).SpanSources).Path);
                await File.WriteAllBytesAsync(chosen, "replaced"u8.ToArray(), ct);
                await model.RefreshRecordingMediaAsync(store, path, project.Media.Source.AbsolutePath, ct);
                Assert.True(model.RecordingOffersLocate(key));
            }
        }
        finally { directory.Delete(recursive: true); }
    }

    [Theory]
    [InlineData("Play")]
    [InlineData("Export")]
    [InlineData("Make it postable")]
    [InlineData("Rewrite")]
    public async Task ChangedRecordingHoldsOnlyDependentActions(string action)
    {
        var ct = TestContext.Current.CancellationToken;
        var directory = Directory.CreateTempSubdirectory("voxclip-recording-actions-");
        try
        {
            var (project, projectPath, source) = await RecordingRefreshFixtureAsync(directory.FullName, ct);
            var primary = project.Edits.Clips.Single();
            var companion = new ClipRange("companion", "r2.w1", "r2.w7", null, ClipOrigin.Manual, null, null, true);
            var model = new EditorViewModel(project with { Edits = project.Edits with { Clips = [primary, companion], ActiveClipId = companion.Id } });
            model.MakeIt.Services = new VoxClip.Core.Tests.Tracks.WinUi.MakeItPostableTests.Stub().Services();
            var store = new ProjectStore();
            await model.RefreshRecordingMediaAsync(store, projectPath, project.Media.Source.AbsolutePath, ct);
            Assert.Null(model.PlaybackRecordingReason);
            Assert.Null(model.ExportBlocked(false, false, companion.Id));
            Assert.True(model.CanMakeItPostable(companion.Id));

            await File.WriteAllBytesAsync(source.AbsolutePath, "replacement"u8.ToArray(), ct);
            await model.RefreshRecordingMediaAsync(store, projectPath, project.Media.Source.AbsolutePath, ct);
            const string reason = "0010 changed on disk. Locate the original to use its words.";
            Assert.Equal(reason, model.RecordingUnavailable(source.ContentKey));
            switch (action)
            {
                case "Play": Assert.Equal(reason, model.PlaybackRecordingReason); break;
                case "Export":
                    Assert.Null(model.ExportBlocked(false, false, primary.Id));
                    Assert.Equal(reason, model.ExportBlocked(false, false, companion.Id));
                    break;
                case "Make it postable":
                    Assert.True(model.CanMakeItPostable(primary.Id));
                    Assert.False(model.CanMakeItPostable(companion.Id));
                    Assert.Equal(reason, model.MakeItRecordingReason(companion.Id));
                    Assert.False(model.MakeItPostable(companion.Id));
                    break;
                default: Assert.Equal(reason, model.RecordingVoiceReason(companion.Id)); break;
            }

            var located = Path.Combine(directory.FullName, "original-0010.mp4");
            await File.WriteAllBytesAsync(located, "original"u8.ToArray(), ct);
            Assert.True(await model.LocateRecordingAsync(store, source, located, projectPath, project.Media.Source.AbsolutePath, ct));
            Assert.Null(model.PlaybackRecordingReason);
            Assert.Null(model.ExportBlocked(false, false, companion.Id));
            Assert.True(model.CanMakeItPostable(companion.Id));
            Assert.Contains("Open 0010", model.RecordingVoiceReason(companion.Id));
        }
        finally { directory.Delete(recursive: true); }
    }

    [Fact]
    public async Task ChangedPrimaryHoldsOnlyScopesUsingIt()
    {
        var ct = TestContext.Current.CancellationToken;
        using var directory = new TempRecordingDirectory();
        var (project, path, companionSource) = await RecordingRefreshFixtureAsync(directory.Path, ct);
        var source = project.Media.Source with { RelativePath = "original/0007.mp4" };
        var primary = project.Edits.Clips.Single();
        var companion = primary with { Id = "companion", StartWordId = "r2.w1", EndWordId = "r2.w7" };
        var model = new EditorViewModel(project with
        {
            Media = project.Media with { Source = source },
            Edits = project.Edits with { Clips = [primary, companion], ActiveClipId = primary.Id },
        });
        model.MakeIt.Services = new VoxClip.Core.Tests.Tracks.WinUi.MakeItPostableTests.Stub().Services();
        var store = new ProjectStore();
        var stage = new PreviewStageState((_, _, _) => { }, _ => { });
        RecordingRenderSource[] primaryBinding = [new(source.ContentKey, "0007", source.AbsolutePath, 0, 48000, 0, 0)];
        RecordingRenderSource[] companionBinding = [new(companionSource.ContentKey, "0010", companionSource.AbsolutePath, 0, 48000, 0, 0)];
        string? PlayHold(RecordingRenderSource[] binding) =>
            stage.RecordingPlaybackHold(model.PlaybackRecordingReason, model.RecordingBindingChanged(binding));
        await model.RefreshRecordingMediaAsync(store, path, source.AbsolutePath, ct);
        Assert.Null(PlayHold(primaryBinding));
        var original = Path.Combine(directory.Path, source.RelativePath!);
        Directory.CreateDirectory(Path.GetDirectoryName(original)!);
        File.Move(source.AbsolutePath, original + ".waiting");
        await File.WriteAllBytesAsync(source.AbsolutePath, "replacement"u8.ToArray(), ct);
        await model.RefreshRecordingMediaAsync(store, path, source.AbsolutePath, ct);

        Assert.True(model.RecordingOffersLocate(source.ContentKey));
        const string reason = "0007 changed on disk. Locate the original to use its words.";
        Assert.Equal(reason, PlayHold(primaryBinding));
        Assert.True(model.RecordingBindingChanged(primaryBinding));
        Assert.False(model.RecordingBindingChanged(companionBinding));
        Assert.Equal(reason, model.ExportBlocked(false, false, primary.Id));
        Assert.Equal(reason, model.MakeItRecordingReason(primary.Id));
        Assert.False(model.CanMakeItPostable(primary.Id));
        Assert.Equal(reason, model.RecordingVoiceReason(primary.Id, wholeScope: true));
        Assert.True(stage.TryReportMissingRecording(model, new RecordingSourceMissingException(source.ContentKey, "0007")));
        Assert.Equal(reason, model.Notice);
        Assert.False(model.IsReadOnly);
        stage.ClearRecordingRetry();
        Assert.Null(model.ExportBlocked(false, false, companion.Id));
        Assert.True(model.CanMakeItPostable(companion.Id));
        Assert.True(model.Apply(new EditOperation.SetActiveClip(companion.Id)));
        Assert.Null(PlayHold(companionBinding));
        Assert.Equal(companionSource.AbsolutePath, await ExportSource(companion.Id));

        File.Move(original + ".waiting", original);
        await model.RefreshRecordingMediaAsync(store, path, source.AbsolutePath, ct);
        Assert.Equal(original, model.ResolvedRecordingPath(source));
        Assert.False(model.RecordingOffersLocate(source.ContentKey));
        Assert.True(model.Apply(new EditOperation.SetActiveClip(primary.Id)));
        Assert.True(model.RecordingBindingChanged(primaryBinding));
        Assert.Null(PlayHold([primaryBinding[0] with { Path = original }]));
        Assert.Null(model.ExportBlocked(false, false, primary.Id));
        Assert.True(model.CanMakeItPostable(primary.Id));
        Assert.Equal(original, await ExportSource(primary.Id));

        async Task<string> ExportSource(string id)
        {
            var route = new ExportDialogRouting(model, id, 0, 0, 0, false, directory.Path, "{clip}");
            var job = await route.JobAsync(route.Targets.Single(), async (scopedProject, state, token) =>
            {
                var media = MediaInfo.FromReference(source);
                var compose = new ComposeSnapshot(media, ExportRenderInput.Plan(media, state), null, new(new(320, 180), 30, 500_000));
                var resolutions = await model.RefreshRecordingMediaAsync(store, path, media.Path, token, scopedProject);
                return await RecordingRendering.BindAsync(scopedProject, compose, store, path, token, resolutions);
            }, ct);
            using var reads = await route.OpenSourcesAsync(job.Snapshot, store, ct);
            return Assert.Single(job.Snapshot.SpanSources.Select(recording => recording.Path).Distinct());
        }
    }

    [Fact]
    public async Task PrimaryBindFailureUsesTheSnapshotsResolutionAfterAnOverlappingRefresh()
    {
        var ct = TestContext.Current.CancellationToken;
        using var directory = new TempRecordingDirectory();
        var (project, path, _) = await RecordingRefreshFixtureAsync(directory.Path, ct);
        var model = new EditorViewModel(project);
        var store = new ProjectStore();
        var media = MediaInfo.FromReference(project.Media.Source);
        await model.RefreshRecordingMediaAsync(store, path, media.Path, ct);

        var original = await File.ReadAllBytesAsync(media.Path, ct);
        await File.WriteAllBytesAsync(media.Path, "replacement on disk"u8.ToArray(), ct);
        var checkedPrimary = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var finishCheck = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var delayedStore = new RecordingStore(async (reference, candidate, token) =>
        {
            var resolution = await store.CheckRecordingAsync(reference, candidate, token);
            if (reference.ContentKey == project.Media.Source.ContentKey)
            {
                checkedPrimary.SetResult();
                await finishCheck.Task.WaitAsync(token);
            }
            return resolution;
        });
        var pending = model.RefreshRecordingMediaAsync(delayedStore, path, media.Path, ct, project);
        try
        {
            await checkedPrimary.Task.WaitAsync(ct);
            await File.WriteAllBytesAsync(media.Path, original, ct);
            await model.RefreshRecordingMediaAsync(store, path, media.Path, ct);
        }
        finally { finishCheck.SetResult(); }
        var resolutions = await pending;

        Assert.Equal(media.Path, model.ResolvedRecordingPath(project.Media.Source));
        var snapshot = new ComposeSnapshot(media, TimelineLayout.Plan(model), null, new(new(320, 180), 30, 500_000));
        var failure = await Assert.ThrowsAsync<RecordingSourceMissingException>(
            () => RecordingRendering.BindAsync(project, snapshot, store, path, ct, resolutions));
        var stage = new PreviewStageState((_, _, _) => { }, _ => { });
        Assert.True(stage.TryReportMissingRecording(model, failure));
        Assert.Equal("0007 changed on disk. Locate the original to use its words.", stage.RecordingRetryReason);
    }

    [Fact]
    public async Task RestoringThePrimaryRetriesTheFailedClipSwitchEvenWithoutAPreviousHold()
    {
        var ct = TestContext.Current.CancellationToken;
        using var directory = new TempRecordingDirectory();
        var (project, path, _) = await RecordingRefreshFixtureAsync(directory.Path, ct);
        var primary = project.Edits.Clips.Single();
        var companion = primary with { Id = "companion", StartWordId = "r2.w1", EndWordId = "r2.w7" };
        var model = new EditorViewModel(project with
        {
            Edits = project.Edits with { Clips = [primary, companion], ActiveClipId = companion.Id },
        });
        var store = new ProjectStore();
        var media = MediaInfo.FromReference(project.Media.Source);
        var stage = new PreviewStageState((_, _, _) => { }, _ => { });
        var original = await File.ReadAllBytesAsync(media.Path, ct);
        await File.WriteAllBytesAsync(media.Path, "replacement on disk"u8.ToArray(), ct);
        var resolutions = await model.RefreshRecordingMediaAsync(store, path, media.Path, ct);
        var lastReason = model.PlaybackRecordingReason;
        Assert.Null(lastReason);

        Assert.True(model.Apply(new EditOperation.SetActiveClip(primary.Id)));
        var snapshot = new ComposeSnapshot(media, TimelineLayout.Plan(model), null, new(new(320, 180), 30, 500_000));
        var failure = await Assert.ThrowsAsync<RecordingSourceMissingException>(
            () => RecordingRendering.BindAsync(model.Project, snapshot, store, path, ct, resolutions));
        Assert.True(stage.TryReportMissingRecording(model, failure));

        await File.WriteAllBytesAsync(media.Path, original, ct);
        resolutions = await model.RefreshRecordingMediaAsync(store, path, media.Path, ct);
        Assert.Null(model.PlaybackRecordingReason);
        Assert.NotNull(stage.RecordingPlaybackHold(model.PlaybackRecordingReason, bindingChanged: false));
        Assert.True(stage.TryBeginRecordingPlaybackRefresh(model.RecordingMediaRevision, lastReason, model.PlaybackRecordingReason, bindingChanged: false));
        await RecordingRendering.BindAsync(model.Project, snapshot, store, path, ct, resolutions);
        stage.ClearRecordingRetry();
        Assert.Null(stage.RecordingPlaybackHold(model.PlaybackRecordingReason, bindingChanged: false));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task RestorePublishedBeforeAnOlderBindFailsQueuesOneRetry(bool retryFails)
    {
        var ct = TestContext.Current.CancellationToken;
        using var directory = new TempRecordingDirectory();
        var (project, path, _) = await RecordingRefreshFixtureAsync(directory.Path, ct);
        var primary = project.Edits.Clips.Single();
        var companion = primary with { Id = "companion", StartWordId = "r2.w1", EndWordId = "r2.w7" };
        var model = new EditorViewModel(project with
        {
            Edits = project.Edits with { Clips = [primary, companion], ActiveClipId = companion.Id },
        });
        var store = new ProjectStore();
        var media = MediaInfo.FromReference(project.Media.Source);
        var stage = new PreviewStageState((_, _, _) => { }, _ => { }) { ShowsPlayer = true };
        var original = await File.ReadAllBytesAsync(media.Path, ct);
        await File.WriteAllBytesAsync(media.Path, "replacement on disk"u8.ToArray(), ct);
        var stale = await model.RefreshRecordingMediaAsync(store, path, media.Path, ct);
        var lastReason = model.PlaybackRecordingReason;
        Assert.Null(lastReason);

        Func<Task>? queuedBind = null;
        var restored = stale;
        Assert.True(model.Apply(new EditOperation.SetActiveClip(primary.Id)));
        var snapshot = new ComposeSnapshot(media, TimelineLayout.Plan(model), null, new(new(320, 180), 30, 500_000));
        model.PropertyChanged += (_, args) =>
        {
            if (args.PropertyName == nameof(EditorViewModel.RecordingMediaRevision)) RefreshPlayback();
        };
        var releaseBind = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var olderBind = BindAsync(stale, releaseBind.Task);

        var changedRevision = model.RecordingMediaRevision;
        await File.WriteAllBytesAsync(media.Path, original, ct);
        restored = await model.RefreshRecordingMediaAsync(store, path, media.Path, ct);
        var restoredRevision = model.RecordingMediaRevision;
        Assert.True(restoredRevision > changedRevision);
        Assert.Null(model.PlaybackRecordingReason);
        Assert.Null(queuedBind);

        releaseBind.SetResult();
        await olderBind;
        Assert.Equal(restoredRevision, model.RecordingMediaRevision);
        Assert.NotNull(stage.RecordingPlaybackHold(model.PlaybackRecordingReason, bindingChanged: false));
        var retry = Assert.IsType<Func<Task>>(queuedBind);
        queuedBind = null;
        await retry();

        Assert.Equal(restoredRevision, model.RecordingMediaRevision);
        Assert.Null(queuedBind);
        if (retryFails)
        {
            Assert.NotNull(stage.RecordingPlaybackHold(model.PlaybackRecordingReason, bindingChanged: false));
            Assert.NotNull(stage.RecordingRetryReason);
            Assert.Equal(stage.RecordingRetryReason, stage.StagePreviewError);
        }
        else
        {
            Assert.Null(stage.RecordingPlaybackHold(model.PlaybackRecordingReason, bindingChanged: false));
            Assert.Null(stage.StagePreviewError);
        }

        void RefreshPlayback()
        {
            var reason = model.PlaybackRecordingReason;
            var shouldRefresh = stage.TryBeginRecordingPlaybackRefresh(model.RecordingMediaRevision, lastReason, reason, bindingChanged: false);
            lastReason = reason;
            if (!shouldRefresh) return;
            Assert.Null(queuedBind);
            queuedBind = () => BindAsync(retryFails ? stale : restored);
        }

        async Task BindAsync(IReadOnlyDictionary<MediaReference, RecordingMediaResolution> resolutions, Task? release = null)
        {
            if (release is not null) await release;
            try
            {
                var bound = await RecordingRendering.BindAsync(model.Project, snapshot, store, path, ct, resolutions);
                Assert.Contains(bound.SpanSources, source => source.ContentKey == project.Media.Source.ContentKey);
                stage.ClearRecordingRetry();
            }
            catch (RecordingSourceMissingException exception)
            {
                Assert.True(stage.TryReportMissingRecording(model, exception));
                await stage.RecheckMissingRecordingAsync(model, () => model.RefreshRecordingMediaAsync(store, path, media.Path, ct), RefreshPlayback);
            }
        }
    }

    [Theory]
    [InlineData(true, true, false)]
    [InlineData(true, false, false)]
    [InlineData(true, true, true)]
    [InlineData(true, false, true)]
    [InlineData(false, false, false)]
    public async Task LocatePrimaryRequiresTheOriginalWhileCompanionsRemain(bool multiRecording, bool exactMatch, bool removeSpokenCompanion)
    {
        var ct = TestContext.Current.CancellationToken;
        using var directory = new TempRecordingDirectory();
        var (project, projectPath, companion) = await RecordingRefreshFixtureAsync(directory.Path, ct);
        var store = new ProjectStore();
        if (multiRecording)
        {
            var extra = Path.Combine(directory.Path, "0014.mp4");
            await File.WriteAllBytesAsync(extra, "other take"u8.ToArray(), ct);
            project = project with { Media = project.Media with { AdditionalSources = [companion,
                companion with { AbsolutePath = extra, ContentKey = await store.ComputeContentKeyAsync(extra, null, ct), SizeBytes = 10 }] } };
        }
        else project = project with { Media = new(project.Media.Source) };
        var source = project.Media.Source;
        var selected = Path.Combine(directory.Path, "selected.mp4");
        File.Move(source.AbsolutePath, selected);
        if (!exactMatch) await File.WriteAllBytesAsync(selected, "replacement"u8.ToArray(), ct);
        var model = new EditorViewModel(project);
        if (removeSpokenCompanion)
        {
            Assert.True(model.RemoveRecording(companion.ContentKey));
            Assert.False(model.HasSpokenCompanions);
            Assert.Contains(companion, model.Project.Media.AdditionalSources!);
            project = model.Project;
        }
        var stage = new PreviewStageState((_, _, _) => { }, _ => { });
        var missing = new RecordingSourceMissingException(source.ContentKey, "0007");
        await model.RefreshRecordingMediaAsync(store, projectPath, source.AbsolutePath, ct);
        stage.RecordingRebinding = true;
        Assert.False(stage.TryReportMissingRecording(model, missing));
        Assert.False(stage.TryReportLoadFailure(missing, source.ContentKey));
        Assert.False(stage.RecordingRebinding);
        if (multiRecording && exactMatch && !removeSpokenCompanion)
        {
            await File.WriteAllBytesAsync(source.AbsolutePath, "replacement"u8.ToArray(), ct);
            await model.RefreshRecordingMediaAsync(store, projectPath, source.AbsolutePath, ct);
            Assert.True(model.RecordingOffersLocate(source.ContentKey));
        }
        else model.SetMediaUnavailable(true);

        var choices = new Queue<string>([selected]);
        var probes = 0;
        var confirmations = 0;
        var located = await model.RelinkAsync(store, projectPath,
            () => Task.FromResult(choices.TryDequeue(out var path) ? path : null),
            path => { probes++; return Task.FromResult(MediaInfo.FromReference(source with { AbsolutePath = path })); },
            () => { confirmations++; return Task.FromResult(true); }, ct);

        Assert.Equal(multiRecording ? 0 : 1, confirmations);
        Assert.Equal(exactMatch || !multiRecording ? 1 : 0, probes);
        Assert.Equal(exactMatch || !multiRecording, located);
        if (located)
        {
            Assert.Equal(selected, model.Project.Media.Source.AbsolutePath);
            Assert.Equal(exactMatch, model.Project.Media.Source.ContentKey == source.ContentKey);
            Assert.Equal(project.Media.AdditionalSources, model.Project.Media.AdditionalSources);
            Assert.Equal(project.Media.SpokenSources, model.Project.Media.SpokenSources);
            Assert.Equal(project.Edits, model.Project.Edits);
            Assert.False(model.IsReadOnly);
            Assert.Null(model.PlaybackRecordingReason);
            if (multiRecording)
            {
                Assert.False(model.RecordingOffersLocate(source.ContentKey));
                Assert.Equal(selected, model.ResolvedRecordingPath(model.Project.Media.Source));
            }
            var saved = (await store.LoadAsync(projectPath, ct)).Project;
            Assert.Equal(selected, saved.Media.Source.AbsolutePath);
            Assert.Equal(project.Media.AdditionalSources?.Select(reference => reference.ContentKey),
                saved.Media.AdditionalSources?.Select(reference => reference.ContentKey));
            Assert.Equal(project.Media.SpokenSources?.Select(reference => reference.SourceKey),
                saved.Media.SpokenSources?.Select(reference => reference.SourceKey));
        }
        else
        {
            Assert.Same(project, model.Project);
            Assert.False(File.Exists(projectPath));
            Assert.Equal("Choose the original file for 0007. Your edits are safe.", model.Notice);
        }
    }

    [Fact]
    public void APreviewRebindDisablesRangeAndCutPlaybackWithoutRemovingTheSelection()
    {
        var model = RecordingOpening();
        model.Select(model.Index("w2"));
        model.Select(model.Index("w4"), extend: true);
        Assert.True(model.CanPreviewCut);
        Assert.Null(model.TimelinePlayRangeReason);

        const string reason = "Rebinding the original recording…";
        model.SetRecordingTransportHold(reason);
        Assert.Equal(reason, model.TimelinePlayRangeReason);
        Assert.False(model.CanPreviewCut);
        Assert.Null(model.PreviewCutRange());
        Assert.False(model.PlayTimelineRange());
        Assert.True(model.HasSelection);

        model.SetRecordingTransportHold(null);
        Assert.True(model.CanPreviewCut);
        Assert.Null(model.TimelinePlayRangeReason);
    }

    [Fact]
    public async Task ResolvedPreviewPathChangeHoldsPlaybackThroughFailureAndRetry()
    {
        var ct = TestContext.Current.CancellationToken;
        using var directory = new TempRecordingDirectory();
        var (project, path, companion) = await RecordingRefreshFixtureAsync(directory.Path, ct);
        var source = companion with { RelativePath = "relocated/0010.mp4" };
        var model = new EditorViewModel(project with { Media = project.Media with { AdditionalSources = [source] } });
        var store = new ProjectStore();
        var primaryPath = project.Media.Source.AbsolutePath;
        var stage = new PreviewStageState((_, _, _) => { }, _ => { }) { ShowsPlayer = false };
        var initialSource = new RecordingRenderSource(source.ContentKey, "0010", source.AbsolutePath, 0, 48000, 0, 0);
        RecordingRenderSource[] bound = [initialSource];
        await model.RefreshRecordingMediaAsync(store, path, primaryPath, ct);
        string? Hold() => stage.RecordingPlaybackHold(model.PlaybackRecordingReason, model.RecordingBindingChanged(bound));
        Assert.Null(Hold());

        var relocated = Path.Combine(directory.Path, source.RelativePath!);
        Directory.CreateDirectory(Path.GetDirectoryName(relocated)!);
        File.Move(source.AbsolutePath, relocated);
        await model.RefreshRecordingMediaAsync(store, path, primaryPath, ct);
        Assert.False(model.RecordingOffersLocate(source.ContentKey));
        Assert.Equal("Rebinding the original recording…", Hold());

        stage.RecordingRebinding = true;
        bound = [];
        const string failure = "Could not reload the preview. Your edits are saved.";
        stage.LoadFailed(new IOException(), failure);
        Assert.Null(stage.StagePreviewError);
        Assert.Equal(failure, stage.RecordingRetryReason);
        Assert.Equal(failure, Hold());
        var revision = model.RecordingMediaRevision;
        await model.RefreshRecordingMediaAsync(store, path, primaryPath, ct);
        Assert.Equal(revision, model.RecordingMediaRevision);
        Assert.Equal(failure, stage.RecordingRetryReason);

        stage.Cleared();
        Assert.Equal(failure, Hold());
        bound = [initialSource with { Path = relocated }];
        stage.ClearRecordingRetry();
        Assert.Null(Hold());
        Assert.Null(stage.RecordingRetryReason);
    }

    [Fact]
    public async Task ACompanionThatReturnsAfterBindingFailsStillOffersReloadPreview()
    {
        var ct = TestContext.Current.CancellationToken;
        using var directory = new TempRecordingDirectory();
        var (project, path, companion) = await RecordingRefreshFixtureAsync(directory.Path, ct);
        var source = companion with { RelativePath = "relocated/0010.mp4" };
        var model = new EditorViewModel(project with { Media = project.Media with { AdditionalSources = [source] } });
        var store = new ProjectStore();
        var media = MediaInfo.FromReference(project.Media.Source);
        var clock = ProjectClock.Build(model.Project);
        var region = clock.Regions.Single(region => region.Key == source.ContentKey);
        var plan = new EditPlan(clock.SampleRate, clock.TotalSamples, [], [new(region.OffsetSamples, region.EndSample)], region.DurationSamples, []);
        var snapshot = new ComposeSnapshot(media, plan, null, new(new(320, 180), 30, 500_000));
        Task<ComposeSnapshot> Bind() => RecordingRendering.BindAsync(model.Project, snapshot, store, path, ct);
        var original = await Bind();

        var relocated = Path.Combine(directory.Path, source.RelativePath!);
        Directory.CreateDirectory(Path.GetDirectoryName(relocated)!);
        File.Move(source.AbsolutePath, relocated);
        await model.RefreshRecordingMediaAsync(store, path, media.Path, ct);
        Assert.True(model.RecordingBindingChanged(original.SpanSources));

        File.Delete(relocated);
        var failure = await Assert.ThrowsAsync<RecordingSourceMissingException>(Bind);
        var stage = new PreviewStageState((_, _, _) => { }, _ => { });
        Assert.True(stage.TryReportMissingRecording(model, failure));
        await File.WriteAllBytesAsync(relocated, "original"u8.ToArray(), ct);
        var revision = model.RecordingMediaRevision;
        await model.RefreshRecordingMediaAsync(store, path, media.Path, ct);
        Assert.Equal(revision, model.RecordingMediaRevision);
        Assert.False(model.RecordingOffersLocate(source.ContentKey));
        Assert.Equal(failure.Message, stage.RecordingRetryReason);
        Assert.Equal(failure.Message, stage.RecordingPlaybackHold(model.PlaybackRecordingReason, false));

        stage.Cleared();
        Assert.Equal(failure.Message, stage.RecordingRetryReason);
        var rebound = await Bind();
        stage.ClearRecordingRetry();
        Assert.Null(stage.RecordingRetryReason);
        Assert.Null(stage.RecordingPlaybackHold(model.PlaybackRecordingReason, model.RecordingBindingChanged(rebound.SpanSources)));
    }

    [Theory]
    [InlineData("held scope")]
    [InlineData("healthy scope")]
    [InlineData("new hold")]
    [InlineData("new engine")]
    [InlineData("hold during seek")]
    [InlineData("unchanged")]
    public async Task SeekAndPlayOnlyReachesTheCurrentPlayableScopeAndEngine(string change)
    {
        var ct = TestContext.Current.CancellationToken;
        using var directory = new TempRecordingDirectory();
        var (project, path, source) = await RecordingRefreshFixtureAsync(directory.Path, ct);
        var primary = project.Edits.Clips.Single();
        var companion = new ClipRange("companion", "r2.w1", "r2.w7", null, ClipOrigin.Manual, null, null, false);
        var model = new EditorViewModel(project with { Edits = project.Edits with { Clips = [primary, companion] } });
        var media = MediaInfo.FromReference(project.Media.Source);
        var store = new ProjectStore();
        if (change == "new hold") Assert.True(model.SetScope(companion.Id));
        else if (change != "healthy scope") File.Delete(source.AbsolutePath);
        await model.RefreshRecordingMediaAsync(store, path, media.Path, ct);
        if (change is not ("new hold" or "healthy scope")) Assert.NotNull(model.RecordingUnavailable(source.ContentKey));
        Assert.Null(model.PlaybackRecordingReason);

        var snapshot = new ComposeSnapshot(media, TimelineLayout.Plan(model), null, new(new(320, 180), 30, 500_000));
        var pending = new TaskCompletionSource<ComposeSnapshot>(TaskCreationOptions.RunContinuationsAsynchronously);
        var original = new SeekPreview();
        var current = original;
        string? rebindHold = null;
        if (change == "hold during seek") original.OnSeek = () => rebindHold = "Rebinding";
        var seek = model.SeekPreviewAsync(0, 0.5, () => current, _ => pending.Task, () => rebindHold ?? model.PlaybackRecordingReason, ct,
            engine => engine.PlayAsync(ct));
        Assert.False(seek.IsCompleted);
        if (change == "held scope")
        {
            Assert.True(model.SetScope(companion.Id));
            Assert.NotNull(model.PlaybackRecordingReason);
        }
        if (change == "healthy scope")
        {
            Assert.True(model.SetScope(companion.Id));
            Assert.Null(model.PlaybackRecordingReason);
        }
        if (change == "new hold")
        {
            File.Delete(source.AbsolutePath);
            await model.RefreshRecordingMediaAsync(store, path, media.Path, ct);
            Assert.NotNull(model.PlaybackRecordingReason);
        }
        if (change == "new engine") current = new SeekPreview();
        pending.SetResult(snapshot);
        var landed = await seek;

        if (change is "unchanged" or "hold during seek")
        {
            Assert.Equal([(0.5, true)], original.Seeks);
            Assert.Equal(change == "unchanged" ? 1 : 0, original.Plays);
            Assert.Equal(change == "unchanged" ? 0.5 : (double?)null, landed);
        }
        else
        {
            Assert.Empty(original.Seeks);
            Assert.Empty(current.Seeks);
            Assert.Equal(0, original.Plays);
            Assert.Equal(0, current.Plays);
        }
    }

    internal sealed class SeekPreview : IPreviewEngine
    {
        internal List<(double Time, bool Exact)> Seeks { get; } = [];
        internal int Plays { get; private set; }
        internal Action? OnSeek { get; set; }
        public PreviewPosition Position => new(0, 0, false);
        public Task SeekAsync(double editedTime, bool exact, CancellationToken ct) { Seeks.Add((editedTime, exact)); OnSeek?.Invoke(); return Task.CompletedTask; }
        public Task LoadAsync(ComposeSnapshot snapshot, IProgress<MediaProgress>? progress, CancellationToken ct) => throw new NotSupportedException();
        public Task PlayAsync(CancellationToken ct) { Plays++; return Task.CompletedTask; }
        public Task PauseAsync(CancellationToken ct) => throw new NotSupportedException();
        public Task UpdateSnapshotAsync(ComposeSnapshot snapshot, CancellationToken ct) => throw new NotSupportedException();
        public Task UpdateCaptionsAsync(CaptionTrack? captions, CancellationToken ct) => throw new NotSupportedException();
        public IAsyncEnumerable<PreviewFrame> ReadFramesAsync(CancellationToken ct) => throw new NotSupportedException();
        public ValueTask DisposeAsync() => ValueTask.CompletedTask;
    }

    [Theory]
    [InlineData(false, "0010 changed on disk. Locate the original to use its words.")]
    [InlineData(true, "0010 is missing. Locate it to use its words.")]
    public async Task ClipRowRewriteKeepsCompanionSuggestionsUnchanged(bool missing, string locateReason)
    {
        var ct = TestContext.Current.CancellationToken;
        using var directory = new TempRecordingDirectory();
        var (project, path, source) = await RecordingRefreshFixtureAsync(directory.Path, ct);
        var primary = project.Edits.Clips.Single();
        var companion = primary with { Id = "companion", StartWordId = "r2.w1", EndWordId = "r2.w7", Origin = ClipOrigin.Ai, Selected = false };
        var model = new EditorViewModel(project with { Edits = project.Edits with { Clips = [primary, companion] } });
        model.Tones = new(RewriteToneCatalog.Load(SharedResources.ResolveRoot()), () => [], _ => Task.CompletedTask);
        var tone = model.RewriteStripItems[0];
        var requests = new List<RewriteAsRequest>();
        model.RewriteAsRequested += (_, request) => requests.Add(request);
        var store = new ProjectStore();
        await model.RefreshRecordingMediaAsync(store, path, project.Media.Source.AbsolutePath, ct);
        const string capabilityReason = "Voice changes work on 0007's words for now. Open 0010 on its own to change its voice.";
        AssertRewriteBlocked(capabilityReason);

        if (missing) File.Delete(source.AbsolutePath);
        else await File.WriteAllBytesAsync(source.AbsolutePath, "replacement"u8.ToArray(), ct);
        await model.RefreshRecordingMediaAsync(store, path, project.Media.Source.AbsolutePath, ct);
        AssertRewriteBlocked(locateReason);
        Assert.Null(model.ClipRowRewriteReason(primary.Id));
        Assert.Null(model.ClipRowRevoiceReason(primary.Id));
        Assert.Equal("Use a whole-take revoice first.", model.ClipRowRevoiceReason(primary.Id, redo: true));
        Assert.True(model.RewriteClipAs(tone, primary.Id));
        Assert.Equal(primary.Id, Assert.Single(requests).ClipId);
        requests.Clear();

        var original = Path.Combine(directory.Path, "original-0010.mp4");
        await File.WriteAllBytesAsync(original, "original"u8.ToArray(), ct);
        Assert.True(await model.LocateRecordingAsync(store, source, original, path, project.Media.Source.AbsolutePath, ct));
        AssertRewriteBlocked(capabilityReason);

        void AssertRewriteBlocked(string reason)
        {
            var before = model.Project;
            Assert.Equal(reason, model.ClipRowRewriteReason(companion.Id));
            Assert.Equal(reason, model.ClipRowRevoiceReason(companion.Id));
            Assert.Equal(reason, model.ClipRowRevoiceReason(companion.Id, redo: true));
            Assert.False(model.RewriteClipAs(tone, companion.Id));
            Assert.Same(before, model.Project);
            Assert.Empty(requests);
            Assert.Equal(companion.Id, Assert.Single(model.SuggestedClips).Id);
            Assert.Equal(primary.Id, model.State!.ActiveClipId);
        }
    }

    [Fact]
    public async Task BatchMakeItPostableSendsOnlySuggestionsThatCanRender()
    {
        var ct = TestContext.Current.CancellationToken;
        var directory = Directory.CreateTempSubdirectory("voxclip-recording-batch-");
        try
        {
            var (project, path, source) = await RecordingRefreshFixtureAsync(directory.FullName, ct);
            var primary = project.Edits.Clips.Single() with { Origin = ClipOrigin.Ai, Selected = false };
            var companion = primary with { Id = "companion", StartWordId = "r2.w1", EndWordId = "r2.w7" };
            await File.WriteAllBytesAsync(source.AbsolutePath, "replacement"u8.ToArray(), ct);
            var store = new ProjectStore();
            var stub = new VoxClip.Core.Tests.Tracks.WinUi.MakeItPostableTests.Stub { Gate = new() };
            var model = new EditorViewModel(project with { Edits = project.Edits with { Clips = [companion], ActiveClipId = null } });
            model.MakeIt.Services = stub.Services();
            await model.RefreshRecordingMediaAsync(store, path, project.Media.Source.AbsolutePath, ct);
            Assert.Equal(model.RecordingUnavailable(source.ContentKey), model.MakeTopRecordingReason);
            Assert.False(model.MakeTopPostable());
            Assert.Empty(stub.Requests);

            model = new EditorViewModel(project with { Edits = project.Edits with { Clips = [companion, primary], ActiveClipId = null } });
            model.MakeIt.Services = stub.Services();
            await model.RefreshRecordingMediaAsync(store, path, project.Media.Source.AbsolutePath, ct);
            Assert.True(model.MakeTopPostable(1));
            Assert.NotNull(model.MakeIt.Run(primary.Id));
            Assert.Null(model.MakeIt.Run(companion.Id));
            var run = model.MakeIt.SeriesTask;
            stub.Gate.SetResult();
            if (run is not null) await run;
        }
        finally { directory.Delete(recursive: true); }
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task RecordingRefreshReusesIdentityUntilFileMetadataChanges(bool changeSize)
    {
        var ct = TestContext.Current.CancellationToken;
        var directory = Directory.CreateTempSubdirectory("voxclip-refresh-recording-");
        try
        {
            var (project, projectPath, source) = await RecordingRefreshFixtureAsync(directory.FullName, ct);
            var model = new EditorViewModel(project);
            var primary = project.Media.Source.AbsolutePath;
            var modified = DateTime.UnixEpoch.AddDays(20_000);
            File.SetLastWriteTimeUtc(source.AbsolutePath, modified);
            var checks = 0;
            var store = new RecordingStore(async (reference, path, token) =>
            {
                if (path == source.AbsolutePath) checks++;
                return await new ProjectStore().CheckRecordingAsync(reference, path, token);
            });
            await model.RefreshRecordingMediaAsync(store, projectPath, primary, ct);
            Assert.Equal(source.AbsolutePath, model.ResolvedRecordingPath(source));
            await model.RefreshRecordingMediaAsync(store, projectPath, primary, ct);
            Assert.Equal(1, checks);
            await File.WriteAllBytesAsync(source.AbsolutePath, changeSize ? "replacement"u8.ToArray() : "replaced"u8.ToArray(), ct);
            File.SetLastWriteTimeUtc(source.AbsolutePath, changeSize ? modified : modified.AddSeconds(2));
            await model.RefreshRecordingMediaAsync(store, projectPath, primary, ct);
            Assert.Equal(2, checks);
            Assert.Equal("0010 changed on disk. Locate the original to use its words.", model.RecordingUnavailable(source.ContentKey));
            Assert.True(model.RecordingOffersLocate(source.ContentKey));
        }
        finally { directory.Delete(recursive: true); }
    }

    [Fact]
    public async Task LocatingOriginalAtItsSavedPathSupersedesAnOlderCheck()
    {
        var ct = TestContext.Current.CancellationToken;
        var directory = Directory.CreateTempSubdirectory("voxclip-locate-recording-");
        var resume = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        try
        {
            var (project, projectPath, source) = await RecordingRefreshFixtureAsync(directory.FullName, ct);
            var model = new EditorViewModel(project);
            var primary = project.Media.Source.AbsolutePath;
            var store = new ProjectStore();
            await File.WriteAllBytesAsync(source.AbsolutePath, "replaced"u8.ToArray(), ct);
            await model.RefreshRecordingMediaAsync(store, projectPath, primary, ct);
            File.SetLastWriteTimeUtc(source.AbsolutePath, DateTime.UnixEpoch.AddDays(20_000));
            var checkedOriginal = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var delayed = new RecordingStore(async (reference, path, token) =>
            {
                var resolution = await store.CheckRecordingAsync(reference, path, token);
                if (path == source.AbsolutePath)
                {
                    checkedOriginal.SetResult();
                    await resume.Task.WaitAsync(token);
                }
                return resolution;
            });
            var older = model.RefreshRecordingMediaAsync(delayed, projectPath, primary, ct);
            await checkedOriginal.Task.WaitAsync(ct);
            await File.WriteAllBytesAsync(source.AbsolutePath, "original"u8.ToArray(), ct);
            Assert.True(await model.LocateRecordingAsync(store, source, source.AbsolutePath, projectPath, primary, ct));
            Assert.Equal(source, model.RecordingReference(source.ContentKey));
            resume.SetResult();
            Assert.True((await older)[source].Changed);
            Assert.Equal(source.AbsolutePath, model.ResolvedRecordingPath(source));
            Assert.False(model.RecordingOffersLocate(source.ContentKey));
        }
        finally { resume.TrySetResult(); directory.Delete(recursive: true); }
    }

    [Fact]
    public async Task UntranscribedCompanionsAreProbedWithoutIdentityChecks()
    {
        var ct = TestContext.Current.CancellationToken;
        var directory = Directory.CreateTempSubdirectory("voxclip-companion-recording-");
        try
        {
            var (project, projectPath, source) = await RecordingRefreshFixtureAsync(directory.FullName, ct);
            var companion = source with { AbsolutePath = Path.Combine(directory.FullName, "b-roll.mp4"), RelativePath = null, ContentKey = "companion" };
            await File.WriteAllBytesAsync(companion.AbsolutePath, "different contents"u8.ToArray(), ct);
            project = project with { Media = project.Media with { AdditionalSources = [source, companion] } };
            var model = new EditorViewModel(project);
            var checks = 0;
            var store = new RecordingStore(async (reference, path, token) =>
            {
                if (reference == companion) checks++;
                return await new ProjectStore().CheckRecordingAsync(reference, path, token);
            });
            await model.RefreshRecordingMediaAsync(store, projectPath, project.Media.Source.AbsolutePath, ct);
            Assert.Equal(companion.AbsolutePath, model.ResolvedRecordingPath(companion));
            Assert.Equal(0, checks);
            Assert.False(model.RecordingOffersLocate(companion.ContentKey));
        }
        finally { directory.Delete(recursive: true); }
    }

    private static async Task<(Project Project, string ProjectPath, MediaReference Source)> RecordingRefreshFixtureAsync(string directory, CancellationToken ct)
    {
        var sourcePath = Path.Combine(directory, "0010.mp4");
        await File.WriteAllBytesAsync(sourcePath, "original"u8.ToArray(), ct);
        var key = await new ProjectStore().ComputeContentKeyAsync(sourcePath, null, ct);
        var primaryPath = Path.Combine(directory, "0007.mp4");
        await File.WriteAllBytesAsync(primaryPath, "the primary"u8.ToArray(), ct);
        var primaryKey = await new ProjectStore().ComputeContentKeyAsync(primaryPath, null, ct);
        var project = RecordingOpening().Project;
        var spoken = project.Media.SpokenSources!.Single();
        var source = project.Media.AdditionalSources!.Single(reference => reference.ContentKey == spoken.SourceKey)
            with { AbsolutePath = sourcePath, RelativePath = null, ContentKey = key, SizeBytes = 8 };
        return (project with { Media = project.Media with
        {
            Source = project.Media.Source with { AbsolutePath = primaryPath, RelativePath = null, ContentKey = primaryKey, SizeBytes = 11 },
            AdditionalSources = [source], SpokenSources = [spoken with { SourceKey = key }],
        } }, Path.Combine(directory, "story.voxclip"), source);
    }

    private sealed class TempRecordingDirectory : IDisposable
    {
        private readonly DirectoryInfo directory = Directory.CreateTempSubdirectory("voxclip-recording-primary-");
        public string Path => directory.FullName;
        public void Dispose() => directory.Delete(recursive: true);
    }

    private sealed class RecordingStore(Func<MediaReference, string, CancellationToken, Task<RecordingMediaResolution>> check) : IProjectStore
    {
        private readonly ProjectStore store = new();
        public Task<RecordingMediaResolution> ResolveRecordingAsync(MediaReference source, string projectPath, string? primaryPath, CancellationToken ct,
            Func<MediaReference, string, CancellationToken, Task<RecordingMediaResolution>>? candidateCheck = null) =>
            store.ResolveRecordingAsync(source, projectPath, primaryPath, ct, candidateCheck ?? check);
        public Task<RecordingMediaResolution> CheckRecordingAsync(MediaReference source, string path, CancellationToken ct) => check(source, path, ct);
        public Task<ProjectOpenResult> LoadAsync(string path, CancellationToken ct) => throw new NotSupportedException();
        public Task SaveAsync(Project project, string path, CancellationToken ct) => throw new NotSupportedException();
        public Task<string?> ResolveMediaAsync(MediaReference source, string projectPath, CancellationToken ct) => throw new NotSupportedException();
        public Task<string> ComputeContentKeyAsync(string path, IProgress<double>? progress, CancellationToken ct) => throw new NotSupportedException();
        public Task<ProjectRelinkResult> RelinkAsync(Project project, string path, MediaInfo probe, bool confirmedDifferent, CancellationToken ct) => throw new NotSupportedException();
    }

    [Fact]
    public async Task TurnOffLevelMatchUpdatesTheSharedRenderInputAndUndoRestoresIt()
    {
        var ct = TestContext.Current.CancellationToken;
        var directory = Directory.CreateTempSubdirectory("voxclip-level-match-");
        try
        {
            var fixture = await RecordingStoryFixture.CreateAsync(directory.FullName, ct);
            var spoken = Assert.Single(fixture.Project.Media.SpokenSources!);
            var model = new EditorViewModel(fixture.Project with
            {
                Media = fixture.Project.Media with { SpokenSources = [spoken with { GainDb = -3.2 }] },
            });
            async Task<double> CompanionGain()
            {
                var snapshot = new ComposeSnapshot(fixture.Primary, TimelineLayout.Plan(model), null, new(new(320, 180), 30, 500_000));
                var bound = await RecordingRendering.BindAsync(model.Project, snapshot, new ProjectStore(), fixture.Path, ct);
                return Assert.Single(bound.SpanSources.Where(source => source.ContentKey == spoken.SourceKey).Select(source => source.GainDb).Distinct());
            }

            Assert.Equal(-3.2, await CompanionGain());
            Assert.True(model.StopMatchingRecordingLevel(spoken.SourceKey));
            Assert.Equal("Don't match level", model.UndoActionName);
            Assert.Equal(0, Assert.Single(model.Project.Media.SpokenSources!).GainDb);
            Assert.Equal(0, await CompanionGain());
            Assert.False(model.StopMatchingRecordingLevel(spoken.SourceKey));
            model.Undo();
            Assert.Equal(-3.2, await CompanionGain());
        }
        finally { directory.Delete(recursive: true); }
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task LevelMatchingDoesNotCommitAfterCancellationOrAProjectEdit(bool cancel)
    {
        var project = RecordingReference().Project;
        var spoken = Assert.Single(project.Media.SpokenSources!);
        var source = project.Media.AdditionalSources!.Single(reference => reference.ContentKey == spoken.SourceKey);
        var model = new EditorViewModel(project with { Media = project.Media with { SpokenSources = null } });
        using var job = new CancellationTokenSource();
        var measured = new TaskCompletionSource<RecordingEdit.AddSpokenSource>(TaskCreationOptions.RunContinuationsAsynchronously);
        var adding = model.AddSpokenRecordingAsync(source, spoken.Transcript, (_, _, token) =>
        {
            Assert.Equal(job.Token, token);
            return measured.Task;
        }, job.Token);
        if (cancel) job.Cancel();
        else model.Apply(new EditOperation.SetWordCuts(["w1"], true));
        var before = model.Project;
        measured.SetResult(new(source.ContentKey, spoken.Transcript, GainDb: -3));
        if (cancel) await Assert.ThrowsAnyAsync<OperationCanceledException>(() => adding);
        else Assert.False(await adding);
        Assert.Same(before, model.Project);
        Assert.Null(model.Project.Media.SpokenSources);
    }

    [Fact]
    public void StartFromAndPutBackUseSeparateUndoSteps()
    {
        var model = RecordingReference();
        var original = model.ActiveClip;
        var primary = model.RecordingRegions[0];
        Assert.True(model.StartFromRecording(primary.Key));
        Assert.Equal("Start from recording", model.UndoActionName);
        Assert.Equal(RecordingViewKind.PlayOrder, model.TranscriptRecordingView.Kind);
        var starter = model.ActiveClip;
        var omitted = Assert.Single(model.OmittedRecordingLines);
        Assert.Equal("restart", omitted.Label);
        Assert.True(model.PutBackRecordingLine(omitted));
        Assert.Equal("Add part", model.UndoActionName);
        Assert.Empty(model.OmittedRecordingLines);
        model.Undo();
        Assert.Equal(starter, model.ActiveClip);
        model.Undo();
        Assert.Equal(original, model.ActiveClip);
    }

    [Fact]
    public void PutBackRestoresConsecutiveLeadingRestartsInRecordingOrder()
    {
        var project = RecordingReference().Project;
        var transcript = project.Transcript!;
        var template = transcript.Words[0];
        string[] text = ["One", "more", "time.", "Let", "me", "start", "again.", "We", "can", "ship", "it."];
        var words = text.Select((word, index) => template with
        {
            Id = $"lead{index}", Text = word, Start = index * .2, End = index * .2 + .15, RawStart = null, RawEnd = null,
        }).ToArray();
        var model = new EditorViewModel(project with { Transcript = transcript with { Words = words } });
        Assert.True(model.StartFromRecording(model.RecordingRegions[0].Key));
        Assert.Equal("lead7", Assert.Single(model.ClipParts).Part.StartWordId);
        var original = model.Project;
        Assert.Equal(["lead0", "lead3"], model.OmittedRecordingLines.Select(line => line.Take.StartWordId));
        var shell = new ShellViewModel();
        shell.Update(model, showingHome: false, [], null);
        Assert.Equal([SidebarKind.OmittedRecordingLine, SidebarKind.OmittedRecordingLine, SidebarKind.Outline],
            shell.Rows.Where(row => row.Kind is SidebarKind.OmittedRecordingLine or SidebarKind.Outline).Take(3).Select(row => row.Kind));
        Assert.True(model.PutBackRecordingLine(model.OmittedRecordingLines[0]));
        Assert.Equal(["lead0", "lead7"], model.ClipParts.Select(part => part.Part.StartWordId));
        var firstRestored = model.Project;
        Assert.True(model.PutBackRecordingLine(Assert.Single(model.OmittedRecordingLines)));
        Assert.Equal(("lead0", "lead10"), (Assert.Single(model.ClipParts).Part.StartWordId, model.ClipParts[0].Part.EndWordId));
        Assert.Empty(model.OmittedRecordingLines);
        Assert.Equal("Add part", model.UndoActionName);
        model.Undo();
        Assert.Equal(ProjectSerialization.Serialize(firstRestored), ProjectSerialization.Serialize(model.Project with { ModifiedAt = firstRestored.ModifiedAt }));
        model.Undo();
        Assert.Equal(ProjectSerialization.Serialize(original), ProjectSerialization.Serialize(model.Project with { ModifiedAt = original.ModifiedAt }));
    }

    [Fact]
    public void SevenRecordingActionsMakeTheSharedFivePartClip()
    {
        var vectors = JsonNode.Parse(FixtureLoader.ReadText("fixtures/recordings/command-cases.json"))!;
        var model = RecordingReference();
        var primary = model.RecordingRegions[0];
        var alternate = model.RecordingRegions[1];
        Assert.True(model.StartFromRecording(primary.Key));
        Assert.Equal("Start from recording", model.UndoActionName);
        var starter = model.ActiveClip;
        var started = ProjectSerialization.Serialize(model.Project);
        var line = Assert.Single(model.RecordingClipLines, line => line.FirstId == "w1");
        Assert.True(model.OpenRecordingVersions(line));
        Assert.NotNull(model.RecordingLineAudition(line, alternate.Key));
        Assert.Same(starter, model.ActiveClip);
        Assert.True(model.UseRecordingLineVersion(line, alternate.Key));
        Assert.Equal("Use version", model.UndoActionName);
        var swapped = model.ActiveClip;
        var swappedProject = ProjectSerialization.Serialize(model.Project);
        model.SetOtherRecordingLinesExpanded(true);
        var solo = Assert.Single(model.OtherRecordingLines, run => run.StartWordId == "r2.w18");
        Assert.Equal(vectors["placement"]!.GetValue<string>(), model.RecordingPlacement(solo));
        Assert.NotNull(model.RecordingSoloAudition(solo));
        Assert.Same(swapped, model.ActiveClip);
        Assert.True(model.InsertRecordingLine(solo));
        Assert.Equal("Add part", model.UndoActionName);
        Assert.Equal(vectors["final"]!["ranges"]!.AsArray().Select(pair => (pair![0]!.GetValue<string>(), pair[1]!.GetValue<string>())),
            model.ClipParts.Select(part => (part.Part.StartWordId, part.Part.EndWordId)));
        var final = ProjectSerialization.Serialize(model.Project);
        model.Undo();
        Assert.Equal(swappedProject, ProjectSerialization.Serialize(model.Project));
        Assert.Equal("Use version", model.UndoActionName);
        model.Undo();
        Assert.Equal(started, ProjectSerialization.Serialize(model.Project));
        Assert.Equal("Use version", model.RedoActionName);
        model.Redo();
        Assert.Equal(swappedProject, ProjectSerialization.Serialize(model.Project));
        Assert.Equal("Add part", model.RedoActionName);
        model.Redo();
        Assert.Equal(final, ProjectSerialization.Serialize(model.Project));
    }

    [Fact]
    public void UniqueLineCanGoAtTheEndWhenItsNeighbourIsOutsideTheClip()
    {
        var model = RecordingOpening();
        var solo = Assert.Single(model.OtherRecordingLines, run => run.StartWordId == "r2.w18");
        var before = ProjectSerialization.Serialize(model.Project);
        Assert.EndsWith("isn't in Clip 1. Insert it at the end, then move it.", model.RecordingSoloDisabledReason(solo));
        Assert.Null(model.RecordingSoloAudition(solo));
        Assert.False(model.InsertRecordingLine(solo));
        Assert.Null(model.RecordingSoloDisabledReason(solo, atEnd: true));
        Assert.True(model.InsertRecordingLine(solo, atEnd: true));
        Assert.Equal("Add part", model.UndoActionName);
        Assert.Equal(("r2.w18", "r2.w21"), (model.ClipParts[^1].Part.StartWordId, model.ClipParts[^1].Part.EndWordId));
        model.Undo();
        Assert.Equal(before, ProjectSerialization.Serialize(model.Project));
    }

    [Fact]
    public void LineVersionKeepsPaidLipSyncInTheOriginalAndSelectsOnlyOneCopy()
    {
        var starter = RecordingReference();
        Assert.True(starter.StartFromRecording(starter.RecordingRegions[0].Key));
        var opening = Assert.Single(starter.RecordingClipLines, line => line.FirstId == "w1");
        var voice = Fixture("lipsync-render-v3.voxclip", "voice-lab").VoiceLab;
        var segment = voice.Segments.First(segment => segment.Candidates.Any(candidate => candidate.Recipe?.Video.Mode == VoiceLabVideoMode.Lipsync));
        var candidate = segment.Candidates.First(candidate => candidate.Recipe?.Video.Mode == VoiceLabVideoMode.Lipsync);
        var recipe = candidate.Recipe!;
        var window = recipe.Video with { WindowStartSample = (long)(starter.Words[starter.Index(opening.FirstId)].Start * 48_000) + 480,
            WindowEndSample = (long)(starter.Words[starter.Index(opening.LastId)].End * 48_000) - 480 };
        var paid = voice with { Segments = [segment with { Candidates = [candidate with { Recipe = recipe with { Video = window } }], SelectedCandidateIndex = 0 }] };
        var model = new EditorViewModel(starter.Project with { VoiceLab = paid });
        var line = Assert.Single(model.RecordingClipLines, line => line.FirstId == "w1");
        var alternate = Assert.Single(line.Alternatives);
        var announcements = new List<string>();
        model.Announcement += (_, message) => announcements.Add(message);
        Assert.Contains("keeps the paid lip sync in Clip 1", model.RecordingLineCopyReason(line, alternate.Key));
        Assert.True(model.UseRecordingLineVersion(line, alternate.Key));
        var copyTitle = $"{starter.ActiveClip?.Title ?? "Clip 1"} copy";
        Assert.Equal($"Made {copyTitle} to keep the lip sync", Assert.Single(announcements));
        Assert.Equal(announcements[0], model.Notice);
        Assert.Equal(copyTitle, model.ActiveClip?.Title);
        Assert.Equal(starter.ActiveClip, model.Project.Edits.Clips[0]);
        Assert.Equal("Use version", model.UndoActionName);

        var copiedOpening = Assert.Single(model.RecordingClipLines, line => line.FirstId == "r2.w1");
        Assert.True(model.UseRecordingLineVersion(copiedOpening, starter.RecordingRegions[0].Key));
        Assert.Equal(2, model.Project.Edits.Clips.Count);
        model.Undo();
        model.Undo();
        Assert.Equal(starter.ActiveClip, Assert.Single(model.Project.Edits.Clips));
        Assert.Equal(paid.Segments, model.Project.VoiceLab.Segments);
    }

    internal static EditorViewModel RecordingOpening()
    {
        var project = Fixture("reference-recordings.voxclip", "recordings");
        var clip = new ClipRange("clip-opening", "w1", "w7", null, ClipOrigin.Manual, null, null, true);
        return new(project with { Edits = project.Edits with { ActiveClipId = clip.Id, Clips = [clip] } });
    }

    [Fact]
    public void RecordingPartPickAddsAfterTheSelectedPartAndUndoRestoresTheClip()
    {
        var model = RecordingOpening();
        model.Select(model.Index("w18"));
        model.Select(model.Index("w23"), extend: true);
        Assert.True(model.AddSelectionAsPart());
        var opening = model.ClipParts[0].Id;
        Assert.True(model.SelectPart(opening));
        Assert.True(model.PickPartFrom(model.RecordingRegions[1].Key));
        Assert.Equal("Select words in 0010 to add them to Clip 1 · after part 1", model.PartPickPrompt);
        Assert.Equal(2, model.RecordingPartNumber);
        Assert.False(model.CanAddPart);
        model.Select(model.Index("r2.w18"));
        model.Select(model.Index("r2.w21"), extend: true);
        Assert.True(model.AddSelectionAsPart());
        Assert.Equal("Add part", model.UndoActionName);
        Assert.Equal(["w1", "r2.w18", "w18"], model.ClipParts.Select(part => part.Part.StartWordId));
        Assert.Equal("Clip 1 · 3 parts · from 0007 and 0010", model.StoryRecordingHeading);
        Assert.NotNull(model.PartPickRecording);
        model.Undo();
        Assert.Equal(["w1", "w18"], model.ClipParts.Select(part => part.Part.StartWordId));
        Assert.Equal("Add part", model.RedoActionName);
    }

    [Fact]
    public void RecordingSelectionCannotCrossAGuardGapAndShowsTheInlineReason()
    {
        var model = RecordingOpening();
        Assert.True(model.ChooseRecordingShortcut(0));
        model.Select(model.Index("w27"));
        model.Select(model.Index("r2.w1"), extend: true);
        Assert.False(model.CanAddPart);
        Assert.False(model.AddSelectionAsPart());
        Assert.Equal("A part comes from one recording. Select words in 0007 only.", model.AddPartHelp);
        Assert.Null(model.UndoActionName);
    }

    [Fact]
    public void WholePartVersionUsesTheMatchedRecordingAndUndoesInOneStep()
    {
        var model = RecordingOpening();
        var opening = Assert.Single(model.ClipParts);
        var version = Assert.Single(model.RecordingVersions(opening));
        Assert.Equal("0010", version.Recording.Label);
        Assert.Null(model.RecordingVersionCopyReason(opening, version));
        Assert.True(model.UseRecordingVersion(opening.Id, version));
        var updated = Assert.Single(model.ClipParts);
        Assert.Equal(opening.Id, updated.Id);
        Assert.Equal(("r2.w1", "r2.w11"), (updated.Part.StartWordId, updated.Part.EndWordId));
        Assert.Equal("Use version", model.UndoActionName);
        model.Undo();
        Assert.Equal("w1", Assert.Single(model.ClipParts).Part.StartWordId);
        Assert.Equal("Use version", model.RedoActionName);
    }

    [Fact]
    public void ProposalReasonIncludesThePartNumberAndItsRecording()
    {
        var model = RecordingStory();
        Assert.Equal(["Part 1 · 0010 · A clearer opening"], model.ProposalRecordingReasons(model.ActiveClip!));
    }

    [Fact]
    public async Task MissingVersionStaysVisibleButCannotBeUsedOrAuditioned()
    {
        var directory = Directory.CreateTempSubdirectory("voxclip-missing-version-");
        try
        {
            var project = RecordingOpening().Project;
            var source = project.Media.AdditionalSources!.First() with { AbsolutePath = Path.Combine(directory.FullName, "0010.mp4"), RelativePath = null };
            var primary = Path.Combine(directory.FullName, "0007.mp4");
            project = project with { Media = project.Media with
            {
                Source = project.Media.Source with { AbsolutePath = primary, RelativePath = null }, AdditionalSources = [source],
            } };
            var model = new EditorViewModel(project);
            await model.RefreshRecordingMediaAsync(new ProjectStore(), Path.Combine(directory.FullName, "story.voxclip"),
                primary, TestContext.Current.CancellationToken);
            var part = Assert.Single(model.ClipParts);
            var version = Assert.Single(model.RecordingVersions(part));
            Assert.Equal("0010 is missing. Locate it to use its words.", model.RecordingVersionDisabledReason(part.Id, version));
            Assert.False(model.UseRecordingVersion(part.Id, version));
            Assert.Null(model.RecordingVersionPreview(part.Id, version));
            Assert.Null(model.UndoActionName);
            Assert.True(model.RecordingOffersLocate(source.ContentKey));
        }
        finally { directory.Delete(recursive: true); }
    }

    [Fact]
    public void RemoveRecordingExplainsThePartThatUsesIt()
    {
        var model = RecordingStory();
        var key = model.RecordingRegions[1].Key;
        Assert.Equal("Clip 1 uses 1 part from 0010. Remove that part first.", model.RemoveRecordingReason(key));
        Assert.False(model.RemoveRecording(key));
        Assert.Null(model.UndoActionName);
    }

    [Fact]
    public void StoryOutlineFollowsPlayOrderAndMovesOnePartInAnUndoStep()
    {
        var model = Story();
        var shell = new ShellViewModel();
        shell.Update(model, false, [], null);
        Assert.Equal("2 parts", Assert.Single(model.Clips).PartsBadge);
        Assert.Equal("0:01", Assert.Single(model.Clips).Duration);
        Assert.Equal(["uh the", "So um,"], shell.Rows.Where(row => row.PartId is not null).Select(row => row.Title));
        Assert.Equal("0:03–0:04", model.ClipParts[0].TakeTime);
        Assert.Equal("Select words outside the clip's parts to add them.", shell.Rows.Single(row => row.Key == "action:add-part").Detail);
        Assert.False(shell.Rows.Single(row => row.Key == "action:add-part").IsEnabled);

        string? announcement = null;
        model.Announcement += (_, text) => announcement = text;
        Assert.True(model.MovePart("first", 1));
        Assert.Equal("Part 1 moved to 2 of 2", announcement);
        Assert.Equal("Move part", model.UndoActionName);
        Assert.Equal(["second", "first"], model.ClipParts.Select(part => part.Id));
        model.Undo();
        Assert.Equal(["first", "second"], model.ClipParts.Select(part => part.Id));
    }

    [Fact]
    public void StoryOutlineDropTargetsTheSpaceBeforeOrAfterAPart()
    {
        var model = Story();
        model.Select(8);
        Assert.True(model.AddSelectionAsPart());
        var added = model.SelectedPart!.Id;

        Assert.Null(model.PartDropIndex("first", "second", after: false));
        var destination = model.PartDropIndex("first", "second", after: true);
        Assert.Equal(1, destination);
        Assert.True(model.MovePart("first", destination!.Value));
        Assert.Equal(["second", "first", added], model.ClipParts.Select(part => part.Id));

        destination = model.PartDropIndex(added, "second", after: false);
        Assert.Equal(0, destination);
        Assert.True(model.MovePart(added, destination!.Value));
        Assert.Equal([added, "second", "first"], model.ClipParts.Select(part => part.Id));
    }

    [Fact]
    public void StoryVoiceExplainsBothBlocksAndOffersFreeOrdinaryClips()
    {
        var model = Story();
        Assert.True(model.SelectPart("second"));
        var voice = model.StoryVoice(prices: VoiceLabPrices.Load())!;
        Assert.Equal("Voice changes work on one part at a time. Make a clip of the part first.", voice.RewriteReason);
        Assert.Equal("Lip sync can't run across the 1 seams of a story clip yet. Make a clip of the part first.", voice.LipSyncReason);
        Assert.Equal("Make Clip of Part 2", voice.MakeSelected);
        Assert.Equal("Make Clips of All 2 Parts", voice.MakeAll);
        Assert.True(voice.VoiceAndLipSync > 0);
        Assert.True(voice.LipSync > 0);
        Assert.True(model.MakeClipsOfParts(model.SelectedPart!.Id));
        var ordinary = Assert.Single(model.Clips, clip => clip.Id != "clip-main");
        Assert.Null(ordinary.Clip.Parts);
        Assert.Equal(("w1", "w2"), (ordinary.Clip.StartWordId, ordinary.Clip.EndWordId));
        Assert.Equal("Make clip of part", model.UndoActionName);
        model.Undo();
        Assert.True(model.Apply(new EditOperation.Toggle("w2")));
        Assert.True(model.MakeClipsOfParts());
        Assert.Equal("Make clips of all parts", model.UndoActionName);
        var parts = model.Clips.Where(clip => clip.Id != "clip-main").ToArray();
        Assert.Equal(2, parts.Length);
        Assert.All(parts, part => Assert.Null(part.Clip.Parts));
        Assert.Contains("w2", model.Project.Edits.CutWordIds);
        Assert.Null(model.StoryVoice());
        model.Undo();
        Assert.Single(model.Clips);
    }

    [Fact]
    public void ShowreelBadgeKeepsTheEditedLength()
    {
        var project = Story().Project;
        var clip = Assert.Single(project.Edits.Clips) with { Kind = StoryClipKind.Showreel };
        var model = new EditorViewModel(project with { Edits = project.Edits with { Clips = [clip] } });
        var row = Assert.Single(model.Clips);
        Assert.Equal("reel", row.PartsBadge);
        Assert.Equal("0:01", row.Duration);
    }

    [Fact]
    public void StoryAddsOnlyAnOutsideSelectionAndTrimsTheSelectedPart()
    {
        var model = Story();
        model.Select(1);
        Assert.False(model.AddSelectionAsPart());
        Assert.Equal("Select words outside the clip's parts to add them.", model.AddPartHelp);
        model.Select(8);
        Assert.True(model.AddSelectionAsPart());
        Assert.Equal("Add part", model.UndoActionName);
        Assert.Equal(8, model.SelectedPart!.First);
        Assert.True(model.SelectPart("second"));
        model.Select(2);
        model.SetClipEdgeAtCaret(false);
        Assert.Equal("Trim part", model.UndoActionName);
        Assert.Equal(["w7", "w3", "w9"], model.ClipParts.Select(part => part.Part.EndWordId));
        Assert.True(model.RemovePart(model.ClipParts[2].Id));
        Assert.Equal("Remove part", model.UndoActionName);
        Assert.True(model.RemovePart("first"));
        Assert.False(model.IsStoryClip);
        Assert.False(model.RemovePart(model.SelectedPart!.Id));
        Assert.Equal("A clip needs one part. Remove Clip instead.", model.RemovePartHelp);
    }

    /// <summary>The long take with no clips, no cuts and no earlier clip-finding runs.</summary>
    private static EditorViewModel Clean()
    {
        var project = Fixture("clip-from-long-take.voxclip");
        return new EditorViewModel(project with { Edits = project.Edits with { Clips = [], CutWordIds = [], CutPauseIds = [], ActiveClipId = null }, Ai = project.Ai with { Results = [] } });
    }

    private static string Clip(EditorViewModel model, int first, int last)
    {
        model.Select(first); model.Select(last, true);
        return model.MakeClip()!;
    }

    private static AiResult Result(EditorViewModel model, params (int First, int Last)[] ranges) => new("run-1", DateTimeOffset.UtcNow, "anthropic", "test-model",
        ClipPreset.Best, null, "en", new string('0', 64),
        ranges.Select((range, index) => new AiClip($"Idea {index + 1}", $"Reason {index + 1}", 8 - index, model.Words[range.First].Id, model.Words[range.Last].Id)).ToArray());

    [Fact]
    public void FindClipsAddsSuggestionsAsOneUndoStep()
    {
        var model = Clean();
        var added = model.AddAiResult(Result(model, (0, 3), (5, 8), (10, 14)));
        Assert.Equal(model.SuggestedClips.Select(clip => clip.Id), added);
        Assert.Equal(3, model.SuggestedClips.Count);
        Assert.Empty(model.KeptClips);
        Assert.All(model.Clips, clip => Assert.True(clip.IsSuggested && !clip.Selected));
        Assert.Single(model.Project.Ai.Results);
        Assert.Equal("8/10 · Reason 1", model.Clips[0].ToolTip);

        model.Undo();
        Assert.Empty(model.Clips);
        Assert.False(model.CanUndo);

        model.Redo();
        Assert.Equal(3, model.SuggestedClips.Count);
        Assert.True(model.KeepAll());
        Assert.Equal(3, model.KeptClips.Count);
        Assert.Empty(model.SuggestedClips);
        model.Undo();
        Assert.Equal(3, model.SuggestedClips.Count);
    }

    [Fact]
    public void KeptClipsAreNumberedBeforeSuggestions()
    {
        var model = Clean();
        var late = Clip(model, 20, 22);
        Clip(model, 0, 2);
        Clip(model, 4, 6);
        Clip(model, 12, 14);
        model.AddAiResult(Result(model, (8, 10)));
        Assert.Equal([1, 2, 3, 4, 5], model.Clips.Select(clip => clip.Number));
        Assert.Equal(late, model.KeptClips[3].Id);
        var suggestion = Assert.Single(model.SuggestedClips);
        Assert.Equal(5, suggestion.Number);
        Assert.Equal("Idea 1", suggestion.Title);

        Assert.True(model.Keep(suggestion.Id));
        Assert.Equal(3, model.Clips.Single(clip => clip.Id == suggestion.Id).Number);
        Assert.True(model.Rename(suggestion.Id, "  Third idea "));
        Assert.Equal("Third idea", model.Clips.Single(clip => clip.Id == suggestion.Id).Title);
        Assert.True(model.Remove(late));
        Assert.Equal(4, model.Clips.Count);
    }

    /// <summary>Export's "Selected clips" exports the kept clips (ADR-R29): every manual clip, whatever its stored selected
    /// flag, and the AI clips the user kept, never a suggestion.</summary>
    [Fact]
    public void ExportedClipsAreTheKeptClipsWithEveryManualClip()
    {
        var model = Clean();
        var manual = Clip(model, 20, 24);
        Assert.True(model.Apply(new EditOperation.SetClipSelected(manual, false)));
        var suggestions = model.AddAiResult(Result(model, (0, 3), (5, 8)));
        Assert.True(model.Apply(new EditOperation.SetClipSelected(suggestions[1], true)));
        Assert.Equal([suggestions[1], manual], model.KeptClips.Select(clip => clip.Id));
        Assert.Equal([suggestions[0]], model.SuggestedClips.Select(clip => clip.Id));
        Assert.False(model.Clips.Single(clip => clip.Id == manual).Selected);
    }

    /// <summary>Design §6.2: from the Full take row, ] selects clip 1; the window cycles by the row's step.</summary>
    [Fact]
    public void RightBracketFromFullTakeSelectsClipOne()
    {
        var model = Clean();
        var first = Clip(model, 0, 3);
        Clip(model, 10, 14);
        Assert.True(model.Apply(new EditOperation.SetActiveClip(null)));
        Assert.Equal(1, ShortcutPolicy.RowClipStep(']', SidebarKind.FullTake, false));
        model.CycleClip(ShortcutPolicy.RowClipStep(']', SidebarKind.FullTake, false));
        Assert.Equal(first, model.State!.ActiveClipId);
    }

    /// <summary>Rename takes at most 120 code points once trimmed; the dialog explains a longer title instead of the reducer
    /// dropping it.</summary>
    [Fact]
    public void RenameExplainsATitleOverTheLimit()
    {
        var model = Clean();
        var id = Clip(model, 0, 3);
        var longest = string.Concat(Enumerable.Repeat("👩🏽‍💻", 30));
        Assert.Equal(120, longest.EnumerateRunes().Count());
        Assert.True(longest.Length > 120);
        Assert.Null(EditorViewModel.ClipTitleProblem(longest));
        Assert.Null(EditorViewModel.ClipTitleProblem("  " + new string('a', 120) + "  "));
        Assert.Null(EditorViewModel.ClipTitleProblem(""));
        Assert.Equal("Use 120 characters or fewer.", EditorViewModel.ClipTitleProblem(new string('a', 121)));
        Assert.Equal("Use 120 characters or fewer.", EditorViewModel.ClipTitleProblem(longest + "!"));
        Assert.True(model.Rename(id, longest));
        Assert.Equal(longest, model.Project.Edits.Clips.Single(clip => clip.Id == id).Title);
        // What the dialog refuses, the reducer would have dropped without a word.
        Assert.False(model.Rename(id, new string('a', 121)));
        Assert.Equal(longest, model.Project.Edits.Clips.Single(clip => clip.Id == id).Title);
    }

    /// <summary>A clip row's Export clip… is judged on its own clip, not on the active scope: a clip with kept words exports
    /// while another clip with every word cut is active, and a clip with every word cut is refused from Full take.</summary>
    [Fact]
    public void ExportIsJudgedOnTheRequestedClip()
    {
        var model = Clean();
        var first = Clip(model, 0, 3);
        var second = Clip(model, 10, 14);
        Assert.True(model.Apply(new EditOperation.SetActiveClip(first)));
        model.Select(0); model.Select(3, true);
        model.CutSelection(false);
        const string NoWords = "Keep at least one word before exporting.";
        Assert.Equal(NoWords, model.ExportBlocked(false, false, first));
        Assert.Null(model.ExportBlocked(false, false, second));
        Assert.True(model.Apply(new EditOperation.SetActiveClip(null)));
        Assert.Equal(NoWords, model.ExportBlocked(false, false, first));
        Assert.Null(model.ExportBlocked(false, false, second));
        Assert.Null(model.ExportBlocked(false, false, null));
    }

    /// <summary>Ctrl+E, the Export button and a clip row's Export clip… share one reason (delta §3.5).</summary>
    [Fact]
    public void ExportSaysWhyItCannotRunForTheScope()
    {
        var model = Clean();
        Assert.Null(model.ExportBlocked(false, false, null));
        var suggestion = model.AddAiResult(Result(model, (0, 3)))[0];
        Assert.Equal("Keep this clip to export it.", model.ExportBlocked(false, false, suggestion));
        Assert.Equal("Locate the video to export.", model.ExportBlocked(false, true, suggestion));
        Assert.Equal("Demo projects have no video to export.", model.ExportBlocked(true, true, null));
        model.Busy = true;
        Assert.Equal("Finish the current task first.", model.ExportBlocked(false, false, null));
        model.Busy = false;
        model.Select(0); model.Select(model.Words.Count - 1, true);
        model.CutSelection(false);
        Assert.Equal("Keep at least one word before exporting.", model.ExportBlocked(false, false, null));
    }

    [Fact]
    public void DismissRemovesOnlyTheSuggestion()
    {
        var model = Clean();
        var kept = Clip(model, 0, 2);
        model.AddAiResult(Result(model, (5, 8), (10, 14)));
        var dismissed = model.SuggestedClips[0].Id;
        Assert.True(model.Dismiss(dismissed));
        Assert.DoesNotContain(model.Clips, clip => clip.Id == dismissed);
        Assert.Equal(kept, Assert.Single(model.KeptClips).Id);
        Assert.Single(model.SuggestedClips);
        Assert.Single(model.Project.Ai.Results);
    }

    [Fact]
    public void MakeClipReturnsTheClipThatAlreadyCoversTheSelection()
    {
        var model = Clean();
        var first = Clip(model, 4, 9);
        var announced = new List<string>();
        model.Announcement += (_, text) => announced.Add(text);
        model.Notice = "stale";
        model.Select(4); model.Select(9, true);
        Assert.Equal(first, model.MakeClip());
        Assert.Single(model.Clips);
        Assert.Equal("", model.Notice);
        Assert.Equal(["Clip 1 already covers these words."], announced);
    }

    /// <summary>Delta §6.2: making a clip is one addClip undo step that selects it, so revealing its row (MainWindow.RevealClip
    /// → EditorPage.SelectScope, which applies setActiveClip) adds no second step and Narrator hears "Clip 1 made.".</summary>
    [Fact]
    public void MakeClipIsOneUndoStepAndRevealingItAddsNone()
    {
        var model = Clean();
        var announced = new List<string>();
        model.Announcement += (_, text) => announced.Add(text);
        var id = Clip(model, 4, 9);
        Assert.Equal(id, model.State!.ActiveClipId);
        Assert.False(model.Apply(new EditOperation.SetActiveClip(id)));
        Assert.Equal(["Clip 1 made."], announced);
        model.Undo();
        Assert.Empty(model.Clips);
        Assert.Null(model.State!.ActiveClipId);
        Assert.False(model.CanUndo);
    }

    [Fact]
    public void MakingAnExistingClipSelectsItAndSaysSoOnce()
    {
        var model = Clean();
        var first = Clip(model, 0, 2);
        var second = Clip(model, 4, 6);
        var announced = new List<string>();
        model.Announcement += (_, text) => announced.Add(text);
        model.Select(0); model.Select(2, true);
        Assert.Equal(first, model.MakeClip());
        Assert.Equal(first, model.State!.ActiveClipId);
        // Revealing the row changes nothing more, and the edit summary never replaces the message.
        Assert.False(model.Apply(new EditOperation.SetActiveClip(first)));
        Assert.Equal(["Clip 1 already covers these words."], announced);
        model.Undo();
        Assert.Equal((first, 1), (model.State!.ActiveClipId, model.Clips.Count));
        Assert.DoesNotContain(model.Clips, clip => clip.Id == second);
    }

    /// <summary>Design §6.2: a manual clip is titled with the first seven words of the selection, as shown.</summary>
    [Fact]
    public void ManualClipsTakeTheFirstSevenWordsAsTheirTitle()
    {
        var model = Clean();
        var whole = Clip(model, 0, 9);
        Assert.Equal("Tere! Täna näitan, kuidas lõigata videot sõnade", model.Clips.Single(clip => clip.Id == whole).Title);
        model.Select(2);
        model.BeginCorrection(); model.CorrectionText = "näitasin,"; model.EndCorrection();
        var corrected = Clip(model, 1, 3);
        Assert.Equal("Täna näitasin, kuidas", model.Clips.Single(clip => clip.Id == corrected).Title);
        Assert.Equal("Täna näitasin, kuidas", model.Project.Edits.Clips.Single(clip => clip.Id == corrected).Title);
    }

    [Fact]
    public void RemovingAnEarlierClipKeepsALaterClipsTitle()
    {
        var model = Clean();
        var early = Clip(model, 0, 2);
        var later = Clip(model, 12, 20);
        Assert.Equal(("Tere! Täna näitan,", 1), (model.Clips.Single(clip => clip.Id == early).Title, model.Clips.Single(clip => clip.Id == early).Number));
        Assert.True(model.Remove(early));
        var row = model.Clips.Single(clip => clip.Id == later);
        Assert.Equal(("palju kiirem kui ajateljel kerimine. Iga sõna", 1), (row.Title, row.Number));
    }

    [Fact]
    public void ClipCommandsAnnounceWhatTheyDid()
    {
        var model = Clean();
        var announced = new List<string>();
        model.Announcement += (_, text) => announced.Add(text);
        var first = Clip(model, 0, 2);
        model.AddAiResult(Result(model, (5, 8), (10, 14)));
        Assert.True(model.Keep(model.SuggestedClips[0].Id));
        Assert.True(model.Dismiss(model.SuggestedClips[0].Id));
        Assert.True(model.Remove(first));
        Assert.True(model.Rename(model.KeptClips[0].Id, "Renamed"));
        Assert.Equal(["Clip 1 made.", "Clip 2 kept.", "Suggestion dismissed.", "Clip 1 removed."], announced);
    }

    [Fact]
    public void CycleClipWalksKeptClipsOnly()
    {
        var model = Clean();
        var one = Clip(model, 0, 2);
        var two = Clip(model, 12, 14);
        model.AddAiResult(Result(model, (5, 8)));
        Assert.True(model.Apply(new EditOperation.SetActiveClip(null)));
        model.CycleClip(1);
        Assert.Equal(one, model.State!.ActiveClipId);
        model.CycleClip(1);
        Assert.Equal(two, model.State!.ActiveClipId);
        model.CycleClip(1);
        Assert.Equal(two, model.State!.ActiveClipId);
        model.CycleClip(-1);
        Assert.Equal(one, model.State!.ActiveClipId);
    }

    [Fact]
    public void SummaryLineCountsCutRunsAndPausesInScope()
    {
        var model = Clean();
        // The length export renders for a scope, worked out without the view model: ExportSelection's frozen state, then
        // the edit plan.
        double Planned(ExportTarget target)
        {
            var state = ExportSelection.Scope(model.State, target)!;
            var source = model.Project.Media.Source;
            var sampleRate = source.Audio?.SampleRate is > 0 ? source.Audio.SampleRate : 48000;
            return EditingEngine.BuildEditPlan(EditingEngine.BuildSegments(state, source.DurationSeconds), source.DurationSeconds, sampleRate, state.PauseKeepSeconds).Duration;
        }
        Assert.Equal("0:16 · No cuts yet", model.SummaryLine);
        Assert.Equal(Planned(new ExportTarget.FullEdit()), model.FullTakeDuration, 9);

        // The long take has pauses after words 16 and 22; clip A spans 12–20 and clip B 21–25.
        var a = Clip(model, 12, 20);
        var b = Clip(model, 21, 25);
        string[] Words(params int[] indexes) => indexes.Select(index => model.Words[index].Id).ToArray();
        // Making a clip makes it the scope (design §6.2); go back to Full take.
        Assert.Equal(b, model.State!.ActiveClipId);
        Assert.True(model.Apply(new EditOperation.SetActiveClip(null)));
        // Three cut runs: words 2–3, 14 and 18–19.
        Assert.True(model.Apply(new EditOperation.SetWordCuts(Words(2, 3, 14, 18, 19), true)));
        Assert.Equal("0:14 after cuts · 3 cuts", model.SummaryLine);
        Assert.Equal("0:16 source · 5 words cut in 3 places · 0 pauses cut", model.SummaryTooltip);
        Assert.Equal(Planned(new ExportTarget.FullEdit()), model.FullTakeDuration, 9);

        // Clip A holds the runs at 14 and 18–19; clip B holds none until its pause is cut.
        Assert.True(model.Apply(new EditOperation.SetActiveClip(a)));
        Assert.Equal("Clip 1 · 0:04 after cuts · 2 cuts", model.SummaryLine);
        Assert.Equal(EditorViewModel.Duration(Planned(new ExportTarget.Clip(a))), model.Clips.Single(clip => clip.Id == a).Duration);
        Assert.True(model.Apply(new EditOperation.SetActiveClip(b)));
        Assert.Equal("Clip 2 · 0:04 · No cuts yet", model.SummaryLine);

        var pause = model.State!.Pauses.Single(item => item.AfterIndex == 22).Id;
        Assert.True(model.Apply(new EditOperation.SetPauseCuts([pause], true)));
        Assert.Equal("Clip 2 · 0:03 after cuts · 1 cut", model.SummaryLine);
        Assert.Equal(EditorViewModel.Duration(Planned(new ExportTarget.Clip(b))), model.Clips.Single(clip => clip.Id == b).Duration);
        Assert.True(model.Apply(new EditOperation.SetActiveClip(null)));
        Assert.Equal("0:13 after cuts · 4 cuts", model.SummaryLine);
        Assert.Equal("0:16 source · 5 words cut in 3 places · 1 pause cut", model.SummaryTooltip);
        // A clip in scope never changes the Full take length.
        Assert.Equal(Planned(new ExportTarget.FullEdit()), model.FullTakeDuration, 9);
    }
}
#endif

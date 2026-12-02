#if WIN_UI_TESTS
using System.Text.Json;
using VoxClip.App.Services;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.Settings;
using Xunit;

namespace VoxClip.Ui.Tests;

public sealed class ExportWorkflowTests
{
    [Fact]
    public void KeepAndExportDialogUsesTheSameShapesForPreflightAndRendering()
    {
        var root = Path.Combine(Environment.GetEnvironmentVariable("VOXCLIP_SHARED_DIR")!, "..", "apps", "windows", "src", "VoxClip.WinUI");
        var dialog = File.ReadAllText(Path.Combine(root, "Controls", "ExportDialog.cs"));
        var toolbar = File.ReadAllText(Path.Combine(root, "Pages", "EditorPage.Shell.cs"));
        Assert.Contains("VideoExportBlockers(targets, shapes,", dialog);
        Assert.Contains("TryStartVideoExportAsync(targets, shapes,", dialog);
        Assert.Contains("ExportDialogRouting.ForAspects(model, shapes,", dialog);
        Assert.Contains("PendingExportTitle(ExportDialogRouting.PendingAspects)", toolbar);
        var routes = ExportDialogRouting.ForAspects(PendingExportModel(1), ExportDialogRouting.PendingAspects, null, 1, 0,
            false, Path.GetTempPath(), "{project}-{clip}-{aspect}").ToArray();
        Assert.Equal([ExportAspect.Landscape, ExportAspect.Portrait], routes.Select(route => route.Project.Export.Aspect));
        Assert.Equal(2, routes.Select(route => route.Paths(Assert.Single(route.Targets)).Mp4).Distinct().Count());
    }

    [Fact]
    public async Task KeepAllAndExportRendersEachRequestedShape()
    {
        var shared = Environment.GetEnvironmentVariable("VOXCLIP_SHARED_DIR")!;
        var fixture = ProjectSerialization.Deserialize(File.ReadAllText(Path.Combine(shared, "fixtures", "projects", "clip-from-long-take.voxclip")));
        var clipId = fixture.Edits.ActiveClipId!;
        var controls = new ProjectClipControls(clipId, 1.25, ClipShape.Square, ClipLook.Original, 0, 0, 0, false, false, 0);
        var model = PendingExportModel(1, ClipControlsProject.Setting(controls, fixture));
        var target = new ExportTarget.Clip(clipId);
        var shapes = ExportDialogRouting.PendingAspects;
        var sizes = new List<PixelSize>();
        Assert.True(await model.TryStartVideoExportAsync([target], shapes, async () =>
        {
            foreach (var route in ExportDialogRouting.ForAspects(model, shapes, clipId, 0, 0, false, Path.GetTempPath(), "{clip}-{aspect}"))
            {
                var job = await route.JobAsync(target, (project, state, _) =>
                {
                    var media = ExportRenderInput.Media(project);
                    var clip = ClipRenderInput.Resolve(project, project.Edits.ActiveClipId, Path.GetTempPath(), shared);
                    return Task.FromResult(new ComposeSnapshot(media, ExportRenderInput.Plan(media, state), null,
                        ExportRenderInput.Output(media, project.Export, clip?.Controls)) { Clip = clip });
                }, TestContext.Current.CancellationToken);
                Assert.Equal(controls.Speed, job.Snapshot.Clip!.Controls!.Speed);
                sizes.Add(ClipControlsRendering.Output(job.Snapshot.Media.OrientedSize, job.Snapshot.Output.FrameRate,
                    job.Aspect, job.Quality, job.Snapshot.Clip.Controls).Size);
            }
        }));
        Assert.Equal([new PixelSize(1920, 1080), new PixelSize(1080, 1920)], sizes);
        Assert.Equal(controls, ClipControlsProject.Controls(clipId, model.Project));
    }

    [Fact]
    public async Task BatchExportStaysFreshForEachRenderedShapeDespiteSavedOverride()
    {
        var shared = Environment.GetEnvironmentVariable("VOXCLIP_SHARED_DIR")!;
        var fixture = ProjectSerialization.Deserialize(File.ReadAllText(Path.Combine(shared, "fixtures", "projects", "clip-from-long-take.voxclip")));
        var clipId = fixture.Edits.ActiveClipId!;
        var controls = new ProjectClipControls(clipId, 1, ClipShape.Square, ClipLook.Original, 0, 0, 0, false, false, 0);
        var model = PendingExportModel(1, ClipControlsProject.Setting(controls, fixture));
        var folder = Path.Combine(Path.GetTempPath(), "voxclip-ledger-" + Guid.NewGuid().ToString("N"));
        var path = Path.Combine(folder, "exports.json");
        var ct = TestContext.Current.CancellationToken;
        try
        {
            var ledger = new ExportLedger(path);
            var routes = ExportDialogRouting.ForAspects(model, ExportDialogRouting.PendingAspects, clipId, 0, 0, false, folder, "{clip}-{aspect}").ToArray();
            model.SetExport(routes[0].Project.Export);
            foreach (var route in routes)
            {
                var target = Assert.Single(route.Targets);
                await route.RecordAsync(ledger, target, route.Paths(target).Mp4, ct);
                var reloaded = new ExportLedger(path);
                await reloaded.LoadAsync(ct);
                model.SetExportRecords(reloaded.Records);
                Assert.Equal(route.Project.Export.Aspect, Assert.Single(reloaded.Records).Aspect);
                Assert.Equal(ClipExportState.Exported, model.ExportStatus(clipId).State);
            }
            model.SetExport(model.Project.Export with { Quality = ExportQuality.High });
            Assert.Equal(ClipExportState.ChangedSinceExport, model.ExportStatus(clipId).State);
        }
        finally { if (Directory.Exists(folder)) Directory.Delete(folder, true); }
    }

    [Theory]
    [InlineData(0, null)]
    [InlineData(1, "Keeps the pending turn, then exports what you hear.")]
    [InlineData(2, "Keeps the 2 pending turns, then exports what you hear.")]
    public async Task KeepsPendingTurnsBeforeStartingExport(int count, string? line)
    {
        var model = PendingExportModel(count);
        Assert.Equal(count == 0 ? null : "Keep All and Export · 16:9 + 9:16", model.PendingExportTitle([ExportAspect.Landscape, ExportAspect.Portrait]));
        Assert.Equal(line, model.PendingExportLine);
        var starts = 0;
        Assert.True(await model.TryStartVideoExportAsync([new ExportTarget.FullEdit()], [ExportAspect.Landscape], () =>
        {
            starts++;
            if (count > 0) Assert.All(model.Project.AgentThread!.Turns, turn => Assert.Equal(AgentTurnState.Kept, turn.State));
            else Assert.Null(model.Project.AgentThread);
            return Task.CompletedTask;
        }));
        Assert.Equal(1, starts);
    }

    [Fact]
    public async Task PendingExportShowsAndAppliesCaptionFixBeforeKeeping()
    {
        var model = PendingExportModel(1);
        model.Select(0); model.Select(3, true);
        var clip = model.MakeClip()!;
        var captions = model.Project.Captions with { StyleId = "vox-highlight", PositionByAspect = new Dictionary<string, CaptionPosition> { ["9:16"] = new(0.5, 0.98) } };
        Assert.True(model.ReplaceProject(model.Project with { Captions = captions }, "Fixture captions"));
        var styles = CaptionStyleLibrary.Load(Environment.GetEnvironmentVariable("VOXCLIP_SHARED_DIR")!);
        ExportTarget[] targets = [new ExportTarget.Clip(clip)];
        var blocker = Assert.Single(model.VideoExportBlockers(targets, [ExportAspect.Portrait], styles));
        Assert.Equal("Captions reach into the 9:16 bottom band.", blocker.Reason);
        Assert.Equal("Centre captions", blocker.Fix);
        Assert.False(await model.TryStartVideoExportAsync(targets, [ExportAspect.Portrait], () => throw new InvalidOperationException("Blocked render started"), styles));
        Assert.True(Assert.Single(model.Project.AgentThread!.Turns).IsPending);
        Assert.True(model.FixVideoExportBlocker(blocker));
        Assert.Empty(model.VideoExportBlockers(targets, [ExportAspect.Portrait], styles));
    }

    [Fact]
    public async Task PendingConflictBlocksFullTakeBeforeKeeping()
    {
        var model = PendingExportConflictModel();
        Assert.NotEmpty(AgentTurns.PlanUndo(model.Project, "turn-1", "change").ConflictingPaths);
        ExportTarget[] targets = [new ExportTarget.FullEdit()];
        Assert.Contains(model.VideoExportBlockers(targets, [ExportAspect.Landscape]), blocker => blocker.Rule == "pending_conflict");
        Assert.False(await model.TryStartVideoExportAsync(targets, [ExportAspect.Landscape], () => throw new InvalidOperationException("Blocked render started")));
        Assert.True(Assert.Single(model.Project.AgentThread!.Turns).IsPending);
    }

    private static EditorViewModel PendingExportConflictModel()
    {
        var model = PendingExportModel(1);
        var project = model.Project;
        var applied = project with { Captions = project.Captions with { StyleId = "vox-highlight" } };
        var change = AgentTurns.Change(project, applied, "change", "Caption style", "Changed the caption style");
        Assert.NotNull(change);
        var turn = Assert.Single(project.AgentThread!.Turns) with { Changes = [change] };
        return new EditorViewModel(applied with { Captions = applied.Captions with { StyleId = "off" }, AgentThread = project.AgentThread with { Turns = [turn] } });
    }

    [Fact]
    public void PendingConflictProvidesInlineInstructionsInsteadOfAnUnwiredFix()
    {
        var model = PendingExportConflictModel();
        model.Select(0); model.Select(3, true);
        var blocker = Assert.Single(model.VideoExportBlockers([new ExportTarget.Clip(model.MakeClip()!)], [ExportAspect.Landscape]),
            blocker => blocker.Rule == "pending_conflict");
        Assert.Null(blocker.Fix);
        Assert.Contains("Undo the later edit", blocker.Reason);
    }

    [Fact]
    public void PendingExportShowsLocateCopyForMissingRecording()
    {
        var model = PendingExportModel(1);
        model.Select(0); model.Select(3, true);
        var clip = model.MakeClip()!;
        var source = model.Project.Media.Source;
        var name = ProjectClock.Label(source);
        var blocker = Assert.Single(model.VideoExportBlockers([new ExportTarget.Clip(clip)], [ExportAspect.Landscape], primaryMissing: true));
        Assert.Equal($"{name} is missing. Locate it to export part 1. Your edits are all here.", blocker.Reason);
        Assert.Equal($"Locate {name}…", blocker.Fix);
        Assert.Equal(source.ContentKey, blocker.MediaKey);
    }

    [Fact]
    public async Task PendingFullTakeIgnoresMissingRecordingWhenAllItsWordsAreCut()
    {
        var directory = Directory.CreateTempSubdirectory("voxclip-export-full-take-");
        try
        {
            var ct = TestContext.Current.CancellationToken;
            var store = new ProjectStore();
            var primaryPath = Path.Combine(directory.FullName, "primary.mp4");
            await File.WriteAllTextAsync(primaryPath, "take", ct);
            var project = ClipSemanticsTests.RecordingOpening().Project;
            var source = project.Media.Source with { AbsolutePath = primaryPath, RelativePath = null, SizeBytes = 4,
                ContentKey = await store.ComputeContentKeyAsync(primaryPath, null, ct) };
            var spoken = Assert.Single(project.Media.SpokenSources!);
            var missing = Assert.Single(project.Media.AdditionalSources!, reference => reference.ContentKey == spoken.SourceKey) with
                { AbsolutePath = Path.Combine(directory.FullName, "missing.mp4"), RelativePath = null };
            spoken = spoken with { Transcript = spoken.Transcript with { Words = [spoken.Transcript.Words[0] with { Start = 0, End = missing.DurationSeconds }] } };
            project = project with { Media = project.Media with { Source = source, AdditionalSources = [missing], SpokenSources = [spoken] },
                AgentThread = PendingExportModel(1).Project.AgentThread };
            var model = new EditorViewModel(project);
            await model.RefreshRecordingMediaAsync(store, Path.Combine(directory.FullName, "test.voxclip"), primaryPath, ct);
            ExportTarget[] targets = [new ExportTarget.FullEdit()];
            Assert.Equal(missing.ContentKey, Assert.Single(model.VideoExportBlockers(targets, [ExportAspect.Landscape])).MediaKey);
            var clock = ProjectClock.Build(project);
            var cut = clock.Words.Where(word => clock.RegionOf(word.Id)?.Key == missing.ContentKey).Select(word => word.Id).ToArray();
            Assert.True(model.ReplaceProject(project with { Edits = project.Edits with { CutWordIds = cut } }, "Cut companion words"));
            Assert.Null(model.RecordingRenderReason(null));
            Assert.Empty(model.VideoExportBlockers(targets, [ExportAspect.Landscape]));
            Assert.True(await model.TryStartVideoExportAsync(targets, [ExportAspect.Landscape], () => Task.CompletedTask));
        }
        finally { directory.Delete(recursive: true); }
    }

    [Theory]
    [InlineData("sibling", false)]
    [InlineData("wrong-content", false)]
    [InlineData("relative", true)]
    public async Task PendingExportUsesTheRenderersFootageIdentity(string placement, bool expectedAvailable)
    {
        var directory = Directory.CreateTempSubdirectory("voxclip-export-footage-");
        try
        {
            var ct = TestContext.Current.CancellationToken;
            var store = new ProjectStore();
            var primaryPath = Path.Combine(directory.FullName, "primary.mp4");
            var footagePath = Path.Combine(directory.FullName, "footage.mp4");
            var projectPath = Path.Combine(directory.FullName, "test.voxclip");
            await File.WriteAllTextAsync(primaryPath, "take", ct);
            await File.WriteAllTextAsync(footagePath, "good", ct);
            var key = await store.ComputeContentKeyAsync(footagePath, null, ct);
            if (placement == "wrong-content") await File.WriteAllTextAsync(footagePath, "fake", ct);
            var model = PendingExportModel(1);
            model.Select(0); model.Select(3, true);
            var clip = model.MakeClip()!;
            var reference = model.Project.Media.Source with { ContentKey = key, SizeBytes = 4, RecordingHash = null,
                AbsolutePath = placement == "wrong-content" ? footagePath : Path.Combine(directory.FullName, "offline", "footage.mp4"),
                RelativePath = placement == "relative" ? "footage.mp4" : null };
            var media = model.Project.Media with { AdditionalSources = [reference],
                Footage = [new("footage", clip, "bRoll", model.Words[1].Start, model.Words[2].End, new(key, 0))] };
            Assert.True(model.ReplaceProject(model.Project with { Media = media }, "Fixture footage"));
            Assert.Equal(expectedAvailable, await store.ResolveMediaAsync(reference, projectPath, ct) is not null);
            await model.RefreshRecordingMediaAsync(store, projectPath, primaryPath, ct);
            ExportTarget[] targets = [new ExportTarget.Clip(clip)];
            Assert.Equal(!expectedAvailable, model.VideoExportBlockers(targets, [ExportAspect.Landscape]).Any(blocker => blocker.MediaKey == key));
            Assert.Equal(expectedAvailable, await model.TryStartVideoExportAsync(targets, [ExportAspect.Landscape], () => Task.CompletedTask));
        }
        finally { directory.Delete(recursive: true); }
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task UnsuccessfulExportDoesNotUndoKeepAll(bool cancelled)
    {
        var model = PendingExportModel(2);
        Exception error = cancelled ? new OperationCanceledException() : new InvalidOperationException("Render failed");
        var caught = await Record.ExceptionAsync(() => model.TryStartVideoExportAsync([new ExportTarget.FullEdit()],
            [ExportAspect.Landscape], () => Task.FromException(error)));
        Assert.Same(error, caught);
        Assert.All(model.Project.AgentThread!.Turns, turn => Assert.Equal(AgentTurnState.Kept, turn.State));
        model.Undo();
        Assert.All(model.Project.AgentThread!.Turns, turn => Assert.True(turn.IsPending));
    }

    private static EditorViewModel PendingExportModel(int count, Project? fixture = null)
    {
        var project = fixture ?? RoundThreeTests.Fixture();
        var turns = Enumerable.Range(1, count).Select(number => new AgentTurn($"turn-{number}", AgentTurnKind.Agent,
            DateTimeOffset.UnixEpoch, new("Edit", []), "fixture", "fixture", "", [], AgentTurnState.Pending, [], [], [])).ToArray();
        return new EditorViewModel(count == 0 ? project : project with { AgentThread = new("thread", AgentMode.Propose, turns) });
    }

    [Fact]
    public void ScopeChoicesKeepTargetRoutingAndTranscriptOrder()
    {
        Assert.IsType<ExportTarget.FullEdit>(Assert.Single(ExportSelection.Targets(ExportScopeKind.FullVideo, "later", ["earlier", "later"])));
        Assert.Equal("later", Assert.IsType<ExportTarget.Clip>(Assert.Single(ExportSelection.Targets(ExportScopeKind.ThisClip, "later", ["earlier", "later"]))).Id);
        Assert.Equal(new[] { "earlier", "later" }, ExportSelection.Targets(ExportScopeKind.AllClips, "later", ["earlier", "later"]).Cast<ExportTarget.Clip>().Select(clip => clip.Id));
        Assert.Empty(ExportSelection.Targets(ExportScopeKind.AllClips, null, []));
        Assert.Throws<ArgumentException>(() => ExportSelection.Targets(ExportScopeKind.ThisClip, "suggestion", ["kept"]));
    }
    [Theory]
    [InlineData(ExportAspect.Source, "source")]
    [InlineData(ExportAspect.Landscape, "16x9")]
    [InlineData(ExportAspect.Portrait, "9x16")]
    [InlineData(ExportAspect.Square, "1x1")]
    public void FullFixtureExportKeepsLegacyFileNamesAndMp4SrtRouting(ExportAspect aspect, string legacySuffix)
    {
        var model = new EditorViewModel(RoundThreeTests.Fixture());
        var folder = Path.Combine(Path.GetTempPath(), "voxclip-routing-" + Guid.NewGuid().ToString("N"));
        var result = ExportSelection.Paths(model.Title, null, aspect, true, folder, "{project}-{clip}-{aspect}");
        Assert.Equal(Path.Combine(folder, model.Title + "-full-" + legacySuffix + ".mp4"), result.Mp4);
        Assert.Equal(Path.ChangeExtension(result.Mp4, ".srt"), result.Srt);
        Assert.Null(ExportSelection.Paths(model.Title, null, aspect, false, folder, "{project}-{clip}-{aspect}").Srt);
        var full = ExportSelection.Scope(model.State, new ExportTarget.FullEdit());
        Assert.Equal(model.State! with { ActiveClipId = null }, full);
    }
    [Fact]
    public async Task ExportLedgerPersistsAndUndoRestoresExportedState()
    {
        var model = new EditorViewModel(RoundThreeTests.Fixture());
        model.Select(0); model.Select(3, true); var clip = model.MakeClip()!;
        var directory = Path.Combine(Path.GetTempPath(), "voxclip-ledger-" + Guid.NewGuid().ToString("N"));
        try
        {
            var ledger = new ExportLedger(Path.Combine(directory, "exports.json"));
            var target = new ExportTarget.Clip(clip);
            await ledger.RecordAsync(model.Project, target, Path.Combine(directory, "clip.mp4"), TestContext.Current.CancellationToken);
            model.SetExportRecords(ledger.Records);
            Assert.Equal(ClipExportState.Exported, model.ExportStatus(clip).State);
            model.Select(2); model.CutSelection();
            Assert.Equal(ClipExportState.ChangedSinceExport, model.ExportStatus(clip).State);
            var shell = new ShellViewModel(); shell.Update(model, false, [], null);
            Assert.Equal(52, shell.Rows.Single(row => row.ClipId == clip).RowHeight);
            model.Undo(); Assert.Equal(ClipExportState.Exported, model.ExportStatus(clip).State);
            model.SetExportActivity(target, ClipExportState.Exporting, 0.42);
            Assert.Equal("Exporting 42%", model.ExportStatus(clip).Label);
            model.SetExportActivity(target, ClipExportState.Failed);
            shell.Update(model, false, [], null);
            Assert.True(shell.Rows.Single(row => row.ClipId == clip).ShowsRetry);
            var events = 0; ledger.Changed += (_, _) => events++;
            await ledger.RecordAsync(model.Project, target, Path.Combine(directory, "clip 2.mp4"), TestContext.Current.CancellationToken);
            Assert.Equal(1, events); Assert.Single(ledger.Records);
            var reopened = new ExportLedger(Path.Combine(directory, "exports.json"));
            await reopened.LoadAsync(TestContext.Current.CancellationToken);
            Assert.Equal(ledger.Records, reopened.Records);
            Assert.Single(reopened.Records);
            Assert.EndsWith("clip 2.mp4", reopened.Records.Single().OutputPath);
        }
        finally { if (Directory.Exists(directory)) Directory.Delete(directory, true); }
    }
    [Fact]
    public async Task LedgerRecordsTheExportedSnapshotWhenTheEditorChangesBeforeSuccess()
    {
        var model = new EditorViewModel(RoundThreeTests.Fixture());
        model.Select(0); model.Select(3, true); var clip = model.MakeClip()!;
        var exportedProject = model.Project;
        var directory = Path.Combine(Path.GetTempPath(), "voxclip-ledger-snapshot-" + Guid.NewGuid().ToString("N"));
        try
        {
            var ledger = new ExportLedger(Path.Combine(directory, "exports.json"));
            var target = new ExportTarget.Clip(clip);
            model.Select(2); model.CutSelection();
            await ledger.RecordAsync(exportedProject, target, Path.Combine(directory, "clip.mp4"), TestContext.Current.CancellationToken);
            model.SetExportRecords(ledger.Records);
            Assert.Equal(ExportFingerprint.For(exportedProject, target), ledger.Records.Single().PlanFingerprint);
            Assert.Equal(ClipExportState.ChangedSinceExport, model.ExportStatus(clip).State);
            model.Undo(); Assert.Equal(ClipExportState.Exported, model.ExportStatus(clip).State);
        }
        finally { if (Directory.Exists(directory)) Directory.Delete(directory, true); }
    }
    [Fact]
    public void FingerprintIgnoresSelectionAndPropertyOrderButTracksOutputChanges()
    {
        var project = RoundThreeTests.Fixture();
        var first = project with { Captions = project.Captions with { Overrides = JsonSerializer.SerializeToElement(new { text = new { transform = "none" }, layout = new { maxWords = 3 } }) } };
        var second = first with { ModifiedAt = first.ModifiedAt.AddHours(1), Captions = first.Captions with { Overrides = JsonSerializer.SerializeToElement(new { layout = new { maxWords = 3 }, text = new { transform = "none" } }) } };
        var target = new ExportTarget.FullEdit();
        Assert.Equal(ExportFingerprint.For(first, target), ExportFingerprint.For(second, target));
        Assert.NotEqual(ExportFingerprint.For(first, target), ExportFingerprint.For(first with { Export = first.Export with { Aspect = ExportAspect.Square } }, target));
        Assert.Equal(64, ExportFingerprint.For(first, target).Length);
    }
    [Fact]
    public void ClipFingerprintDoesNotChangeForACutOutsideItsRange()
    {
        var model = new EditorViewModel(RoundThreeTests.Fixture());
        model.Select(0); model.Select(2, true); var clip = model.MakeClip()!;
        var target = new ExportTarget.Clip(clip);
        var before = ExportFingerprint.For(model.Project, target);
        model.Apply(new EditOperation.SetActiveClip(null)); model.Select(8); model.CutSelection();
        Assert.Equal(before, ExportFingerprint.For(model.Project, target));
        Assert.Equal("Rendering 1 of 2 · 50% · about 1 min left", ExportProgressText.Format(1, 2, 0.5, 45));
        Assert.Equal("Rendering 1 of 2…", ExportProgressText.Format(1, 2, null, 0));
        var original = RoundThreeTests.Fixture();
        Assert.Equal(original.Media.Source.DurationSeconds, new EditorViewModel(original with { Transcript = null }).FullTakeDuration);
    }
}
#endif

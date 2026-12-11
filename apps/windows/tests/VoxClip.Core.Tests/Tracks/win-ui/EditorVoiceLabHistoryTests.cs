#if WIN_UI_TESTS
using System.Text;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Services.Project;
using Xunit;

namespace VoxClip.Ui.Tests;

public sealed class EditorVoiceLabHistoryTests
{
    private static (Project Project, VoiceLabSegment[] Segments, VoiceLabAsset[] Assets, VoiceLabVoiceReference Voice) Acceptance(string name)
    {
        var vectors = System.Text.Json.Nodes.JsonNode.Parse(File.ReadAllText(Path.Combine(Shared, "fixtures/voice-lab/accept-all-cases.json")))!;
        var input = vectors["inputs"]![name]!;
        return (ProjectSerialization.Deserialize(input["project"]!.ToJsonString()),
            input["segments"]!.AsArray().Select(item => System.Text.Json.JsonSerializer.Deserialize(item!.ToJsonString(), ProjectJsonContext.Default.VoiceLabSegment)!).ToArray(),
            input["assets"]!.AsArray().Select(item => System.Text.Json.JsonSerializer.Deserialize(item!.ToJsonString(), ProjectJsonContext.Default.VoiceLabAsset)!).ToArray(),
            System.Text.Json.JsonSerializer.Deserialize(input["voice"]!.ToJsonString(), ProjectJsonContext.Default.VoiceLabVoiceReference)!);
    }
    [Theory]
    [InlineData("Rewrite clip 2")]
    [InlineData("Rewrite 8 words")]
    [InlineData("Rewrite full take")]
    public void AcceptAllCutsAndCorrectionsUseOneNamedUndoAndExactRedo(string title)
    {
        var input = Acceptance("mixed"); var editor = Editor(input.Project); var before = Canonical(editor.Project);
        EditOperation[] operations = [new EditOperation.Correct("w3", "Today"), new EditOperation.SetWordCuts(["w2"], true)];
        Assert.False(editor.ApplyVoiceLab(new VoiceLabEditCommand.AcceptAll(input.Segments, input.Assets, input.Voice)));
        Assert.False(editor.CanUndo);
        Assert.False(editor.ApplyVoiceLab([], [], input.Voice, VoiceLabOutputScope.Full, title));
        Assert.Equal(before, Canonical(editor.Project)); Assert.False(editor.CanUndo);
        Assert.True(editor.ApplyVoiceLab(input.Segments, input.Assets, input.Voice, VoiceLabOutputScope.Full, title, input.Project, operations), editor.Notice);
        Assert.Equal(title, editor.UndoActionName); var after = Canonical(editor.Project);
        Assert.Equal("Today", editor.Project.Edits.Corrections["w3"]); Assert.Contains("w2", editor.Project.Edits.CutWordIds);
        Assert.Equal(after, Canonical(ProjectSerialization.Deserialize(ProjectSerialization.Serialize(editor.Project))));
        editor.Undo(); Assert.Equal(before, Canonical(editor.Project)); Assert.False(editor.CanUndo); Assert.Equal(title, editor.RedoActionName);
        editor.Redo(); Assert.Equal(after, Canonical(editor.Project)); Assert.Equal(title, editor.UndoActionName);
    }
    [Fact]
    public async Task SingleAcceptWithAnAdjacentCutIsRefusedByThePrePaymentRules()
    {
        var input = Acceptance("cut-invalidates-seam"); var editor = Editor(input.Project); var before = Canonical(editor.Project);
        var segment = input.Segments[0]; var recipe = segment.Candidates[0].Recipe!;
        var window = new VoiceLabWindow(segment.Replace.FirstWordId, segment.Replace.LastWordId, [], [], segment.Replace.Start, segment.Replace.End,
            recipe.Video.SourceStartSample, recipe.Video.SourceEndSample,
            new(recipe.Seams.In.Kind, segment.Replace.Start, recipe.Video.SourceStartSample, recipe.Seams.In.FadeSamples),
            new(recipe.Seams.Out.Kind, segment.Replace.End, recipe.Video.SourceEndSample, recipe.Seams.Out.FadeSamples));
        Assert.Throws<VoiceLabProjectException>(() => VoiceLabRenderContract.ValidatePlacement(editor.ProjectWithLocalOperations(input.Project, []), VoiceLabOutputScope.Clip("clip-main"), window));
        using var session = new RewriteSession(editor, 3, 4, new(1000, 0.01, Enumerable.Repeat(0.01f, 700).ToArray()), null);
        session.Edit("new words");
        var review = session.Review!;
        var hunk = review.VoiceHunks[0] with { Window = window, PatchText = "new words", Fit = new(1, 1, true) };
        typeof(RewriteSession).GetProperty("Review", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance)!
            .SetValue(session, review with { VoiceHunks = [hunk], Budget = review.Budget with { Copy = null } });
        Assert.True(session.GenerationIsCurrent);
        var reads = 0;
        var error = await Assert.ThrowsAsync<RewriteGenerationException>(() => session.GenerationInputAsync("fixture", "eleven_v3", 1, true,
            (request, _) => { reads++; return Task.FromResult((VoiceLabSourceExcerpt.Whole([0f]), new AudioEnvelope(1000, 0.01, []))); }, CancellationToken.None));
        Assert.Contains("proposed cuts", error.Message); Assert.Equal(0, reads);
        Assert.Null(session.Generation?.Quote); // The quote, paid run and publication cannot be reached without an input.
        Assert.False(editor.ApplyVoiceLab(new VoiceLabEditCommand.Accept(segment, input.Assets, input.Voice)));
        Assert.Equal(before, Canonical(editor.Project)); Assert.False(editor.CanUndo);
    }
    private static string Shared => Environment.GetEnvironmentVariable("VOXCLIP_SHARED_DIR")!;
    private static Project Fixture() => ProjectSerialization.Deserialize(File.ReadAllText(Path.Combine(Shared, "fixtures/voice-lab/passage-render-v3.voxclip")));
    private static byte[] Canonical(Project project) => Encoding.UTF8.GetBytes(ProjectSerialization.Serialize(project));
    private static Project Empty(Project project) => project with { SchemaVersion = 1, VoiceLab = new([]) };
    private static VoiceLabEditCommand.Accept Accept(Project project) => new(project.VoiceLab.Segments[0], project.VoiceLab.Assets!, project.VoiceLab.Voices![0] with { Status = VoiceLabVoiceStatus.Active });
    private static EditorViewModel Editor(Project project) => new(project, now: () => project.ModifiedAt);
    private static void Ai(EditorViewModel editor, bool expected)
    {
        Assert.Equal(expected, editor.ContainsAiSpeech());
        Assert.Equal(expected, Enumerable.Range(0, editor.Words.Count).Any(index => editor.PresentedWord(index).AiModified));
        var shell = new ShellViewModel();
        shell.Update(editor, false, [], null);
        Assert.Equal(expected, shell.Rows.Single(row => row.Kind == SidebarKind.FullTake).MetaStatus.Contains("AI modified", StringComparison.Ordinal));
    }

    [Theory]
    [InlineData("accept", false, true)]
    [InlineData("off", true, false)]
    [InlineData("on", false, true)]
    [InlineData("delete", true, false)]
    [InlineData("candidate", true, true)]
    public async Task EveryCommandIsOneByteExactHistoryStep(string action, bool beforeAi, bool afterAi)
    {
        var fixture = Fixture();
        var initial = action == "accept" ? Empty(fixture) : action == "on" ? VoiceLabProject.SetEnabled(fixture, "vl-passage", false) : fixture;
        VoiceLabEditCommand command = action switch
        {
            "accept" => Accept(fixture),
            "off" => new VoiceLabEditCommand.SetEnabled("vl-passage", false),
            "on" => new VoiceLabEditCommand.SetEnabled("vl-passage", true),
            "delete" => new VoiceLabEditCommand.Delete("vl-passage"),
            _ => new VoiceLabEditCommand.ChooseCandidate("vl-passage", 1)
        };
        var editor = Editor(initial);
        var before = Canonical(initial);
        var changed = 0;
        editor.Changed += (_, _) => changed++;
        Ai(editor, beforeAi);
        Assert.False(editor.IsDirty);
        Assert.True(editor.ApplyVoiceLab(command));
        Assert.Equal(1, changed);
        Assert.True(editor.Project.ModifiedAt > initial.ModifiedAt);
        var after = Canonical(editor.Project);
        Assert.Equal(Canonical(new VoiceLabEditHistory(initial).Apply(command, initial.ModifiedAt.AddTicks(1)).Present), after);
        Assert.True(editor.IsDirty);
        Assert.Same(initial.Transcript, editor.Project.Transcript);
        Assert.Same(initial.Edits, editor.Project.Edits);
        Ai(editor, afterAi);
        editor.Undo();
        Assert.Equal(before, Canonical(editor.Project));
        Assert.False(editor.IsDirty);
        Assert.False(editor.CanUndo);
        Assert.True(editor.CanRedo);
        Ai(editor, beforeAi);
        editor.Redo();
        Assert.Equal(after, Canonical(editor.Project));
        Assert.True(editor.IsDirty);
        Assert.False(editor.CanRedo);
        Ai(editor, afterAi);
        Assert.Equal(after, Canonical(ProjectSerialization.Deserialize(ProjectSerialization.Serialize(editor.Project))));
        var directory = Path.Combine(Path.GetTempPath(), "voxclip-voice-history-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(directory);
        try
        {
            var path = Path.Combine(directory, "take.voxclip");
            var store = new ProjectStore();
            await store.SaveAsync(editor.Project, path, TestContext.Current.CancellationToken);
            var written = await File.ReadAllBytesAsync(path, TestContext.Current.CancellationToken);
            var reopened = await store.LoadAsync(path, TestContext.Current.CancellationToken);
            Assert.Equal(written, Encoding.UTF8.GetBytes(ProjectSerialization.SerializeForSave(reopened.Project)));
            Ai(Editor(reopened.Project), afterAi);
        }
        finally { Directory.Delete(directory, true); }
    }

    [Fact]
    public void CapabilitiesAndChangesDuringCaptionCancellationRefuseVoiceLabEdits()
    {
        var editor = Editor(Fixture());
        var snapshot = editor.Project;
        var command = new VoiceLabEditCommand.SetEnabled("vl-passage", false);
        editor.Busy = true;
        Assert.False(editor.ApplyVoiceLab(command));
        editor.Busy = false;
        editor.SetMediaUnavailable(true);
        Assert.False(editor.ApplyVoiceLab(command));
        editor.SetMediaUnavailable(false);
        editor.CaptionDrag.Begin(editor.Project.Export.Aspect);
        editor.CaptionDrag.Cancelled += (_, _) => editor.SetExport(editor.Project.Export with { Aspect = ExportAspect.Square });
        Assert.False(editor.ApplyVoiceLab(command, snapshot));
        Assert.False(editor.CanUndo);
        Assert.True(editor.Project.VoiceLab.Segments[0].Enabled);
    }

    [Fact]
    public void NoOpsPreserveRedoTimestampDirtyAndNotifications()
    {
        var editor = Editor(Fixture());
        Assert.True(editor.ApplyVoiceLab(new VoiceLabEditCommand.SetEnabled("vl-passage", false)));
        editor.Undo();
        var before = editor.Project;
        var changed = 0;
        editor.Changed += (_, _) => changed++;
        Assert.False(editor.ApplyVoiceLab(new VoiceLabEditCommand.SetEnabled("vl-passage", true)));
        Assert.False(editor.ApplyVoiceLab(new VoiceLabEditCommand.ChooseCandidate("vl-passage", 0)));
        Assert.Same(before, editor.Project);
        Assert.True(editor.CanRedo);
        Assert.False(editor.CanUndo);
        Assert.False(editor.IsDirty);
        Assert.Equal(0, changed);
    }

    [Theory]
    [InlineData("missing")]
    [InlineData("candidate")]
    [InlineData("duplicate")]
    [InlineData("stale")]
    public void InvalidAndStaleCommandsCannotMutateProjectOrHistory(string reason)
    {
        var fixture = Fixture();
        var editor = Editor(reason == "duplicate" ? Empty(fixture) : fixture);
        var snapshot = editor.Project;
        var command = reason switch
        {
            "missing" => (VoiceLabEditCommand)new VoiceLabEditCommand.Delete("missing"),
            "candidate" => new VoiceLabEditCommand.ChooseCandidate("vl-passage", 99),
            "duplicate" => Accept(fixture) with { Assets = [.. fixture.VoiceLab.Assets!, fixture.VoiceLab.Assets![0]] },
            _ => new VoiceLabEditCommand.Delete("vl-passage")
        };
        if (reason == "stale") Assert.True(editor.ApplyVoiceLab(new VoiceLabEditCommand.SetEnabled("vl-passage", false)));
        var before = Canonical(editor.Project);
        var history = (editor.CanUndo, editor.CanRedo, editor.IsDirty);
        Assert.False(editor.ApplyVoiceLab(command, snapshot));
        Assert.Equal(before, Canonical(editor.Project));
        Assert.Equal(history, (editor.CanUndo, editor.CanRedo, editor.IsDirty));
    }

    [Fact]
    public async Task ConcurrentCommandsWithOneSnapshotCommitAtMostOnce()
    {
        var editor = Editor(Fixture());
        var snapshot = editor.Project;
        using var barrier = new Barrier(3);
        Task<bool> Start(VoiceLabEditCommand command) => Task.Run(() => { barrier.SignalAndWait(TestContext.Current.CancellationToken); return editor.ApplyVoiceLab(command, snapshot); }, TestContext.Current.CancellationToken);
        var first = Start(new VoiceLabEditCommand.SetEnabled("vl-passage", false));
        var second = Start(new VoiceLabEditCommand.Delete("vl-passage"));
        barrier.SignalAndWait(TestContext.Current.CancellationToken);
        var results = await Task.WhenAll(first, second);
        Assert.Single(results, result => result);
        editor.Undo();
        Assert.Equal(Canonical(snapshot), Canonical(editor.Project));
        Assert.False(editor.CanUndo);
    }

    [Fact]
    public void ReentrantVoiceLabActionCannotReplaceTheCommittingAction()
    {
        var editor = Editor(Fixture());
        var reentered = true;
        EventHandler handler = (_, _) => reentered = editor.ApplyVoiceLab(new VoiceLabEditCommand.Delete("vl-passage"));
        editor.Changed += handler;
        Assert.True(editor.ApplyVoiceLab(new VoiceLabEditCommand.SetEnabled("vl-passage", false)));
        Assert.False(reentered);
        Assert.Single(editor.Project.VoiceLab.Segments);
        editor.Changed -= handler;
        editor.Undo();
        Assert.False(editor.CanUndo);
    }

    [Fact]
    public async Task EditDuringPendingSaveRemainsDirtyUntilItsOwnSnapshotSaves()
    {
        var editor = Editor(Fixture());
        var pending = new PendingProjectSave(editor.Project, editor.MarkSaved);
        editor.Changed += (_, _) => pending.Mark(editor.Project);
        Assert.True(editor.ApplyVoiceLab(new VoiceLabEditCommand.SetEnabled("vl-passage", false)));
        var firstSnapshot = editor.Project;
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var saving = pending.FlushAsync(async (_, _) => await release.Task, TestContext.Current.CancellationToken);
        Assert.True(editor.ApplyVoiceLab(new VoiceLabEditCommand.ChooseCandidate("vl-passage", 1)));
        release.SetResult();
        await saving;
        Assert.True(editor.IsDirty);
        Assert.True(pending.HasChanges);
        Assert.Equal(1, editor.Project.VoiceLab.Segments[0].SelectedCandidateIndex);
        await pending.FlushAsync((snapshot, _) => { Assert.Same(editor.Project, snapshot); return Task.CompletedTask; }, TestContext.Current.CancellationToken);
        Assert.False(editor.IsDirty);
        Assert.False(pending.HasChanges);
        editor.Undo();
        Assert.Equal(Canonical(firstSnapshot), Canonical(editor.Project));
        Assert.True(editor.IsDirty);
        Assert.True(pending.HasChanges);
        editor.Redo();
        Assert.False(editor.IsDirty);
        Ai(editor, false);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task LeaveFreezesUnsavedVoiceLabStateAndResumesOnlyOnFailure(bool fail)
    {
        var editor = Editor(Fixture());
        var pending = new PendingProjectSave(editor.Project, editor.MarkSaved);
        editor.Changed += (_, _) => pending.Mark(editor.Project);
        Assert.True(editor.ApplyVoiceLab(new VoiceLabEditCommand.Delete("vl-passage")));
        var snapshot = editor.Project;
        var leave = new ProjectLeaveBoundary(editor);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var leaving = leave.BeginAsync(() => pending.FlushAsync(async (saved, _) =>
        {
            Assert.Same(snapshot, saved);
            await release.Task;
            if (fail) throw new IOException("fixture save failure");
        }, TestContext.Current.CancellationToken));
        Assert.False(editor.ApplyVoiceLab(Accept(Fixture())));
        editor.Undo();
        Assert.Same(snapshot, editor.Project);
        release.SetResult();
        if (fail) await Assert.ThrowsAsync<IOException>(() => leaving); else await leaving;
        Assert.Equal(!fail, leave.IsLeaving);
        Assert.Equal(fail, editor.IsDirty);
        Assert.Equal(fail, pending.HasChanges);
        Ai(editor, false);
        if (!fail) leave.Resume();
        editor.Undo();
        Ai(editor, true);
        Assert.Equal(!fail, editor.IsDirty);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void NewVoiceOrOrdinaryEditInvalidatesRedoWithoutSplittingTheStep(bool ordinary)
    {
        var editor = Editor(Fixture());
        var original = Canonical(editor.Project);
        Assert.True(editor.ApplyVoiceLab(new VoiceLabEditCommand.SetEnabled("vl-passage", false)));
        editor.Undo();
        if (ordinary) Assert.True(editor.Apply(new EditOperation.Correct("w1", "changed")));
        else Assert.True(editor.ApplyVoiceLab(new VoiceLabEditCommand.Delete("vl-passage")));
        var changed = Canonical(editor.Project);
        Assert.False(editor.CanRedo);
        editor.Redo();
        Assert.Equal(changed, Canonical(editor.Project));
        editor.Undo();
        Assert.Equal(original, Canonical(editor.Project));
        Assert.False(editor.CanUndo);
    }

    [Fact]
    public void MixedCaptionEditAndVoiceHistoryRestoresBothLayersExactly()
    {
        var editor = Editor(Fixture());
        editor.MoveCaptionAnchor(new(0.2, 0.3));
        var caption = Canonical(editor.Project);
        Assert.True(editor.ApplyVoiceLab(new VoiceLabEditCommand.SetEnabled("vl-passage", false)));
        var voice = Canonical(editor.Project);
        editor.MoveCaptionAnchor(new(0.3, 0.4));
        editor.Undo();
        Assert.Equal(voice, Canonical(editor.Project));
        editor.Undo();
        Assert.Equal(caption, Canonical(editor.Project));
        editor.Redo();
        Assert.Equal(voice, Canonical(editor.Project));
        Ai(editor, false);
    }

    [Fact]
    public void HistoryAndOtherDocumentsProtectCompleteAssetIdentities()
    {
        var fixture = Fixture();
        var editor = Editor(Empty(fixture));
        Assert.True(editor.ApplyVoiceLab(Accept(fixture)));
        editor.Undo();
        Assert.Empty(VoiceLabAssetRetention.References(editor.Project));
        var asset = fixture.VoiceLab.Assets![0];
        var file = new VoiceLabRetainedFile(asset.File, "fixture:identity", 42, 100);
        var start = fixture.ModifiedAt;
        var first = VoiceLabAssetRetention.Observe(VoiceLabRetentionLedger.Empty, fixture.Id, [file], new HashSet<string>(), start, new("test", 0));
        var eligible = VoiceLabAssetRetention.Observe(first.Ledger, fixture.Id, [file], new HashSet<string>(), start.AddDays(7), new("test", 7 * 86400));
        Assert.True(eligible.CanDelete(file, new HashSet<string>()));
        Assert.False(eligible.CanDelete(file, editor.VoiceLabAssetReferences()));
        Assert.False(eligible.CanDelete(file with { Identity = "replaced" }, new HashSet<string>()));
        editor.Redo();
        Assert.False(eligible.CanDelete(file, editor.VoiceLabAssetReferences()));
        editor.Undo();
        Assert.True(editor.Apply(new EditOperation.Correct("w1", "changed")));
        Assert.DoesNotContain(asset.File, editor.VoiceLabAssetReferences());
        Assert.False(eligible.CanDelete(file, editor.VoiceLabAssetReferences([fixture])));
        Assert.True(eligible.CanDelete(file, editor.VoiceLabAssetReferences()));
    }

    [Fact]
    public void RedoAssetsCannotBeReintroducedWithADifferentIdentity()
    {
        var fixture = Fixture();
        var initial = Empty(fixture);
        var editor = Editor(initial);
        Assert.True(editor.ApplyVoiceLab(Accept(fixture)));
        editor.Undo();
        var command = Accept(fixture) with { Assets = fixture.VoiceLab.Assets!.Select(asset => asset with { CreatedAt = asset.CreatedAt.AddSeconds(1) }).ToArray() };
        Assert.NotNull(command.ApplyingTo(initial));
        Assert.False(editor.ApplyVoiceLab(command));
        Assert.True(editor.CanRedo);
        Assert.Equal(Canonical(initial), Canonical(editor.Project));
    }

    [Fact]
    public async Task PendingWriterProtectsItsSnapshotEvenAfterCurrentChanges()
    {
        var fixture = Fixture();
        var pending = new PendingProjectSave(Empty(fixture));
        pending.Mark(fixture);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var saving = pending.FlushAsync(async (_, _) => await release.Task, TestContext.Current.CancellationToken);
        pending.Mark(Empty(fixture));
        var editor = Editor(Empty(fixture));
        Assert.Subset(editor.VoiceLabAssetReferences(pending.RetainedProjects).ToHashSet(), VoiceLabAssetRetention.References(fixture).ToHashSet());
        release.SetResult();
        await saving;
        Assert.Empty(editor.VoiceLabAssetReferences(pending.RetainedProjects));
    }

    [Fact]
    [Trait("Category", "RequiresWindows")]
    public async Task NativeSavedVoiceLabProjectReopensByteForByte()
    {
        if (!OperatingSystem.IsWindows()) Assert.Skip("The App save/reopen evidence is owed on Windows.");
        var path = Environment.GetEnvironmentVariable("VOXCLIP_VOICELAB_SAVED_PROJECT");
        if (string.IsNullOrEmpty(path)) Assert.Skip("Set VOXCLIP_VOICELAB_SAVED_PROJECT to the owned App-saved passage fixture.");
        Assert.Equal(".voxclip", Path.GetExtension(path));
        var before = await File.ReadAllBytesAsync(path, TestContext.Current.CancellationToken);
        var reopened = await new ProjectStore().LoadAsync(path, TestContext.Current.CancellationToken);
        var editor = Editor(reopened.Project);
        var after = Canonical(editor.Project);
        Assert.Equal(before, after);
        await File.WriteAllBytesAsync(path + ".before.canonical", before, TestContext.Current.CancellationToken);
        await File.WriteAllBytesAsync(path + ".reopened.canonical", after, TestContext.Current.CancellationToken);
    }

    [Fact]
    public void DebugTranscriptActionsAreAbsentFromRelease()
    {
        var assembly = typeof(EditorViewModel).Assembly;
#if DEBUG
        Assert.NotNull(assembly.GetType("VoxClip.App.ViewModels.DebugVoiceLabActions"));
#else
        Assert.DoesNotContain(assembly.GetTypes(), type => type.Name.StartsWith("DebugVoiceLabAction", StringComparison.Ordinal));
#endif
        var source = File.ReadAllText(Path.Combine(Path.GetDirectoryName(Shared)!, "apps/windows/src/VoxClip.WinUI/Controls/TranscriptView.cs"));
        var action = source.IndexOf("DebugVoiceLabActions.For", StringComparison.Ordinal);
        Assert.True(action >= 0);
        var start = source.LastIndexOf("#if DEBUG", action, StringComparison.Ordinal);
        Assert.True(start >= 0 && start < action);
        Assert.True(source.IndexOf("#endif", start, StringComparison.Ordinal) > action);
    }

#if DEBUG
    [Fact]
    public void DebugMenuFollowsSelectionBetaAndStaleSnapshots()
    {
        var editor = Editor(Fixture());
        Assert.Empty(DebugVoiceLabActions.For(editor, true).Actions);
        editor.Select(editor.Index("w4"));
        Assert.Empty(DebugVoiceLabActions.For(editor, false).Actions);
        var menu = DebugVoiceLabActions.For(editor, true);
        Assert.Equal(["VoiceLab.Off", "VoiceLab.Delete", "VoiceLab.Candidate.1", "VoiceLab.Candidate.2"], menu.Actions.Select(action => action.Id));
        Assert.True(menu.Actions.Single(action => action.Id == "VoiceLab.Candidate.1").Selected);
        Assert.False(menu.Apply(editor, menu.Actions[0], false));
        Assert.True(menu.Apply(editor, menu.Actions[0], true));
        Assert.False(menu.Apply(editor, menu.Actions[1], true));
        Ai(editor, false);
        menu = DebugVoiceLabActions.For(editor, true);
        Assert.Equal("VoiceLab.On", menu.Actions[0].Id);
        Assert.True(menu.Apply(editor, menu.Actions[0], true));
        Ai(editor, true);
        editor.SetMediaUnavailable(true);
        Assert.Empty(DebugVoiceLabActions.For(editor, true).Actions);
    }

    /// <summary>A word touching the stored range off the source grid, by under a sample, is the AI's (voice-lab §10.1): the
    /// transcript shows it as AI modified and its menu offers the AI passage. The fit stores the range's edges as sample ÷
    /// rate; w4 starts one ulp or half a sample before the stored start, or w5 ends one ulp after the stored end. A w5 that
    /// really crosses the end by 2.5 samples stays the recording's. The Mac twin is TranscriptSampleGridTests.</summary>
    [Theory]
    [InlineData("startOneUlp", true)]
    [InlineData("startHalfSample", true)]
    [InlineData("endOneUlp", true)]
    [InlineData("endCrosses", false)]
    public void DebugMenuMeetsTheRangeOnTheSourceGrid(string touch, bool covered)
    {
        const int rate = 48_000, startSample = 124_799, endSample = 148_800;
        double lower = startSample / (double)rate, upper = endSample / (double)rate;
        var fixture = Fixture();
        var segments = fixture.VoiceLab.Segments.Select(segment => segment.Id == "vl-passage"
            ? segment with { Replace = segment.Replace with { Start = lower, End = upper } } : segment).ToArray();
        var words = fixture.Transcript!.Words.Select(word => (word.Id, touch) switch
        {
            ("w4", "startOneUlp") => word with { Start = Math.BitDecrement(lower) },
            ("w4", "startHalfSample") => word with { Start = (startSample - 0.5) / rate },
            ("w5", "endOneUlp") => word with { End = Math.BitIncrement(upper) },
            ("w5", "endCrosses") => word with { End = upper + 2.5 / rate },
            _ => word
        }).ToArray();
        var project = fixture with
        {
            Media = fixture.Media with { Source = fixture.Media.Source with { Audio = new(rate, 1) } },
            Transcript = fixture.Transcript with { Words = words },
            VoiceLab = fixture.VoiceLab with { Segments = segments }
        };
        var grid = new VoiceLabSampleGrid(rate);
        var edge = touch.StartsWith("start", StringComparison.Ordinal) ? words.Single(word => word.Id == "w4") : words.Single(word => word.Id == "w5");
        if (touch.StartsWith("start", StringComparison.Ordinal)) Assert.True(edge.Start < lower && grid.Sample(edge.Start) == startSample);
        else if (covered) Assert.True(edge.End > upper && grid.Sample(edge.End) == endSample);
        else Assert.Equal(endSample + 3, grid.Sample(edge.End));
        var editor = Editor(project);
        Assert.True(editor.PresentedWord(editor.Index("w4")).AiModified);
        editor.Select(editor.Index(edge.Id));
        var actions = DebugVoiceLabActions.For(editor, true).Actions.Select(action => action.Id).ToArray();
        Assert.Equal(covered, actions.Contains("VoiceLab.Delete"));
        if (covered) Assert.True(segments.Single(segment => segment.Id == "vl-passage").Replace.Covers(edge.Start, edge.End, rate));
    }
#endif
}
#endif

using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Domain.Editing;
using VoxClip.Tests.Support;
using Xunit;
using static VoxClip.Core.Tests.VoiceTakeIdentityVectors;
#if WIN_UI_TESTS
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Services.Project;
using VoxClip.Media.VoiceLab;
using static VoxClip.Core.Tests.Tracks.WinUi.RewriteAutoFixTests;
#endif

namespace VoxClip.Core.Tests;

#if !WIN_UI_TESTS
/// <summary>What paid voice work is made from (voice-lab.md "What counts as an edit"), replayed from the shared
/// voice-take-identity-cases.json the Mac Core replays too (<c>RewriteTakeCurrencyTests</c>): a save, the tab, music, captions, clip
/// controls, motion, export, share and VoxClip's own rate samples leave <see cref="ProjectVoiceTakeIdentity"/> as it is; the clip's
/// words, cuts, pauses and corrections, the transcript, the pause threshold, the source and clean audio change it.</summary>
public sealed class VoiceTakeIdentityTests
{
    [Fact]
    public void PartEditPreservesPaidWholeClipAsACopy()
    {
        var original = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/voice-lab/whole-clip-revoice-project.voxclip"));
        ClipPart[] parts = [new("second", "w2", "w2"), new("first", "w1", "w1")];
        var project = EditingEngine.ApplyEditing(original, new EditOperation.SetClipParts("clip-main", parts));
        Assert.Equal(original.Edits.Clips[0], project.Edits.Clips[0]);
        Assert.Equal(parts, project.Edits.Clips[^1].PlayParts);
        Assert.Equal(project.Edits.Clips[^1].Id, project.Edits.ActiveClipId);
        Assert.Same(original.VoiceLab, project.VoiceLab);
        Assert.Equal(original.VoiceLab.WholeClipRevoices, ProjectSerialization.Deserialize(ProjectSerialization.Serialize(project)).VoiceLab.WholeClipRevoices);
    }

    [Fact]
    public void SwapTakeSelectsCopyAndKeepsPaidVoiceInOriginal()
    {
        var original = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/voice-lab/whole-clip-revoice-project.voxclip"));
        var clip = original.Edits.Clips[0] with { Title = null };
        var companion = original.Media.Source with { ContentKey = new string('b', 64) };
        original = original with { Media = original.Media with { AdditionalSources = [companion] }, Edits = original.Edits with { Clips = [clip] } };
        original = Assert.IsType<RecordingEditResult.Applied>(RecordingEdits.Apply(new RecordingEdit.AddSpokenSource(companion.ContentKey, original.Transcript!), original)).Project;
        var swap = new RecordingEdit.SwapTake(clip.Id, clip.PlayParts[0].Id, "r2.w3", "r2.w8");
        var result = Assert.IsType<RecordingEditResult.Applied>(RecordingEdits.Apply(swap, original));
        Assert.Equal("Use version", result.UndoName);
        Assert.Equal("Made Clip 1 copy to keep the paid voice work.", result.Announcement);
        var copy = result.Project.Edits.Clips[^1];
        Assert.Equal("Clip 1 copy", copy.Title);
        Assert.Equal(copy.Id, result.Project.Edits.ActiveClipId);
        Assert.Equal(("r2.w3", "r2.w8"), (copy.StartWordId, copy.EndWordId));
        Assert.Equal(clip, result.Project.Edits.Clips[0]);
        var reloaded = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(result.Project));
        Assert.Equal(original.VoiceLab.WholeClipRevoices!.Select(record => record.Id), reloaded.VoiceLab.WholeClipRevoices!.Select(record => record.Id));
        Assert.Equal(ProjectVoiceTakeIdentity.IdentityKey(original, new(clip.Id, null, null), null),
            ProjectVoiceTakeIdentity.IdentityKey(reloaded, new(clip.Id, null, null), null));
        var again = Assert.IsType<RecordingEditResult.Applied>(RecordingEdits.Apply(
            new RecordingEdit.SwapTake(copy.Id, copy.PlayParts[0].Id, "w1", "w2"), reloaded));
        Assert.Equal(2, again.Project.Edits.Clips.Count);
        Assert.Null(again.Announcement);
    }

    [Fact]
    public void RecordingShortcutsCopyInsteadOfCuttingPaidVoice()
    {
        var original = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/voice-lab/whole-clip-revoice-project.voxclip"));
        var clip = original.Edits.Clips[0] with { Title = null, StartWordId = "w1", EndWordId = "w9" };
        var companion = original.Media.Source with { ContentKey = new string('b', 64) };
        original = original with
        {
            Media = original.Media with { AdditionalSources = [companion] },
            Edits = original.Edits with { Clips = [clip] },
            VoiceLab = original.VoiceLab with { WholeClipRevoices = null },
        };
        original = Assert.IsType<RecordingEditResult.Applied>(RecordingEdits.Apply(new RecordingEdit.AddSpokenSource(companion.ContentKey, original.Transcript!), original)).Project;
        var beat = TakeMatch.Build(ProjectClock.Build(original)).Beats[0];
        RecordingEdit[] commands = [new RecordingEdit.StartFromRecording(companion.ContentKey),
            new RecordingEdit.UseLineVersion(clip.Id, beat.Id, companion.ContentKey),
            new RecordingEdit.InsertLine(clip.Id, companion.ContentKey, "r2.w9", "r2.w9", "w5")];
        foreach (var command in commands)
        {
            var result = Assert.IsType<RecordingEditResult.Applied>(RecordingEdits.Apply(command, original));
            var copy = result.Project.Edits.Clips[^1];
            Assert.Equal("Clip 1 copy", copy.Title);
            Assert.Equal("Made Clip 1 copy to keep the paid voice work.", result.Announcement);
            Assert.Equal(copy.Id, result.Project.Edits.ActiveClipId);
            Assert.Equal(clip, result.Project.Edits.Clips[0]);
            Assert.Same(original.VoiceLab, result.Project.VoiceLab);
            var reopened = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(result.Project));
            Assert.True(VoiceLabOutputPlanner.Build(reopened, new VoiceLabOutputScope(copy.Id)).OutputSamples > 0);
        }
    }

    [Fact]
    public void SharedCasesHaveTheirSchemaAndCount()
    {
        var root = Cases.Value;
        Assert.Equal(new[] { "schema", "caseCount", "project", "base", "cases", "sharedKeyCase" }, root.Select(pair => pair.Key));
        Assert.Equal("voxclip-voice-take-identity/1", root["schema"]!.GetValue<string>());
        Assert.Equal(39, root["caseCount"]!.GetValue<int>());
        Assert.Equal(39, Rows("cases").Count());
        Assert.Equal(39, Rows("cases").Select(row => row["id"]!.GetValue<string>()).Distinct().Count());
    }

    [Fact]
    public void EveryCaseKeepsOrChangesWhatTakesAreMadeFrom()
    {
        foreach (var row in Rows("cases"))
        {
            var id = row["id"]!.GetValue<string>();
            var before = Rows("base").Concat(row["before"]?.AsArray().Select(set => set!) ?? []);
            var baseline = Project(before);
            var changed = Project(before.Concat(row["set"]!.AsArray().Select(set => set!)));
            var (scope, enclosing) = Scope(row["scope"]!);
            var sameIdentity = ProjectVoiceTakeIdentity.IdentityKey(baseline, scope, enclosing) == ProjectVoiceTakeIdentity.IdentityKey(changed, scope, enclosing);
            Assert.True(sameIdentity == row["sameIdentity"]!.GetValue<bool>(), id + ": " + row["why"]!.GetValue<string>());
            var sameInputs = ProjectVoiceTakeIdentity.RewriteInputsKey(baseline, scope, enclosing) == ProjectVoiceTakeIdentity.RewriteInputsKey(changed, scope, enclosing);
            Assert.True(sameInputs == row["sameRewriteInputs"]!.GetValue<bool>(), id + " (rewrite inputs): " + row["why"]!.GetValue<string>());
            var proposal = new VoxClip.Core.Services.VoiceLab.SavedRewriteProposalStore("", baseline.Id, scope, enclosing);
            Assert.True((proposal.Inputs(baseline) == proposal.Inputs(changed)) == row["sameRewriteInputs"]!.GetValue<bool>(), id + " (saved Rewrite inputs)");
            Assert.NotEqual(ProjectSerialization.Serialize(baseline), ProjectSerialization.Serialize(changed));
        }
    }

    [Fact]
    public void TheSharedKeyChangesTheVoiceIdentityButNotTextInputs()
    {
        var (paid, changed, row) = SharedKeyCase();
        var (scope, enclosing) = Scope(row["scope"]!);
        Assert.Equal(row["sameIdentity"]!.GetValue<bool>(),
            ProjectVoiceTakeIdentity.IdentityKey(paid, scope, enclosing) == ProjectVoiceTakeIdentity.IdentityKey(changed, scope, enclosing));
        Assert.Equal(row["sameRewriteInputs"]!.GetValue<bool>(),
            ProjectVoiceTakeIdentity.RewriteInputsKey(paid, scope, enclosing) == ProjectVoiceTakeIdentity.RewriteInputsKey(changed, scope, enclosing));
    }

    [Theory]
    [InlineData("passage-project")]
    [InlineData("lipsync-render-v3")]
    public void ExistingPaidProjectsReopenUnchanged(string name)
    {
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText($"fixtures/voice-lab/{name}.voxclip"));
        var encoded = ProjectSerialization.Serialize(project);
        Assert.NotEmpty(project.VoiceLab.Segments);
        Assert.Equal(encoded, ProjectSerialization.Serialize(ProjectSerialization.Deserialize(encoded)));
    }

    [Fact]
    public void AProjectWithNoCleanAudioChoiceIsCleanAudioOff()
    {
        var project = Project(Rows("base"));
        var legacy = project with { VoiceLab = project.VoiceLab with { CleanAudio = null } };
        Assert.Equal(ProjectVoiceTakeIdentity.IdentityKey(project, RewriteScope.Clip("clip-main"), null),
            ProjectVoiceTakeIdentity.IdentityKey(legacy, RewriteScope.Clip("clip-main"), null));
    }

    /// <summary>A cut w2 seated its w3 edge before paid work over the clip w3–w7 was bought, so the work counts that key. Restoring w2,
    /// outside the clip, keeps the key (the planner ignores it): the work stays current and the full take has no cut.</summary>
    [Fact]
    public void RestoringACutBesidePaidWorkKeepsItCurrent()
    {
        JsonNode[] seated = [JsonNode.Parse("""{"path": "/schemaVersion", "value": 8}""")!, JsonNode.Parse("""{"path": "/edits/cutWordIds", "value": ["w2"]}""")!,
            JsonNode.Parse("""{"path": "/edits/cutEdges", "value": {"w3": 1.04}}""")!];
        var cut = Project(Rows("base").Concat(seated));
        var scope = RewriteScope.Clip("clip-main");
        var restored = EditingEngine.ApplyEditing(cut, new EditOperation.Toggle("w2"));
        var paid = new Dictionary<string, CutEdges.Freeze>(StringComparer.Ordinal)
        {
            [cut.Media.Source.ContentKey] = new([], [new CutEdges.PaidScope("w3", "w7", CutEdges.ScopePlan.Clip)]),
        };
        var held = CutEdges.Finalize(cut, restored, new Dictionary<string, VoxClip.Core.Domain.Transcript.AudioEnvelope>(), paid);
        Assert.Empty(held.Edits.CutWordIds);
        Assert.Equal(new Dictionary<string, double> { ["w3"] = 1.04 }, held.Edits.CutEdges);
        Assert.Equal(ProjectVoiceTakeIdentity.IdentityKey(cut, scope, null), ProjectVoiceTakeIdentity.IdentityKey(held, scope, null));
        Assert.Equal(ProjectVoiceTakeIdentity.RewriteInputsKey(cut, scope, null), ProjectVoiceTakeIdentity.RewriteInputsKey(held, scope, null));
        var state = EditingEngine.FromProject(held)! with { ActiveClipId = null };
        Assert.Empty(EditingEngine.BuildPlan(state, held.Media.Source.DurationSeconds, 48000).Cuts);
        // With nothing paid there, the restore drops the key, so a cut and its restore leave the edits as they were.
        Assert.Null(CutEdges.Finalize(cut, restored, new Dictionary<string, VoxClip.Core.Domain.Transcript.AudioEnvelope>()).Edits.CutEdges);
    }

    /// <summary>The same restore with the w3 key at 1.15, inside w3 past the word edge 1.05: applied, it opened the clip at 1.15, and
    /// with w2 restored the clip opens at its own edge. The restore changes what the paid work is made from, so the key goes and the
    /// work is stale.</summary>
    [Fact]
    public void RestoringACutThatMovedPaidWorksEdgeMakesItStale()
    {
        JsonNode[] seated = [JsonNode.Parse("""{"path": "/schemaVersion", "value": 8}""")!, JsonNode.Parse("""{"path": "/edits/cutWordIds", "value": ["w2"]}""")!,
            JsonNode.Parse("""{"path": "/edits/cutEdges", "value": {"w3": 1.15}}""")!];
        var cut = Project(Rows("base").Concat(seated));
        var scope = RewriteScope.Clip("clip-main");
        var restored = EditingEngine.ApplyEditing(cut, new EditOperation.Toggle("w2"));
        var paid = new Dictionary<string, CutEdges.Freeze>(StringComparer.Ordinal)
        {
            [cut.Media.Source.ContentKey] = new([], [new CutEdges.PaidScope("w3", "w7", CutEdges.ScopePlan.Clip)]),
        };
        var dropped = CutEdges.Finalize(cut, restored, new Dictionary<string, VoxClip.Core.Domain.Transcript.AudioEnvelope>(), paid);
        Assert.Empty(dropped.Edits.CutWordIds);
        Assert.Null(dropped.Edits.CutEdges);
        Assert.NotEqual(ProjectVoiceTakeIdentity.IdentityKey(cut, scope, null), ProjectVoiceTakeIdentity.IdentityKey(dropped, scope, null));
        Assert.NotEqual(ProjectVoiceTakeIdentity.RewriteInputsKey(cut, scope, null), ProjectVoiceTakeIdentity.RewriteInputsKey(dropped, scope, null));
        long Opening(Project project) =>
            EditingEngine.BuildPlan(EditingEngine.FromProject(project)! with { ActiveClipId = "clip-main" }, project.Media.Source.DurationSeconds, 48000).Cuts[0].EndSample;
        Assert.Equal(55_200, Opening(cut));
        Assert.Equal(50_400, Opening(dropped));
    }

    /// <summary>Both cut at the clip's own edge: w3, its first word, is cut from its key at 1.15 (inside w3), or w7, its last, up to its
    /// key at 3.58 (inside w7), with paid work over the clip w3–w7. Cutting the word just outside the clip changes nothing the clip
    /// hears, because its plan cut that word already and applied the key at neither step, so the key stays and the work stays current.
    /// A selection over the same words outside every clip plans the full take, where the key kept part of the edge word: the same
    /// cut closes it, so there the key goes.</summary>
    [Fact]
    public void CuttingTheWordBesideACutClipEdgeKeepsPaidWorkCurrent()
    {
        foreach (var (edgeWord, key, value, outside) in new[] { ("w3", "w3", 1.15, "w2"), ("w7", "w8", 3.58, "w8") })
        {
            var edge = new JsonObject { [key] = value };
            JsonNode[] seated = [JsonNode.Parse("""{"path": "/schemaVersion", "value": 8}""")!,
                new JsonObject { ["path"] = "/edits/cutWordIds", ["value"] = new JsonArray(edgeWord) }, new JsonObject { ["path"] = "/edits/cutEdges", ["value"] = edge }];
            var cut = Project(Rows("base").Concat(seated));
            var scope = RewriteScope.Clip("clip-main");
            var both = EditingEngine.ApplyEditing(cut, new EditOperation.Toggle(outside));
            Dictionary<string, CutEdges.Freeze> Paid(CutEdges.ScopePlan plan) => new(StringComparer.Ordinal)
            {
                [cut.Media.Source.ContentKey] = new([], [new CutEdges.PaidScope("w3", "w7", plan)]),
            };
            var held = CutEdges.Finalize(cut, both, new Dictionary<string, VoxClip.Core.Domain.Transcript.AudioEnvelope>(), Paid(CutEdges.ScopePlan.Clip));
            Assert.Equal(new Dictionary<string, double> { [key] = value }, held.Edits.CutEdges);
            Assert.Equal(ProjectVoiceTakeIdentity.IdentityKey(cut, scope, null), ProjectVoiceTakeIdentity.IdentityKey(held, scope, null));
            Assert.Equal(ProjectVoiceTakeIdentity.RewriteInputsKey(cut, scope, null), ProjectVoiceTakeIdentity.RewriteInputsKey(held, scope, null));
            IReadOnlyList<MediaInterval> ClipCuts(Project project) =>
                EditingEngine.BuildPlan(EditingEngine.FromProject(project)! with { ActiveClipId = "clip-main" }, project.Media.Source.DurationSeconds, 48000).Cuts;
            Assert.Equal(ClipCuts(cut), ClipCuts(held));
            var selection = RewriteScope.Selection(2, 6);
            var dropped = CutEdges.Finalize(cut, both, new Dictionary<string, VoxClip.Core.Domain.Transcript.AudioEnvelope>(), Paid(CutEdges.ScopePlan.FullTake));
            Assert.Null(dropped.Edits.CutEdges);
            Assert.NotEqual(ProjectVoiceTakeIdentity.IdentityKey(cut, selection, null), ProjectVoiceTakeIdentity.IdentityKey(dropped, selection, null));
        }
    }

}
#endif

internal static class VoiceTakeIdentityVectors
{
    internal static readonly Lazy<JsonObject> Cases = new(() => JsonNode.Parse(FixtureLoader.ReadText("fixtures/voice-lab/voice-take-identity-cases.json"))!.AsObject());
    internal static IEnumerable<JsonNode> Rows(string key) => Cases.Value[key]!.AsArray().Select(row => row!);

    internal static (Project Paid, Project Changed, JsonNode Row) SharedKeyCase()
    {
        var row = Cases.Value["sharedKeyCase"]!;
        var before = Rows("base").Concat(row["before"]!.AsArray().Select(set => set!)).ToArray();
        return (Project(before), Project(before.Concat(row["set"]!.AsArray().Select(set => set!))), row);
    }

    internal static Project Project(IEnumerable<JsonNode> sets)
    {
        var root = JsonNode.Parse(FixtureLoader.ReadText(Cases.Value["project"]!.GetValue<string>()))!;
        foreach (var set in sets) Set(root, set["path"]!.GetValue<string>(), set["value"]);
        return ProjectSerialization.Deserialize(root.ToJsonString());
    }

    /// <summary><paramref name="value"/> at the JSON pointer <paramref name="path"/> (no escapes).</summary>
    private static void Set(JsonNode root, string path, JsonNode? value)
    {
        var parts = path.Split('/', StringSplitOptions.RemoveEmptyEntries);
        var node = root;
        foreach (var part in parts[..^1]) node = node is JsonArray array ? array[int.Parse(part)]! : node[part]!;
        var copy = value?.DeepClone();
        if (node is JsonArray list) list[int.Parse(parts[^1])] = copy;
        else node.AsObject()[parts[^1]] = copy;
    }

    internal static (RewriteScope Scope, string? Enclosing) Scope(JsonNode scope) => scope["kind"]!.GetValue<string>() switch
    {
        "clip" => (RewriteScope.Clip(scope["clipId"]!.GetValue<string>()), null),
        "fullTake" => (RewriteScope.FullTake, null),
        "selection" => (RewriteScope.Selection(scope["first"]!.GetValue<int>(), scope["last"]!.GetValue<int>()), scope["enclosingClipId"]?.GetValue<string>()),
        var kind => throw new InvalidDataException(kind),
    };
}
#if WIN_UI_TESTS
/// <summary>The Rewrite session follows only what it reads (Mac <c>RewriteSession.move</c>): an export, caption or clip style change
/// moves it on to the edited project and keeps its generation, paid takes included; an edit inside it closes it, as before. Another
/// AI connector no longer ends takes.</summary>
public sealed class VoiceTakeIdentitySessionTests
{
    private const double WholeClipExtraSeconds = 4;

    [Fact]
    public void ASharedKeyGoesStaleInALiveRewrite()
    {
        var (paid, changed, row) = SharedKeyCase();
        var (scope, _) = Scope(row["scope"]!);
        var editor = new EditorViewModel(paid);
        using var session = new RewriteSession(editor, 0, 1, Envelope(), null, scope: scope);
        Assert.True(session.VoiceSpendCurrent);
        Assert.True(editor.ReplaceProject(changed, "Cut w3"));
        Assert.True(session.IsOpen);
        Assert.Equal(row["sameIdentity"]!.GetValue<bool>(), session.VoiceSpendCurrent);
    }

    [Fact]
    public async Task DiscardThenReopenAdoptsThePaidWholeClipWithoutSending()
    {
        var (inactive, _, row) = SharedKeyCase();
        var (scope, _) = Scope(row["scope"]!);
        var basis = LengthenForWholeClip(inactive);
        var root = Directory.CreateTempSubdirectory("voxclip-discard-whole-clip-").FullName;
        try
        {
            var editor = new EditorViewModel(basis);
            editor.SetCutEdgePaidRoot(root);
            WholeClipVoiceRecovery info;
            var request = Guid.NewGuid();
            using (var session = new RewriteSession(editor, 0, 1, Envelope(), null, scope: scope))
            {
                session.ConfigureSavedProposal(root);
                var selection = await SelectWholeClipAsync(session);
                info = selection.Recovery;
                WriteWholeClipCheckpoint(root, selection.Edited, info);
                session.Edit("New wording here");
                session.PaidTakeSaved(request, info.RecordId, .04m);
            }
            Assert.True(editor.DiscardRewrite(Assert.Single(editor.UnappliedRewrites)));

            var reopenedEditor = new EditorViewModel(ProjectSerialization.Deserialize(ProjectSerialization.Serialize(editor.Project)));
            reopenedEditor.SetCutEdgePaidRoot(root);
            Assert.Empty(reopenedEditor.UnappliedRewrites);
            var store = new VoxClip.Core.Services.VoiceLab.SavedRewriteProposalStore(root, basis.Id, scope, null);
            var paid = Assert.IsType<VoxClip.Core.Services.VoiceLab.SavedRewriteProposal>(store.Load(reopenedEditor.Project, DateTimeOffset.UtcNow));
            Assert.Equal(request, Assert.Single(paid.PatchRequests));
            Assert.Equal(info.RecordId, paid.VoiceRecordId);
            using var reopened = new RewriteSession(reopenedEditor, 0, 1, Envelope(), null, scope: scope);
            ConfigureWholeClipRecovery(reopened, root);
            Assert.True(reopened.CanRestoreWholeClip);
            await reopened.RestoreWholeClipAsync();
            Assert.Equal(info, reopened.WholeClipVoice?.Recovery);
            Assert.True(reopened.WholeClipReviewCurrent);
        }
        finally { Directory.Delete(root, true); }
    }

    [Theory]
    [InlineData("active", true)]
    [InlineData("legacy", true)]
    [InlineData("unrelated", false)]
    public async Task PaidWholeClipRecoveryAcceptsOnlyMatchingBaseKeys(string storedKey, bool recovered)
    {
        var (inactive, active, row) = SharedKeyCase();
        var (scope, enclosing) = Scope(row["scope"]!);
        Assert.Equal(row["windowsLegacyCheckpointBaseKey"]!.GetValue<string>(),
            RewriteSession.WholeClipHash(ProjectVoiceTakeIdentity.Key(ProjectVoiceTakeIdentity.Of(active, scope, enclosing))));
        var basis = LengthenForWholeClip(inactive);
        var root = Directory.CreateTempSubdirectory("voxclip-whole-clip-identity-").FullName;
        try
        {
            using var session = new RewriteSession(new EditorViewModel(basis), 0, 1, Envelope(), null, scope: scope);
            var selection = await SelectWholeClipAsync(session);
            var legacy = Assert.IsType<WholeClipVoiceRecovery>(selection.LegacyRecovery);
            var oldBaseKey = RewriteSession.WholeClipHash(ProjectVoiceTakeIdentity.Key(ProjectVoiceTakeIdentity.Of(LengthenForWholeClip(active), scope, enclosing)));
            Assert.Equal(oldBaseKey, legacy.BaseKey);
            Assert.NotEqual(selection.Recovery.BaseKey, legacy.BaseKey);
            var info = storedKey switch { "active" => selection.Recovery, "legacy" => legacy, _ => legacy with { BaseKey = new string('b', 64) } };
            WriteWholeClipCheckpoint(root, selection.Edited, info);

            Assert.Equal(recovered ? info : null, selection.ReadCheckpoint(root)?.Recovery);
            ConfigureWholeClipRecovery(session, root);
            Assert.True(session.CanRestoreWholeClip);
            await session.RestoreWholeClipAsync();
            Assert.Equal(recovered ? info : null, session.WholeClipVoice?.Recovery);
            Assert.Equal(info, WholeClipVoiceCheckpoint.Read(root, basis.Id, info.BaseKey, info.Identity)?.Recovery);
        }
        finally { Directory.Delete(root, true); }
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task WholeClipCheckpointDoesNotRestoreAfterSharedEdgeDeactivates(bool legacy)
    {
        var (inactive, active, row) = SharedKeyCase();
        var (scope, _) = Scope(row["scope"]!);
        var root = Directory.CreateTempSubdirectory("voxclip-whole-clip-identity-").FullName;
        try
        {
            using (var session = new RewriteSession(new EditorViewModel(LengthenForWholeClip(active)), 0, 1, Envelope(), null, scope: scope))
            {
                var selection = await SelectWholeClipAsync(session);
                var info = legacy ? Assert.IsType<WholeClipVoiceRecovery>(selection.LegacyRecovery) : selection.Recovery;
                WriteWholeClipCheckpoint(root, selection.Edited, info);
                Assert.Equal(info, selection.ReadCheckpoint(root)?.Recovery);
            }
            var checkpoint = Assert.Single(Directory.GetFiles(root, "*.draft", SearchOption.AllDirectories));
            var contents = File.ReadAllBytes(checkpoint);

            using var reopened = new RewriteSession(new EditorViewModel(LengthenForWholeClip(inactive)), 0, 1, Envelope(), null, scope: scope);
            ConfigureWholeClipRecovery(reopened, root);
            Assert.True(reopened.CanRestoreWholeClip);
            await reopened.RestoreWholeClipAsync();

            Assert.Null(reopened.WholeClipVoice);
            Assert.Equal("No unused whole-clip voice matches this clip as edited.", reopened.WholeClipStatus);
            Assert.Equal(checkpoint, Assert.Single(Directory.GetFiles(root, "*.draft", SearchOption.AllDirectories)));
            Assert.Equal(contents, File.ReadAllBytes(checkpoint));
        }
        finally { Directory.Delete(root, true); }
    }

    [Fact]
    public async Task RawEdgeCheckpointRecoversOnlyWhenTheClippedPlanStillMatches()
    {
        var root = Directory.CreateTempSubdirectory("voxclip-whole-clip-identity-").FullName;
        try
        {
            var rows = Rows("cases").Where(row => row["id"]!.GetValue<string>().StartsWith("cut-edge-clipped-to-", StringComparison.Ordinal)).ToArray();
            var (scope, enclosing) = Scope(rows[0]["scope"]!);
            var before = Rows("base").Concat(rows[0]["before"]!.AsArray().Select(set => set!)).ToArray();
            var paid = LengthenForWholeClip(Project(before));
            var oldInputs = ProjectVoiceTakeIdentity.RewriteInputs(paid, scope, enclosing);
            var oldIdentity = ProjectVoiceTakeIdentity.Key(oldInputs with
                { VoiceLab = oldInputs.VoiceLab with { CleanAudio = paid.VoiceLab.CleanAudio ?? new(VoiceLabCleanAudioMode.Off, null, null) } });
            var info = new WholeClipVoiceRecovery(RewriteSession.WholeClipHash($"whole-clip-base/2\n{oldIdentity}"),
                RewriteSession.WholeClipHash("paid voice"), scope.ClipId!, Guid.NewGuid().ToString("D"), "Paid voice");
            WriteWholeClipCheckpoint(root, paid, info);

            var recovered = new List<(bool Restore, bool BeforePricing)>();
            foreach (var row in rows)
            {
                var changed = LengthenForWholeClip(Project(before.Concat(row["set"]!.AsArray().Select(set => set!))));
                using var reopened = new RewriteSession(new EditorViewModel(changed), 2, 6, Envelope(), null, scope: scope);
                ConfigureWholeClipRecovery(reopened, root);
                await reopened.RestoreWholeClipAsync();
                var currentIdentity = ProjectVoiceTakeIdentity.IdentityKey(changed, scope, enclosing);
                var recovery = info with { BaseKey = RewriteSession.WholeClipHash($"whole-clip-base/2\n{currentIdentity}") };
                var selection = new WholeClipSelection(changed, null, recovery, 0, []);
                recovered.Add((reopened.WholeClipVoice is not null, selection.ReadCheckpoint(root) is not null));
            }
            var expected = rows.Select(row => row["sameIdentity"]!.GetValue<bool>()).Select(same => (same, same));
            Assert.Equal(expected, recovered);
            Assert.Equal(info, WholeClipVoiceCheckpoint.Read(root, paid.Id, info.BaseKey, info.Identity)?.Recovery);
        }
        finally { Directory.Delete(root, true); }
    }

    [Theory]
    [InlineData(null, null)]
    [InlineData(0, "corrupt")]
    [InlineData(3, "{")]
    [InlineData(3, null)]
    [InlineData(4, "?")]
    public async Task WholeClipRestoreSkipsNewerUnusableLegacyCheckpoint(int? corruptLine, string? replacement)
    {
        var (inactive, active, row) = SharedKeyCase();
        var (scope, _) = Scope(row["scope"]!);
        var basis = LengthenForWholeClip(inactive);
        var root = Directory.CreateTempSubdirectory("voxclip-whole-clip-identity-").FullName;
        try
        {
            using var session = new RewriteSession(new EditorViewModel(basis), 0, 1, Envelope(), null, scope: scope);
            var selection = await SelectWholeClipAsync(session);
            var older = Assert.IsType<WholeClipVoiceRecovery>(selection.LegacyRecovery);
            WriteWholeClipCheckpoint(root, selection.Edited, older);
            var olderPath = Assert.Single(Directory.GetFiles(root, "*.draft", SearchOption.AllDirectories));
            File.SetLastWriteTimeUtc(olderPath, DateTime.UtcNow.AddMinutes(-1));
            var newer = older with { Identity = RewriteSession.WholeClipHash("different cut plan") };
            WriteWholeClipCheckpoint(root, LengthenForWholeClip(active), newer);
            var newerPath = Assert.Single(Directory.GetFiles(root, "*.draft", SearchOption.AllDirectories), path => path != olderPath);
            if (corruptLine is { } line)
            {
                var lines = File.ReadAllLines(newerPath);
                lines[line] = replacement ?? System.Text.Json.JsonSerializer.Serialize(newer with { Script = null! });
                File.WriteAllLines(newerPath, lines);
            }
            var newerContents = File.ReadAllBytes(newerPath);

            ConfigureWholeClipRecovery(session, root);
            await session.RestoreWholeClipAsync();

            Assert.Equal(older, session.WholeClipVoice?.Recovery);
            Assert.Equal(newerContents, File.ReadAllBytes(newerPath));
        }
        finally { Directory.Delete(root, true); }
    }

    private static Project LengthenForWholeClip(Project project)
    {
        const double extra = WholeClipExtraSeconds;
        var transcript = project.Transcript!;
        var words = transcript.Words.Select((word, index) => word with
        {
            Start = index == 0 ? word.Start : word.Start + extra,
            End = word.End + extra,
            RawStart = index == 0 ? word.RawStart : word.RawStart + extra,
            RawEnd = word.RawEnd + extra,
        }).ToArray();
        return project with
        {
            Media = project.Media with { Source = project.Media.Source with { DurationSeconds = project.Media.Source.DurationSeconds + extra } },
            Transcript = transcript with { Words = words, DurationSeconds = transcript.DurationSeconds + extra },
            Edits = project.Edits with { CutEdges = project.Edits.CutEdges!.ToDictionary(edge => edge.Key, edge => edge.Value + extra) },
        };
    }

    private static async Task<WholeClipSelection> SelectWholeClipAsync(RewriteSession session)
    {
        var recordId = Guid.NewGuid().ToString("D");
        var generation = new RewriteGeneration(new UnusedRunner(), _ => Task.FromResult(new RewriteGenerationChoices([new(recordId, "My voice")], [])),
            (_, _, _, _) => Task.FromResult<VoiceLabTakeInput?>(null), _ => Task.FromResult(true), _ => Task.FromResult<decimal?>(null),
            () => session.GenerationIsCurrent, action => { action(); return Task.CompletedTask; });
        session.ConfigureGeneration(generation);
        await generation.DiscoverAsync();
        return Assert.IsType<WholeClipSelection>(session.BuildWholeClipSelection(WholeClipIntent.Revoice));
    }

    private static void ConfigureWholeClipRecovery(RewriteSession session, string root) =>
        session.ConfigureWholeClip((_, _, _) => throw new InvalidOperationException("No paid work should be sent."),
            (id, key) => WholeClipVoiceCheckpoint.ReadNewestFirst(root, id, key), _ => { }, (_, _, _, _) => Task.CompletedTask);

    private static void WriteWholeClipCheckpoint(string root, Project edited, WholeClipVoiceRecovery info)
    {
        var fixture = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/voice-lab/passage-render-v3.voxclip"));
        var fixtureRate = fixture.Media.Source.Audio!.SampleRate;
        var grid = new VoiceLabSampleGrid(edited.Media.Source.Audio!.SampleRate);
        long Scale(long sample) => (long)grid.Sample(sample / (double)fixtureRate);
        long Shift(long sample) => (long)grid.Sample(sample / (double)fixtureRate + WholeClipExtraSeconds);
        VoiceLabSeam ScaleSeam(VoiceLabSeam seam) => seam with
            { FadeSamples = Scale(seam.FadeSamples), SourceHandleSamples = Scale(seam.SourceHandleSamples) };
        var template = Assert.Single(fixture.VoiceLab.Segments);
        var segment = template with
        {
            Id = Guid.NewGuid().ToString("D"),
            Replace = template.Replace with { Start = template.Replace.Start + WholeClipExtraSeconds, End = template.Replace.End + WholeClipExtraSeconds },
            Candidates = template.Candidates.Select(candidate =>
            {
                var recipe = candidate.Recipe!;
                var chunk = Assert.Single(recipe.Chunks);
                var tone = recipe.RoomTone!;
                return candidate with { Recipe = recipe with
                {
                    Chunks = [chunk with { SourceStartSample = Shift(chunk.SourceStartSample), SourceEndSample = Shift(chunk.SourceEndSample) }],
                    RoomTone = tone with { SourceStartSample = Shift(tone.SourceStartSample), SourceEndSample = Shift(tone.SourceEndSample) },
                    Seams = new(ScaleSeam(recipe.Seams.In), ScaleSeam(recipe.Seams.Out)),
                    Video = recipe.Video with { SourceStartSample = Shift(recipe.Video.SourceStartSample),
                        SourceEndSample = Shift(recipe.Video.SourceEndSample), OutputSamples = Scale(recipe.Video.OutputSamples) },
                } };
            }).ToArray(),
        };
        var draft = edited with { VoiceLab = fixture.VoiceLab with { Segments = [segment] } };
        WholeClipVoiceCheckpoint.Keep(root, new(draft, [segment.Id], 1.25m) { Recovery = info });
    }

    [Fact]
    public void SavedReviewOpensWithoutAnAiAndExplicitDiscardRemovesIt()
    {
        var root = Directory.CreateTempSubdirectory("voxclip-saved-review-").FullName;
        try
        {
            var editor = Editor();
            var store = new VoxClip.Core.Services.VoiceLab.SavedRewriteProposalStore(root, editor.Project.Id, RewriteScope.Selection(10, 12), null);
            var journal = JsonNode.Parse(File.ReadAllText(Path.Combine(SharedResources.ResolveRoot(), "fixtures", "voice-lab", "take-journal-cases.json")))!;
            var entry = journal["entries"]![0]!.AsObject();
            var request = Guid.Parse(entry["requestID"]!.GetValue<string>());
            var assetId = Path.GetFileNameWithoutExtension(entry["assetFile"]!.GetValue<string>());
            var now = DateTimeOffset.UtcNow;
            var asset = VoiceLabAssetStore.Write(new byte[480], 24000, editor.Project.Id, assetId, root, now, TestContext.Current.CancellationToken);
            entry["assetFile"] = asset.File;
            entry["assetSha256"] = asset.Sha256;
            entry["createdAt"] = now.UtcDateTime.ToString("yyyy-MM-ddTHH:mm:ss'Z'", System.Globalization.CultureInfo.InvariantCulture);
            var takes = Directory.CreateDirectory(Path.Combine(root, editor.Project.Id, "takes"));
            File.WriteAllText(Path.Combine(takes.FullName, assetId + ".json"), entry.ToJsonString());
            using (var original = new RewriteSession(editor, 10, 12, Envelope(), null))
            {
                Assert.False(original.ConfigureSavedProposal(root));
                original.Edit("New wording here");
                Assert.Null(store.Load(editor.Project, DateTimeOffset.UtcNow));
                original.PaidTakeSaved(request, entry["recordID"]!.GetValue<string>(), .04m);
            }
            var checkpoint = Assert.IsType<VoxClip.Core.Services.VoiceLab.SavedRewriteProposal>(store.Load(editor.Project, DateTimeOffset.UtcNow));
            Assert.Equal(.04m, checkpoint.PatchUsd);
            Assert.Equal(request, Assert.Single(checkpoint.PatchRequests));

            using var session = new RewriteSession(editor, 10, 12, Envelope(), null);
            Assert.True(session.ConfigureSavedProposal(root));
            Assert.Equal("New wording here", session.NewWords);
            Assert.Equal(new[] { "New", "wording", "here" }, Assert.Single(session.Review!.Diff.Hunks).NewTokens);
            Assert.Equal(1, session.PaidTakeCount);
            Assert.True(session.HoldsPaidWork);
            Assert.False(session.RequestClose());
            session.KeepWorking();
            Assert.NotNull(store.Load(editor.Project, DateTimeOffset.UtcNow));
            Assert.True(session.DiscardForAnotherProposal());
            Assert.False(session.HoldsPaidWork);
            Assert.Null(store.Load(editor.Project, DateTimeOffset.UtcNow));
            Assert.Contains(request, VoiceLabTakeJournalSettlement.RecoverableRequests(editor.Project.Id, root, now));
        }
        finally { Directory.Delete(root, true); }
    }

    [Fact]
    public void EditsOutsideTheRewriteKeepTheSessionAndItsGeneration()
    {
        var editor = Editor();
        using var session = new RewriteSession(editor, 10, 12, Envelope(), null);
        var generation = Generation(session);
        session.ConfigureGeneration(generation);
        Assert.True(session.GenerationIsCurrent);
        editor.SetExport(editor.Project.Export with { Aspect = ExportAspect.Square });
        Assert.True(session.IsOpen && ReferenceEquals(session.Generation, generation) && ReferenceEquals(session.Project, editor.Project));
        Assert.True(session.GenerationIsCurrent && session.VoiceSpendCurrent);
        editor.SetCaptions(editor.Project.Captions with { Position = new(0.5, 0.2) });
        Assert.True(session.IsOpen && ReferenceEquals(session.Generation, generation) && ReferenceEquals(session.Project, editor.Project));
        Assert.True(session.GenerationIsCurrent);
        // A cut outside the selection's words is outside what it reads, too.
        Assert.True(editor.Apply(new EditOperation.SetWordCuts(["w40"], true)));
        Assert.True(session.IsOpen && ReferenceEquals(session.Generation, generation) && session.GenerationIsCurrent);
        Assert.True(editor.Apply(new EditOperation.SetWordCuts(["w11"], true)));
        Assert.True(session.IsOpen);
        Assert.Equal("These words changed", session.ScopeChangedHeadline);
        Assert.Null(session.Generation);
    }

    [Fact]
    public void AnotherConnectorDoesNotEndTakes()
    {
        var connector = true;
        var editor = Editor();
        using var session = new RewriteSession(editor, 10, 12, Envelope(), null, connectorIsCurrent: () => connector);
        session.ConfigureGeneration(Generation(session));
        connector = false;
        Assert.True(session.GenerationIsCurrent);
    }

    /// <summary>Paid takes and another AI connector: the session stays with its takes, current. With nothing paid the connector
    /// change still ends the proposal.</summary>
    [Fact]
    public async Task AnotherConnectorKeepsASessionWithPaidTakesOpen()
    {
        var connectorIsCurrent = true;
        var connector = new Connector(Reply, (_, ordinals) => Rows(ordinals, "x"));
        using var session = await PricedAsync(connector, new Runner((_, _) => (Fit, Passed)), value =>
            new RewriteSession(Editor(), 10, 12, Envelope(), new(value, "chosen", "Stub", "local", ""), consent: _ => Task.FromResult(true),
                connectorIsCurrent: () => connectorIsCurrent));
        await SettleAsync(session);
        var generation = session.Generation;
        Assert.True(session.HasPaidTakes);
        connectorIsCurrent = false;
        session.SettingsChanged(true);
        Assert.True(session.IsOpen && ReferenceEquals(session.Generation, generation) && session.GenerationIsCurrent && session.HasPaidTakes);

        var unpaidCurrent = true;
        using var unpaid = new RewriteSession(Editor(), 10, 12, Envelope(), null, connectorIsCurrent: () => unpaidCurrent);
        unpaid.ConfigureGeneration(Generation(unpaid));
        unpaidCurrent = false;
        unpaid.SettingsChanged(true);
        Assert.False(unpaid.IsOpen);
    }

    /// <summary>The panel's X and Esc (<c>RewritePanel.RequestClose</c>) never dispose paid takes unasked (Mac
    /// <c>RewritePaidWorkGuardTests</c>): the session asks and stays open with its takes, Keep Working takes the question back, and only
    /// Discard and Close disposes them. With nothing paid it closes at once.</summary>
    [Fact]
    public async Task ClosingOverPaidTakesAsksFirst()
    {
        var connector = new Connector(Reply, (_, ordinals) => Rows(ordinals, "x"));
        using var session = await PricedAsync(connector, new Runner((_, _) => (Fit, Passed)), value => Session(value));
        await SettleAsync(session);
        Assert.True(session.HasPaidTakes);
        Assert.False(session.RequestClose());
        Assert.True(session.CloseAsked && session.IsOpen && session.HasPaidTakes);
        Assert.Equal(session.PaidTakeCount == 1 ? "Close Rewrite and discard 1 paid take?" : $"Close Rewrite and discard {session.PaidTakeCount} paid takes?",
            RewriteSession.CloseQuestion(session.PaidTakeCount));
        session.KeepWorking();
        Assert.False(session.CloseAsked);
        Assert.True(session.IsOpen && session.HasPaidTakes);

        using var unpaid = new RewriteSession(Editor(), 10, 12, Envelope(), null, connectorIsCurrent: () => true);
        Assert.True(unpaid.RequestClose());
        Assert.False(unpaid.CloseAsked);
    }

    /// <summary>The selection's change voices w9 as a bridge (it touches w10). Cutting w9 is an edit beside the selection: the paid takes
    /// stay, Use waits, and the review says why and how to get them back; an undo makes them current and clears the line. A cut that
    /// moves no window keeps them current with no line.</summary>
    [Fact]
    public async Task ACutBesidePaidTakesSaysWhyUseWaitsAndUndoBringsThemBack()
    {
        var editor = BridgedEditor();
        var connector = new Connector(Reply, (_, ordinals) => Rows(ordinals, "x"));
        using var session = await PricedAsync(connector, new Runner((_, _) => (Fit, Passed)), value => Session(value, editor: editor));
        await SettleAsync(session);
        var windows = session.GenerationWindows.ToArray();
        Assert.True(session.HasPaidTakes && session.GenerationIsCurrent);
        Assert.Contains("w9", session.PricedVoiceHunks[0].Window!.LeftBridgeWordIds);

        Assert.True(editor.Apply(new EditOperation.SetWordCuts(["w40"], true)));
        Assert.True(session.IsOpen && !session.TakeWindowsMoved && session.GenerationIsCurrent && session.Problem.Length == 0);

        Assert.True(editor.Apply(new EditOperation.SetWordCuts(["w9"], true)));
        Assert.True(session.IsOpen && session.TakeWindowsMoved && session.HasPaidTakes && session.VoiceSpendCurrent);
        Assert.False(session.GenerationIsCurrent);
        Assert.Equal(windows, session.GenerationWindows);
        Assert.Equal(session.TakeWindowsMovedCopy(), session.Problem);
        Assert.StartsWith("The words beside these words changed after these takes were made, so they can't go in as they are. Your ", session.Problem);
        Assert.Contains(" kept: undo the edit to use ", session.Problem);

        editor.Undo();
        Assert.True(session.IsOpen && !session.TakeWindowsMoved && session.GenerationIsCurrent);
        Assert.Equal("", session.Problem);
        Assert.Equal(windows, session.GenerationWindows);
    }

    /// <summary><see cref="Editor"/> with w9 ending where w10 starts, so a change of w10 bridges w9.</summary>
    private static EditorViewModel BridgedEditor()
    {
        var editor = Editor();
        var project = editor.Project;
        var words = project.Transcript!.Words.Select(word => word.Id == "w9" ? word with { End = 11 } : word).ToArray();
        return new(project with { Transcript = project.Transcript with { Words = words } },
            now: () => new DateTimeOffset(2026, 11, 21, 0, 0, 0, TimeSpan.Zero));
    }

    private static RewriteGeneration Generation(RewriteSession session) =>
        new(new UnusedRunner(), _ => Task.FromResult(new RewriteGenerationChoices([], [])), (_, _, _, _) => Task.FromResult<VoiceLabTakeInput?>(null),
            _ => Task.FromResult(false), _ => Task.FromResult<decimal?>(null), () => session.GenerationIsCurrent, action => { action(); return Task.CompletedTask; });

    private static EditorViewModel Editor()
    {
        var project = ProjectSerialization.Deserialize(File.ReadAllText(Path.Combine(SharedResources.ResolveRoot(), "fixtures", "projects", "interview-take.voxclip")));
        var words = Enumerable.Range(0, 80).Select(index => new TimedWord("w" + index, "word" + index, WordKind.Word, index + 1, index + 1.4,
            null, null, 1, null, TimingSource.Native)).ToArray();
        project = project with { Transcript = project.Transcript! with { Words = words },
            Media = project.Media with { Source = project.Media.Source with { DurationSeconds = 100, Audio = new(48000, 1) } },
            Edits = project.Edits with { CutWordIds = [], CutPauseIds = [], Corrections = new Dictionary<string, string>(), Clips = [], ActiveClipId = null } };
        return new(project, now: () => new DateTimeOffset(2026, 11, 21, 0, 0, 0, TimeSpan.Zero));
    }
    private static AudioEnvelope Envelope() => new(48000, 0.01, Enumerable.Repeat(0.01f, 10000).ToArray());

    /// <summary>No take is made here: nothing reaches a provider.</summary>
    private sealed class UnusedRunner : IVoiceLabTakeRunner
    {
        public Task<VoiceLabTakeRunQuote> PrepareAsync(VoiceLabTakeInput input, CancellationToken ct = default) => throw new NotSupportedException();
        public Task<VoiceLabTakeRunResult> ExecuteAsync(VoiceLabTakeRunQuote quote, bool approved, Func<IReadOnlyList<VoiceLabTakeRow>, Task>? progress = null,
            CancellationToken ct = default) => throw new NotSupportedException();
        public Task DiscardPendingAsync() => Task.CompletedTask;
        public void InvalidatePreparation() { }
        public bool IsQuoteFresh(VoiceLabTakeRunQuote quote) => false;
        public Task<VoiceLabMonthlyCap?> RefreshMonthlyCapAsync(VoiceLabMonthlyCap? cap, CancellationToken ct = default) => Task.FromResult(cap);
        public Task<VoiceLabTakeRunResult> ExecuteWithDispatchAsync(VoiceLabTakeRunQuote quote, VoiceLabRunDispatch dispatch,
            Func<IReadOnlyList<VoiceLabTakeRow>, Task>? progress = null, CancellationToken ct = default) => throw new NotSupportedException();
    }
}
#endif

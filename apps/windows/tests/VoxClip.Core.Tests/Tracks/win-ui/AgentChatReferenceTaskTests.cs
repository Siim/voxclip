#if WIN_UI_TESTS
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.App.Services;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Captions;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.ExportChecks;
using VoxClip.Core.Domain.Music;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Media;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.Settings;
using VoxClip.Core.Tests.Tracks.WinAi;
using VoxClip.Media.Captions;
using VoxClip.Media.Pipeline;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Ui.Tests;

public sealed class AgentChatReferenceTaskTests
{
    private sealed record FixtureOutput(double Duration, PixelSize Size);

    private sealed class FixtureExporter : IExporter
    {
        public async Task<ExportResult> ExportAsync(ExportJob job, IProgress<ExportProgress>? progress, CancellationToken ct)
        {
            var duration = job.Snapshot.Speed.Rendered(job.Snapshot.Timeline.Duration);
            var output = job.Snapshot.Output;
            await File.WriteAllTextAsync(job.OutputPath, JsonSerializer.Serialize(new FixtureOutput(duration, output.Size)), ct);
            return new(job.OutputPath, null, duration, output.Size.Width, output.Size.Height, output.FrameRate,
                (long)Math.Round(duration * output.FrameRate), output.AudioSampleRate, (long)Math.Round(duration * output.AudioSampleRate), "synthetic", "fixture", 0);
        }
    }

    [Fact]
    public async Task SevenActionsKeepTheHandTrimAndRouteBothCheckedShapesWithoutBuying()
    {
        var ct = TestContext.Current.CancellationToken;
        var directory = Directory.CreateTempSubdirectory("voxclip-chat-reference-");
        try
        {
            var shared = FixtureLoader.SharedRoot;
            var store = new ProjectStore();
            var fixture = ProjectSerialization.Deserialize(JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/suggestion-cases.json"))!["projects"]!["three"]!.ToJsonString());
            async Task<MediaReference> Local(MediaReference reference)
            {
                var name = Path.GetFileName(reference.AbsolutePath);
                var path = Path.Combine(directory.FullName, name);
                await File.WriteAllTextAsync(path, name, ct);
                return reference with { AbsolutePath = path, RelativePath = null, SizeBytes = new FileInfo(path).Length, ContentKey = await store.ComputeContentKeyAsync(path, null, ct) };
            }
            var primary = await Local(fixture.Media.Source);
            var companions = await Task.WhenAll(fixture.Media.AdditionalSources!.Select(Local));
            var keys = fixture.Media.AdditionalSources!.Zip(companions).ToDictionary(pair => pair.First.ContentKey, pair => pair.Second.ContentKey);
            var project = fixture with { Media = fixture.Media with { Source = primary, AdditionalSources = companions,
                SpokenSources = fixture.Media.SpokenSources!.Select(source => source with { SourceKey = keys[source.SourceKey] }).ToArray() },
                Captions = fixture.Captions with { StyleId = "off" }, Music = [new("reference-bed", null,
                    new($"{fixture.Id}/music-reference-bed.wav", new string('a', 64), 30), MusicSource.Library, "Reference bed", "Fixture", MusicLicense.By,
                    "Reference bed by Fixture", "https://example.com/reference-bed", null, -20, false, 0, 0, 0)] };
            var editor = new EditorViewModel(project);
            var path = Path.Combine(directory.FullName, "test.voxclip");
            await editor.RefreshRecordingMediaAsync(store, path, primary.AbsolutePath, ct);
            int purchases = 0;
            var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
                duration: () => (int)editor.ProjectClockDuration, openOffer: (_, _) => { purchases++; return Task.CompletedTask; }, cap: () => editor.VideoSpendBudget);
            editor.Changed += (_, _) => chat.UpdateProject();
            var replies = new Queue<JsonObject>();
            var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (_, model, _) => Task.FromResult(new RawCompletion(null, replies.Dequeue(), model, new StopKind.Complete(), null, null)));
            var session = new AgentChatSession(editor.Project, shared, connector, "fixture", projectPath: path, cache: directory.FullName);
            chat.AttachSession(session);
            var actions = new List<string>();
            JsonObject Proposal(JsonObject fields)
            {
                fields["reason"] = "Build the reference cut.";
                return new() { ["tool"] = "propose_timeline", ["args"] = fields };
            }
            void Reply(params JsonObject[] calls) => replies.Enqueue(new() { ["say"] = "Here is the cut.", ["done"] = true,
                ["calls"] = new JsonArray(calls), ["next"] = new JsonArray("Add music and captions, then export") });
            static JsonArray Parts(int first) => new([.. new[] { (first, first + 1), (8, 9), (20, 23), (32, 34), (40, 43) }
                .Select(pair => new JsonObject { ["startWord"] = pair.Item1, ["endWord"] = pair.Item2 })]);

            Reply(Proposal(new() { ["newClip"] = new JsonObject { ["kind"] = "story", ["title"] = "X clip" }, ["parts"] = Parts(4), ["label"] = "Clip 1" }));
            actions.Add("chip"); await chat.SendAsync(chat.Chips.Single(chip => chip.Id == "best-parts" && chip.Enabled).Prompt, ct);
            var first = Assert.Single(chat.ReviewChanges);
            var clip = Assert.Single(editor.Project.Edits.Clips, clip => clip.Title == "X clip");
            chat.ReviewRequested += (entry, play) =>
            {
                Assert.True(play);
                var focus = entry.Focus(editor.Project);
                Assert.Equal(clip.Id, focus.Scope); Assert.Equal(TimelineLane.V1, focus.Ghost?.Lane);
                editor.SetScope(focus.Scope);
                editor.Select(TimelineLayout.WordAt(editor.Words, focus.Ghost!.Source));
            };
            actions.Add("play"); chat.PlayTurn(first.Turn);
            Reply(Proposal(new() { ["clipId"] = clip.Id, ["revises"] = first.Turn.Id, ["parts"] = Parts(16), ["label"] = "Opening" }));
            actions.Add("correction"); chat.Draft = "Use 0007's opening instead"; await chat.SendAsync(Assert.IsType<AgentRequest>(chat.TakeDraft()), ct: ct);
            Assert.Equal(first.Turn.Id, Assert.Single(chat.ReviewChanges).Turn.Id);
            var third = editor.ActiveClip!.PlayParts[2];
            var end = editor.Words[editor.Index(third.EndWordId) - 1];
            actions.Add("trim"); Assert.True(new TimelineEditSession(editor, clip.Id).Commit([new TimelineEdit.Trim(new(TimelineItemType.Part, third.Id), TimelineEdge.End, end.End)]));
            Assert.Contains(editor.Project.AgentThread!.Turns.SelectMany(turn => turn.Events), item => item.Kind == AgentEventKind.Hand && item.UndoName == "Trim part 3" && item.Target == clip.Title);
            var undo = AgentTurns.PlanUndo(editor.Project, first.Turn.Id);
            Assert.True(undo.RequiresConfirmation); Assert.Contains(undo.Dependants, item => item.UndoName == "Trim part 3");
            var cameraReplay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/camera-look-replay.json"))!;
            var lookLabel = cameraReplay["label"]!.GetValue<string>();
            Reply(Proposal(new() { ["clipId"] = clip.Id, ["musicTrackId"] = "reference-bed", ["label"] = "Library music" }),
                Proposal(new() { ["clipId"] = clip.Id, ["captionStyle"] = "vox-highlight", ["label"] = "Captions" }),
                Proposal(new() { ["clipId"] = clip.Id, ["look"] = cameraReplay["look"]!.DeepClone(), ["label"] = lookLabel }),
                new() { ["tool"] = "offer", ["args"] = new JsonObject { ["kind"] = "generateMusic", ["target"] = clip.Id, ["brief"] = "Quiet piano" } });
            actions.Add("chip"); await chat.SendAsync(chat.Chips.Single(chip => chip.Label == "Add music and captions, then export" && chip.Enabled).Prompt
                + " " + cameraReplay["words"]!.GetValue<string>(), ct);
            var last = chat.Turns.Last().Turn;
            Assert.All(last.Steps, step => Assert.True(step.Ok, step.Digest));
            Assert.Equal(AgentOfferState.Offered, Assert.Single(last.Offers).State);
            var look = chat.ReviewChanges.Single(entry => entry.Change.Label == lookLabel);
            var replay = ClipControlsProject.Controls(clip.Id, ProjectSerialization.Deserialize(ProjectSerialization.Serialize(editor.Project)));
            Assert.Equal((cameraReplay["look"]!["id"]!.GetValue<string>(), cameraReplay["look"]!["amount"]!.GetValue<int>(), cameraReplay["contrast"]!.GetValue<int>(),
                cameraReplay["warmth"]!.GetValue<int>(), cameraReplay["highlights"]!.GetValue<int>()), (replay?.ColorGrade?.Preset, replay?.ColorGrade?.Amount,
                replay?.ColorAdjustments?.Contrast, replay?.ColorAdjustments?.Warmth, replay?.ColorGrade?.Highlights));
            Assert.Equal(TimelineLane.FX, look.Focus(editor.Project).Ghost?.Lane);
            actions.Add("undo change"); chat.Undo(last.Id, look.Change.Id);
            var ghost = chat.ReviewChanges.Single(entry => entry.Change.Id == look.Change.Id).Focus(editor.Project).Ghost;
            Assert.True(ghost?.Entry.Undone); Assert.Equal(TimelineLane.FX, ghost!.Lane);
            var bytes = ProjectSerialization.Serialize(editor.Project);
            chat.SetBefore(true); Assert.True(chat.ComparingBefore); Assert.DoesNotContain(chat.PreviewProject().Edits.Clips, item => item.Id == clip.Id);
            chat.SetBefore(false); Assert.Same(editor.Project, chat.PreviewProject()); Assert.Equal(bytes, ProjectSerialization.Serialize(editor.Project));
            Assert.Equal(end.Id, editor.ActiveClip!.PlayParts[2].EndWordId);
            Assert.Contains(3, AgentProposalChange.Words(editor.Project)[third.StartWordId].Parts);

            var shapes = ExportDialogRouting.PendingAspects;
            var target = new ExportTarget.Clip(clip.Id);
            var styles = CaptionStyleLibrary.Load(shared);
            Assert.Empty(editor.VideoExportBlockers([target], shapes, styles));
            var jobs = new List<ExportJob>();
            var exporter = new FixtureExporter();
            var ledger = new ExportLedger(Path.Combine(directory.FullName, "exports.json"));
            actions.Add("Keep All and Export");
            Assert.True(await editor.TryStartVideoExportAsync([target], shapes, async () =>
            {
                foreach (var route in ExportDialogRouting.ForAspects(editor, shapes, clip.Id, 0, 0, false, directory.FullName, "{clip}-{aspect}"))
                {
                    var job = await route.JobAsync(target, async (current, state, token) =>
                    {
                        var media = ExportRenderInput.Media(current);
                        var input = ClipRenderInput.Resolve(current, clip.Id, directory.FullName, shared);
                        var plan = ExportRenderInput.Plan(media, state);
                        var output = ExportRenderInput.Output(media, current.Export, input?.Controls);
                        var settings = ClipCaptionStyles.Settings(current, clip.Id);
                        Assert.Equal("vox-highlight", settings.StyleId);
                        var captions = await CaptionEngine.BuildAsync(new(styles.Styles.Single(style => style.Id == settings.StyleId), settings, output.Size,
                            ExportRenderInput.CaptionWords(current, state!, plan, null, input?.Effects?.Effects), state!.Transcript.Language, plan.Duration), new HarfBuzzGlyphShaper(shared), null, token);
                        Assert.NotEmpty(captions.Pages);
                        return await RecordingRendering.BindAsync(current, new ComposeSnapshot(media, plan, captions, output) { Clip = input }, store, path, token);
                    }, ct);
                    jobs.Add(job);
                    Assert.Equal(3, job.Snapshot.SpanSources.Select(source => source.ContentKey).Distinct().Count());
                    Assert.Equal("Reference bed", job.Snapshot.Clip?.Music?.Entry.Title);
                    var edit = ExportCheckExpectation.Make(job.Snapshot, route.State(target));
                    Assert.NotEmpty(edit.Words); Assert.True(edit.RecordingSeams.Count >= 2);
                    using var reads = await route.OpenSourcesAsync(job.Snapshot, store, ct);
                    var result = await exporter.ExportAsync(job, null, ct);
                    await route.RecordAsync(ledger, target, result.Output, ct);
                    var written = JsonSerializer.Deserialize<FixtureOutput>(await File.ReadAllTextAsync(result.Output, ct))!;
                    var track = new ExportCheckTrack(0, written.Duration);
                    var report = ExportCheck.Run(new(edit.Words, edit.Words.Select(word => new ExportCheckHeard(word.Text, word.Start, word.End)).ToArray(),
                        track, track, 1 / job.Snapshot.Output.FrameRate, new(job.Loudness, ExportCheck.TargetLufs, -2), written.Size) { Cuts = edit.Cuts, Phrases = edit.Phrases,
                        Boxes = ExportCheckExpectation.CaptionBoxes(job.Snapshot.Captions, written.Size, job.Snapshot.Speed),
                        Recordings = edit.RecordingSeams.Select(seam => new ExportCheckRecordingMeasurement(seam, true, -16, -16)).ToArray() });
                    Assert.True(report.Passed);
                }
            }));
            Assert.Equal(7, actions.Count); Assert.Equal([ExportAspect.Landscape, ExportAspect.Portrait], jobs.Select(job => job.Aspect));
            Assert.Equal(2, jobs.Select(job => job.OutputPath).Distinct().Count());
            Assert.All(jobs, job => Assert.True(File.Exists(job.OutputPath)));
            Assert.Equal(0, chat.PendingCount); Assert.Empty(AgentProposalChange.Words(editor.Project));
            Assert.Equal(end.Id, editor.ActiveClip!.PlayParts[2].EndWordId);
            Assert.Equal(0, purchases);
        }
        finally { directory.Delete(recursive: true); }
    }
}
#endif

using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Tests.Support;
using System.Text.Json.Nodes;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinAi;

public sealed class VoiceLabRenderContractTests
{
    static Project Fixture(string name = "passage-render-v3") => ProjectSerialization.Deserialize(
        File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "voice-lab", name + ".voxclip")));
    static void Error(VoiceLabProjectErrorCode code, Action action) => Assert.Equal(code, Assert.Throws<VoiceLabProjectException>(action).Code);
    static Project Replace(Project project, VoiceLabSegment segment) => project with { VoiceLab = project.VoiceLab with { Segments = [segment] } };

    [Fact]
    public void HardJoinedPatchesKeepATwentyMillisecondSourceRun()
    {
        var project = Fixture("one-sample-gap-render-v3");
        var segments = project.VoiceLab.Segments.Select((segment, index) =>
        {
            var candidates = segment.Candidates.Select(candidate =>
            {
                var recipe = candidate.Recipe!;
                if (index == 0)
                {
                    var sourceWords = recipe.Words!;
                    var words = sourceWords.Select((word, ordinal) => ordinal == sourceWords.Count - 1 ? word with { End = 0.54 } : word).ToArray();
                    recipe = recipe with { OutDuration = 0.68, Audio = recipe.Audio with { TrimEnd = recipe.Audio.TrimStart + 0.68 }, Words = words,
                        Chunks = [recipe.Chunks[0] with { SourceEndSample = 3180, AssembledEndFrame = recipe.Chunks[0].AssembledStartFrame + 16320 }],
                        Video = recipe.Video with { SourceEndSample = 3180, OutputSamples = 680 },
                        Seams = recipe.Seams with { Out = new(VoiceLabSeamKind.Hard, 12, 6, 144, VoiceLabHardJoin.Pause(words, 0.68, false)) } };
                }
                else
                {
                    var words = recipe.Words!.Select((word, ordinal) => ordinal == 0 ? word with { Start = 0.14 } : word).ToArray();
                    recipe = recipe with { Words = words, Seams = recipe.Seams with { In = new(VoiceLabSeamKind.Hard, 12, 6, 144, VoiceLabHardJoin.Pause(words, 0.3, true)) } };
                }
                return candidate with { Recipe = recipe };
            }).ToArray();
            return segment with { Replace = index == 0 ? segment.Replace with { End = 3.18 } : segment.Replace,
                OutDuration = index == 0 ? 0.68 : segment.OutDuration, Audio = candidates[0].Recipe!.Audio, Words = candidates[0].Recipe!.Words, Candidates = candidates };
        }).ToArray();
        project = project with { VoiceLab = project.VoiceLab with { Segments = segments } };
        var prepared = VoiceLabRenderContract.Prepare(project, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight);
        Assert.Contains(prepared.OutputPlan.Pieces, piece => piece.Kind == VoiceLabOutputPieceKind.Source && piece.SourceEndSample - piece.SourceStartSample == 20);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void PaidAudioStillCannotRenderWithFailedOrMissingChecks(bool uncheckedAudio)
    {
        var project = Fixture(); var segment = project.VoiceLab.Segments[0];
        var candidates = segment.Candidates.ToArray(); var selected = candidates[segment.SelectedCandidateIndex];
        var qa = selected.Recipe!.Qa;
        qa = uncheckedAudio ? qa with { TranscriptExact = null, TranscriptMatch = null, SpeakerScore = null, SpeakerPassed = null }
            : qa with { TranscriptExact = false, TranscriptMatch = .5, SpeakerPassed = false };
        candidates[segment.SelectedCandidateIndex] = selected with { Recipe = selected.Recipe with { Qa = qa } };
        project = Replace(project, segment with { Candidates = candidates });
        Error(VoiceLabProjectErrorCode.QaRejected, () => VoiceLabRenderContract.Prepare(project, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight));
        Error(VoiceLabProjectErrorCode.QaRejected, () => VoiceLabRenderContract.Prepare(project, VoiceLabOutputScope.Clip(project.Edits.Clips[0].Id), VoiceLabLabelPosition.TopRight));
    }

    [Theory]
    [InlineData("v1/text-to-dialogue/with-timestamps", "eleven_v4", true)]
    [InlineData("v1/text-to-dialogue/with-timestamps", "eleven_v3", false)]
    [InlineData("v1/text-to-dialogue/with-timestamps", "eleven_v4_turbo", false)]
    [InlineData("v1/text-to-dialogue/with-timestamps/extra", "eleven_v4", false)]
    [InlineData("v1/text-to-speech/voice123/with-timestamps", "eleven_v4", false)]
    [InlineData("v1/text-to-speech/voice123/with-timestamps", "eleven_v3", true)]
    public void DialogueRenderEndpointAndModelMustMatch(string endpoint, string model, bool accepted)
    {
        var project = Fixture();
        var segment = project.VoiceLab.Segments[0];
        var first = segment.Candidates[0];
        var recipe = first.Recipe!;
        var provenance = recipe.Provenance with { Endpoint = endpoint, Model = model };
        project = Replace(project, segment with { Provenance = provenance, Candidates = [first with { Recipe = recipe with {
            Provenance = provenance } }, segment.Candidates[1]] });
        if (accepted) Assert.Single(VoiceLabRenderContract.Prepare(project, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight).SelectedSegmentRecipes);
        else Error(VoiceLabProjectErrorCode.EndpointUnsupported, () => VoiceLabRenderContract.Prepare(project, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight));
    }
    [Fact]
    public void PassageAndFullTakePrepareAndRoundTrip()
    {
        var passage = Fixture();
        Assert.Equal(3, passage.SchemaVersion);
        Assert.Equal(ProjectSerialization.Serialize(passage), ProjectSerialization.Serialize(ProjectSerialization.Deserialize(ProjectSerialization.Serialize(passage))));
        var prepared = VoiceLabRenderContract.Prepare(passage, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight);
        Assert.Equal(7000, prepared.OutputPlan.OutputSamples);
        Assert.Single(prepared.SelectedSegmentRecipes);
        Assert.True(prepared.Disclosure.Required);
        Assert.False(prepared.Disclosure.Persistent);
        Assert.Equal(.7, prepared.Disclosure.OutputAiSeconds, 6);
        Assert.Equal(new VoiceLabLabelInterval(0,3.7), Assert.Single(prepared.Disclosure.Intervals));
        Assert.Equal(.15, prepared.Disclosure.FadeSeconds);
        prepared.Verify(passage, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight);
        var stale = passage with { Captions = passage.Captions with { StyleId = "vox-highlight" } };
        Error(VoiceLabProjectErrorCode.StaleRenderContract, () => prepared.Verify(stale, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight));
        var full = VoiceLabRenderContract.Prepare(Fixture("full-take-render-v3"), VoiceLabOutputScope.Full, VoiceLabLabelPosition.BottomLeft);
        Assert.Equal(2, Assert.Single(full.SelectedSegmentRecipes).Recipe.Chunks.Count);
        Assert.True(full.Disclosure.Persistent);
        Assert.Equal(new VoiceLabLabelInterval(0,7), Assert.Single(full.Disclosure.Intervals));
    }
    [Fact]
    public void SelectionAndSourceRestore()
    {
        var original = Fixture();
        var chosen = VoiceLabProject.SelectCandidate(original, "vl-passage", 1);
        Assert.Equal(.2, chosen.VoiceLab.Segments[0].Audio.TrimStart, 6);
        Assert.Equal(-1, chosen.VoiceLab.Segments[0].Audio.GainDb);
        Assert.Equal((uint)8, chosen.VoiceLab.Segments[0].Provenance.Seed);
        Assert.Equal(.12, chosen.VoiceLab.Segments[0].Words![0].Start);
        Assert.Equal((uint)8, Assert.Single(VoiceLabRenderContract.Prepare(chosen, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopLeft).SelectedSegmentRecipes).Recipe.Seed);
        Assert.Equal(ProjectSerialization.Serialize(original), ProjectSerialization.Serialize(VoiceLabProject.SelectCandidate(chosen, "vl-passage", 0)));
        var disabled = VoiceLabProject.SetEnabled(original, "vl-passage", false);
        Assert.Empty(VoiceLabRenderContract.Prepare(disabled, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight).SelectedSegmentRecipes);
        Assert.Equal(ProjectSerialization.Serialize(original), ProjectSerialization.Serialize(VoiceLabProject.SetEnabled(disabled, "vl-passage", true)));
        var deleted = VoiceLabProject.Delete(original, "vl-passage");
        Assert.Equal(2, deleted.VoiceLab.Assets!.Count);
        Assert.False(VoiceLabRenderContract.Prepare(deleted, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight).Disclosure.Required);
        Error(VoiceLabProjectErrorCode.NeedsVoiceLabUpgrade, () => VoiceLabRenderContract.Prepare(Fixture("passage-project"), VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight));
    }
    [Fact]
    public void InvalidPolicyAndVideoCapability()
    {
        var good = Fixture(); var segment = good.VoiceLab.Segments[0]; var first = segment.Candidates[0]; var recipe = first.Recipe!;
        Error(VoiceLabProjectErrorCode.MissingRenderPolicy, () => VoiceLabProject.Validate(Replace(good, segment with { Candidates = [first with { Recipe = null }, segment.Candidates[1]] })));
        Error(VoiceLabProjectErrorCode.MissingRenderPolicy, () => VoiceLabProject.Validate(Replace(good, segment with { Candidates = [first with { Recipe = recipe with { RoomTone = null } }, segment.Candidates[1]] })));
        Error(VoiceLabProjectErrorCode.InvalidFadeHandles, () => VoiceLabProject.Validate(Replace(good, segment with { Candidates = [first with { Recipe = recipe with { Seams = recipe.Seams with { In = recipe.Seams.In with { AssetHandleFrames = 1 } } } }, segment.Candidates[1]] })));
        Error(VoiceLabProjectErrorCode.QaRejected, () => VoiceLabProject.Validate(Replace(good, segment with { Candidates = [first with { Recipe = recipe with { Qa = recipe.Qa with { PeakDbfs = double.NaN } } }, segment.Candidates[1]] })));
        var retimed = Replace(good, segment with { Candidates = [first with { Recipe = recipe with { Video = recipe.Video with { Mode = VoiceLabVideoMode.Retimed, RetimeFactor = 1 } } }, segment.Candidates[1]] });
        VoiceLabProject.Validate(retimed);
        Error(VoiceLabProjectErrorCode.VideoModeUnsupported, () => VoiceLabRenderContract.Prepare(retimed, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight));
        var raw = File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "voice-lab", "passage-render-v3.voxclip"));
        Assert.ThrowsAny<Exception>(() => ProjectSerialization.Deserialize(raw.Replace("\"mode\": \"source\"", "\"mode\": \"unrecognised\"", StringComparison.Ordinal)));
    }
    [Fact]
    public void SelectedVoiceRoundTripsWithoutAFalseSpeakerMeasurement()
    {
        var project = Fixture("selected-voice-render-v3");
        var segment = project.VoiceLab.Segments[0];
        var selected = segment.Candidates[segment.SelectedCandidateIndex];
        var recipe = selected.Recipe!;
        var qa = recipe.Qa;
        Assert.True(qa.OutputSpeakerCheckSkipped);
        Project Build(VoiceLabRenderQa evidence) => Replace(project, segment with {
            Qa = segment.Qa with { SpeakerScore = evidence.SpeakerScore },
            Candidates = segment.Candidates.Select((candidate, index) => index == segment.SelectedCandidateIndex
                ? selected with { Recipe = recipe with { Qa = evidence } } : candidate).ToArray()
        });
        var reopened = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(project));
        VoiceLabRenderContract.Prepare(reopened, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight);
        Error(VoiceLabProjectErrorCode.QaRejected, () => VoiceLabProject.Validate(Build(qa with { OutputSpeakerCheckSkipped = null })));
        Error(VoiceLabProjectErrorCode.QaRejected, () => VoiceLabProject.Validate(Build(qa with { SpeakerPassed = true })));
        Error(VoiceLabProjectErrorCode.QaRejected, () => VoiceLabProject.Validate(Build(qa with { TranscriptExact = false, TranscriptMatch = 0 })));
    }
    [Fact]
    public void DisclosureThresholdsAndStockConversion()
    {
        var at = VoiceLabRenderContract.Prepare(Fixture("disclosure-at-30-render-v3"), VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight);
        var above = VoiceLabRenderContract.Prepare(Fixture("disclosure-above-30-render-v3"), VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight);
        Assert.Equal(2.1, at.Disclosure.OutputAiSeconds, 6); Assert.False(at.Disclosure.Persistent);
        Assert.Equal(2.101, above.Disclosure.OutputAiSeconds, 6); Assert.True(above.Disclosure.Persistent);
        var stock = VoiceLabRenderContract.Prepare(Fixture("voice-changer-half-render-v3"), VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight);
        Assert.Equal(3.5, stock.Disclosure.OutputAiSeconds); Assert.True(stock.Disclosure.Persistent);
        Assert.Equal(["voiceChanger"], stock.Disclosure.Kinds);
        Assert.Equal("The voice in this video was changed with AI.", stock.Disclosure.PostText);
    }
    [Theory]
    [InlineData(3)]
    [InlineData(4)]
    public void ConversionNeedsMeasuredQaButNoTtsRank(int version)
    {
        var conversion = Fixture("voice-changer-half-render-v3") with { SchemaVersion = version };
        var segment = conversion.VoiceLab.Segments[0];
        conversion = Replace(conversion, segment with { Candidates = [segment.Candidates[0] with { Score = null }] });
        var roundTrip = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(conversion));
        Assert.Equal(ProjectSerialization.Serialize(conversion), ProjectSerialization.Serialize(roundTrip));
        Assert.Single(VoiceLabRenderContract.Prepare(roundTrip, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight).SelectedSegmentRecipes);
        segment = conversion.VoiceLab.Segments[0];
        var candidate = segment.Candidates[0];
        var recipe = candidate.Recipe!;
        var bad = Replace(conversion, segment with { Candidates = [candidate with { Recipe = recipe with {
            Qa = recipe.Qa with { PeakDbfs = 0 } } }] });
        Error(VoiceLabProjectErrorCode.QaRejected, () => VoiceLabProject.Validate(bad));

        var tts = Fixture() with { SchemaVersion = version };
        segment = tts.VoiceLab.Segments[0];
        tts = Replace(tts, segment with { Candidates = [segment.Candidates[0] with { Score = null }, segment.Candidates[1]] });
        Error(VoiceLabProjectErrorCode.InvalidCandidate, () => VoiceLabProject.Validate(tts));
        var legacy = Fixture("passage-project");
        segment = legacy.VoiceLab.Segments[0];
        legacy = Replace(legacy, segment with { Kind = VoiceLabSegmentKind.VoiceChanger, Text = null, Words = null,
            Candidates = [segment.Candidates[0] with { Score = null }] });
        Error(VoiceLabProjectErrorCode.InvalidCandidate, () => VoiceLabProject.Validate(legacy));
    }

    [Fact]
    public void DisclosureLineLanguageUsesThePrimarySubtag()
    {
        using var share = FixtureLoader.ReadJson(Path.Combine("fixtures", "share", "cases.json"));
        var lines = share.RootElement.GetProperty("lines");
        var languages = share.RootElement.GetProperty("languages").EnumerateArray().ToArray();
        Assert.Equal(10, languages.Length);
        foreach (var language in languages)
        {
            var code = language.GetProperty("code").GetString();
            var key = language.GetProperty("estonian").GetBoolean() ? "et" : "en";
            foreach (var (name, kinds) in new[] { ("passage-render-v3", "tts"), ("voice-changer-half-render-v3", "voiceChangerStock") })
            {
                var project = Fixture(name);
                project = project with { Transcript = project.Transcript! with { Language = code } };
                // The shared disclosure corpus also includes language strings forbidden in
                // persisted transcripts. Strict project snapshots reject these before rendering.
                if (code is not null && !System.Text.RegularExpressions.Regex.IsMatch(code, @"\A[a-z]{2,3}(?:-[A-Za-z0-9]{2,8})*\z"))
                {
                    var rejected = Assert.Throws<VoxClip.Core.Domain.Shared.VoxClipException>(() =>
                        VoiceLabRenderContract.Prepare(project, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight));
                    Assert.Equal("transcript/language: invalid value", rejected.Message);
                    continue;
                }
                var line = VoiceLabRenderContract.Prepare(project, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight).Disclosure.PostText;
                Assert.Equal(lines.GetProperty(kinds).GetProperty(key).GetString(), line);
            }
        }
    }
    [Fact]
    public void ChunksAndChangedDurationSourceCapability()
    {
        var good = Fixture("full-take-render-v3"); var segment = good.VoiceLab.Segments[0]; var first = segment.Candidates[0];
        Error(VoiceLabProjectErrorCode.InvalidRange, () => VoiceLabProject.Validate(Replace(good, segment with {
            Candidates = [first with { Recipe = first.Recipe! with { Chunks = [first.Recipe!.Chunks[0]] } }, segment.Candidates[1]] })));
        var passage = Fixture(); segment = passage.VoiceLab.Segments[0]; first = segment.Candidates[0];
        var recipe = first.Recipe!;
        var audio = recipe.Audio with { TrimEnd = .85, Stretch = 1 };
        recipe = recipe with { OutDuration = .75, Audio = audio,
            Chunks = [recipe.Chunks[0] with { AssembledEndFrame = 20400 }], Video = recipe.Video with { OutputSamples = 750 } };
        passage = Replace(passage, segment with { OutDuration = .75, Audio = audio,
            Candidates = [first with { Recipe = recipe }, segment.Candidates[1]] });
        VoiceLabProject.Validate(passage);
        Error(VoiceLabProjectErrorCode.VideoModeUnsupported, () => VoiceLabRenderContract.Prepare(passage, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight));
    }
    /// <summary>A Mac recipe may carry the room-tone bed's end gain (voice-lab §8.7 item 3): it reads, validates and
    /// writes back; a flat bed keeps the earlier encoding; the gain moves linearly in dB across the window.</summary>
    [Fact]
    public void RoomToneEndGainRoundTripsAndRamps()
    {
        var passage = Fixture(); var segment = passage.VoiceLab.Segments[0]; var first = segment.Candidates[0];
        var tone = Assert.IsType<VoiceLabRoomTone>(first.Recipe!.RoomTone);
        Assert.Null(tone.EndGainDb);
        Assert.DoesNotContain("endGainDb", ProjectSerialization.Serialize(passage), StringComparison.Ordinal);
        var ramp = tone with { GainDb = 6, EndGainDb = -2 };
        var ramped = Replace(passage, segment with { Candidates = [first with { Recipe = first.Recipe with { RoomTone = ramp } }, segment.Candidates[1]] });
        VoiceLabProject.Validate(ramped);
        var json = ProjectSerialization.Serialize(ramped);
        Assert.Contains("\"endGainDb\": -2", json, StringComparison.Ordinal);
        var back = ProjectSerialization.Deserialize(json);
        Assert.Equal(ramp, back.VoiceLab.Segments[0].Candidates[0].Recipe!.RoomTone);
        Assert.Equal(json, ProjectSerialization.Serialize(back));
        Assert.Equal(6, ramp.GainDbAt(-5, 100)); Assert.Equal(-2, ramp.GainDbAt(150, 100)); Assert.Equal(2, ramp.GainDbAt(50, 100), 12);
        Assert.Equal(6, tone with { GainDb = 6 } is var flat ? flat.GainDbAt(50, 100) : 0);
        var bad = Replace(passage, segment with { Candidates = [first with { Recipe = first.Recipe with { RoomTone = ramp with { EndGainDb = double.NaN } } }, segment.Candidates[1]] });
        Assert.ThrowsAny<Exception>(() => VoiceLabProject.Validate(bad));
    }
    [Fact]
    public void AcceptRejectsMalformedCandidateIndices()
    {
        var project = Fixture(); var segment = project.VoiceLab.Segments[0];
        Error(VoiceLabProjectErrorCode.InvalidCandidate, () => VoiceLabProject.Accept(project, [], segment with { Candidates = [] }));
        Error(VoiceLabProjectErrorCode.InvalidCandidate, () => VoiceLabProject.Accept(project, [], segment with { SelectedCandidateIndex = 99 }));
    }
    [Fact]
    public void SelectedScopeSeamWindows()
    {
        var touching = Fixture("touching-render-v3");
        var prepared = VoiceLabRenderContract.Prepare(touching, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight);
        Assert.Equal(2, prepared.SelectedSegmentRecipes.Count);
        var gap = Fixture("one-sample-gap-render-v3");
        Assert.Contains(VoiceLabOutputPlanner.Build(gap, VoiceLabOutputScope.Full).Pieces,
            p => p.Kind == VoiceLabOutputPieceKind.Source && p.SourceEndSample-p.SourceStartSample == 1);
        Error(VoiceLabProjectErrorCode.OverlappingFades, () => VoiceLabRenderContract.Prepare(gap, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight));
        var clipped = Fixture("clipped-seam-render-v3");
        Error(VoiceLabProjectErrorCode.InvalidFadeHandles, () => VoiceLabRenderContract.Prepare(clipped, VoiceLabOutputScope.Clip("clip-edge"), VoiceLabLabelPosition.TopRight));
        Assert.Equal(2, VoiceLabRenderContract.Prepare(clipped, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight).SelectedSegmentRecipes.Count);
    }
    [Fact]
    public void StretchedAssetHandlesUseRawFramesAtTheAssetRate()
    {
        var original = Fixture();
        Project WithHandles(long incoming, long outgoing)
        {
            var segment = original.VoiceLab.Segments[0]; var candidate = segment.Candidates[0]; var recipe = candidate.Recipe!;
            var audio = recipe.Audio with { TrimEnd = .856, Stretch = .7/(.856-.1) };
            recipe = recipe with { Audio = audio, Chunks = [recipe.Chunks[0] with { AssembledEndFrame = 20544 }],
                Seams = recipe.Seams with { In = recipe.Seams.In with { AssetHandleFrames = incoming },
                                            Out = recipe.Seams.Out with { AssetHandleFrames = outgoing } } };
            return Replace(original, segment with { Audio = audio, Candidates = [candidate with { Recipe = recipe }, segment.Candidates[1]] });
        }
        // 10 output samples at 1 kHz require ceil(10 * 24 kHz / (1 kHz * (0.7 / 0.756))) = 260 raw frames.
        var sufficient = WithHandles(260, 260);
        VoiceLabProject.Validate(sufficient);
        Assert.Single(VoiceLabRenderContract.Prepare(sufficient, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight).SelectedSegmentRecipes);
        Error(VoiceLabProjectErrorCode.InvalidFadeHandles, () => VoiceLabProject.Validate(WithHandles(259, 260)));
        Error(VoiceLabProjectErrorCode.InvalidFadeHandles, () => VoiceLabProject.Validate(WithHandles(260, 259)));
    }
    [Fact]
    public void TouchingSynthSeamUsesOneHalfHandleFromEachAsset()
    {
        var original = Fixture("touching-render-v3");
        Project WithHandles(long outgoing, long incoming)
        {
            var first = original.VoiceLab.Segments[0]; var second = original.VoiceLab.Segments[1];
            var firstCandidate = first.Candidates[0]; var secondCandidate = second.Candidates[0];
            first = first with { Candidates = [firstCandidate with { Recipe = firstCandidate.Recipe! with {
                Seams = firstCandidate.Recipe!.Seams with { Out = firstCandidate.Recipe!.Seams.Out with { AssetHandleFrames = outgoing } } } }, first.Candidates[1]] };
            second = second with { Candidates = [secondCandidate with { Recipe = secondCandidate.Recipe! with {
                Seams = secondCandidate.Recipe!.Seams with { In = secondCandidate.Recipe!.Seams.In with { AssetHandleFrames = incoming } } } }, second.Candidates[1]] };
            return original with { VoiceLab = original.VoiceLab with { Segments = [first, second] } };
        }
        // Each side of the one 20-sample seam supplies 10 output samples: 240 frames at 24 kHz.
        var sufficient = WithHandles(240, 240);
        VoiceLabProject.Validate(sufficient);
        var prepared = VoiceLabRenderContract.Prepare(sufficient, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight);
        Assert.Equal(2, prepared.SelectedSegmentRecipes.Count);
        Assert.Equal(20, prepared.SelectedSegmentRecipes[0].Recipe.Seams.Out.FadeSamples);
        Assert.Equal(20, prepared.SelectedSegmentRecipes[1].Recipe.Seams.In.FadeSamples);
        Error(VoiceLabProjectErrorCode.InvalidFadeHandles, () => VoiceLabProject.Validate(WithHandles(239, 240)));
        Error(VoiceLabProjectErrorCode.InvalidFadeHandles, () => VoiceLabProject.Validate(WithHandles(240, 239)));
    }
    [Fact]
    public void CandidateDurationBaselines()
    {
        using var document = FixtureLoader.ReadJson("fixtures/voice-lab/render-cases.json");
        foreach (var name in new[] { "unity-binary64-residual-eight", "unity-binary64-residual-nine", "unity-legacy-source-grid-only", "unity-inconsistent-alternate",
            "nonunity-inconsistent-alternate", "nonunity-consistent-alternate" })
        {
            var vector = document.RootElement.GetProperty(name);
            double startTime = vector.GetProperty("replace")[0].GetDouble(), endTime = vector.GetProperty("replace")[1].GetDouble();
            double rate = vector.GetProperty("sourceRate").GetDouble();
            var assetRate = vector.GetProperty("assetRate").GetInt32();
            var frames = vector.GetProperty("outputFrames").GetInt64();
            var duration = vector.GetProperty("outDuration").GetDouble();
            var project = Fixture();
            project = project with {
                Media = project.Media with { Source = project.Media.Source with { Audio = project.Media.Source.Audio! with { SampleRate = (int)rate },
                    DurationSeconds = Math.Max(project.Media.Source.DurationSeconds, endTime + 1.5) } },
                Transcript = project.Transcript! with { Words = [new TimedWord("w4", "source", WordKind.Word, 2, 2.4, null, null, null, null, VoxClip.Core.Domain.Transcript.TimingSource.Native)] },
                Edits = project.Edits with { Clips = [], ActiveClipId = null }
            };
            var segment = project.VoiceLab.Segments[0];
            var recipe = segment.Candidates[0].Recipe!;
            var asset = project.VoiceLab.Assets![0];
            long trimStartFrame = assetRate / 2;
            var trimEndFrame = trimStartFrame + frames;
            var trimEnd = trimEndFrame / (double)assetRate;
            var start = VoiceLabGeometry.Samples(startTime, rate); var end = VoiceLabGeometry.Samples(endTime, rate);
            var windowFrames = VoxClip.Core.Domain.Editing.EditingMath.Round((end - start) * (double)assetRate / rate);
            var baseline = endTime - startTime;
            var residual = VoxClip.Core.Domain.Editing.EditingMath.Round((duration - baseline) * assetRate);
            var binaryDuration = baseline + residual / assetRate;
            var tolerance = 4 * Math.Max(Math.BitIncrement(duration) - duration, Math.BitIncrement(baseline) - baseline);
            var binaryFits = windowFrames + residual == frames && Math.Abs(duration - binaryDuration) <= tolerance;
            Assert.Equal(vector.GetProperty("baseline").GetString() == "binary64", binaryFits);
            var fade = VoiceLabGeometry.Samples(VoiceLabPatchConstants.HARD_SEAM_FADE, rate);
            recipe = recipe with {
                Audio = new VoiceLabAudio(asset.Id, 0.5, trimEnd, 1, 0), OutDuration = duration,
                Words = [new VoiceLabWord("Patch", 0.1, 0.7, true)], Qa = recipe.Qa with { TranscriptTokens = 1 },
                RoomTone = new VoiceLabRoomTone(0, VoiceLabGeometry.Samples(0.5, rate), 0),
                Chunks = [new VoiceLabChunk(start, end, "request-baseline", recipe.Seed, asset.Id, asset.Sha256, trimStartFrame, trimEndFrame)],
                Seams = new VoiceLabSeams(VoiceLabHandles.Seam(VoiceLabSeamKind.Hard, fade, true, assetRate, rate, 1), VoiceLabHandles.Seam(VoiceLabSeamKind.Hard, fade, false, assetRate, rate, 1)),
                Video = recipe.Video with { SourceStartSample = start, SourceEndSample = end, OutputSamples = VoiceLabGeometry.Samples(duration, rate) }
            };
            segment = segment with { Replace = new VoiceLabReplacement(startTime, endTime, "w4", "w4"), Audio = recipe.Audio,
                OutDuration = duration, Words = recipe.Words, Candidates = [segment.Candidates[0] with { Recipe = recipe }] };
            project = project with { VoiceLab = project.VoiceLab with { Segments = [segment], Assets = [asset with { SampleRate = assetRate,
                DurationSeconds = vector.TryGetProperty("assetDuration", out var assetDuration) ? assetDuration.GetDouble() : trimEnd + 0.5 }] } };
            VoiceLabProject.Validate(project); VoiceLabRenderValidation.Validate(project);
            if (vector.TryGetProperty("alternateOutputFrames", out var alternateFrames))
            {
                var alternateEndFrame = trimStartFrame + alternateFrames.GetInt64();
                var alternateEnd = alternateEndFrame / (double)assetRate;
                var alternate = recipe with { Audio = recipe.Audio with { TrimEnd = alternateEnd,
                    Stretch = vector.TryGetProperty("alternateStretch", out var alternateStretch) ? alternateStretch.GetDouble() : 1 },
                    Chunks = [recipe.Chunks[0] with { AssembledEndFrame = alternateEndFrame }] };
                var candidate = segment.Candidates[0] with { Recipe = alternate };
                project = Replace(project, segment with { Candidates = [segment.Candidates[0], candidate] });
                if (vector.TryGetProperty("alternateStretch", out _))
                {
                    var contentDuration = alternateEnd - alternate.Audio.TrimStart;
                    Assert.True(Math.Abs(alternate.Audio.Stretch - duration / contentDuration) <= 1e-6);
                    Assert.InRange(contentDuration / duration, 0.92, 1.08);
                }
                if (vector.TryGetProperty("validationError", out var validationError))
                {
                    Assert.Equal("invalidSegment", validationError.GetString());
                    Error(VoiceLabProjectErrorCode.InvalidSegment, () => VoiceLabProject.Validate(project));
                    Error(VoiceLabProjectErrorCode.InvalidSegment, () => VoiceLabRenderValidation.Validate(project));
                    Error(VoiceLabProjectErrorCode.InvalidSegment, () => VoiceLabProject.SelectCandidate(project, segment.Id, 1));
                }
                else
                {
                    VoiceLabProject.Validate(project); VoiceLabRenderValidation.Validate(project);
                    var selected = VoiceLabProject.SelectCandidate(project, segment.Id, 1);
                    VoiceLabProject.Validate(selected); VoiceLabRenderValidation.Validate(selected);
                    Assert.Equal(alternate.Audio.Stretch, VoiceLabRenderContract.Prepare(selected, VoiceLabOutputScope.Full,
                        VoiceLabLabelPosition.TopRight).SelectedSegmentRecipes[0].Recipe.Audio.Stretch);
                    CandidateSelectionParity(project, alternate);
                }
                project = Replace(project, segment with { Candidates = [segment.Candidates[0], candidate with { Rejected = "fixture" }] });
                VoiceLabProject.Validate(project); VoiceLabRenderValidation.Validate(project);
            }
            if (name != "unity-binary64-residual-nine") Assert.Equal(VoiceLabGeometry.Samples(duration, rate) / rate, duration);
        }
    }
    private static void CandidateSelectionParity(Project project, VoiceLabRenderRecipe recipe)
    {
        static bool Accepts(Action operation)
        {
            try { operation(); return true; }
            catch (VoiceLabProjectException) { return false; }
        }
        var accepted = 0;
        var refused = 0;
        void Check(VoiceLabRenderRecipe alternate)
        {
            var segment = project.VoiceLab.Segments[0];
            var probe = Replace(project, segment with { Candidates = [segment.Candidates[0], segment.Candidates[1] with { Recipe = alternate }] });
            var renderAccepts = Accepts(() => VoiceLabRenderValidation.Validate(probe));
            var projectAccepts = Accepts(() => VoiceLabProject.Validate(probe));
            var selectionAccepts = Accepts(() => VoiceLabProject.SelectCandidate(probe, segment.Id, 1));
            Assert.Equal(renderAccepts, projectAccepts);
            Assert.Equal(renderAccepts, selectionAccepts);
            if (renderAccepts) accepted++; else refused++;
        }
        double assetRate = 96_000;
        double sourceRate = 8_000;
        double[] stretches = [0.9999991, 0.9999996, 1, 1.0000004, 1.0000009, 1.0000011, 1.05, 1 / 1.08, 1 / 0.92];
        for (var trimOffset = -2; trimOffset <= 2; trimOffset++)
        for (var durationOffset = -2; durationOffset <= 2; durationOffset++)
        foreach (var stretch in stretches)
        {
            var duration = recipe.OutDuration + durationOffset / assetRate;
            Check(recipe with {
                Audio = recipe.Audio with { TrimEnd = recipe.Audio.TrimEnd + trimOffset / assetRate, Stretch = stretch },
                OutDuration = duration,
                Chunks = [recipe.Chunks[0] with { AssembledEndFrame = recipe.Chunks[0].AssembledEndFrame + trimOffset }],
                Video = recipe.Video with { OutputSamples = VoiceLabGeometry.Samples(duration, sourceRate) }
            });
        }
        Check(recipe with { Chunks = [] });
        Check(recipe with { Seams = recipe.Seams with { In = recipe.Seams.In with { AssetHandleFrames = 0 } } });
        Check(recipe with { Qa = recipe.Qa with { PeakDbfs = 0 } });
        Check(recipe with { Words = [recipe.Words![0] with { Synthetic = false }] });
        Check(recipe with { Provenance = recipe.Provenance with { Endpoint = "https://example.invalid" } });
        Check(recipe with { ConsentVerifiedAt = null });
        Check(recipe with { Video = recipe.Video with { OutputSamples = recipe.Video.OutputSamples + 1 } });
        Assert.True(accepted > 0 && refused > 0);
        Assert.Equal(232, accepted + refused);
        Console.WriteLine($"Candidate selection parity: {accepted} accepted, {refused} refused; no reverse gap");
    }
    [Fact]
    public void HalfUpAndRequestBinding()
    {
        using var document = System.Text.Json.JsonDocument.Parse(File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "voice-lab", "render-cases.json")));
        var vector = document.RootElement.GetProperty("sample-grid-half-up");
        Assert.Equal(vector.GetProperty("samples").GetInt64(), VoxClip.Core.Domain.Editing.EditingMath.Round(vector.GetProperty("seconds").GetDouble()*vector.GetProperty("rate").GetDouble()));
        var project = Fixture(); var prepared = VoiceLabRenderContract.Prepare(project, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight);
        Error(VoiceLabProjectErrorCode.StaleRenderContract, () => prepared.Verify(project, VoiceLabOutputScope.Clip("clip-main"), VoiceLabLabelPosition.TopRight));
        Error(VoiceLabProjectErrorCode.StaleRenderContract, () => prepared.Verify(VoiceLabProject.SelectCandidate(project, "vl-passage", 1), VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight));
    }
    [Fact]
    public void PreparedCollectionsAreDetachedAndReadOnly()
    {
        var project = Fixture();
        var segment = project.VoiceLab.Segments[0]; var recipe = segment.Candidates[0].Recipe!;
        var chunks = recipe.Chunks.ToArray(); var words = recipe.Words!.ToArray();
        project = Replace(project, segment with { Candidates = [segment.Candidates[0] with { Recipe = recipe with { Chunks = chunks, Words = words } }, segment.Candidates[1]] });
        var prepared = VoiceLabRenderContract.Prepare(project, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight);
        var savedChunk = prepared.SelectedSegmentRecipes[0].Recipe.Chunks[0];
        chunks[0] = chunks[0] with { RequestId = "changed" };
        words[0] = words[0] with { Text = "changed" };
        Assert.Equal(savedChunk, prepared.SelectedSegmentRecipes[0].Recipe.Chunks[0]);
        Assert.NotEqual("changed", prepared.SelectedSegmentRecipes[0].Recipe.Words![0].Text);
        Assert.Throws<NotSupportedException>(() => ((IList<VoiceLabChunk>)prepared.SelectedSegmentRecipes[0].Recipe.Chunks)[0] = chunks[0]);
        Assert.Throws<NotSupportedException>(() => ((IList<VoiceLabWord>)prepared.SelectedSegmentRecipes[0].Recipe.Words!).Clear());
        Assert.Throws<NotSupportedException>(() => ((IList<VoiceLabSelectedRecipe>)prepared.SelectedSegmentRecipes).Clear());
        Assert.Throws<NotSupportedException>(() => ((IList<VoiceLabOutputPiece>)prepared.OutputPlan.Pieces).Clear());
        Assert.Throws<NotSupportedException>(() => ((IList<VoiceLabLabelInterval>)prepared.Disclosure.Intervals).Clear());
        Assert.Throws<NotSupportedException>(() => ((IList<string>)prepared.Disclosure.Kinds).Clear());
        Error(VoiceLabProjectErrorCode.StaleRenderContract, () => prepared.Verify(project, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight));
    }
    [Fact]
    public void InvalidEnumsRejectJsonAndPublicValues()
    {
        var raw = File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "voice-lab", "voice-changer-half-render-v3.voxclip"));
        foreach (var (field, value) in new[] { ("voiceSource", "stock"), ("status", "deleted"), ("mode", "source"),
                     ("kind", "gap"), ("scope", "passage") })
        {
            var original = $"\"{field}\": \"{value}\"";
            Assert.ThrowsAny<Exception>(() => ProjectSerialization.Deserialize(raw.Replace(original, $"\"{field}\": 99", StringComparison.Ordinal)));
        }
        var project = Fixture("voice-changer-half-render-v3"); var segment = project.VoiceLab.Segments[0]; var first = segment.Candidates[0];
        Error(VoiceLabProjectErrorCode.InvalidSegment, () => VoiceLabProject.Validate(Replace(project, segment with { Scope = (VoiceLabSegmentScope)99 })));
        Error(VoiceLabProjectErrorCode.InvalidSegment, () => VoiceLabProject.Validate(Replace(project, segment with { Candidates = [first with { Recipe = first.Recipe! with { VoiceSource = (VoiceLabVoiceSource)99 } }, segment.Candidates[1]] })));
        Error(VoiceLabProjectErrorCode.InvalidSegment, () => VoiceLabProject.Validate(Replace(project, segment with { Candidates = [first with { Recipe = first.Recipe! with { Video = first.Recipe!.Video with { Mode = (VoiceLabVideoMode)99 } } }, segment.Candidates[1]] })));
        Error(VoiceLabProjectErrorCode.InvalidSegment, () => VoiceLabProject.Validate(Replace(project, segment with { Candidates = [first with { Recipe = first.Recipe! with { Seams = first.Recipe!.Seams with { Out = first.Recipe!.Seams.Out with { Kind = (VoiceLabSeamKind)99 } } } }, segment.Candidates[1]] })));
        Error(VoiceLabProjectErrorCode.ConsentUnverified, () => VoiceLabProject.Validate(project with { VoiceLab = project.VoiceLab with { Voices = project.VoiceLab.Voices!.Select(v => v with { Status = (VoiceLabVoiceStatus)99 }).ToArray() } }));
    }
    [Fact]
    public void InvalidPublicLabelPositionRejectsBeforePreparation()
    {
        var project = Fixture();
        Error(VoiceLabProjectErrorCode.InvalidSegment, () => VoiceLabRenderContract.Prepare(project, VoiceLabOutputScope.Full, (VoiceLabLabelPosition)99));
    }
    [Fact]
    public void MalformedV3WireShapesAreProjectUnreadable()
    {
        var raw = File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "voice-lab", "passage-render-v3.voxclip"));
        var changes = new (string Name, Action<JsonNode> Apply)[]
        {
            ("schemaVersion numeric string", root => root["schemaVersion"] = "3"),
            ("voiceLab", root => root["voiceLab"] = 42),
            ("missing voiceLab", root => root.AsObject().Remove("voiceLab")),
            ("cleanAudio", root => root["voiceLab"]!["cleanAudio"] = 42),
            ("missing cleanAudio", root => root["voiceLab"]!.AsObject().Remove("cleanAudio")),
            ("voices array", root => root["voiceLab"]!["voices"] = 42),
            ("voice object", root => root["voiceLab"]!["voices"]![0] = 42),
            ("segments array", root => root["voiceLab"]!["segments"] = 42),
            ("segment object", root => root["voiceLab"]!["segments"]![0] = 42),
            ("candidates array", root => root["voiceLab"]!["segments"]![0]!["candidates"] = 42),
            ("candidate object", root => root["voiceLab"]!["segments"]![0]!["candidates"]![0] = 42),
            ("recipe object", root => root["voiceLab"]!["segments"]![0]!["candidates"]![0]!["recipe"] = 42),
            ("qa object", root => root["voiceLab"]!["segments"]![0]!["candidates"]![0]!["recipe"]!["qa"] = 42),
            ("video object", root => root["voiceLab"]!["segments"]![0]!["candidates"]![0]!["recipe"]!["video"] = 42),
            ("seams object", root => root["voiceLab"]!["segments"]![0]!["candidates"]![0]!["recipe"]!["seams"] = 42),
            ("incoming seam object", root => root["voiceLab"]!["segments"]![0]!["candidates"]![0]!["recipe"]!["seams"]!["in"] = 42),
            ("outgoing seam object", root => root["voiceLab"]!["segments"]![0]!["candidates"]![0]!["recipe"]!["seams"]!["out"] = 42),
            ("numeric enum string", root => root["voiceLab"]!["segments"]![0]!["kind"] = "99"),
            ("unknown enum string", root => root["voiceLab"]!["segments"]![0]!["kind"] = "unknown")
        };
        foreach (var (name, apply) in changes)
        {
            var document = JsonNode.Parse(raw)!;
            apply(document);
            var error = Assert.Throws<VoxClipException>(() => ProjectSerialization.Deserialize(document.ToJsonString()));
            Assert.True(error.Code == VoxClipErrorCode.ProjectUnreadable, $"{name}: {error.Code}");
        }
    }
    [Fact]
    public void ExcludedScopeAndInvalidV3References()
    {
        var project = Fixture();
        var sourceOnly = project with { Edits = project.Edits with { Clips = [project.Edits.Clips[0] with { StartWordId = "w1", EndWordId = "w2" }] } };
        var prepared = VoiceLabRenderContract.Prepare(sourceOnly, VoiceLabOutputScope.Clip("clip-main"), VoiceLabLabelPosition.TopRight);
        Assert.Empty(prepared.SelectedSegmentRecipes); Assert.False(prepared.Disclosure.Required);
        Error(VoiceLabProjectErrorCode.UnsafePath, () => VoiceLabProject.Validate(project with { VoiceLab = project.VoiceLab with { Assets = [project.VoiceLab.Assets![0] with { File = "../outside.wav" }, project.VoiceLab.Assets[1]] } }));
        Error(VoiceLabProjectErrorCode.DanglingAsset, () => VoiceLabProject.Validate(Replace(project, project.VoiceLab.Segments[0] with { Audio = project.VoiceLab.Segments[0].Audio with { AssetId = "missing" } })));
        var raw = File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "voice-lab", "passage-render-v3.voxclip"));
        Assert.ThrowsAny<Exception>(() => ProjectSerialization.Deserialize(raw.Replace("\"schemaVersion\": 3", "\"schemaVersion\": 5", StringComparison.Ordinal)));
        Assert.ThrowsAny<Exception>(() => ProjectSerialization.Deserialize(raw.Replace("\"assetId\": null,\n      \"mix\": null", "\"mix\": null", StringComparison.Ordinal)));
        foreach (var missing in new[] { "seams", "video", "qa", "consentVerifiedAt" })
        {
            var node = System.Text.Json.Nodes.JsonNode.Parse(raw)!;
            node["voiceLab"]!["segments"]![0]!["candidates"]![0]!["recipe"]!.AsObject().Remove(missing);
            Assert.ThrowsAny<Exception>(() => ProjectSerialization.Deserialize(node.ToJsonString()));
        }
        using var extension = System.Text.Json.JsonDocument.Parse("{\"value\":7}");
        var extended = project with { Extensions = new Dictionary<string, System.Text.Json.JsonElement> { ["example.keep"] = extension.RootElement.Clone() } };
        Assert.Equal(7, ProjectSerialization.Deserialize(ProjectSerialization.Serialize(extended)).Extensions!["example.keep"].GetProperty("value").GetInt32());
    }
}

using System.Diagnostics;
using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Music;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.Settings;
using VoxClip.Core.Services.VoiceLab;
using ClipProject = VoxClip.Core.Domain.Shared.Project;

namespace VoxClip.Core.Services.LLM;

public sealed partial class AgentChatSession
{
    private static readonly JsonElement EmptyArguments = JsonElement.Parse("{}");
    private static readonly AgentChatJsonContext Wire = AgentChatJsonContext.Default;

    private static bool ProposalInputsMatch(ClipProject snapshot, ClipProject current) =>
        snapshot.Id == current.Id && SameValue(snapshot.Transcript, current.Transcript) &&
        SameValue(Unordered(snapshot.Edits with { ActiveClipId = current.Edits.ActiveClipId }), Unordered(current.Edits)) &&
        SameValue(snapshot.Media, current.Media) && SameValue(snapshot.Captions, current.Captions) &&
        SameValue(snapshot.ClipStyle, current.ClipStyle) && SameValue(snapshot.StyleKit, current.StyleKit) && SameValue(snapshot.ClipControls, current.ClipControls) &&
        SameValue(snapshot.MotionCues, current.MotionCues) && SameValue(snapshot.ClipEffects, current.ClipEffects) &&
        SameValue(snapshot.Music, current.Music) && SameValue(snapshot.Share.Captions, current.Share.Captions) &&
        SameValue(snapshot.VoiceLab, current.VoiceLab);

    /// <summary>The editor rebuilds cuts from sets, so their order carries no meaning.</summary>
    private static ProjectEdits Unordered(ProjectEdits edits) => edits with
    {
        CutWordIds = [.. edits.CutWordIds.Order(StringComparer.Ordinal)],
        CutPauseIds = [.. edits.CutPauseIds.Order(StringComparer.Ordinal)],
    };

    private static bool SameValue<T>(T snapshot, T current) =>
        ReferenceEquals(snapshot, current) || JsonElement.DeepEquals(
            JsonSerializer.SerializeToElement(snapshot, typeof(T), ProjectJsonContext.Default),
            JsonSerializer.SerializeToElement(current, typeof(T), ProjectJsonContext.Default));

    private async Task<ClipProject?> PerformAsync(AgentChatReply.Call call, Run run, ClipProject expectedProposalInputs,
        CancellationToken ct, bool advanceOnRead = false)
    {
        Retarget(run, publish: false);
        var stopwatch = Stopwatch.StartNew();
        var snapshot = Project;
        var candidate = snapshot;
        var turn = run.Turn;
        JsonObject output;
        var appliedProposal = false;
        var ok = false;
        try
        {
            if (!HarnessToolDefinition.AgentTools.TryGetValue(call.Tool, out var tool)) throw new HarnessException($"Unknown tool: {call.Tool}");
            if (tool == HarnessTool.ProposeTimeline && !ProposalInputsMatch(expectedProposalInputs, snapshot))
                throw new HarnessException("stale: the words changed");
            if (tool == HarnessTool.ProposeTimeline && Mode == AgentMode.AskFirst) throw new HarnessException("Waiting for Go.");
            var arguments = JsonSerializer.SerializeToElement(call.Args, Wire.JsonObject);
            var timeline = tool == HarnessTool.ProposeTimeline ? HarnessChatTools.Timeline(arguments) : default;
            if (tool == HarnessTool.ProposeTimeline)
            {
                AgentAimBounds.Require(turn.Request.Aim, run.Range, snapshot, timeline.Arguments, timeline.Revises, turn.Request.StyleKit is not null);
                foreach (var list in timeline.Alternates)
                    foreach (var alt in list)
                        AgentAimBounds.Require(turn.Request.Aim, run.Range, snapshot, alt.Timeline, timeline.Revises, turn.Request.StyleKit is not null);
                var hasAlternates = timeline.Alternates.Any(list => list.Count > 0);
                if (hasAlternates && turn.Request.Aim?.Kind != AgentAimKind.Change && turn.Changes.Any(item => item.HasAlternates))
                    throw new HarnessException("Offer alternates on at most one change per turn.");
            }
            var aim = tool == HarnessTool.ProposeTimeline && turn.Request.Aim?.Kind == AgentAimKind.Change ? turn.Request.Aim : null;
            var revision = aim?.TurnId ?? timeline.Revises;
            // The project without the revised turn or change, where its revision is proposed. The tool runs on the snapshot's
            // basis; the proposal is then applied again on the live project's, so a note or hand edit saved during the await survives.
            ClipProject RevisionBasis(ClipProject source)
            {
                if (revision is null) return source;
                var basis = AgentTurns.Undo(source, AgentTurns.PlanUndo(source, revision, aim?.ChangeId));
                var existing = basis.Edits.Clips.Select(clip => clip.Id).ToHashSet(StringComparer.Ordinal);
                var targets = HarnessTimeline.ReadSeries(timeline.Arguments).Select(intent => intent.Proposal.Target.ClipId).ToHashSet(StringComparer.Ordinal);
                var removed = source.Edits.Clips.Where(clip => !existing.Contains(clip.Id)).ToArray();
                var discarded = removed.Where(clip => !targets.Contains(clip.Id)).ToArray();
                if (discarded.Length > 0)
                {
                    var windows = StoryClips.LipsyncWindows(source).ToArray();
                    var words = windows.Length == 0 ? [] : ProjectClock.Build(source).Words;
                    if (discarded.Any(clip => source.VoiceLab.WholeClipRevoices?.Any(record => record.ClipId == clip.Id) == true ||
                        windows.Length > 0 && StoryClips.Times(clip, words).Any(span => windows.Any(window => StoryClips.Overlaps(span, window)))))
                        throw new HarnessException("Revising this turn would remove a clip with paid voice work. Propose a new clip instead.");
                }
                // A restored clip goes back in its place, after the clip that came before it.
                var clips = basis.Edits.Clips.ToList();
                var all = source.Edits.Clips;
                for (var index = 0; index < all.Count; index++)
                {
                    if (existing.Contains(all[index].Id) || !targets.Contains(all[index].Id)) continue;
                    var previous = all.Take(index).LastOrDefault(earlier => clips.Any(clip => clip.Id == earlier.Id));
                    clips.Insert(previous is null ? 0 : clips.FindIndex(clip => clip.Id == previous.Id) + 1, all[index]);
                }
                return clips.Count == basis.Edits.Clips.Count ? basis : basis with { Edits = basis.Edits with { Clips = clips } };
            }
            if (revision is not null)
            {
                var original = snapshot.AgentThread?.Turns.FirstOrDefault(item => item.Id == revision);
                if (aim is not null && ((timeline.Revises is not null && timeline.Revises != revision) || original?.RevisionOf == turn.Id))
                    throw new HarnessException("Revise only the aimed change once per request.");
                if (aim is null && original?.IsPending != true)
                    throw new HarnessException($"Turn {revision[1..]} is already kept. Propose a new change instead.");
            }
            // The revision's new effects and cues take the aimed change's ids; others get ids outside it.
            Func<IReadOnlyList<ClipAutopilotOperation>, ClipProject, IReadOnlyList<ClipAutopilotOperation>>? RevisionIds(ClipProject applied, ClipProject without) =>
                revision is not null && aim?.ChangeId is { } changeId && applied.AgentThread?.Turns.FirstOrDefault(item => item.Id == revision)?
                    .Changes.FirstOrDefault(change => change.Id == changeId) is { } original
                    ? AgentChangeContext.RevisionIds(original, without, applied) : null;
            var basis = RevisionBasis(snapshot);
            var result = await HarnessTools.Call(tool, arguments, basis, sharedRoot, projectPath, cache, decodeFrames, music, check, LiveContext.CapLeft, ct: ct,
                styleKit: turn.Request.StyleKit, revisionIds: RevisionIds(snapshot, basis));
            if (stopping || ct.IsCancellationRequested) return null;
            if (tool == HarnessTool.ProposeTimeline)
            {
                Retarget(run, publish: false);
                turn = run.Turn;
            }
            var live = Project;
            if (tool == HarnessTool.ProposeTimeline && !ProposalInputsMatch(snapshot, live))
                throw new HarnessException("stale: the words changed");
            if (tool == HarnessTool.ProposeTimeline)
            {
                var currentAim = turn.Request.Aim?.Kind == AgentAimKind.Change ? turn.Request.Aim : null;
                if (currentAim != aim) throw new HarnessException("The aimed change moved. Try the proposal again.");
                AgentAimBounds.Require(turn.Request.Aim, run.Range, live, timeline.Arguments, revision, turn.Request.StyleKit is not null);
                foreach (var list in timeline.Alternates)
                    foreach (var alt in list)
                        AgentAimBounds.Require(turn.Request.Aim, run.Range, live, alt.Timeline, revision, turn.Request.StyleKit is not null);
            }
            candidate = live;
            if (tool == HarnessTool.ProposeTimeline) basis = RevisionBasis(live);
            output = result.Fields;
            var refusal = AgentChatPrompt.String((output["refusals"] as JsonArray)?.LastOrDefault()?["reason"]);
            if (revision is not null && refusal is not null) throw new HarnessException(refusal);
            var firstOffer = turn.Offers.Count;
            if (result.Proposal is { } wire)
                (candidate, turn) = Apply(HarnessProposal.Read(JsonSerializer.SerializeToElement(wire, Wire.JsonObject)), result, output, basis, candidate, turn, revision, run, aim?.ChangeId,
                    RevisionIds(candidate, basis));
            if (tool == HarnessTool.Offer)
            {
                var offer = AgentOfferCatalog.Make($"{turn.Id}-o{turn.Offers.Count + 1}", output, candidate);
                turn = turn with { Offers = [.. turn.Offers, offer] };
                output = QuoteResult(offer);
            }
            if (tool == HarnessTool.Check)
            {
                turn = turn with { Check = ReadCheck(output["checks"]) };
                run.Checked = (basis with { AgentThread = null }, arguments.GetProperty("clipId").GetString()!,
                    HarnessChatTools.Strings(arguments, "targets", 8, 32));
            }
            if (tool == HarnessTool.PointTo)
            {
                var link = new AgentLink(output["panel"]!.GetValue<string>(), output["label"]!.GetValue<string>(), AgentChatPrompt.String(output["target"]));
                turn = turn with { Links = [.. turn.Links ?? [], link] };
            }
            if (tool == HarnessTool.ReadFrames)
                run.Images = (result.Frames ?? []).Take(4).Select(frame => new LlmImage($"Source frame at {frame.Actual} seconds",
                    "image/jpeg", Convert.FromBase64String(frame.Jpeg), 0, 0)).ToArray();
            if (tool == HarnessTool.ProposeTimeline)
            {
                output.Remove("pricedActions");
                if (turn.Offers.Count > firstOffer)
                    output["offers"] = new JsonArray(turn.Offers.Skip(firstOffer).Select(QuoteResult).ToArray());
            }
            if (refusal is not null || run.RefusedTool == call.Tool)
            {
                run.Refusal = refusal;
                run.RefusedTool = refusal is null ? null : call.Tool;
            }
            ok = refusal is null;
            appliedProposal = result.Proposal is not null && candidate != live;
        }
        catch (Exception error)
        {
            if (stopping || ct.IsCancellationRequested) return null;
            candidate = Project;
            turn = run.Turn;
            var refusal = error switch
            {
                HarnessException => error.Message,
                AgentTurnException { Error: AgentTurnError.OutsideAim } => AgentAimBounds.ChangeRefusal,
                _ => "The change was refused.",
            };
            run.Refusal = refusal;
            run.RefusedTool = call.Tool;
            output = new() { ["refusal"] = refusal };
        }
        var digest = string.Concat(AgentChatPrompt.Text(output).EnumerateRunes().Take(240).Select(rune => rune.ToString()));
        turn = turn with { Steps = [.. turn.Steps, new(call.Tool, ok, digest, (int)Math.Min(int.MaxValue, stopwatch.ElapsedMilliseconds))] };
        run.Results.Add((JsonNode)new JsonObject { ["tool"] = call.Tool, ["args"] = call.Args.DeepClone(), ["result"] = output, ["ok"] = ok });
        var saved = Save(turn, candidate, appliedProposal);
        run.Turn = turn;
        if (advanceOnRead && ok && call.Tool.StartsWith("read_", StringComparison.Ordinal))
            return ProposalInputsMatch(snapshot, candidate) ? saved : snapshot;
        return appliedProposal ? saved : null;
    }

    private AgentTurn AppendReviewChange(ClipProject before, ClipProject after, string label, string? check, AgentTurn turn)
    {
        var change = AgentTurns.Change(before, after, $"{turn.Id}-c{turn.Changes.Count + 1}", label, "Agent edit");
        if (change is null) return turn;
        var review = check is not null && Mode != AgentMode.Claude ? AgentReviewState.NeedsYou : AgentReviewState.Applied;
        return turn with { Changes = [.. turn.Changes, change with { Check = check, Review = review, Version = 1 }] };
    }

    private AgentTurn AppendPartReviewChanges(ClipProject before, ClipProject after, string clipId, string label,
        IReadOnlyDictionary<string, string> checks, AgentTurn turn)
    {
        var clip = after.Edits.Clips.First(candidate => candidate.Id == clipId);
        var parts = clip.PlayParts;
        var pending = Enumerable.Range(0, parts.Count).Where(index => checks.ContainsKey(PartKey(index))).ToArray();
        var priorParts = before.Edits.Clips.FirstOrDefault(candidate => candidate.Id == clipId)?.Parts ?? [];
        var survivingIds = parts.Select(part => part.Id).Intersect(priorParts.Select(part => part.Id)).ToHashSet();
        (string?, string?) Slot(IReadOnlyList<ClipPart> arrangement, int index) => (
            arrangement.Take(index).LastOrDefault(part => survivingIds.Contains(part.Id))?.Id,
            arrangement.Skip(index + 1).FirstOrDefault(part => survivingIds.Contains(part.Id))?.Id);
        var priorSlots = priorParts.Select((part, index) => (Part: part, Slot: Slot(priorParts, index))).ToArray();
        var unmatched = priorSlots.Where(prior => !survivingIds.Contains(prior.Part.Id)).ToArray();
        var words = ProjectClock.Build(after).Words;
        var order = words.Select((word, index) => (word.Id, index)).ToDictionary(word => word.Id, word => word.index);
        var staged = parts.Cast<ClipPart?>().ToArray();
        var checkpoints = new List<(ClipProject Snapshot, string? Check)>();

        foreach (var index in pending)
        {
            var part = parts[index];
            var proposedSlot = Slot(parts, index);
            var matching = priorSlots.FirstOrDefault(prior => prior.Part.Id == part.Id);
            if (matching.Part is { } priorPart)
            {
                staged[index] = priorPart == part || matching.Slot == proposedSlot ? priorPart : null;
                continue;
            }
            var candidates = unmatched.Where(prior => prior.Slot == proposedSlot).Select(prior => prior.Part).ToArray();
            var overlapping = candidates.Where(prior => order[prior.StartWordId] <= order[part.EndWordId] &&
                order[part.StartWordId] <= order[prior.EndWordId]).ToArray();
            if (overlapping.Length > 1) return AppendCombined();
            staged[index] = overlapping.FirstOrDefault() ??
                (priorParts.Count == parts.Count && unmatched.Length == 1 ? candidates.FirstOrDefault() : null);
        }
        // Replacements sharing a slot must keep the old parts' order; otherwise Undo could restore one at the wrong end.
        var lastInSlot = new Dictionary<(string?, string?), int>();
        foreach (var index in pending)
        {
            if (staged[index] is not { } prior || prior.Id == parts[index].Id) continue;
            var priorIndex = priorParts.Select((part, position) => (part.Id, position)).First(entry => entry.Id == prior.Id).position;
            var key = Slot(parts, index);
            if (lastInSlot.TryGetValue(key, out var last) && last >= priorIndex) return AppendCombined();
            lastInSlot[key] = priorIndex;
        }

        if (!Capture(checks.GetValueOrDefault("clip"))) return AppendCombined();
        foreach (var index in pending)
        {
            staged[index] = parts[index];
            if (!Capture(checks[PartKey(index)])) return AppendCombined();
        }
        var previous = before;
        foreach (var (snapshot, check) in checkpoints)
        {
            turn = AppendReviewChange(previous, snapshot, label, check, turn);
            previous = snapshot;
        }
        return turn;

        AgentTurn AppendCombined() => AppendReviewChange(before, after, label,
            checks.GetValueOrDefault("clip") ?? checks[PartKey(pending[0])], turn);

        bool Capture(string? reason)
        {
            var subset = staged.OfType<ClipPart>().ToArray();
            if (subset.Length == 0 && reason is null) return true;
            var snapshot = after;
            if (!subset.SequenceEqual(parts))
            {
                var range = clip with
                {
                    StartWordId = subset.MinBy(part => order[part.StartWordId])?.StartWordId ?? clip.StartWordId,
                    EndWordId = subset.MaxBy(part => order[part.EndWordId])?.EndWordId ?? clip.EndWordId,
                    Parts = subset.Length > 1 ? subset : null,
                    Kind = subset.Length > 1 ? clip.Kind : null,
                    LeadInSeconds = subset.FirstOrDefault()?.StartWordId == parts[0].StartWordId ? clip.LeadInSeconds : null,
                };
                if (!StoryClips.Valid(range, words)) return false;
                snapshot = after with { Edits = after.Edits with { Clips = after.Edits.Clips.Select(candidate => candidate.Id == clipId ? range : candidate).ToArray() } };
            }
            checkpoints.Add((snapshot, reason));
            return true;
        }
    }

    private static string PartKey(int index) => $"part-{index.ToString(CultureInfo.InvariantCulture)}";

    private (ClipProject Project, AgentTurn Turn) Apply(HarnessProposal proposal, HarnessResult result, JsonObject fields, ClipProject basis,
        ClipProject live, AgentTurn turn, string? revision, Run run, string? replacingChangeId,
        Func<IReadOnlyList<ClipAutopilotOperation>, ClipProject, IReadOnlyList<ClipAutopilotOperation>>? ids)
    {
        var refused = (fields["refusals"] as JsonArray ?? []).Select(refusal => refusal?["timelineIndex"]?.GetValue<int>()).ToHashSet();
        var labels = fields["labels"] as JsonArray ?? [];
        var targets = new List<string>();
        fields["changes"] = new JsonArray();
        var priorChanges = turn.Changes.Count;
        var edited = basis;
        string? revisionCheck = null;
        IReadOnlyList<AgentChangeAlternate>? revisionAlternates = null;
        string? revisionChosenAlternate = null;
        var revisionOffers = new List<AgentOffer>();
        var revisionRanges = new List<(string ClipId, IReadOnlyDictionary<string, string> Checks)>();
        var intents = proposal.Timelines;
        for (var index = 0; index < intents.Count; index++)
        {
            if (refused.Contains(index)) continue;
            var previousChangeCount = turn.Changes.Count;
            var single = proposal.PinTimeline(index, edited);
            var transcript = proposal.RecordingKeyAt(index) is { } key ? HarnessRecording.CachedTranscript(key, cache ?? DataLocations.Resolve().Cache) : null;
            var target = proposal.ClipIdAt(index);
            var checks = result.ReviewChecks is { } allChecks && index < allChecks.Count ? allChecks[index] : null;
            var alternates = result.Alternates is { } allAlternates && index < allAlternates.Count ? allAlternates[index] : null;
            if (alternates is { Count: > 0 })
            {
                var mainReview = single.Review(edited, sharedRoot, recordingTranscript: transcript, preparedMusic: result.PreparedMusic,
                    styleKit: turn.Request.StyleKit, ids: ids);
                var mainLabel = index < labels.Count ? AgentChatPrompt.String(labels[index]) : null;
                var mainChecks = checks ?? new Dictionary<string, string>();
                var versions = new List<AgentAlternates.VersionInput>
                {
                    new(proposal.ParsedTimelineAt(index), mainReview.Project, mainReview.Pending, mainLabel, mainChecks)
                };
                foreach (var alt in alternates)
                {
                    var altProposal = new HarnessProposal([alt.Timeline], edited);
                    var altTranscript = alt.Timeline.RecordingKey is { } altKey
                        ? HarnessRecording.CachedTranscript(altKey, cache ?? DataLocations.Resolve().Cache) : null;
                    var altReview = altProposal.ReviewForClip(edited, sharedRoot, target, 0, altTranscript, preparedMusic: result.PreparedMusic,
                        styleKit: turn.Request.StyleKit, ids: ids);
                    versions.Add(new(alt.Timeline, altReview.Project, altReview.Pending, alt.Label, alt.Checks));
                }
                var slot = AgentAlternates.Validate(versions, edited, target);
                var cardLabel = mainLabel ?? AgentAlternates.DefaultCardLabel(slot);
                var built = new List<AgentChangeAlternate>();
                var claudeCandidates = new List<AgentAlternates.ClaudeCandidate>();
                for (var vIndex = 0; vIndex < versions.Count; vIndex++)
                {
                    var version = versions[vIndex];
                    var letter = AgentAlternates.Letters[vIndex];
                    var versionLabel = AgentAlternates.VersionLabel(version, versions, slot, edited, target, isMain: vIndex == 0);
                    var versionPatch = AgentTurns.Change(edited, version.Project, "alt", versionLabel, "Agent edit")?.Patch ?? [];
                    var versionCheck = version.Checks.OrderBy(pair => pair.Key, StringComparer.Ordinal).Select(pair => pair.Value).FirstOrDefault();
                    string? offerId = null;
                    foreach (var pending in version.Pending)
                    {
                        var created = BuildAlternateOffer(pending, version.Project, target, turn);
                        if (created is null) continue;
                        turn = turn with { Offers = [.. turn.Offers, created] };
                        offerId ??= created.Id;
                    }
                    built.Add(new(letter, versionLabel, versionPatch, versionCheck, offerId));
                    claudeCandidates.Add(new(version.Project, versionPatch, versionCheck, offerId));
                }
                if (revision is not null)
                {
                    // A revised row's versions resolve their offers on the row's own turn, so the new offers move there,
                    // named after that turn so they stay unique.
                    var moved = built.Select(item => item.OfferId).OfType<string>().ToHashSet(StringComparer.Ordinal);
                    string RowId(string id) => $"{revision}-{id}";
                    revisionOffers.AddRange(turn.Offers.Where(offer => moved.Contains(offer.Id)).Select(offer => offer with { Id = RowId(offer.Id) }));
                    turn = turn with { Offers = turn.Offers.Where(offer => !moved.Contains(offer.Id)).ToArray() };
                    built = built.Select(item => item.OfferId is { } id ? item with { OfferId = RowId(id) } : item).ToList();
                }
                var chosenIndex = Mode == AgentMode.Claude
                    ? AgentAlternates.PickForClaudeMode(claudeCandidates, edited, target, sharedRoot, projectPath)
                    : 0;
                var chosen = built[chosenIndex];
                if (revision is null)
                {
                    var changeId = $"{turn.Id}-c{turn.Changes.Count + 1}";
                    var baseChange = AgentTurns.Change(edited, versions[chosenIndex].Project, changeId, cardLabel, "Agent edit");
                    var row = (baseChange ?? new AgentChange(changeId, cardLabel, "Agent edit", AgentChangeState.Applied, [])) with
                    {
                        Check = chosen.Check,
                        Review = Mode == AgentMode.Claude ? AgentReviewState.Kept : AgentReviewState.NeedsYou,
                        Version = 1,
                        ClipId = target,
                        Alternates = built,
                        ChosenAlternate = chosen.Id,
                    };
                    turn = turn with { Changes = [.. turn.Changes, row] };
                }
                else
                {
                    revisionAlternates = built;
                    revisionChosenAlternate = chosen.Id;
                    revisionCheck = chosen.Check;
                }
                targets.Add(target);
                edited = versions[chosenIndex].Project;
                continue;
            }
            if (revision is not null && checks is { Count: > 0 }) revisionRanges.Add((target, checks));
            var checkpoints = new List<(ClipAutopilotOperation Operation, ClipProject Project)>();
            Action<ClipAutopilotOperation, ClipProject>? capture = checks is { Count: > 0 }
                ? (operation, project) => checkpoints.Add((operation, project)) : null;
            var review = single.Review(edited, sharedRoot, recordingTranscript: transcript, preparedMusic: result.PreparedMusic, styleKit: turn.Request.StyleKit, checkpoint: capture,
                ids: ids);
            var label = (index < labels.Count ? AgentChatPrompt.String(labels[index]) : null) ?? intents[index].Reason;
            var previous = edited;
            var effectPrefix = $"{target[..Math.Min(48, target.Length)]}-plan-fx-";
            foreach (var (operation, snapshot) in checkpoints)
            {
                var reviewKey = operation.Id.StartsWith(effectPrefix, StringComparison.Ordinal) ? "effect-" + operation.Id[effectPrefix.Length..] : operation.Id;
                var changeLabel = operation.Reason.Length == 0 ? label : operation.Reason;
                var firstPartCheck = reviewKey == "clip" ? checks?.Keys.Order(StringComparer.Ordinal).FirstOrDefault(key => key.StartsWith("part-", StringComparison.Ordinal)) : null;
                if (revision is not null)
                {
                    if (reviewKey != "clip" && revisionCheck is null && previous != snapshot)
                        revisionCheck = checks?.GetValueOrDefault(reviewKey);
                }
                else turn = firstPartCheck is not null && checks is not null
                    ? AppendPartReviewChanges(previous, snapshot, target, changeLabel, checks, turn)
                    : AppendReviewChange(previous, snapshot, changeLabel, checks?.GetValueOrDefault(reviewKey), turn);
                previous = snapshot;
            }
            if (revision is null)
            {
                turn = AppendReviewChange(previous, review.Project, label, null, turn);
                if (turn.Changes.Count > previousChangeCount)
                    turn = turn with { Changes = turn.Changes.Select((change, row) => row < previousChangeCount ? change : change with { ClipId = target }).ToArray() };
            }
            targets.Add(target);
            using var rewrites = review.Pending.Select(operation => operation.Action).OfType<ClipAutopilotAction.Rewrite>().GetEnumerator();
            foreach (var action in fields["pricedActions"] as JsonArray ?? [])
            {
                if (action?["timelineIndex"]?.GetValue<int>() != index || AgentChatPrompt.String(action["kind"]) is not { } kind) continue;
                var offerFields = new JsonObject { ["kind"] = kind == "generateIllustration" ? "illustration" : kind,
                    ["target"] = target, ["brief"] = action["prompt"]?.DeepClone(), ["quote"] = action["price"]?.DeepClone() };
                if (kind == "rewrite")
                {
                    var words = ProjectClock.Build(review.Project).Words;
                    if (!rewrites.MoveNext() || rewrites.Current is not { Words: { Start: >= 0, Count: > 0 and <= 500 } span } rewrite || span.End >= words.Count)
                        throw new HarnessException("The rewrite words are no longer available for an offer.");
                    offerFields["kind"] = "revoice";
                    offerFields["brief"] = rewrite.Text;
                    offerFields["words"] = new JsonArray([.. words.Skip(span.Start).Take(span.Count).Select(word => JsonValue.Create(word.Id))]);
                }
                try { turn = turn with { Offers = [.. turn.Offers, AgentOfferCatalog.Make($"{turn.Id}-o{turn.Offers.Count + 1}", offerFields, review.Project)] }; }
                catch (HarnessException) when (kind != "rewrite") { }
            }
            edited = review.Project;
        }
        fields["clipIds"] = new JsonArray([.. targets.Select(target => JsonValue.Create(target))]);
        var existingClips = basis.Edits.Clips.Select(clip => clip.Id).ToHashSet(StringComparer.Ordinal);
        turn = AgentClipReference.WithClipReferences(turn, targets.Where(id => !existingClips.Contains(id)), edited);
        if (Mode == AgentMode.Claude) turn = turn with { WasKept = true };
        if (revision is null)
        {
            fields["changes"] = ChangeList(turn.Changes.Skip(priorChanges));
            return (edited, turn);
        }
        if (edited == basis && revisionOffers.Count == 0) return (live, turn);
        var revised = AgentTurns.Revise(live, edited, revision, turn.Id, $"{revision}-{turn.Id}",
            AgentChatPrompt.String(labels.FirstOrDefault()) ?? proposal.Timelines[0].Reason, "Revise agent edit", ReviewCheck,
            Mode == AgentMode.Claude ? AgentReviewState.Applied : AgentReviewState.NeedsYou, replacingChangeId,
            revisionAlternates, revisionChosenAlternate, revisionOffers);
        if (run.Checked is { } prior && live.Edits.Clips.Any(clip => clip.Id == prior.ClipId) &&
            !revised.Edits.Clips.Any(clip => clip.Id == prior.ClipId) &&
            targets.FirstOrDefault(target => revised.Edits.Clips.Any(clip => clip.Id == target)) is { } replacement)
        {
            run.Checked = (prior.Project, replacement, prior.Targets);
            turn = turn with { Check = null };
        }
        var changes = revised.AgentThread?.Turns.FirstOrDefault(item => item.Id == revision)?.Changes ?? [];
        if (replacingChangeId is not null) changes = changes.Where(change => change.Id == replacingChangeId).ToArray();
        fields["changes"] = ChangeList(changes);
        if (Mode == AgentMode.Claude) return (replacingChangeId is null ? AgentTurns.Keep(revised, revision)
            : revisionAlternates is { Count: > 1 } ? AgentTurns.KeepVersions(revised, revision, replacingChangeId)
            : AgentTurns.KeepChange(revised, revision, replacingChangeId), turn);
        run.Claims.AddRange(AgentChatMatch.Kinds(changes));
        return (revised, turn);

        string? ReviewCheck(ClipProject checkpoint)
        {
            foreach (var (clipId, checks) in revisionRanges)
            {
                if (edited.Edits.Clips.FirstOrDefault(candidate => candidate.Id == clipId) is not { } clip) continue;
                var prior = checkpoint.Edits.Clips.FirstOrDefault(candidate => candidate.Id == clipId);
                if (prior is null && checks.TryGetValue("clip", out var clipCheck)) return clipCheck;
                var priorParts = prior?.PlayParts.ToArray() ?? [];
                var parts = clip.PlayParts;
                var survivingIds = priorParts.Select(part => part.Id).Intersect(parts.Select(part => part.Id)).ToHashSet();
                for (var index = 0; index < parts.Count; index++)
                {
                    if (!checks.TryGetValue(PartKey(index), out var partCheck)) continue;
                    var priorIndex = Array.IndexOf(priorParts, parts[index]);
                    if (priorIndex < 0) return partCheck;
                    var priorPredecessors = priorParts.Take(priorIndex).Select(part => part.Id).Intersect(survivingIds).ToHashSet();
                    var newPredecessors = parts.Take(index).Select(part => part.Id).Intersect(survivingIds);
                    if (!priorPredecessors.SetEquals(newPredecessors)) return partCheck;
                }
            }
            return revisionCheck;
        }
    }

    private AgentOffer? BuildAlternateOffer(ClipAutopilotOperation pending, ClipProject versionProject, string target, AgentTurn turn)
    {
        var offerFields = new JsonObject { ["target"] = target };
        switch (pending.Action)
        {
            case ClipAutopilotAction.Rewrite rewrite:
                var words = ProjectClock.Build(versionProject).Words;
                if (rewrite.Words is not { Start: >= 0, Count: > 0 and <= 500 } span || span.End >= words.Count)
                    throw new HarnessException("The rewrite words are no longer available for an offer.");
                var estimate = VoiceLabPricing.Estimate(VoiceLabPricedOperation.ElevenLabsTextToSpeech, "eleven_multilingual_v2",
                    VoiceLabTextLength.Length(rewrite.Text), 1, null, VoiceLabPrices.Load(sharedRoot));
                offerFields["kind"] = "revoice";
                offerFields["brief"] = rewrite.Text;
                offerFields["quote"] = estimate.Usd is { } usd ? VoiceLabCostPresentation.Format(usd) : null;
                offerFields["words"] = new JsonArray([.. words.Skip(span.Start).Take(span.Count).Select(word => JsonValue.Create(word.Id))]);
                return AgentOfferCatalog.Make($"{turn.Id}-o{turn.Offers.Count + 1}", offerFields, versionProject);
            case ClipAutopilotAction.Music music:
                offerFields["kind"] = "generateMusic";
                offerFields["brief"] = music.Cue.Picked.Prompt;
                offerFields["quote"] = HarnessProposal.MusicPrice(versionProject, sharedRoot, target);
                try { return AgentOfferCatalog.Make($"{turn.Id}-o{turn.Offers.Count + 1}", offerFields, versionProject); }
                catch (HarnessException) { return null; }
            default:
                return null;
        }
    }

    private static JsonArray ChangeList(IEnumerable<AgentChange> changes) => new([.. changes.Select(change => new JsonObject
    {
        ["id"] = change.Id, ["label"] = change.Label, ["paths"] = new JsonArray([.. change.Patch.Select(patch => JsonValue.Create(patch.Path))])
    })]);

    private static JsonObject QuoteResult(AgentOffer offer) => new() { ["offerId"] = offer.Id, ["quote"] = offer.QuoteUSD };

    private static AgentCheck? ReadCheck(JsonNode? value) => value is JsonObject fields && fields["ok"] is JsonValue ok && ok.TryGetValue<bool>(out var flag)
        ? new(flag, (fields["lines"] as JsonArray ?? []).Select(line => AgentChatPrompt.String(line is JsonObject entry ? entry["text"] : line)).OfType<string>().ToArray()) : null;

    private async Task<JsonObject> DigestAsync(CancellationToken ct)
    {
        var snapshot = Project;
        var clip = OpenClipId;
        var listing = await ReadAsync(HarnessTool.ReadClips, EmptyArguments);
        var digest = new JsonObject { ["mode"] = JsonSerializer.SerializeToNode(Mode, Wire.AgentMode), ["openClip"] = clip, ["playhead"] = LiveContext.Playhead,
            ["capLeft"] = LiveContext.CapLeft?.ToString(CultureInfo.InvariantCulture) };
        void Add(string name, JsonNode? value)
        {
            var proposed = digest.DeepClone().AsObject();
            proposed[name] = value;
            if (Encoding.UTF8.GetByteCount(AgentChatPrompt.Text(proposed)) <= 3_000) digest = proposed;
        }
        void AddRows(string name, IEnumerable<JsonNode?> rows)
        {
            foreach (var row in rows)
            {
                var kept = (digest[name] as JsonArray)?.DeepClone().AsArray() ?? [];
                kept.Add(row?.DeepClone());
                Add(name, kept);
            }
        }
        AddRows("selection", (LiveContext.Selection ?? []).Select(item => JsonSerializer.SerializeToNode(item, Wire.AgentContext)));
        Add("style", snapshot.ClipStyle is { } style ? JsonSerializer.SerializeToNode(style, Wire.ClipStyle) : null);
        if (clip is not null && await ReadAsync(HarnessTool.ReadDecisions, JsonSerializer.SerializeToElement(new JsonObject { ["clipId"] = clip }, Wire.JsonObject)) is { } decisions)
            Add("openClipDecisions", decisions);
        AddRows("recordings", listing?["recordings"] as JsonArray ?? []);
        AddRows("clips", (listing?["clips"] as JsonArray ?? []).OrderByDescending(row => AgentChatPrompt.String(row?["id"]) == clip));
        var turns = snapshot.AgentThread?.Turns ?? [];
        AddRows("pending", turns.Where(turn => turn.IsPending).Select(turn => new JsonObject
            { ["id"] = turn.Id, ["changes"] = new JsonArray([.. turn.Changes.Select(change => JsonValue.Create(change.Label))]) }));
        AddRows("handEdits", turns.TakeLast(2).SelectMany(turn => turn.Events).Where(item => item.Kind == AgentEventKind.Hand)
            .Select(item => new JsonObject { ["name"] = item.UndoName, ["target"] = item.Target }));
        return digest;

        async Task<JsonNode?> ReadAsync(HarnessTool tool, JsonElement arguments)
        {
            try { return (await HarnessTools.Call(tool, arguments, snapshot, sharedRoot, ct: ct)).Fields; }
            catch (HarnessException) { return null; }
        }
    }

    private JsonArray History(string currentId)
    {
        var turns = (Project.AgentThread?.Turns ?? []).Where(turn => turn.Id != currentId).TakeLast(30).ToArray();
        return new(turns.Select((turn, index) =>
        {
            var fields = new JsonObject { ["id"] = turn.Id, ["user"] = turn.Request.Text, ["summary"] = turn.Summary };
            if (index >= turns.Length - 6)
            {
                fields["state"] = JsonSerializer.SerializeToNode(turn.State, Wire.AgentTurnState);
                fields["changes"] = new JsonArray([.. turn.Changes.Select(change => new JsonObject
                    { ["label"] = change.Label, ["state"] = JsonSerializer.SerializeToNode(change.State, Wire.AgentChangeState) })]);
                fields["offers"] = JsonSerializer.SerializeToNode(turn.Offers, Wire.IReadOnlyListAgentOffer);
                fields["events"] = new JsonArray([.. turn.Events.Select(item => new JsonObject
                    { ["kind"] = JsonSerializer.SerializeToNode(item.Kind, Wire.AgentEventKind), ["name"] = item.UndoName, ["target"] = item.Target })]);
            }
            return (JsonNode)fields;
        }).ToArray());
    }
}

internal static class AgentChatMatch
{
    private static readonly (string Name, string[] Mentions, string[] Paths)[] Categories =
    [
        ("music", ["music", "soundtrack", "track"], ["music"]),
        ("captions", ["caption", "subtitles"], ["caption"]),
        ("look", ["look", "grade", "color", "colour"], ["look", "grade"]),
        ("punch-in", ["punch-in", "punch in", "zoom"], ["effects", "frame", "zoom"]),
        ("title", ["title", "headline"], ["title"])
    ];
    private static readonly string[] Negations = ["no ", "not ", "didn't", "couldn't", "can't", "offered", "suggested", "can add"];
    private static readonly string[] Claims = ["added", "set ", "applied", "changed", "updated", "picked", "selected", "removed"];

    internal static IEnumerable<string> Kinds(IReadOnlyList<AgentChange> changes)
    {
        var paths = changes.Where(change => change.State == AgentChangeState.Applied).SelectMany(change => change.Patch).Select(patch => patch.Path.ToLowerInvariant()).ToArray();
        return Categories.Where(category => paths.Any(path => category.Paths.Any(path.Contains))).Select(category => category.Name);
    }

    internal static string? Missing(string summary, IReadOnlyList<AgentChange> changes, IReadOnlyList<string> revised)
    {
        var existing = Kinds(changes).Concat(revised).ToHashSet(StringComparer.Ordinal);
        var clauses = summary.ToLowerInvariant().Split('.', ';', '!', '?', '\n');
        return Categories.FirstOrDefault(category => !existing.Contains(category.Name) &&
            clauses.Any(clause => !Negations.Any(clause.Contains) && Claims.Any(clause.Contains) && category.Mentions.Any(clause.Contains))).Name;
    }
}

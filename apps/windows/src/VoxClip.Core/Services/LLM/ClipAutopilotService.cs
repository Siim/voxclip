using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Captions;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.Settings;
using VoxClip.Core.Services.VoiceLab;

namespace VoxClip.Core.Services.LLM;

/// <summary>A checked plan and where it came from (ai.md §16).</summary>
public sealed record ClipAutopilotResult(ClipAutopilotSeries Series, string Model, bool UsedFallback, int DroppedItems, LlmUsage? Usage, int PromptVersion, string PromptSha256)
{
    /// <summary>Fallback notices from all sends, keyed by skill name.</summary>
    public ImmutableDictionary<string, string> SkillNotices { get; init; } = ImmutableDictionary<string, string>.Empty;
    /// <summary>The clip request's plan, or the best clip of a series.</summary>
    public ClipAutopilotPlan? Plan => Series.Plans.FirstOrDefault();
}

/// <summary>What a running plan is doing, for the progress lines (ai.md §16.3). Sent in order from the service; <c>Clip</c> indexes the
/// moments of a series or the spans of a <c>clips</c> request, and is 0 of 1 for a single clip.</summary>
public abstract record ClipAutopilotProgress
{
    /// <summary>A bound recipe was replaced by the shipped recipe.</summary>
    public sealed record SkillNotice(SkillLibrary.FallbackNotice Notice) : ClipAutopilotProgress;
    /// <summary>The series' first stage was sent.</summary>
    public sealed record PickingMoments : ClipAutopilotProgress;
    /// <summary>The first stage's checked moments.</summary>
    public sealed record Picked(IReadOnlyList<ClipAutopilotMoment> Moments) : ClipAutopilotProgress;
    /// <summary>A clip's plan was sent.</summary>
    public sealed record Planning(int Clip, int Of) : ClipAutopilotProgress;
    /// <summary>A signed-in CLI plan is waiting before another attempt.</summary>
    public sealed record WaitingForRateLimit(int Clip, int RetryInSeconds) : ClipAutopilotProgress;
    /// <summary>A clip's returned plan is being checked.</summary>
    public sealed record Checking(int Clip) : ClipAutopilotProgress;
    /// <summary>A clip's plan came back checked.</summary>
    public sealed record Planned(int Clip, int Of) : ClipAutopilotProgress;
    /// <summary>That clip's checked plan, sent the moment it is ready and before <see cref="Planned"/>, while the other clips are still
    /// planned: Claude mode applies and shows each clip as it comes (ai.md §16.12).</summary>
    public sealed record Ready(int Clip, int Of, ClipAutopilotPlan Plan) : ClipAutopilotProgress;
    /// <summary>A clip's plan failed; the others go on.</summary>
    public sealed record Failed(int Clip, int Of) : ClipAutopilotProgress;
}

/// <summary>The "Make it postable" planner (ai.md §16): asks the chosen connector for every decision a postable clip needs and
/// checks the reply item by item. A clip is one send at extra high effort; a series picks its moments at high effort, then plans
/// each one, at most <see cref="MaxParallelPlans"/> at once. It never applies, generates or bills anything. Twin of the Mac
/// <c>ClipAutopilotService</c>.</summary>
public sealed class ClipAutopilotService(LlmRunner runner, LlmCatalog catalog, string sharedRoot, DataLocations? data = null)
{
    /// <summary>A clip plan's effort.</summary>
    public const Effort PlanEffort = Effort.XHigh;
    /// <summary>The series' first stage, which only picks moments.</summary>
    public const Effort MomentsEffort = Effort.High;
    /// <summary>Clip plans in flight at once.</summary>
    public const int MaxParallelPlans = 3;
    /// <summary>Seconds to wait between CLI rate-limit attempts.</summary>
    public static IReadOnlyList<int> ConnectorRetrySeconds { get; } = Array.AsReadOnly(new[] { 2, 8, 30 });
    internal Func<TimeSpan, CancellationToken, Task> WaitForSeriesRetry { get; init; } = Task.Delay;

    /// <summary>A send and what it was prepared from, so the clip's frames can be added when they arrive.</summary>
    private sealed record Prepared(LlmRequest Request, ClipAutopilotContext Context, ClipAutopilotRequest Input, ConnectorId Connector,
        ClipAutopilotMomentBrief? Moment, string DiscoveryTaste, IReadOnlyList<SkillLibrary.FallbackNotice> SkillNotices);

    private sealed class Resources
    {
        internal Resources(string root, DataLocations? data, int? modelContext = null)
        {
            Prompt = ClipAutopilotPrompt.Load(root);
            ListenThrough = ClipListenThrough.Load(root);
            Styles = CaptionStyleLibrary.Load(root).Styles;
            Fonts = ClipAutopilotFonts.Load(root);
            Skills = data is null ? SkillLibrary.ForRequests(root) : SkillLibrary.Load(root, data.Root);
            ModelContext = modelContext;
        }
        internal ClipAutopilotPrompt Prompt { get; }
        internal ClipListenThrough? ListenThrough { get; }
        internal IReadOnlyList<CaptionStyle> Styles { get; }
        internal IReadOnlyDictionary<ClipAutopilotFont, string> Fonts { get; }
        internal SkillLibrary Skills { get; }
        internal int? ModelContext { get; }
    }

    /// <summary>The first request a plan sends: the clip's plan, the series' moments, or the first span's plan of a clips request, with
    /// <paramref name="frames"/> when given (never on a series' moments stage).</summary>
    public LlmRequest Request(ClipAutopilotRequest input, ConnectorId connector, ClipAutopilotFrames? frames = null) => First(input, connector, frames).Request;

    /// <summary>What the first reply is checked against.</summary>
    public ClipAutopilotContext Context(ClipAutopilotRequest input, ClipAutopilotFrames? frames = null) => First(input, ConnectorId.ClaudeCode, frames).Context;

    private Prepared First(ClipAutopilotRequest input, ConnectorId connector, ClipAutopilotFrames? frames)
    {
        var resources = new Resources(sharedRoot, data);
        if (input.Mode is ClipAutopilotMode.Clips clips)
        {
            if (clips.Spans.Count == 0) throw ClipAutopilotRequestBuilder.Invalid();
            var moment = input.Moments.Count == clips.Spans.Count ? Briefs(input.Moments)[0] : null;
            return Prepare(input.ForClip(clips.Spans[0]), resources, connector, moment, frames);
        }
        if (input.IsSeries && input.Moments.Count > 0)
        {
            var first = Briefs(input.Moments)[0];
            return Prepare(input.ForClip(new(first.Moment.StartWord, first.Moment.EndWord)), resources, connector, first, frames);
        }
        return Prepare(input, resources, connector, null, input.IsSeries ? null : frames);
    }

    /// <summary>Picks and checks the moments without planning them, and returns the digest of the submitted transcript block.</summary>
    public async Task<(ClipAutopilotResult Result, string InputSha256)> PickMomentsAsync(ClipAutopilotRequest input, ILlmConnector connector, string model,
        CancellationToken ct = default, Action<SkillLibrary.FallbackNotice>? skillNotice = null)
    {
        if (!input.IsSeries || !VoiceLabLlmChecks.IsValidModel(model)) throw ClipAutopilotRequestBuilder.Invalid();
        var resources = new Resources(sharedRoot, data, await catalog.ResolveContextTokensAsync(connector, model, ct).ConfigureAwait(false));
        var prepared = Prepare(input, resources, connector.Id);
        var notices = prepared.SkillNotices.DistinctBy(notice => notice.Name, StringComparer.Ordinal).ToArray();
        foreach (var notice in notices) skillNotice?.Invoke(notice);
        var (reply, replies) = await SendMomentsAsync(prepared, connector, model, ct).ConfigureAwait(false);
        var (moments, repairs) = ClipAutopilotValidator.Moments(reply.Object, prepared.Context);
        var digest = Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(prepared.Request.CachedBlock ?? "")));
        return (Result(new ClipAutopilotSeries([], moments, repairs), replies, reply.Model, resources,
            notices.ToImmutableDictionary(notice => notice.Name, notice => notice.Text, StringComparer.Ordinal)), digest);
    }

    /// <summary>Plans <paramref name="input"/>. <paramref name="lanes"/> are extra connectors of the same kind, one per parallel clip
    /// plan; without them the clip plans go one after another. A failed clip plan is left out and listed in the repairs; the run
    /// fails only when every clip plan does, or on cancellation. <paramref name="frames"/> gives each clip plan its frames when it is
    /// about to be sent (never the series' moments stage).</summary>
    public async Task<ClipAutopilotResult> PlanAsync(ClipAutopilotRequest input, ILlmConnector connector, string model, IReadOnlyList<ILlmConnector>? lanes = null,
        Action<ClipAutopilotProgress>? progress = null, CancellationToken ct = default, ClipAutopilotFrameSource? frames = null)
    {
        lanes ??= [];
        if (!VoiceLabLlmChecks.IsValidModel(model) || lanes.Any(lane => lane.Id != connector.Id)) throw ClipAutopilotRequestBuilder.Invalid();
        var resources = new Resources(sharedRoot, data, await catalog.ResolveContextTokensAsync(connector, model, ct).ConfigureAwait(false));
        var reported = new ConcurrentDictionary<string, string>(StringComparer.Ordinal);
        void Report(Prepared item)
        {
            foreach (var notice in item.SkillNotices)
                if (reported.TryAdd(notice.Name, notice.Text)) progress?.Invoke(new ClipAutopilotProgress.SkillNotice(notice));
        }
        ClipAutopilotResult Completed(ClipAutopilotSeries series, IReadOnlyList<LlmResult> replies, string answeredModel) =>
            Result(series, replies, answeredModel, resources, reported.ToImmutableDictionary(StringComparer.Ordinal));
        var all = new[] { connector }.Concat(lanes.Take(MaxParallelPlans - 1)).ToArray();
        switch (input.Mode)
        {
            case ClipAutopilotMode.Clip:
            {
                var text = Prepare(input, resources, connector.Id);
                Report(text);
                progress?.Invoke(new ClipAutopilotProgress.Planning(0, 1));
                var prepared = await ShowingAsync(text, frames, 0, resources, ct).ConfigureAwait(false);
                var reply = await SendAsync(prepared, all[0], model, ct).ConfigureAwait(false);
                var plan = ClipAutopilotValidator.Plan(reply.Object, prepared.Context, out var failure)
                    ?? throw LlmErrors.Create(LlmErrorKind.InvalidOutput, "", model, LlmFeature.ClipAutopilot, detail: failure ?? "The plan has no words of the clip.");
                progress?.Invoke(new ClipAutopilotProgress.Checking(0));
                plan = await ListenThroughAsync(plan, prepared, all[0], model, resources, Report, ct).ConfigureAwait(false);
                progress?.Invoke(new ClipAutopilotProgress.Planned(0, 1));
                return Completed(new ClipAutopilotSeries([plan]), [reply], reply.Model);
            }
            case ClipAutopilotMode.Clips clips:
            {
                if (clips.Spans.Count == 0 || clips.Spans.Count > resources.Prompt.Limits.MaxClips ||
                    input.Moments.Count != 0 && input.Moments.Count != clips.Spans.Count) throw ClipAutopilotRequestBuilder.Invalid();
                // With Find Clips' moments each plan knows its rank and the other clips, as a series' second stage does.
                var briefs = input.Moments.Count == 0 ? null : Briefs(input.Moments);
                var items = clips.Spans.Select((span, index) => Prepare(input.ForClip(span), resources, connector.Id, briefs?[index])).ToArray();
                foreach (var item in items) Report(item);
                var outcome = await PlanAllAsync(items, all, model, resources, frames, progress, Report, ct).ConfigureAwait(false);
                // Told they are moments of one series, Find Clips' clips share one look (looks spec §9.2); spans alone are planned on their own.
                var series = ClipAutopilotValidator.Series(outcome.Plans, [], outcome.Failures, [], input.Moments.Count == 0 ? null : resources.Prompt.Library,
                    outcome.DimFaces);
                return Completed(series, outcome.Replies, outcome.Replies.FirstOrDefault()?.Model ?? model);
            }
            default:
            {
                var moments = input.Moments;
                IReadOnlyList<ClipAutopilotPlan.Repair> repairs = [];
                LlmResult? selection = null;
                IReadOnlyList<LlmResult> selectionReplies = [];
                if (moments.Count == 0)
                {
                    var prepared = Prepare(input, resources, connector.Id);
                    Report(prepared);
                    progress?.Invoke(new ClipAutopilotProgress.PickingMoments());
                    (selection, selectionReplies) = await SendMomentsAsync(prepared, all[0], model, ct).ConfigureAwait(false);
                    (moments, repairs) = ClipAutopilotValidator.Moments(selection.Object, prepared.Context);
                    progress?.Invoke(new ClipAutopilotProgress.Picked(moments));
                    if (moments.Count == 0) return Completed(new ClipAutopilotSeries([], [], repairs), selectionReplies, selection.Model);
                }
                if (moments.Count > resources.Prompt.Limits.MaxClips) throw ClipAutopilotRequestBuilder.Invalid();
                var items = Briefs(moments).Select(brief => Prepare(input.ForClip(new(brief.Moment.StartWord, brief.Moment.EndWord)), resources, connector.Id, brief)).ToArray();
                foreach (var item in items) Report(item);
                var outcome = await PlanAllAsync(items, all, model, resources, frames, progress, Report, ct).ConfigureAwait(false);
                var series = ClipAutopilotValidator.Series(outcome.Plans, moments, outcome.Failures, repairs, resources.Prompt.Library, outcome.DimFaces);
                return Completed(series, [.. selectionReplies, .. outcome.Replies],
                    outcome.Replies.FirstOrDefault()?.Model ?? selection?.Model ?? model);
            }
        }
    }

    /// <summary>The same send with the clip's frames from <paramref name="source"/>: the summary and candidates in the instruction, the
    /// images on the request. Unchanged without a source, for a series' moments stage, or when the source has none.</summary>
    private async Task<Prepared> ShowingAsync(Prepared prepared, ClipAutopilotFrameSource? source, int clip, Resources resources, CancellationToken ct)
    {
        if (source is null || prepared.Input.IsSeries) return prepared;
        ct.ThrowIfCancellationRequested();
        var frames = await source(clip, prepared.Context.Scope, ct).ConfigureAwait(false);
        ct.ThrowIfCancellationRequested();
        return frames is null ? prepared : Prepare(prepared.Input, resources, prepared.Connector, prepared.Moment, frames);
    }

    /// <summary>One send, after the model's context check (ai.md §12.8). The frames count too: Anthropic's estimate per image, which
    /// only a connector that takes images is sent.</summary>
    private sealed record OutlinePrompt(int PromptVersion, string SchemaName, int MaxOutputTokens,
        string System, string Instruction, string MomentsPrefix, string MomentsSuffix, JsonObject Schema);

    private async Task<(OutlinePrompt Prompt, string Text)?> LoadOutlinePromptAsync(CancellationToken ct)
    {
        try
        {
            var text = await File.ReadAllTextAsync(Path.Combine(sharedRoot, "prompts", "clip-autopilot-outline.json"), ct).ConfigureAwait(false);
            if (JsonNode.Parse(text) is not JsonObject prompt ||
                prompt["promptVersion"] is not JsonValue version || !version.TryGetValue<int>(out var promptVersion) || promptVersion <= 0 ||
                prompt["maxOutputTokens"] is not JsonValue tokens || !tokens.TryGetValue<int>(out var maxOutputTokens) || maxOutputTokens <= 0 ||
                AiJson.String(prompt["schemaName"]) is not { } schemaName || AiJson.String(prompt["system"]) is not { } system ||
                AiJson.String(prompt["instruction"]) is not { } instruction || AiJson.String(prompt["momentsPrefix"]) is not { } momentsPrefix ||
                AiJson.String(prompt["momentsSuffix"]) is not { } momentsSuffix ||
                prompt["schema"] is not JsonObject schema || !ClipAutopilotPrompt.IsSchema(schema)) return null;
            return (new(promptVersion, schemaName, maxOutputTokens, system, instruction, momentsPrefix, momentsSuffix, schema), text);
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or JsonException) { return null; }
    }

    private async Task<(LlmResult Reply, IReadOnlyList<LlmResult> Replies)> SendMomentsAsync(Prepared prepared, ILlmConnector connector, string model, CancellationToken ct)
    {
        var context = prepared.Context;
        var seconds = prepared.Input.Mode is ClipAutopilotMode.Series { Range: null }
            ? prepared.Input.Transcript.DurationSeconds : context.Words[context.Scope.End].End - context.Words[context.Scope.Start].Start;
        var count = context.Scope.Indices.Count(context.IsListedWord);
        if ((seconds <= context.Prompt.OutlineSeconds && count <= context.Prompt.OutlineWords) ||
            await LoadOutlinePromptAsync(ct).ConfigureAwait(false) is not { } loaded)
        {
            var reply = await SendAsync(prepared, connector, model, ct).ConfigureAwait(false);
            return (reply, [reply]);
        }

        var (prompt, promptText) = loaded;
        var block = ClipAutopilotRequestBuilder.TranscriptBlock(context.Words, context.Scope.Indices.Where(context.IsListed).ToArray(),
            context.Corrections, context.Pauses.Where(pause => !context.CutPauseIds.Contains(pause.Id)).ToArray(), context.Prompt)
            + prepared.Input.NotesBlock(new(context.Scope.Start, context.Scope.End)) + prepared.DiscoveryTaste;
        static string Hash(string text) => Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(text)));
        var key = Hash($"{prompt.PromptVersion}\n{Hash(promptText)}\n{prepared.Request.Language}\n{block}");
        var schema = prompt.Schema;
        var cache = data?.Cache ?? (TestProcess.IsRunning && string.IsNullOrEmpty(Environment.GetEnvironmentVariable("VOXCLIP_DATA_DIR"))
            ? Path.GetDirectoryName(TestProcess.Logs)! : DataLocations.Resolve().Cache);
        var file = Path.Combine(cache, "AutopilotOutlines", key + ".json");
        JsonObject? outline = null;
        try
        {
            var value = JsonNode.Parse(await File.ReadAllTextAsync(file, ct).ConfigureAwait(false));
            outline = LlmOutput.Validate(new RawCompletion(null, value, model, new StopKind.Complete(), null, null), schema).Object;
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or JsonException) { }

        var replies = new List<LlmResult>();
        var rejected = new List<LlmUsage>();
        if (outline is null)
        {
            var first = prepared with { Request = prepared.Request with
            {
                System = prompt.System, CachedBlock = block, Instruction = prompt.Instruction,
                SchemaName = prompt.SchemaName, Schema = schema, MaxOutputTokens = catalog.Cap(connector.Id, prompt.MaxOutputTokens),
                Tag = "clip-autopilot-outline"
            } };
            try
            {
                var reply = await SendAsync(first, connector, model, ct, rejectedUsage: rejected.Add).ConfigureAwait(false);
                replies.Add(reply);
                outline = reply.Object;
                try { await AtomicFile.WriteAsync(file, outline.ToJsonString(), ct).ConfigureAwait(false); }
                catch (Exception exception) when (exception is IOException or UnauthorizedAccessException) { }
            }
            catch (LlmException exception) when (exception.Error.Kind is LlmErrorKind.InvalidOutput or LlmErrorKind.Truncated
                or LlmErrorKind.Refused or LlmErrorKind.Timeout or LlmErrorKind.RateLimited or LlmErrorKind.ContextTooLong)
            {
                ct.ThrowIfCancellationRequested();
            }
        }

        var outlinedRequest = outline is null ? null : prepared.Request with
        {
            Instruction = prepared.Request.Instruction + "\n\n" + prompt.MomentsPrefix + outline.ToJsonString() + prompt.MomentsSuffix
        };
        var selection = await SendAsync(prepared, connector, model, ct, outlinedRequest).ConfigureAwait(false);
        if (selection.Usage is { } usage) rejected.Add(usage);
        selection = selection with { Usage = SumUsage(rejected) };
        replies.Add(selection);
        return (selection, replies);
    }

    private async Task<LlmResult> SendAsync(Prepared prepared, ILlmConnector connector, string model, CancellationToken ct,
        LlmRequest? withOutline = null, Action<LlmUsage>? rejectedUsage = null)
    {
        static bool FitsByteLimit(LlmRequest request) => Encoding.UTF8.GetByteCount(request.System + request.CachedBlock + request.Instruction) <= 400_000;
        var request = prepared.Request;
        if (!FitsByteLimit(request))
            throw LlmErrors.Create(LlmErrorKind.ContextTooLong, "", model, LlmFeature.ClipAutopilot);
        var context = await catalog.ResolveContextTokensAsync(connector, model, ct).ConfigureAwait(false);
        var safety = catalog.Data["policy"]!["tokenEstimate"]!["contextSafetyFactor"]!.GetValue<double>();
        var images = connector.SupportsImages ? request.Images.Sum(image => image.EstimatedTokens) : 0;
        bool Fits(LlmRequest candidate) => VoiceLabLlmChecks.ContextFits(context, VoiceLabLlmChecks.RequiredTokens(catalog, candidate) + images, safety);
        async Task<LlmResult> RunAsync(LlmRequest candidate)
        {
            ct.ThrowIfCancellationRequested();
            var reply = await runner.RunCoreAsync(candidate, connector, model, ct, rejectedUsage: rejectedUsage).ConfigureAwait(false);
            ct.ThrowIfCancellationRequested();
            return reply;
        }
        if (withOutline is not null && FitsByteLimit(withOutline) && Fits(withOutline))
        {
            try { return await RunAsync(withOutline).ConfigureAwait(false); }
            catch (LlmException exception) when (exception.Error.Kind == LlmErrorKind.ContextTooLong) { ct.ThrowIfCancellationRequested(); }
        }
        if (!Fits(request)) throw LlmErrors.Create(LlmErrorKind.ContextTooLong, "", model, LlmFeature.ClipAutopilot);
        return await RunAsync(request).ConfigureAwait(false);
    }

    /// <summary>The clip plans of <paramref name="items"/>, each lane sending one at a time, in item order as lanes free up.</summary>
    private async Task<(ClipAutopilotPlan?[] Plans, IReadOnlyList<LlmResult> Replies, IReadOnlyDictionary<int, string> Failures, IReadOnlySet<int> DimFaces)> PlanAllAsync(
        IReadOnlyList<Prepared> items, IReadOnlyList<ILlmConnector> lanes, string model, Resources resources, ClipAutopilotFrameSource? frames,
        Action<ClipAutopilotProgress>? progress, Action<Prepared> report, CancellationToken ct)
    {
        var plans = new ClipAutopilotPlan?[items.Count];
        var replies = new LlmResult?[items.Count];
        var failures = new Dictionary<int, string>();
        var dimFaces = new HashSet<int>();
        Exception? firstError = null;
        var gate = new object();
        var next = -1;
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(ct);
        var cancelled = false;
        void Report(ClipAutopilotProgress value)
        {
            lock (gate) if (!cancelled) progress?.Invoke(value);
        }
        async Task Lane(ILlmConnector connector)
        {
            while (true)
            {
                int item;
                lock (gate)
                {
                    if (cancelled || next + 1 >= items.Count) return;
                    item = ++next;
                    progress?.Invoke(new ClipAutopilotProgress.Planning(item, items.Count));
                }
                try
                {
                    var shown = await ShowingAsync(items[item], frames, item, resources, linked.Token).ConfigureAwait(false);
                    var reply = await SendSeriesPlanAsync(shown, connector, model, item, items.Count, Report, linked.Token).ConfigureAwait(false);
                    Report(new ClipAutopilotProgress.Checking(item));
                    var plan = ClipAutopilotValidator.Plan(reply.Object, shown.Context, out var failure);
                    if (plan is not null)
                        plan = await ListenThroughAsync(plan, shown, connector, model, resources, report, linked.Token).ConfigureAwait(false);
                    var dimFace = ClipAutopilotValidator.DimFace(shown.Context);
                    if (plan is not null && dimFace) plan = plan with { HasDimFace = true };
                    lock (gate)
                    {
                        if (cancelled) return;
                        replies[item] = reply;
                        plans[item] = plan;
                        if (dimFace) dimFaces.Add(item);
                        if (plan is null) failures[item] = failure ?? "the plan has no words of the clip";
                        if (plan is not null) progress?.Invoke(new ClipAutopilotProgress.Ready(item, items.Count, plan));
                        progress?.Invoke(plan is null ? new ClipAutopilotProgress.Failed(item, items.Count) : new ClipAutopilotProgress.Planned(item, items.Count));
                    }
                }
                catch (Exception error) when (error is OperationCanceledException || error is LlmException { Error.Kind: LlmErrorKind.Cancelled } || ct.IsCancellationRequested)
                {
                    lock (gate) cancelled = true;
                    await linked.CancelAsync().ConfigureAwait(false);
                    return;
                }
                // Any other failure fails its clip only, as on the Mac; the others go on.
                catch (Exception error) when (error is not OutOfMemoryException)
                {
                    lock (gate)
                    {
                        failures[item] = "the plan failed: " + (error is LlmException llm ? llm.Error.Kind.ToString() : "error");
                        firstError ??= error;
                        progress?.Invoke(new ClipAutopilotProgress.Failed(item, items.Count));
                    }
                }
            }
        }
        await Task.WhenAll(lanes.Select(Lane)).ConfigureAwait(false);
        if (cancelled) throw LlmErrors.Create(LlmErrorKind.Cancelled, "");
        if (plans.All(plan => plan is null) && firstError is not null) throw firstError;
        return (plans, replies.OfType<LlmResult>().ToArray(), failures, dimFaces);
    }

    private async Task<ClipAutopilotPlan> ListenThroughAsync(ClipAutopilotPlan plan, Prepared prepared, ILlmConnector connector,
        string model, Resources resources, Action<Prepared> report, CancellationToken ct)
    {
        if (resources.ListenThrough is not { } check) return plan with { ListenThrough = ClipListenThrough.Unavailable };
        IReadOnlyList<string> Heard(ClipAutopilotPlan candidate, ClipAutopilotContext source)
        {
            var context = source.Correcting(candidate.Corrections);
            return ClipListenThrough.HeardParts(candidate.Parts.Select(part => (part.StartWord, part.EndWord)), context.Words,
                index => !context.IsListed(index) || (!context.Words[index].IsUnclearSpeech &&
                    candidate.Cuts.Any(cut => cut.StartWord <= index && index <= cut.EndWord)), context.Text, prepared.Input.VoiceSegments);
        }
        Task<ClipListenThroughVerdict?> Verdict(IReadOnlyList<string> parts, ClipAutopilotPlan candidate) => check.CheckAsync(parts, LlmFeature.ClipAutopilot,
            runner, connector, model, prepared.Request.Timeout, prepared.Request.Language, ct, prepared.Input.NotesBlock(candidate.Span));

        var playback = Heard(plan, prepared.Context);
        plan = plan with { ListenThrough = await Verdict(playback, plan).ConfigureAwait(false) };
        if (plan.ListenThrough is not { HasProblems: true } failure || ClipListenThrough.Skipped(connector) is not null) return plan;
        try
        {
            var scope = prepared.Context.Scope;
            var edge = check.RepairContextWords;
            var input = prepared.Input.ForClip(new(Math.Max(0, scope.Start - edge), Math.Min(prepared.Context.Words.Count - 1, scope.End + edge)))
                with { SelectedParts = null };
            var repair = Prepare(input, resources, connector.Id, frames: prepared.Context.Frames, mayChooseShape: true);
            report(repair);
            var context = repair.Context with { MayChooseShape = true };
            var schema = repair.Request.Schema;
            schema["properties"]!["kind"] = context.Prompt.MomentsSchema["properties"]!["clips"]!["items"]!["properties"]!["kind"]!.DeepClone();
            schema["required"]!.AsArray().Add((JsonNode?)JsonValue.Create("kind"));
            var request = repair.Request with { Instruction = repair.Request.Instruction + check.Feedback(playback, failure) };
            var reply = await runner.RunAsync(request, connector, model, ct).ConfigureAwait(false);
            if (ClipAutopilotValidator.Plan(reply.Object, context, out _) is not { } revised) return plan;
            var result = await Verdict(Heard(revised, context), revised).ConfigureAwait(false);
            return result is not { NotChecked: null } ? plan : revised with { ListenThrough = result };
        }
        catch (LlmException error) when (error.Error.Kind != LlmErrorKind.Cancelled && !ct.IsCancellationRequested) { return plan; }
    }

    private async Task<LlmResult> SendSeriesPlanAsync(Prepared prepared, ILlmConnector connector, string model, int clip, int total,
        Action<ClipAutopilotProgress> progress, CancellationToken ct)
    {
        if (connector.Id is ConnectorId.ClaudeCode or ConnectorId.Codex)
        {
            foreach (var seconds in ConnectorRetrySeconds)
            {
                try { return await SendAsync(prepared, connector, model, ct).ConfigureAwait(false); }
                catch (LlmException error) when (error.Error.Kind is LlmErrorKind.RateLimited or LlmErrorKind.Overloaded)
                {
                    ct.ThrowIfCancellationRequested();
                    progress(new ClipAutopilotProgress.WaitingForRateLimit(clip, seconds));
                    await WaitForSeriesRetry(TimeSpan.FromSeconds(seconds), ct).ConfigureAwait(false);
                    ct.ThrowIfCancellationRequested();
                    progress(new ClipAutopilotProgress.Planning(clip, total));
                }
            }
        }
        return await SendAsync(prepared, connector, model, ct).ConfigureAwait(false);
    }

    private static LlmUsage? SumUsage(IReadOnlyList<LlmUsage> usages)
    {
        if (usages.Count == 0) return null;
        long? Sum(Func<LlmUsage, long?> part)
        {
            var values = usages.Select(part).OfType<long>().ToArray();
            return values.Length == 0 ? null : values.Sum();
        }
        return new LlmUsage(Sum(item => item.Input), Sum(item => item.Output), Sum(item => item.CacheRead), Sum(item => item.CacheWrite));
    }

    private static ClipAutopilotResult Result(ClipAutopilotSeries series, IReadOnlyList<LlmResult> replies, string model, Resources resources,
        ImmutableDictionary<string, string> notices)
    {
        var usage = SumUsage(replies.Select(reply => reply.Usage).OfType<LlmUsage>().ToArray());
        return new(series, model, replies.Any(reply => reply.UsedFallback), replies.Sum(reply => reply.DroppedItems), usage,
            resources.Prompt.PromptVersion, resources.Prompt.Sha256) { SkillNotices = notices };
    }

    /// <summary>The second stage's briefs: each moment's rank, the caption styles of the others and the others themselves.</summary>
    private static IReadOnlyList<ClipAutopilotMomentBrief> Briefs(IReadOnlyList<ClipAutopilotMoment> moments) =>
        moments.Select((moment, index) =>
        {
            var others = moments.Where((_, other) => other != index).ToArray();
            return new ClipAutopilotMomentBrief(index + 1, moments.Count, moment, others.Select(item => item.CaptionStyle).Where(style => style.Length > 0).ToArray(), others);
        }).ToArray();

    private static string TimeoutKind(ConnectorId id) => id switch
    {
        ConnectorId.ClaudeCode or ConnectorId.Codex => "cli", ConnectorId.Ollama or ConnectorId.LmStudio => "localServer",
        ConnectorId.AppleFoundation => "appleFoundation", _ => "cloud"
    };

    private Prepared Prepare(ClipAutopilotRequest input, Resources resources, ConnectorId connector, ClipAutopilotMomentBrief? moment = null, ClipAutopilotFrames? frames = null, bool mayChooseShape = false)
    {
        var prompt = resources.Prompt;
        var pauses = EditingAlgorithms.DetectPauses(input.Transcript.Words, input.Edits.PauseThresholdSeconds);
        var shown = input.IsSeries ? null : frames;
        var rendered = ClipAutopilotRequestBuilder.Render(input, prompt, resources.Styles, resources.Fonts, pauses, moment, shown);
        var moments = input.IsSeries;
        var takes = moments && input.Recordings?.CanCompare == true && prompt.TakesSystem.Length > 0;
        var system = moments ? prompt.MomentsSystem + (takes ? "\n\n" + prompt.TakesSystem : "") : prompt.System;
        var offered = moments ? [] : input.FootageSources.Where(source => source.Video is not null).Take(32).ToArray();
        List<string> runs = (moment?.Moment.Kind ?? input.SelectedKind) switch
        {
            "story" => [input.DiscoveryRun],
            var kind when string.Equals(kind, nameof(StoryClipKind.Showreel), StringComparison.OrdinalIgnoreCase) => [SkillLibrary.ShowreelShape],
            "stretch" => [SkillLibrary.SingleStretchShape],
            _ => moments || mayChooseShape ? [input.DiscoveryRun, SkillLibrary.SingleStretchShape, SkillLibrary.ShowreelShape] : [SkillLibrary.SingleStretchShape]
        };
        if (input.DiscoveryRun == SkillLibrary.ClaudeMode && !runs.Contains(SkillLibrary.ClaudeMode)) runs.Add(SkillLibrary.ClaudeMode);
        if (!moments)
        {
            runs.AddRange([SkillLibrary.MakeItPostable, SkillLibrary.LookChoices]);
            if (offered.Length > 0) runs.Add(SkillLibrary.BRollChoices);
        }
        var bindings = runs.Select(run => (Run: run, Binding: resources.Skills.Bind(run,
            run == input.DiscoveryRun ? input.DiscoverySkill : run == SkillLibrary.MakeItPostable ? input.PostSkill : null,
            resources.ModelContext, catalog.Estimate))).ToArray();
        var discovery = bindings.FirstOrDefault(pair => pair.Run == input.DiscoveryRun).Binding?.Skill;
        var notices = bindings.Select(pair => pair.Binding?.Fallback).OfType<SkillLibrary.FallbackNotice>().ToArray();
        var taste = string.Concat(bindings.Select(pair => pair.Binding?.Skill).OfType<ResolvedSkill>()
            .DistinctBy(skill => skill.Name, StringComparer.Ordinal).Select(skill => "\n\n" + skill.TasteBlock()));
        var block = rendered.CachedBlock + (takes ? "\n\n" + input.Recordings!.Block("words", range => range, new(rendered.Scope.Start, rendered.Scope.End)) : "")
            + input.NotesBlock(new(rendered.Scope.Start, rendered.Scope.End)) + taste;
        var tracks = new SortedDictionary<string, string>(StringComparer.Ordinal);
        if (!moments)
            foreach (var track in input.MusicTracks.OrderBy(item => item.Key, StringComparer.Ordinal).Take(32))
                tracks[track.Key] = string.Concat(track.Value.EnumerateRunes().Take(150));
        var instruction = rendered.Instruction;
        if (offered.Length > 0)
        {
            var inventory = offered.Select(source =>
            {
                var label = Path.GetFileNameWithoutExtension(source.AbsolutePath);
                if (source.RecordingHash is { } hash && label.EndsWith("--" + hash, StringComparison.Ordinal)) label = label[..^(hash.Length + 2)];
                return (JsonNode)new JsonObject { ["sourceKey"] = source.FootageKey, ["label"] = string.Concat(label.EnumerateRunes().Take(150)),
                    ["seconds"] = source.DurationSeconds, ["description"] = string.Concat((input.FootageDescriptions.GetValueOrDefault(source.FootageKey) ?? "").EnumerateRunes().Take(500)) };
            });
            instruction += "\n\nOffered recordings (metadata only):\n" + new JsonArray(inventory.ToArray()).ToJsonString();
        }
        if (tracks.Count > 0) instruction += "\n\nSaved music tracks by id:\n" + new JsonObject(tracks.Select(track =>
            new KeyValuePair<string, JsonNode?>(track.Key, JsonValue.Create(track.Value)))).ToJsonString();
        if (System.Text.Encoding.UTF8.GetByteCount(system + block + instruction) > 400_000)
            throw LlmErrors.Create(LlmErrorKind.ContextTooLong, "", "", LlmFeature.ClipAutopilot);
        var output = catalog.Cap(connector, moments ? prompt.MomentsOutputTokens : prompt.ClipOutputTokens);
        var timeout = catalog.Timeout(TimeoutKind(connector));
        if (timeout < prompt.MinimumTimeout) timeout = prompt.MinimumTimeout;
        var schema = (moments ? prompt.MomentsSchema : prompt.Schema).DeepClone().AsObject();
        if (takes) schema["properties"]!["clips"]!["items"]!["properties"]!["parts"]!["items"]!["properties"]!["takeReason"] = prompt.TakesReason!.DeepClone();
        var request = new LlmRequest(LlmFeature.ClipAutopilot, system, block, instruction,
            moments ? prompt.MomentsSchemaName : prompt.SchemaName, schema, output,
            moments ? MomentsEffort : PlanEffort, timeout, input.Language ?? input.Transcript.Language,
            moments ? "clip-autopilot-moments" : moment is null ? "clip-autopilot" : "clip-autopilot-series-clip") { Images = shown?.Images ?? [] };
        var context = new ClipAutopilotContext(input.Transcript.Words, input.Edits.Corrections, input.Edits.CutWordIds.ToHashSet(StringComparer.Ordinal),
            pauses, input.Edits.CutPauseIds.ToHashSet(StringComparer.Ordinal), input.Edits.PauseKeepSeconds, rendered.Scope,
            resources.Styles.Select(style => style.Id).ToHashSet(StringComparer.Ordinal), resources.Fonts, input.CaptionPreference, prompt, moments ? null : input.Tone, shown)
        {
            OfferedParts = moments ? null : moment?.Moment.Parts ?? input.SelectedParts ?? [new(rendered.Scope.Start, rendered.Scope.End)],
            KeepsOfferedShape = moment?.Moment.OrderedParts is null,
            Kind = moment?.Moment.Kind ?? input.SelectedKind, MissingFromTake = moment?.Moment.MissingFromTake,
            Recordings = input.Recordings,
            PacingKeepIds = input.PacingKeepIds,
            FootageSources = offered.GroupBy(source => source.FootageKey, StringComparer.Ordinal).ToDictionary(group => group.Key, group => group.First().DurationSeconds, StringComparer.Ordinal),
            MusicTrackIds = tracks.Keys.ToHashSet(StringComparer.Ordinal)
        };
        return new(request, context, input, connector, moment, discovery is null ? "" : "\n\n" + discovery.TasteBlock(), notices);
    }
}

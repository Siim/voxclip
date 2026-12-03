using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Project;
using VoxClip.Media.Audio;
using VoxClip.Media.Frames;

namespace VoxClip.Cli;

internal sealed class HarnessProject
{
    private static readonly StringComparison PathComparison = OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
    private readonly string path;
    private readonly string id;

    private HarnessProject(string path, string id) { this.path = path; this.id = id; }

    internal static async Task<HarnessProject> OpenAsync(string path, CancellationToken ct)
    {
        path = HarnessInbox.CanonicalLocalPath(path, allowLinks: true);
        return new(path, (await ReadAsync(path, ct).ConfigureAwait(false)).Id);
    }

    internal async Task<HarnessResult> CallAsync(HarnessTool tool, JsonElement arguments, CancellationToken ct)
    {
        var project = await ReadAsync(path, ct).ConfigureAwait(false);
        if (project.Id != id) throw new HarnessException("The selected project changed. Restart the connection.");
        if (tool == HarnessTool.ProposeTimeline && arguments.ValueKind == JsonValueKind.Object && arguments.TryGetProperty("revises", out _))
            throw new HarnessException("Revising is only for the in-app chat.");
        var result = await HarnessTools.Call(tool, arguments, project, null, path, decodeFrames: HarnessFrameDecoder.Decode, chat: false, ct: ct).ConfigureAwait(false);
        if (result.Proposal is { } proposal) await StageAsync(proposal, ct).ConfigureAwait(false);
        return result;
    }

    internal static async Task<(JsonArray Applied, JsonArray Refusals)> ApplyAsync(string path, JsonElement arguments, CancellationToken ct)
    {
        path = HarnessInbox.CanonicalLocalPath(path, allowLinks: true);
        var original = await ReadJsonAsync(path, ct).ConfigureAwait(false);
        var project = ProjectSerialization.Deserialize(original);
        var store = new ProjectStore();
        var timelines = HarnessTimeline.ReadSeries(arguments);
        var shared = SharedResources.ResolveRoot();
        var cache = DataLocations.Resolve().Cache;
        var applied = new JsonArray();
        var refusals = new JsonArray();
        for (var index = 0; index < timelines.Count; index++)
        {
            ct.ThrowIfCancellationRequested();
            var timeline = timelines[index];
            try
            {
                var proposal = new HarnessProposal(timeline, project);
                var transcript = timeline.RecordingKey is { } key ? HarnessRecording.CachedTranscript(key, cache) : null;
                var review = proposal.Review(project, shared, recordingTranscript: transcript);
                var clipId = proposal.ClipIdAt(0);
                foreach (var operation in review.Pending)
                {
                    const string priced = "Priced actions require approval in VoxClip.";
                    const string inApp = "Only VoxClip can prepare this action.";
                    var (kind, reason) = operation.Action switch
                    {
                        ClipAutopilotAction.Music => ("generateMusic", priced),
                        ClipAutopilotAction.Rewrite => ("rewrite", priced),
                        ClipAutopilotAction.Asset { Kind: "illustration" } => ("generateIllustration", priced),
                        ClipAutopilotAction.Asset => ("findSound", inApp),
                        _ => (DecisionName(operation), inApp)
                    };
                    refusals.Add(Refusal(reason, index, kind));
                }
                if (ReferenceEquals(review.Project, project))
                {
                    if (review.Pending.Count == 0) refusals.Add(Refusal("The timeline doesn't change the project.", index));
                    continue;
                }
                var next = review.Project;
                if (timeline.RecordingKey is { } recordingKey && transcript is not null && next.Media.SpokenSources is { } spokenSources)
                {
                    var matched = await RecordingLevelMatch.MatchOnAddAsync(project, new(recordingKey, transcript), store, path, ct).ConfigureAwait(false);
                    ct.ThrowIfCancellationRequested();
                    if (matched.GainDb is { } gain)
                        next = next with { Media = next.Media with { SpokenSources = spokenSources.Select(source =>
                            source.SourceKey == recordingKey ? source with { GainDb = gain } : source).ToArray() } };
                }
                var changes = review.Operations.Where(operation => !review.Pending.Contains(operation)).Select(DecisionName).ToHashSet(StringComparer.Ordinal);
                if (timeline.RecordingKey is not null) changes.Add("useRecording");
                if (timeline.TimelineEditCount > (timeline.RecordingKey is null ? 0 : 1)) changes.Add("timeline");
                applied.Add(new JsonObject { ["timelineIndex"] = index, ["clipId"] = clipId,
                    ["changes"] = new JsonArray(changes.Order(StringComparer.Ordinal).Select(change => (JsonNode?)JsonValue.Create(change)).ToArray()) });
                project = next;
            }
            catch (Exception exception) when (exception is not OperationCanceledException)
            {
                refusals.Add(Refusal(exception.Message, index));
            }
        }
        if (applied.Count != 0)
        {
            if (await ReadJsonAsync(path, ct).ConfigureAwait(false) != original)
                throw new HarnessException("The project changed. Ask for a new timeline proposal.");
            await store.SaveAsync(project, path, ct).ConfigureAwait(false);
        }
        return (applied, refusals);
    }

    internal static JsonObject Refusal(string reason, int? index = null, string? kind = null)
    {
        var fields = new JsonObject { ["reason"] = CliApplication.RedactDiagnostic(reason) };
        if (index is { } position) fields["timelineIndex"] = position;
        if (kind is not null) fields["kind"] = kind;
        return fields;
    }

    private static string DecisionName(ClipAutopilotOperation operation) => JsonNamingPolicy.CamelCase.ConvertName(operation.Decision.ToString());

    internal static async Task<JsonObject> NewAsync(string input, string output, bool force, CancellationToken ct)
    {
        var source = HarnessInbox.CanonicalLocalPath(input, allowLinks: true);
        output = Path.GetFullPath(output);
        if (!string.Equals(Path.GetExtension(output), ".voxclip", StringComparison.OrdinalIgnoreCase) ||
            string.Equals(output, source, PathComparison))
            throw new HarnessException("Choose a .voxclip output that is not the source video.");
        const string exists = "The --out file already exists. Use --force to replace it.";
        var file = new FileInfo(output);
        if (file.Exists || file.LinkTarget is not null || Directory.Exists(output))
        {
            if (!force) throw new HarnessException(exists);
            if ((file.Attributes & (FileAttributes.Directory | FileAttributes.Device | FileAttributes.ReparsePoint)) != 0)
                throw new HarnessException("Choose a regular file for --out.");
            if (string.Equals(HarnessInbox.CanonicalLocalPath(output, allowLinks: true), source, PathComparison))
                throw new HarnessException("Choose a .voxclip output that is not the source video.");
        }
        var store = new ProjectStore();
        var key = await store.ComputeContentKeyAsync(source, null, ct).ConfigureAwait(false);
        var transcript = RecordingTranscriptCache.Read(key, DataLocations.Resolve().Cache) ??
            throw new HarnessException("No transcript for this video yet: transcribe it first with voxclip-cli transcribe --open VIDEO --out PROJECT.voxclip.");
        var media = await CliOperations.ProbeInputAsync(source, ct).ConfigureAwait(false);
        if (media.Video is null) throw new HarnessException("Choose a video for --open.");
        var project = CliOperations.NewProject(media, transcript, key);
        try { await store.SaveAsync(project, output, ct, overwrite: force).ConfigureAwait(false); }
        catch (IOException) when (!force && (File.Exists(output) || Directory.Exists(output) || new FileInfo(output).LinkTarget is not null))
        { throw new HarnessException(exists); }
        return new JsonObject { ["output"] = output, ["words"] = transcript.Words.Count };
    }

    private static async Task<Project> ReadAsync(string path, CancellationToken ct) =>
        ProjectSerialization.Deserialize(await ReadJsonAsync(path, ct).ConfigureAwait(false));

    private static async Task<string> ReadJsonAsync(string path, CancellationToken ct)
    {
        if (!string.Equals(Path.GetExtension(path), ".voxclip", StringComparison.OrdinalIgnoreCase) ||
            !string.Equals(path, HarnessInbox.CanonicalLocalPath(path, allowLinks: false), PathComparison) ||
            (File.GetAttributes(path) & (FileAttributes.Directory | FileAttributes.Device)) != 0)
            throw new HarnessException("Choose a saved .voxclip project file.");
        return await File.ReadAllTextAsync(path, new UTF8Encoding(false, true), ct).ConfigureAwait(false);
    }

    private async Task StageAsync(JsonObject proposal, CancellationToken ct)
    {
        var destination = path + ".proposal.json";
        var bytes = JsonSerializer.SerializeToUtf8Bytes(proposal, HarnessCommands.JsonOptions);
        if (bytes.Length > HarnessProposal.MaximumBytes) throw new HarnessException("This timeline proposal is too large.");
        var temporary = Path.Join(Path.GetDirectoryName(path), $".voxclip-proposal-{Guid.NewGuid():N}");
        var options = new FileStreamOptions { Access = FileAccess.Write, Mode = FileMode.CreateNew, Options = FileOptions.Asynchronous };
        if (!OperatingSystem.IsWindows()) options.UnixCreateMode = UnixFileMode.UserRead | UnixFileMode.UserWrite;
        var stream = new FileStream(temporary, options);
        try
        {
            await using (stream.ConfigureAwait(false)) await stream.WriteAsync(bytes, ct).ConfigureAwait(false);
            ct.ThrowIfCancellationRequested();
            if (OperatingSystem.IsWindows()) File.Move(temporary, destination, overwrite: false);
            else if (Link(temporary, destination) != 0)
                throw new IOException("Can't publish the proposal next to the project.");
        }
        catch (IOException) when (Path.Exists(destination))
        {
            throw new HarnessException("Review the pending timeline in VoxClip before sending another.");
        }
        finally { File.Delete(temporary); }
    }

    [DllImport("libc", EntryPoint = "link")]
    private static extern int Link([MarshalAs(UnmanagedType.LPUTF8Str)] string source, [MarshalAs(UnmanagedType.LPUTF8Str)] string destination);
}

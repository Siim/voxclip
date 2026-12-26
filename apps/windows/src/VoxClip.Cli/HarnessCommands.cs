using System.CommandLine;
using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Services.Project;

namespace VoxClip.Cli;

internal static class HarnessCommands
{
    internal static JsonSerializerOptions JsonOptions => JsonSerializerOptions.Web;

    internal static bool IsHarness(string command) => command is "mcp" or "transcript" or "clips" or "takes" or "decisions" or "frames" or "propose-timeline" or "apply-timeline" or "new";

    internal static void Register(Command root)
    {
        var project = new Option<string>("--project") { Required = true, Description = "Path to one saved .voxclip project." };
        var offset = new Option<long>("--offset") { Description = "Zero-based transcript index." };
        var limit = new Option<int>("--limit") { Description = "Items per page, 1–500 (default 200).", DefaultValueFactory = _ => 200 };
        var recording = new Option<string?>("--recording-key") { Description = "Preview a cached local companion transcript." };
        var clip = new Option<string>("--clip") { Required = true, Description = "Clip id from clips." };
        var times = new Option<string[]>("--time") { Required = true, Description = "Source seconds. Repeat up to four times." };
        var picture = new Option<string?>("--picture") { Description = "source (the default): the recording as filmed. finished: the clip's finished frames." };
        var framesClip = new Option<string?>("--clip") { Description = "With --picture finished, the clip to draw; it may be left out for a proposal of one clip." };
        var proposal = new Option<string?>("--proposal") { Description = "With --picture finished, the staged proposal's id, drawn before anyone keeps it." };

        Add("mcp", "Serve local tools over stdio for one saved .voxclip project.", null, null);
        Add("transcript", "Read a page of a project's timed transcript as JSON.", HarnessTool.ReadTranscript,
            (result, _) => result.GetValue(recording) is { } key
                ? Arguments(new { offset = result.GetValue(offset), limit = result.GetValue(limit), recordingKey = key })
                : Arguments(new { offset = result.GetValue(offset), limit = result.GetValue(limit) }), offset, limit, recording);
        Add("clips", "List a project's clips as JSON.", HarnessTool.ReadClips, (_, _) => Arguments(new { }));
        Add("takes", "Read matched takes across recordings as JSON.", HarnessTool.ReadTakes, (_, _) => Arguments(new { }));
        Add("decisions", "Read a clip's saved decisions as JSON.", HarnessTool.ReadDecisions,
            (result, _) => Arguments(new { clipId = result.GetValue(clip) }), clip);
        Add("frames", "Read local JPEG frames at project times as JSON: source thumbnails, or a clip's finished picture.", HarnessTool.ReadFrames,
            (result, _) =>
            {
                var fields = new JsonObject { ["times"] = new JsonArray([.. result.GetValue(times)!.Select(text => JsonValue.Create(SourceTime(text)))]) };
                if (result.GetValue(picture) is { } choice) fields["picture"] = choice;
                if (result.GetValue(framesClip) is { } clipId) fields["clipId"] = clipId;
                if (result.GetValue(proposal) is { } id) fields["proposal"] = id;
                return Arguments(fields);
            }, times, picture, framesClip, proposal);
        Add("propose-timeline", "Read a JSON timeline on stdin and stage it for review in VoxClip.", HarnessTool.ProposeTimeline,
            (_, ct) => ReadTimelineAsync(ct));

        var apply = new Command("apply-timeline", "Read a JSON timeline on stdin and apply it to a closed project without spending.");
        apply.Options.Add(project);
        root.Subcommands.Add(apply);
        apply.SetAction(async (result, ct) =>
        {
            (JsonArray Applied, JsonArray Refusals) report;
            try
            {
                var input = await ReadTimelineAsync(ct).ConfigureAwait(false);
                report = await HarnessProject.ApplyAsync(result.GetValue(project)!, input, ct).ConfigureAwait(false);
            }
            catch (Exception exception) when (exception is not OperationCanceledException)
            { report = (new JsonArray(), new JsonArray(HarnessProject.Refusal(exception.Message))); }
            await WriteAsync(new { applied = report.Applied, refusals = report.Refusals }, ct).ConfigureAwait(false);
            return report.Applied.Count == 0 ? 3 : 0;
        });

        var open = new Option<string>("--open") { Required = true, Description = "Source video." };
        var output = new Option<string>("--out") { Required = true, Description = "Destination .voxclip project." };
        var force = new Option<bool>("--force") { Description = "Replace an existing project file." };
        var create = new Command("new", "Save a project from a video and its cached transcript.");
        create.Options.Add(open);
        create.Options.Add(output);
        create.Options.Add(force);
        root.Subcommands.Add(create);
        create.SetAction(async (result, ct) =>
        {
            try
            {
                var reply = await HarnessProject.NewAsync(result.GetValue(open)!, result.GetValue(output)!, result.GetValue(force), ct).ConfigureAwait(false);
                await WriteAsync(reply, ct).ConfigureAwait(false);
                return 0;
            }
            catch (Exception exception) when (exception is not OperationCanceledException)
            {
                await Console.Error.WriteLineAsync(CliApplication.RedactDiagnostic(exception.Message)).ConfigureAwait(false);
                return 3;
            }
        });

        void Add(string name, string description, HarnessTool? tool,
            Func<ParseResult, CancellationToken, Task<JsonElement>>? arguments, params Option[] options)
        {
            var command = new Command(name, description);
            command.Options.Add(project);
            foreach (var option in options) command.Options.Add(option);
            root.Subcommands.Add(command);
            command.SetAction(async (result, ct) =>
            {
                var scope = await HarnessProject.OpenAsync(result.GetValue(project)!, ct).ConfigureAwait(false);
                if (tool is { } selected)
                {
                    var request = await arguments!(result, ct).ConfigureAwait(false);
                    var reply = await scope.CallAsync(selected, request, ct).ConfigureAwait(false);
                    await WriteAsync(reply.Frames is null ? reply.Fields : new { frames = reply.Frames }, ct).ConfigureAwait(false);
                }
                else await new HarnessSession(scope, SharedResources.ResolveRoot()).RunAsync(ct).ConfigureAwait(false);
                return 0;
            });
        }

        static Task<JsonElement> Arguments(object arguments) => Task.FromResult(JsonSerializer.SerializeToElement(arguments, JsonOptions));
        static double SourceTime(string text) => double.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out var time) && double.IsFinite(time)
            ? time : throw new HarnessException("Give one to four project times inside a recording.");
    }

    internal static async Task WriteAsync(object message, CancellationToken ct)
    {
        await Console.Out.WriteLineAsync(JsonSerializer.Serialize(message, JsonOptions).AsMemory(), ct).ConfigureAwait(false);
        await Console.Out.FlushAsync(ct).ConfigureAwait(false);
    }

    private static async Task<JsonElement> ReadTimelineAsync(CancellationToken ct)
    {
        using var input = Console.OpenStandardInput();
        var bytes = new byte[HarnessProposal.MaximumBytes + 1];
        var count = await input.ReadAtLeastAsync(bytes, bytes.Length, false, ct).ConfigureAwait(false);
        if (count > HarnessProposal.MaximumBytes) throw new HarnessException("This timeline proposal is too large.");
        try
        {
            using var document = JsonDocument.Parse(bytes.AsMemory(0, count));
            return document.RootElement.Clone();
        }
        catch (JsonException) { throw new HarnessException("Read a valid JSON timeline from stdin."); }
    }
}

internal sealed class HarnessSession(HarnessProject project, string sharedRoot)
{
    private static readonly Dictionary<string, HarnessTool> Tools = new(StringComparer.Ordinal)
    {
        ["read_transcript"] = HarnessTool.ReadTranscript, ["read_clips"] = HarnessTool.ReadClips,
        ["read_takes"] = HarnessTool.ReadTakes,
        ["read_decisions"] = HarnessTool.ReadDecisions, ["read_frames"] = HarnessTool.ReadFrames,
        ["propose_timeline"] = HarnessTool.ProposeTimeline
    };
    private readonly HarnessRpc rpc = new(Tools, new JsonArray([.. Tools.Select(tool => HarnessToolDefinition.Create(tool.Key, tool.Value, sharedRoot))]),
        "Read the saved VoxClip project. Only VoxClip can keep edits or run priced actions.", project.CallAsync);

    internal async Task RunAsync(CancellationToken ct)
    {
        using var input = Console.OpenStandardInput();
        var block = new byte[8192];
        var line = new byte[HarnessProposal.MaximumBytes];
        var written = 0;
        var discard = false;
        while (await input.ReadAsync(block, ct).ConfigureAwait(false) is > 0 and var read)
        {
            for (var start = 0; start < read;)
            {
                var newline = Array.IndexOf(block, (byte)'\n', start, read - start);
                var end = newline < 0 ? read : newline;
                if (!discard && end - start > line.Length - written)
                {
                    await HarnessCommands.WriteAsync(HarnessRpc.Error(null, -32700, "Message is too large."), ct).ConfigureAwait(false);
                    discard = true;
                }
                if (!discard)
                {
                    block.AsSpan(start, end - start).CopyTo(line.AsSpan(written));
                    written += end - start;
                }
                if (newline < 0) break;
                if (!discard && written > 0 && await rpc.ReceiveAsync(line.AsMemory(0, written), ct).ConfigureAwait(false) is { } reply)
                    await HarnessCommands.WriteAsync(reply, ct).ConfigureAwait(false);
                discard = false;
                written = 0;
                start = end + 1;
            }
        }
    }

}

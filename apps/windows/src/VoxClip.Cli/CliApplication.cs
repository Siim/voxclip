using System.CommandLine;
using System.CommandLine.Help;
using System.CommandLine.Parsing;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.Share;
namespace VoxClip.Cli;

internal static class CliApplication
{
    private static readonly Option<bool> Json = new("--json") { Description = "Print exactly one final JSON object.", Recursive = true };
    private static readonly Option<bool> Quiet = new("--quiet") { Description = "Suppress human progress on stderr.", Recursive = true };
    private static readonly Option<bool> RuntimeTerms = new("--runtime-terms") { Description = "Print the bundled Windows component terms and their SHA-256.", Recursive = true };
    private static readonly Option<string?> AcceptRuntimeTerms = new("--accept-runtime-terms") { Description = "Accept the displayed Windows component terms SHA-256 for this user.", Recursive = true };
    private static readonly Redactor BasicRedactor = new([], Environment.GetFolderPath(Environment.SpecialFolder.UserProfile));
    private static readonly Lazy<Redactor> DiagnosticRedactor = new(ServicesMergeAdapter.DiagnosticRedactor);
    internal static string Version => AppVersion.Current;

    internal static async Task<int> RunAsync(string[] args, CancellationToken ct, ExportInputReader? openExport = null, ExportPreparer? prepareExport = null,
        WindowsRuntimeAgreement? runtimeAgreement = null, Func<string, bool>? inputExists = null)
    {
        var root = BuildCommand(openExport, prepareExport, inputExists);
        var result = root.Parse(ExportArguments(args));
        if (result.Errors.Count > 0)
        {
            foreach (var error in result.Errors) Console.Error.WriteLine(BasicRedactor.Redact(error.Message));
            if (result.GetValue(Json)) WriteJson(new(false, CommandName(result), null,
                new("usageError", BasicRedactor.Redact(result.Errors[0].Message)), Version));
            return 2;
        }
        var runtimeAgreementWork = false;
        var normalWorkAuthorized = false;
        int FailRun(string code, string message, int exitCode) => Fail(result, code, message, exitCode,
            redactor: normalWorkAuthorized ? DiagnosticRedactor.Value : BasicRedactor);
        try
        {
            if (result.GetValue(RuntimeTerms) || result.GetValue(AcceptRuntimeTerms) is not null)
            {
                runtimeAgreementWork = true;
                var agreement = runtimeAgreement ?? WindowsRuntimeAgreement.ForCurrentUser();
                var terms = agreement.LoadTerms();
                if (result.GetValue(RuntimeTerms))
                {
                    if (result.GetValue(Json)) WriteJson(new(true, "runtime-terms", terms.Sha256 + "\n" + terms.DisplayText, null, Version));
                    else Console.Out.WriteLine(terms.DisplayText + "\n\nSHA-256: " + terms.Sha256);
                    return 0;
                }
                agreement.Accept(terms, result.GetValue(AcceptRuntimeTerms)!);
                if (result.GetValue(Json)) WriteJson(new(true, "accept-runtime-terms", terms.Sha256, null, Version));
                else Console.Out.WriteLine("Windows component terms accepted for this user (" + terms.Sha256 + ").");
                return 0;
            }
            var informationalAction = result.Action is HelpAction ||
                root.Options.OfType<VersionOption>().Any(option => result.GetResult(option) is not null) ||
                result.CommandResult.Command.Name == "version";
            if ((OperatingSystem.IsWindows() || runtimeAgreement is not null) && !informationalAction)
            {
                runtimeAgreementWork = true;
                var agreement = runtimeAgreement ?? WindowsRuntimeAgreement.ForCurrentUser();
                var terms = agreement.LoadTerms();
                if (!agreement.IsAccepted(terms))
                    return FailRun("runtimeTermsRequired",
                        "Review the Windows component terms with `voxclip-cli --runtime-terms`, then run `voxclip-cli --accept-runtime-terms <SHA-256>`.", 7);
            }
            runtimeAgreementWork = false;
            normalWorkAuthorized = !informationalAction && !HarnessCommands.IsHarness(result.CommandResult.Command.Name);
            // The App's launch check before any work: the shared root and its share-text rules.
            if (!informationalAction) SharePostText.Preflight();
            return await result.InvokeAsync(new InvocationConfiguration { EnableDefaultExceptionHandler = false, ProcessTerminationTimeout = null }, ct).ConfigureAwait(false);
        }
        catch (InvalidDataException exception) when (runtimeAgreementWork) { return FailRun("runtimeTermsUnavailable", exception.Message, 7); }
        catch (IOException) when (runtimeAgreementWork)
        { return FailRun("runtimeTermsUnavailable", "Could not read or save the Windows component terms. Check the installed files and user data permissions.", 7); }
        catch (UnauthorizedAccessException) when (runtimeAgreementWork)
        { return FailRun("runtimeTermsUnavailable", "Could not read or save the Windows component terms. Check the installed files and user data permissions.", 7); }
        catch (OperationCanceledException) { return FailRun("cancelled", string.Empty, 6); }
        catch (HarnessException exception) { return FailRun("projectUnreadable", exception.Message, 3); }
        catch (CliUsageException exception) { return FailRun("usageError", exception.Message, 2); }
        catch (CliInputException exception) { return FailRun(exception.Failure.WireCode, FailureMessage(exception.Failure), 3); }
        catch (Exception exception) when (AiMergeAdapter.IsGate(exception))
        {
            var gate = AiMergeAdapter.Gate(exception);
            return FailRun(gate.Code, gate.Message, gate.ExitCode);
        }
        catch (LlmException exception)
        {
            var mapped = new VoxClipException(exception.Error.Code, exception.Error.UserMessage);
            return FailRun(mapped.WireCode, mapped.Message, mapped.ExitCode);
        }
        catch (VoxClipException exception)
        {
            return FailRun(exception.WireCode, FailureMessage(exception), exception.ExitCode);
        }
        catch (VoxClip.Core.Domain.VoiceLab.VoiceLabProjectException exception)
        { return FailRun("exportFailed", exception.Code switch
            {
                VoxClip.Core.Domain.VoiceLab.VoiceLabProjectErrorCode.UnsupportedRendering or VoxClip.Core.Domain.VoiceLab.VoiceLabProjectErrorCode.NeedsVoiceLabUpgrade =>
                    "This Voice Lab project needs a reviewed v3 render recipe before export. Your video and edits are still here.",
                VoxClip.Core.Domain.VoiceLab.VoiceLabProjectErrorCode.VideoModeUnsupported =>
                    "This Voice Lab video timing or mode is not supported in this build. Your generated audio and edits are saved.",
                VoxClip.Core.Domain.VoiceLab.VoiceLabProjectErrorCode.UnsupportedAssetFormat =>
                    "This Windows build cannot read this generated audio format. Keep the paid file for a supported build.",
                VoxClip.Core.Domain.VoiceLab.VoiceLabProjectErrorCode.CleanAudioUnsupported =>
                    "This Voice Lab Clean audio edit cannot be rendered in this build. Your video and edits are saved.",
                _ => "This Voice Lab render recipe cannot be used here (" + exception.Code + "). Your generated audio and edits are saved."
            }, 5); }
        catch (VoxClip.Media.VoiceLab.VoiceLabAssetException exception)
        { return FailRun("exportFailed", exception.Message, 5); }
        catch (VoxClip.Media.VoiceLab.VoiceLabTempoException exception)
        { return FailRun("exportFailed", exception.Message, 5); }
        catch (JsonException) { return FailRun("projectUnreadable", "This project file can't be read: the input JSON is invalid.", 3); }
        catch (FileNotFoundException) { return FailRun("mediaMissing", "The input file cannot be found.", 3); }
        catch (DirectoryNotFoundException) { return FailRun("mediaMissing", "The input folder cannot be found.", 3); }
        catch (IOException) { return FailRun(result.CommandResult.Command == root ? "exportFailed" : "projectUnreadable", "The file could not be read or written.", result.CommandResult.Command == root ? 5 : 3); }
        catch (UnauthorizedAccessException) { return FailRun(result.CommandResult.Command == root ? "exportFailed" : "projectUnreadable", "Permission to access the file was denied.", result.CommandResult.Command == root ? 5 : 3); }
        catch (Exception) { return FailRun("unexpectedFailure", "The command could not be completed.", 1); }
    }

    internal static string FailureMessage(VoxClipException exception) => exception is MediaException { Code: VoxClipErrorCode.DecodeFailed }
        ? $"VoxClip couldn't decode this video: {exception.Message.TrimEnd('.')}. Your edits are saved." : exception.Message;

    /// <summary>The command line parsed as the CLI parses it, so one command can run another's path (autopilot's export).</summary>
    internal static ParseResult Parse(string[] args) => BuildCommand(null, null, null).Parse(ExportArguments(args));

    internal static string RedactDiagnostic(string message) => DiagnosticRedactor.Value.Redact(message);

    private static string[] ExportArguments(string[] args) => args is ["export", ..] &&
        (args.Length == 1 || args[1].StartsWith('-')) ? args[1..] : args;

    private static RootCommand BuildCommand(ExportInputReader? openExport, ExportPreparer? prepareExport, Func<string, bool>? inputExists)
    {
        var root = new RootCommand("VoxClip headless media tool. Export is the default command; 'export' is optional.");
        root.Options.Add(Json);
        root.Options.Add(Quiet);
        root.Options.Add(RuntimeTerms);
        root.Options.Add(AcceptRuntimeTerms);
        HarnessCommands.Register(root);
        Add(root, "--open", "Project or media path.");
        Add(root, "--export", "Destination MP4 path.");
        Add(root, "--style", "Caption style id, or off.");
        Choice(root, "--aspect", "Output aspect (defaults to the clip's frame, then the project's aspect).", "source", "16:9", "9:16", "1:1", "4:5");
        Add(root, "--clip", "Stored clip id, mutually exclusive with --range.");
        Add(root, "--range", "Inclusive startWordIndex:endWordIndex.");
        Add(root, "--transcript", "Use a fixture word transcript.");
        Speech(root);
        Flag(root, "--cut-fillers", "Cut fillers before pause tightening.");
        Flag(root, "--tighten-pauses", "Cut long pauses after fillers.");
        Choice(root, "--quality", "Encoding quality.", "standard", "high");
        root.Options.Add(new Option<string?>("--fps") { Description = "Constant output frame rate." });
        Add(root, "--srt", "SRT sidecar path.");
        Add(root, "--audio-out", "Also write edited, faded Float32 WAV.");
        Add(root, "--music", "Saved project track ID to mix for this export.");
        Add(root, "--music-file", "Local audio file to mix for this export.");
        Flag(root, "--with-music", "Include the music bed in --audio-out.");
        Choice(root, "--loudness", "social (-14 LUFS, true peak at most -1 dBTP; the default) or off.", "social", "off");
        root.Validators.Add(validation =>
        {
            if (validation.GetValue(RuntimeTerms) && validation.GetValue(AcceptRuntimeTerms) is not null)
                validation.AddError("Use --runtime-terms or --accept-runtime-terms, not both.");
            if (validation.GetValue<string?>("--clip") is not null && validation.GetValue<string?>("--range") is not null)
                validation.AddError("--clip and --range are mutually exclusive.");
            if (validation.GetValue<string?>("--music") is not null && validation.GetValue<string?>("--music-file") is not null)
                validation.AddError("Use either --music or --music-file, not both.");
            if (validation.GetValue<bool>("--with-music") && validation.GetValue<string?>("--audio-out") is null)
                validation.AddError("--with-music requires --audio-out.");
            if (validation.GetValue<string?>("--fps") is { } fps && !TryFps(fps, out _))
                validation.AddError("--fps must be greater than zero and at most 60");
            if (validation.GetValue<string?>("--range") is { } range)
            {
                var bounds = range.Split(':');
                if (bounds.Length != 2 || !int.TryParse(bounds[0], NumberStyles.None, CultureInfo.InvariantCulture, out var first) ||
                    !int.TryParse(bounds[1], NumberStyles.None, CultureInfo.InvariantCulture, out var last) || first > last)
                    validation.AddError("--range must be non-negative inclusive start:end indices, with start <= end.");
            }
        });
        Stub(root, "export", openExport, prepareExport);
        // The export self-check (ADR-R49): exit 0 when every check is ok or skipped, 8 when any warns.
        var check = Command(root, "check", "Check an export against the project clip it came from: words, sync, loudness and captions. Exit 0 when every " +
            "check is ok or skipped, 8 when any warns. The audio is transcribed with an installed, verified Whisper model only; without one the words are skipped.");
        Add(check, "--project", "The project the export came from.", true);
        Add(check, "--clip", "The clip: its number in the project's clip list (1 is the first) or its ID.", true);
        check.Arguments.Add(new Argument<string>("export") { Description = "The exported MP4." });
        Choice(check, "--aspect", "16:9, 9:16, 1:1, 4:5 or source, as exported; read from the export's frame when left out.", "source", "16:9", "9:16", "1:1", "4:5");
        Add(check, "--style", "Caption style ID or off, when the export was given --style.");
        Choice(check, "--loudness", "social (the default) or off: the loudness the export ran with.", "social", "off");
        Stub(check, "check", openExport);

        var probe = Command(root, "probe", "Print media probe facts.");
        probe.Arguments.Add(new Argument<string>("media"));
        Stub(probe, "probe", inputExists: inputExists);
        var transcribe = Command(root, "transcribe", "Transcribe and save a project.");
        Add(transcribe, "--open", "Source media.", true);
        Speech(transcribe, requireEngine: true);
        Add(transcribe, "--raw-out", "Raw engine-response cache copy.");
        Flag(transcribe, "--no-dtw", "Disable Whisper DTW alignment.");
        Flag(transcribe, "--diarize", "Request supported diarization.");
        Add(transcribe, "--out", "Destination .voxclip project.", true);
        Stub(transcribe, "transcribe");
        var models = Command(root, "models", "Manage transcription models.");
        Stub(models, "models");
        foreach (var operation in new[] { "list", "install", "verify", "remove" })
        {
            var command = Command(models, operation, "Model " + operation + ".");
            if (operation != "list") command.Arguments.Add(new Argument<string>("id"));
            Stub(command, "models " + operation);
        }
        var plan = Command(root, "plan", "Print the edit plan.");
        Add(plan, "--open", "Project path.", true);
        Stub(plan, "plan");
        var caption = Command(root, "render-caption", "Render one transparent caption golden case.");
        Add(caption, "--case", "Caption layout fixture; style is read from its input.");
        Add(caption, "--tiles", "Gallery preview-tiles.json, mutually exclusive with --case.");
        caption.Options.Add(new Option<string?>("--sample") { Description = "Render one zero-based case sample instead of all samples." });
        Add(caption, "--out", "PNG destination.", true);
        caption.Validators.Add(validation =>
        {
            var hasCase = validation.GetValue<string?>("--case") is not null;
            var hasTiles = validation.GetValue<string?>("--tiles") is not null;
            if (hasCase == hasTiles) validation.AddError("Specify exactly one of --case or --tiles.");
            if (validation.GetValue<string?>("--sample") is { } sample &&
                (!int.TryParse(sample, NumberStyles.None, CultureInfo.InvariantCulture, out _) || !hasCase))
                validation.AddError("--sample must be a non-negative index with --case.");
        });
        Stub(caption, "render-caption");
        var clips = Command(root, "find-clips", "Find clips without modifying the project.");
        Add(clips, "--open", "Project path.", true);
        Choice(clips, "--preset", "Prompt preset.", "best", "hooks", "topics", "quotes", "bestTakes", "custom").Required = true;
        Add(clips, "--instruction", "Custom instruction (never logged).");
        Add(clips, "--connector", "Connector catalog id.", true);
        Add(clips, "--model", "Model id.");
        Flag(clips, "--no-snap", "Disable line-boundary snapping.");
        Flag(clips, "--dry-run", "Print rendered prompts without sending.");
        Stub(clips, "find-clips");
        // ✦ Claude does it all, headless (design §6.7, ai.md §16.12): Find Clips, then the top clips planned at once and each applied (and
        // exported) as soon as its plan is ready.
        var autopilot = Command(root, "autopilot", "Make the top clips of a video postable, as Claude mode does, and time each stage. Reuse matching saved music; otherwise report it as pending.");
        Add(autopilot, "--open", "Source media, or a project with a transcript.", true);
        Add(autopilot, "--connector", "Connector catalog id.", true);
        Add(autopilot, "--model", "LLM model id.");
        Add(autopilot, "--count", "How many top clips to make (1-12; default 3).");
        Choice(autopilot, "--preset", "Shape planner note: hooks, topics or quotes; best (default) adds no note.", "best", "hooks", "topics", "quotes");
        Add(autopilot, "--transcript", "Fixture words JSON instead of transcription.");
        Choice(autopilot, "--engine", "Transcription engine (apple is macOS-only).", "whisper", "apple", "elevenlabs");
        Add(autopilot, "--transcription-model", "Installed transcription model catalog id.");
        Add(autopilot, "--language", "auto or a BCP47 language code.");
        Add(autopilot, "--out-dir", "Folder for each clip's MP4 and the project; nothing is exported without it.");
        Choice(autopilot, "--aspect", "16:9, 9:16 (the default) or 1:1.", "16:9", "9:16", "1:1");
        Flag(autopilot, "--timings", "Print each stage's wall time as JSON (in the --json result, else on stdout).");
        Flag(autopilot, "--no-check", "Don't check each exported clip (words, sync, loudness and captions).");
        autopilot.Validators.Add(validation =>
        {
            if (validation.GetValue<string?>("--count") is { } count &&
                (!int.TryParse(count, NumberStyles.None, CultureInfo.InvariantCulture, out var value) || value is < 1 or > 12))
                validation.AddError("--count must be 1 to 12");
        });
        Stub(autopilot, "autopilot", openExport, prepareExport);
        // The on-device frame analysis of one clip (ADR-R48), with the Mac's flags, JSON and exit codes. Without the face models it measures
        // nothing and exits 7 (modelMissing).
        var frames = Command(root, "analyze-frames", "Measure a clip's frames on this PC (faces, eyes, screens) without modifying the project.");
        Add(frames, "--open", "Project file, or a media file with --transcript and --words.", true);
        Add(frames, "--clip", "Saved clip ID (with a project).");
        Add(frames, "--transcript", "Transcript JSON (fixture words) when --open is a media file.");
        Add(frames, "--words", "With --transcript: the clip as first:last word indices.");
        Flag(frames, "--video-pass", "First run the whole video's sentence-frame pass, as Claude mode does beside Find Clips, and time it, the clip's frames from it and its opening scan.");
        Flag(frames, "--no-cache", "Analyze every frame again and leave the cache untouched.");
        Flag(frames, CliAnalyzeFrames.FacesOnly, "Measure faces only: this CLI reads no text, so text and screens aren't looked for and nothing is cached.");
        Add(frames, "--sheet-out", "Folder to write the frame sheet's JPEGs to.");
        frames.Validators.Add(validation =>
        {
            if (CliAnalyzeFrames.UsageError(validation.GetValue<string?>("--clip"), validation.GetValue<string?>("--transcript"),
                    validation.GetValue<string?>("--words")) is { } error)
                validation.AddError(error);
        });
        Stub(frames, "analyze-frames");
        var test = Command(root, "llm-test", "Run the connector test.");
        Add(test, "--connector", "Connector catalog id.", true);
        Add(test, "--model", "Model id.");
        Stub(test, "llm-test");
        Stub(Command(root, "encoders", "Probe the Windows H264 encoder ladder."), "encoders");
        var version = Command(root, "version", "Print version and runtime platform.");
        version.SetAction(result =>
        {
            var platform = OperatingSystem.IsWindows() ? "windows" : OperatingSystem.IsMacOS() ? "macos" : "linux";
            var text = $"VoxClip {Version} ({platform}-{RuntimeInformation.ProcessArchitecture.ToString().ToLowerInvariant()})";
            if (result.GetValue(Json)) WriteJson(new(true, "version", text, null, Version));
            else Console.Out.WriteLine(text);
            return 0;
        });
        return root;
    }

    internal static bool TryFps(string value, out double fps)
        => double.TryParse(value, NumberStyles.Float, CultureInfo.InvariantCulture, out fps) &&
            double.IsFinite(fps) && fps > 0 && fps <= 60;

    internal static int? Sample(ParseResult arguments)
    {
        var value = arguments.GetValue<string?>("--sample");
        return value is null ? null : int.Parse(value, NumberStyles.None, CultureInfo.InvariantCulture);
    }

    private static void Speech(Command command, bool requireEngine = false)
    {
        Choice(command, "--engine", "Transcription engine (apple is macOS-only).", "whisper", "apple", "elevenlabs").Required = requireEngine;
        Add(command, "--model", "Installed model catalog id.");
        Add(command, "--language", "auto or a BCP47 language code.");
    }
    private static Command Command(Command parent, string name, string description)
    {
        var child = new Command(name, description);
        parent.Subcommands.Add(child);
        return child;
    }
    private static void Add(Command command, string name, string description, bool required = false)
        => command.Options.Add(new Option<string?>(name) { Description = description, Required = required });
    private static void Flag(Command command, string name, string description)
        => command.Options.Add(new Option<bool>(name) { Description = description });
    private static Option<string?> Choice(Command command, string name, string description, params string[] choices)
    {
        var option = new Option<string?>(name) { Description = description };
        option.AcceptOnlyFromAmong(choices);
        command.Options.Add(option);
        return option;
    }
    private static void Stub(Command command, string name, ExportInputReader? openExport = null, ExportPreparer? prepareExport = null,
        Func<string, bool>? inputExists = null) => command.SetAction(async (result, ct) =>
    {
        ct.ThrowIfCancellationRequested();
        if (name == "export" && (result.GetValue<string?>("--open") is null || result.GetValue<string?>("--export") is null))
            return Fail(result, "usageError", "Export requires --open and --export.", 2, name);
        var path = name == "probe" ? result.GetValue<string>("media") : result.GetValue<string?>("--open");
        if (name != "export" && path is not null && !(inputExists ?? File.Exists)(path))
            return Fail(result, "mediaMissing", "The input file cannot be found.", 3, name);
        var fields = await CliOperations.ExecuteAsync(name, result, ct, openExport, prepareExport).ConfigureAwait(false);
        fields["ok"] = true; fields["command"] = name; fields["version"] = Version;
        // analyze-frames prints the Mac's bytes (sorted keys, Swift's numbers, one LF), and nothing without --json, as the Mac does.
        if (name == "analyze-frames") { if (result.GetValue(Json)) Console.Out.Write(VoxClip.Core.Domain.Frames.FrameJson.MacText(fields) + "\n"); }
        else if (result.GetValue(Json)) Console.Out.WriteLine(fields.ToJsonString());
        else if (name == "autopilot") { if (CliAutopilot.HumanOutput(fields) is { } timings) Console.Out.WriteLine(timings); }
        else if (name == "check") Console.Out.WriteLine(CliCheck.Summary(fields["check"]!.AsObject()));
        else if (name == "export")
        {
            Console.Out.WriteLine(fields["output"]?.GetValue<string>());
            Console.Out.WriteLine("encoder: " + fields["encoder"]?.GetValue<string>());
        }
        else Console.Out.WriteLine(fields["output"]?.GetValue<string>() ?? fields.ToJsonString());
        return name == "check" ? CliCheck.ExitCode(fields) : 0;
    });
    private static int Fail(ParseResult result, string code, string message, int exitCode, string? command = null, Redactor? redactor = null)
    {
        var scrubber = redactor ?? DiagnosticRedactor.Value;
        if (result.GetValue(Json)) WriteJson(new(false, command ?? CommandName(result), null, new(code, scrubber.Redact(message)), Version));
        else if (message.Length != 0) Console.Error.WriteLine(scrubber.Redact(code + ": " + message));
        return exitCode;
    }
    private static void WriteJson(CliEnvelope value) => Console.Out.Write(JsonSerializer.Serialize(value, CliJsonContext.Default.CliEnvelope) + "\n");
    private static string CommandName(ParseResult result) => result.CommandResult.Parent is null ? "export" :
        result.CommandResult.Parent is CommandResult parent && parent.Command.Name == "models" ? "models " + result.CommandResult.Command.Name : result.CommandResult.Command.Name;
}
internal sealed record CliError(string Code, string Message);
internal sealed record CliEnvelope(bool Ok, string Command,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Output,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] CliError? Error, string Version);
[JsonSourceGenerationOptions(NewLine = JsonFormatting.NewLine, PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase)]
[JsonSerializable(typeof(CliEnvelope))]
internal partial class CliJsonContext : JsonSerializerContext;

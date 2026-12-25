#pragma warning disable CS1591
using System.Text.Json;
using System.Text.Json.Serialization;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Clips;

namespace VoxClip.Core.Domain.Editing;

[JsonConverter(typeof(AgentEnumConverter<AgentMode>))]
public enum AgentMode { Propose, Claude, AskFirst }
[JsonConverter(typeof(AgentEnumConverter<AgentTurnKind>))]
public enum AgentTurnKind { Agent, Run, Outside }
[JsonConverter(typeof(AgentEnumConverter<AgentTurnState>))]
public enum AgentTurnState { Queued, Running, Pending, Kept, Undone, Partial, Stopped, Failed }
[JsonConverter(typeof(AgentEnumConverter<AgentContextKind>))]
public enum AgentContextKind { Clip, Part, Recording, Words, Line, Panel, LaneItem, TimeRange }
[JsonConverter(typeof(AgentEnumConverter<AgentChangeState>))]
public enum AgentChangeState { Applied, Undone }

[JsonConverter(typeof(AgentEnumConverter<AgentReviewState>))]
public enum AgentReviewState { NeedsYou, Applied, Kept, Undone, Revising }

public enum AgentReviewLevel { Less, Balanced, More }
[JsonConverter(typeof(AgentEnumConverter<AgentOfferKind>))]
public enum AgentOfferKind { GenerateMusic, Revoice, Illustration, LipSync, MakeItPostable }
[JsonConverter(typeof(AgentEnumConverter<AgentOfferState>))]
public enum AgentOfferState { Offered, Bought, Declined, Failed }
[JsonConverter(typeof(AgentEnumConverter<AgentEventKind>))]
public enum AgentEventKind { Hand, Keep, Undo, Redo, Bought }

public sealed record AgentThread(string Id, AgentMode Mode, IReadOnlyList<AgentTurn> Turns);
public sealed record AgentTurn(string Id, AgentTurnKind Kind, DateTimeOffset CreatedAt, AgentRequest Request,
    string Connector, string Model, string Summary, IReadOnlyList<AgentStep> Steps, AgentTurnState State,
    IReadOnlyList<AgentChange> Changes, IReadOnlyList<AgentOffer> Offers, IReadOnlyList<AgentEvent> Events,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? RevisionOf = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] AgentCheck? Check = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? WasKept = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] DateTimeOffset? CompletedAt = null)
{
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public IReadOnlyList<AgentLink>? Links { get; init => field = value is { Count: > 0 } ? value : null; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public IReadOnlyList<AgentClipReference>? ProposedClips { get; init; }

    [JsonIgnore]
    public bool IsPending => State == AgentTurnState.Pending ||
        ((State is AgentTurnState.Partial or AgentTurnState.Stopped) && WasKept != true && Changes.Any(change => change.State == AgentChangeState.Applied));

    public bool IsIndividuallyKept(AgentChange change) => change.Review == AgentReviewState.Kept ||
        (change.Patch.Count != 0 && change.Patch.All(IsIndividuallyKept));

    public AgentReviewState ReviewState(AgentChange change) => change.State == AgentChangeState.Undone || State == AgentTurnState.Undone
        ? AgentReviewState.Undone : State == AgentTurnState.Kept || WasKept == true || IsIndividuallyKept(change)
            ? AgentReviewState.Kept : change.Review ?? AgentReviewState.Applied;

    internal bool IsIndividuallyKept(AgentPatch patch) =>
        patch.BeforeMissing == true && ProposedClips?.Any(clip => clip.WasKept && patch.Path == $"/edits/clips[id={AgentPatchPath.Escape(clip.Id)}]") == true ||
        (patch.BeforeMissing == true || AgentEffectCard.CatalogueLookClip(patch) is not null) &&
        Events.Any(item => item.Kind == AgentEventKind.Keep && item.UndoName == AgentTurns.EffectKeepName(patch.Path));
}

public sealed record AgentRequest(string Text, IReadOnlyList<AgentContext> Context,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] AgentAim? Aim = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] ResolvedSkill? Skill = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] StyleKit? StyleKit = null)
{
    /// <summary>The order the live chat accepted this request in (#112), stamped by the session so whatever it hands back is
    /// shown in that order. Memory only: it is never saved and never makes two requests differ.</summary>
    [JsonIgnore]
    public long? Acceptance { get; init; }

    /// <summary>True only when the creator typed or pasted this text in the composer: an answer button, a chip or Notes sends text
    /// that is not, and the session never sets it. Memory only, like <see cref="Acceptance"/>: never saved, so a request read back
    /// from the file or the saved queue is false, and it never makes two requests differ. Only addresses in such text reach the
    /// agent as the creator's (<c>creatorAddresses</c>).</summary>
    [JsonIgnore]
    public bool WrittenByCreator { get; init; }

    public bool Equals(AgentRequest? other) => other is not null && (ReferenceEquals(this, other) ||
        Text == other.Text && EqualityComparer<IReadOnlyList<AgentContext>>.Default.Equals(Context, other.Context) &&
        Aim == other.Aim && Skill == other.Skill && StyleKit == other.StyleKit);

    public override int GetHashCode() => HashCode.Combine(Text, Context, Aim, Skill, StyleKit);
}
public sealed record AgentContext(AgentContextKind Kind,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? ClipId = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] int? Part = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? SourceKey = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? StartWordId = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? EndWordId = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] int? Line = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Panel = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? ItemId = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? ItemKind = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? StartSeconds = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? EndSeconds = null);
public sealed record AgentStep(string Tool, bool Ok, string Digest, int Ms);
/// <summary>A chat link to a panel. A Mac's Open Context Demo link also carries the web address the creator wrote and a time range on
/// the target clip's clock (v10 only, doc/spec/agent-chat-proposals.md); Windows keeps them unchanged and never makes one.</summary>
public sealed record AgentLink(string Panel, string Label,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Target = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Url = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? Start = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? End = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Source = null)
{
    [JsonIgnore]
    public bool HasContextDemoFields => Url is not null || Start is not null || End is not null || Source is not null;
}
public sealed record AgentChangeAlternate(string Id, string Label, IReadOnlyList<AgentPatch> Patch,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Check = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? OfferId = null)
{
    [JsonIgnore]
    public bool HasBoundPatch => Patch.Count > 0;
}
public sealed record AgentChange(string Id, string Label, string UndoName, AgentChangeState State, IReadOnlyList<AgentPatch> Patch,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Check = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] AgentReviewState? Review = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] int? Version = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? PreviousLabel = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? ClipId = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] IReadOnlyList<AgentChangeAlternate>? Alternates = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? ChosenAlternate = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] DateTimeOffset? DecidedAt = null)
{
    [JsonIgnore]
    public int ReviewVersion => Version ?? 1;
    [JsonIgnore]
    public bool HasAlternates => Alternates is { Count: > 1 };
    [JsonIgnore]
    public int OtherVersionCount => Alternates is { Count: > 1 } list ? list.Count - 1 : 0;

    internal static bool IsValidCheck(string reason) => !string.IsNullOrWhiteSpace(reason) && reason.EnumerateRunes().Count() <= 140 &&
        !reason.Any(character => character < ' ' || character is '\u0085' or '\u2028' or '\u2029');
}
public sealed record AgentPatch(string Path, JsonElement Before, JsonElement After,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? BeforeMissing = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? AfterMissing = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] int? BeforeIndex = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] int? AfterIndex = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? PreviousId = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? NextId = null);
public sealed record AgentOffer(string Id, AgentOfferKind Kind, string Label,
    [property: JsonPropertyName("quoteUSD")] string QuoteUSD, AgentOfferState State,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? AssetId = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Target = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Brief = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] IReadOnlyList<string>? Words = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] ClipPlanMusicShape? MusicShape = null);
public sealed record AgentCheck(bool Ok, IReadOnlyList<string> Lines);
public sealed record AgentEvent(AgentEventKind Kind, string UndoName, string Target, DateTimeOffset At,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] IReadOnlyList<AgentPatch>? Patch = null);

internal sealed class AgentEnumConverter<T> : JsonConverter<T> where T : struct, Enum
{
    private static readonly Dictionary<string, T> Names = Enum.GetValues<T>()
        .ToDictionary(value => JsonNamingPolicy.CamelCase.ConvertName(value.ToString()), StringComparer.Ordinal);

    public override T Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) =>
        reader.TokenType == JsonTokenType.String && Names.TryGetValue(reader.GetString()!, out var value)
            ? value : throw new JsonException($"Invalid {typeof(T).Name}.");

    public override void Write(Utf8JsonWriter writer, T value, JsonSerializerOptions options)
    {
        if (!Enum.IsDefined(value)) throw new JsonException($"Invalid {typeof(T).Name}.");
        writer.WriteStringValue(JsonNamingPolicy.CamelCase.ConvertName(value.ToString()));
    }
}

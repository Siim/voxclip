using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace VoxClip.Core.Domain.Editing;

#pragma warning disable CS1591
public enum LearningState { Offered, Approving, Approved, Declined, NotSaved }

public enum LearningEvidenceKind { Said, Undid, Kept }

/// <summary>
/// What a learned rule rests on: the creator's words in a turn, or a change they kept or undid. The summary is the creator's
/// words or the change label, captured when the rule was offered.
/// </summary>
public sealed record LearningEvidence(LearningEvidenceKind Kind, string TurnId, string? ChangeId, string Summary);

/// <summary>
/// A rule Claude offered for one of the creator's skills (#113), from the agent turn <c>TurnId</c>. Stored in
/// &lt;data dir&gt;/learnings.json, never in a project.
/// </summary>
public sealed record Learning(string Id, string Rule, string Skill, IReadOnlyList<LearningEvidence> Evidence, string ProjectId,
    string TurnId, string Connector, string Model, DateTimeOffset CreatedAt, LearningState State = LearningState.Offered, string? Reason = null,
    string? Request = null, JsonObject? Reply = null, int? Version = null, string? Passage = null, DateTimeOffset? ApprovedAt = null,
    string? Recipe = null, LearningPending? Pending = null, int? Offset = null)
{
    /// <summary>
    /// Approving with a request but no stored reply: VoxClip stopped, or the connector failed after the request went out. The last
    /// try may have been charged, so the next is a fresh, priced Try again. While this process still waits on the request, the app
    /// shows it as working instead.
    /// </summary>
    public bool Interrupted => State == LearningState.Approving && Request is not null && Reply is null;
}

/// <summary>
/// Written just before Approve saves the skill: the skill and the SHA-256 of the exact text being saved. If VoxClip stops before
/// the offer is marked, recovery finds this text in the skill and finishes the approval; it never guesses.
/// </summary>
public sealed record LearningPending(string Skill, string Sha256);

/// <summary>The <c>learn</c> field of the agent's final step, and the decisions the model bases it on.</summary>
public static partial class AgentLearning
{
    public const int MaxRuleCharacters = 200;
    public const int MaxEvidence = 5;
    public const int MaxDecisions = 20;

    public sealed record Offer(string Rule, string Skill, IReadOnlyList<LearningEvidence> Evidence)
    {
        public static Offer? Create(string rule, string skill, IReadOnlyList<LearningEvidence> evidence) =>
            AgentLearning.Rule(rule) is { } trimmed && skill.Length > 0 && evidence.Count is >= 1 and <= MaxEvidence
                ? new(trimmed, skill, evidence) : null;
    }

    public static string Wire(LearningState state) => state switch
    {
        LearningState.Offered => "offered", LearningState.Approving => "approving", LearningState.Approved => "approved", LearningState.Declined => "declined", _ => "notSaved"
    };

    public static LearningState? ReadState(string? value) => value switch
    {
        "offered" => LearningState.Offered, "approving" => LearningState.Approving, "approved" => LearningState.Approved, "declined" => LearningState.Declined,
        "notSaved" => LearningState.NotSaved, _ => null
    };

    public static string Wire(LearningEvidenceKind kind) => kind switch
    {
        LearningEvidenceKind.Said => "said", LearningEvidenceKind.Undid => "undid", _ => "kept"
    };

    public static LearningEvidenceKind? ReadKind(string? value) => value switch
    {
        "said" => LearningEvidenceKind.Said, "undid" => LearningEvidenceKind.Undid, "kept" => LearningEvidenceKind.Kept, _ => null
    };

    /// <summary>The trimmed rule, or null when it is blank, longer than 200 characters, spans lines, or is more than one sentence.</summary>
    public static string? Rule(string text)
    {
        var rule = text.Trim();
        if (rule.Length == 0 || rule.EnumerateRunes().Count() > MaxRuleCharacters) return null;
        return rule.Any(character => character < 32 || character is (char)0x7F or (char)0x85 or (char)0x2028 or (char)0x2029) || !IsOneSentence(rule)
            ? null : rule;
    }

    /// <summary>The sentence-break tables, shared with macOS through shared/fixtures/learnings/cases.json.</summary>
    internal const string Terminators = ".!?…。！？‼⁇";
    internal const string FullWidthTerminators = "。！？";
    internal const string ClosingMarks = "\"'”’)]»」』）】〕〉》";
    internal static readonly string[] Abbreviations = ["Dr", "Mr", "Mrs", "Ms", "St", "vs", "etc", "e.g", "i.e", "approx", "No"];

    /// <summary>
    /// One sentence: no break before the end. A break is a terminator, with any further terminators, closing quotes or brackets and
    /// combining marks after it, followed by whitespace and more text. A full-width terminator followed by any more text is a break
    /// too. A full stop right after a listed abbreviation ("Dr.", "e.g.") isn't a break, and "1.5 dB" has none. Reads runes, as
    /// macOS reads Unicode scalars, so a mark can't hide a full stop.
    /// </summary>
    internal static bool IsOneSentence(string rule)
    {
        var runes = rule.EnumerateRunes().ToArray();
        var index = 0;
        while (index < runes.Length)
        {
            var mark = runes[index++];
            if (!Terminators.Contains(mark.ToString(), StringComparison.Ordinal) || mark.Value == '.' && Abbreviation(runes, index - 1)) continue;
            var fullWidth = FullWidthTerminators.Contains(mark.ToString(), StringComparison.Ordinal);
            while (index < runes.Length && (Terminators.Contains(runes[index].ToString(), StringComparison.Ordinal) ||
                ClosingMarks.Contains(runes[index].ToString(), StringComparison.Ordinal) || IsCombining(runes[index])))
                fullWidth |= FullWidthTerminators.Contains(runes[index++].ToString(), StringComparison.Ordinal);
            if (index < runes.Length && (fullWidth || Rune.IsWhiteSpace(runes[index]))) return false;
        }
        return true;
    }

    /// <summary>The letters and full stops just before <paramref name="end"/> spell a listed abbreviation, as listed or with a capital first letter.</summary>
    private static bool Abbreviation(Rune[] runes, int end)
    {
        var start = end;
        while (start > 0 && (runes[start - 1].Value == '.' || Rune.IsLetter(runes[start - 1]))) start--;
        if (start == end) return false;
        var word = string.Concat(runes[start..end].Select(rune => rune.ToString()));
        return Abbreviations.Any(entry => entry == word || char.ToUpperInvariant(entry[0]) + entry[1..] == word);
    }

    private static bool IsCombining(Rune rune) => Rune.GetUnicodeCategory(rune) is UnicodeCategory.NonSpacingMark or
        UnicodeCategory.SpacingCombiningMark or UnicodeCategory.EnclosingMark;

    /// <summary>Validates an offer against the skill names and the project's turns. Anything invalid is dropped (null).</summary>
    public static Offer? Read(JsonNode? value, IReadOnlySet<string> skills, IReadOnlyList<AgentTurn> turns)
    {
        if (value is not JsonObject fields || fields.Count != 3 || !fields.ContainsKey("rule") || !fields.ContainsKey("skill") ||
            !fields.ContainsKey("evidence") || Text(fields["rule"]) is not { } rule || Text(fields["skill"]) is not { } skill ||
            !skills.Contains(skill) || fields["evidence"] is not JsonArray items) return null;
        var evidence = new List<LearningEvidence>();
        foreach (var item in items)
        {
            if (item is not JsonObject entry || entry.Any(field => field.Key is not ("kind" or "turnId" or "changeId")) ||
                ReadKind(Text(entry["kind"])) is not { } kind || Text(entry["turnId"]) is not { } turnId ||
                turns.LastOrDefault(turn => turn.Id == turnId) is not { } turn) return null;
            string? changeId;
            if (entry["changeId"] is null) changeId = null;
            else if (Text(entry["changeId"]) is { } id) changeId = id;
            else return null;
            if (kind == LearningEvidenceKind.Said)
            {
                if (changeId is not null) return null;
                evidence.Add(new(kind, turnId, null, turn.Request.Text));
            }
            else
            {
                if (changeId is null || turn.Changes.FirstOrDefault(change => change.Id == changeId) is not { } change) return null;
                evidence.Add(new(kind, turnId, changeId, change.Label));
            }
        }
        return Offer.Create(rule, skill, evidence);
    }

    public static JsonObject ToJson(LearningEvidence evidence)
    {
        var json = new JsonObject { ["kind"] = Wire(evidence.Kind), ["turnId"] = evidence.TurnId };
        if (evidence.ChangeId is { } changeId) json["changeId"] = changeId;
        json["summary"] = evidence.Summary;
        return json;
    }

    /// <summary>The first patch path without member selectors, cut to three keys: <c>/music[id=bed]/gainDb</c> is <c>music/gainDb</c>.</summary>
    public static string Kind(IReadOnlyList<AgentPatch> patch)
    {
        if (patch.Count == 0) return "edit";
        var keys = MemberSelector().Replace(patch[0].Path, "").Split('/', StringSplitOptions.RemoveEmptyEntries).Take(3).ToArray();
        return keys.Length == 0 ? "edit" : string.Join('/', keys);
    }

    /// <summary>
    /// The creator's last 20 Keep and Undo decisions, newest first by when they were made. Claude mode's automatic keeps carry
    /// no decision time, so they aren't listed.
    /// </summary>
    public static JsonArray RecentDecisions(AgentThread? thread)
    {
        var decisions = new List<(DateTimeOffset At, JsonNode Value)>();
        foreach (var turn in thread?.Turns ?? [])
            foreach (var change in turn.Changes)
            {
                var decision = turn.ReviewState(change) switch { AgentReviewState.Kept => "keep", AgentReviewState.Undone => "undo", _ => null };
                if (decision is null || change.DecidedAt is not { } at) continue;
                decisions.Add((at, new JsonObject
                {
                    ["decision"] = decision, ["kind"] = Kind(change.Patch), ["summary"] = change.Label, ["turnId"] = turn.Id, ["changeId"] = change.Id
                }));
            }
        var newest = decisions.Select((item, index) => (item.At, item.Value, Index: index))
            .OrderByDescending(item => item.At).ThenByDescending(item => item.Index);
        return new JsonArray([.. newest.Take(MaxDecisions).Select(item => item.Value)]);
    }

    /// <summary>Frame 7: an approved learning's passage, at the 1-based line where it starts.</summary>
    public sealed record LearnedNote(string Id, int Line, string Passage, DateTimeOffset ApprovedAt);

    /// <summary>
    /// Each approved learning for <paramref name="skill"/> whose passage is still where its approval put it, by line. A note never
    /// moves to another copy of the passage.
    /// </summary>
    public static IReadOnlyList<LearnedNote> LearnedNotes(string markdown, string skill, IEnumerable<Learning> learnings) =>
    [
        .. learnings.Select(learning =>
        {
            if (learning.State != LearningState.Approved || learning.Skill != skill || learning.Passage is not { Length: > 0 } passage ||
                learning.ApprovedAt is not { } approvedAt || learning.Offset is not { } start || start < 0 || start + passage.Length > markdown.Length ||
                string.CompareOrdinal(markdown, start, passage, 0, passage.Length) != 0) return null;
            var breaks = 0;
            for (var index = 0; index < start; index++)
                if (markdown[index] == '\n' || markdown[index] == '\r' && (index + 1 >= markdown.Length || markdown[index + 1] != '\n')) breaks++;
            return new LearnedNote(learning.Id, breaks + 1, passage, approvedAt);
        }).OfType<LearnedNote>().OrderBy(note => note.Line)
    ];

    /// <summary>"← learned, approved today", "… yesterday", or "… Dec 3", by the local calendar.</summary>
    public static string LearnedLabel(DateTime approvedAt, DateTime now) => $"← learned, approved {LearnedDay(approvedAt, now)}";

    public static string LearnedDay(DateTime approvedAt, DateTime now) =>
        approvedAt.Date == now.Date ? "today"
        : approvedAt.Date == now.Date.AddDays(-1) ? "yesterday"
        : approvedAt.ToString("MMM d", CultureInfo.InvariantCulture);

    /// <summary>The request-data block: the turn the model may cite as <c>said</c>, the skill names it may target, and the decisions.</summary>
    public static JsonObject RequestBlock(string turnId, IEnumerable<string> skills, AgentThread? thread) => new()
    {
        ["turnId"] = turnId,
        ["skills"] = new JsonArray([.. skills.Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal).Select(name => (JsonNode)name)]),
        ["decisions"] = RecentDecisions(thread)
    };

    private static string? Text(JsonNode? node) => node is JsonValue value && value.TryGetValue<string>(out var text) ? text : null;

    [GeneratedRegex(@"\[[^\]]*\]")]
    private static partial Regex MemberSelector();
}

/// <summary>Applies a <c>learn-into-skill-v1</c> reply: exact quoted passages and their replacements, or one appended sentence.</summary>
public static class SkillPassages
{
    public const int MaxPassages = 8;
    public const string NotSavedPrefix = "Not saved.";

    public enum Failure { NoMatch, Ambiguous, Overlap, Header, Unchanged, Invalid }

    public sealed class FailureException(Failure failure) : Exception(Reason(failure))
    {
        public Failure Failure { get; } = failure;
    }

    public static string Reason(Failure failure) => failure switch
    {
        Failure.NoMatch => "Claude quoted a passage that isn’t in the skill.",
        Failure.Ambiguous => "Claude quoted a passage that appears more than once in the skill.",
        Failure.Overlap => "Claude quoted passages that overlap in the skill.",
        Failure.Header => "Claude tried to change the skill’s header.",
        Failure.Unchanged => "The skill text didn’t change.",
        _ => "Claude’s reply couldn’t be read as a skill edit."
    };

    /// <summary>An applied edit: the new text, and the passage it added with the UTF-16 offset where that passage starts in it.</summary>
    public sealed record AppliedEdit(string Text, string? Passage, int? Offset);

    public static string Apply(JsonNode? edit, string text) => Applied(edit, text).Text;

    /// <summary>The passage an edit adds is its appended line, or else its last replacement's new text, trimmed.</summary>
    public static AppliedEdit Applied(JsonNode? edit, string text)
    {
        if (edit is not JsonObject { Count: 2 } fields || !fields.ContainsKey("replace") || !fields.ContainsKey("append") ||
            fields["replace"] is not JsonArray { Count: <= MaxPassages } items) throw new FailureException(Failure.Invalid);
        string? append;
        if (fields["append"] is null) append = null;
        else if (fields["append"] is JsonValue value && value.TryGetValue<string>(out var line)) append = line;
        else throw new FailureException(Failure.Invalid);
        var passages = new List<(string Old, string New)>();
        foreach (var item in items)
        {
            if (item is not JsonObject { Count: 2 } pair || pair["old"] is not JsonValue oldValue || !oldValue.TryGetValue<string>(out var old) ||
                pair["new"] is not JsonValue newValue || !newValue.TryGetValue<string>(out var replacement)) throw new FailureException(Failure.Invalid);
            passages.Add((old, replacement));
        }
        // Every quote is checked against the recipe Claude was given before anything is replaced.
        var header = HeaderEnd(text);
        var found = new List<(int Start, int End, string New)>();
        foreach (var (old, replacement) in passages)
        {
            var start = old.Length == 0 ? -1 : text.IndexOf(old, StringComparison.Ordinal);
            if (start < 0) throw new FailureException(Failure.NoMatch);
            if (text.IndexOf(old, start + 1, StringComparison.Ordinal) >= 0) throw new FailureException(Failure.Ambiguous);
            if (start < header) throw new FailureException(Failure.Header);
            var end = start + old.Length;
            if (found.Any(other => start < other.End && other.Start < end)) throw new FailureException(Failure.Overlap);
            found.Add((start, end, replacement));
        }
        var builder = new StringBuilder();
        var cursor = 0;
        int? lastStart = null;
        foreach (var (passage, index) in found.Select((passage, index) => (passage, index)).OrderBy(item => item.passage.Start))
        {
            builder.Append(text, cursor, passage.Start - cursor);
            if (index == found.Count - 1) lastStart = builder.Length;
            builder.Append(passage.New);
            cursor = passage.End;
        }
        var result = builder.Append(text, cursor, text.Length - cursor).ToString();
        string? added = null;
        int? offset = null;
        if (lastStart is { } inserted && found[^1].New.Trim() is { Length: > 0 } trimmed)
        {
            added = trimmed;
            offset = inserted + found[^1].New.IndexOf(trimmed, StringComparison.Ordinal);
        }
        if (append?.Trim() is { Length: > 0 } sentence)
        {
            if (result.Length > 0 && !result.EndsWith('\n')) result += "\n";
            added = sentence;
            offset = result.Length;
            result += sentence + "\n";
        }
        return result == text ? throw new FailureException(Failure.Unchanged) : new AppliedEdit(result, added, offset);
    }

    /// <summary>Where the <c>---</c> header ends, including its closing line; 0 when the text has no header.</summary>
    /// <summary>The lowercase hex SHA-256 of the text's UTF-8, which binds an Approve request to the recipe it quoted.</summary>
    public static string Hash(string text) => Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(text)));

    internal static int HeaderEnd(string text) => SkillLibrary.Header(text).End;
}

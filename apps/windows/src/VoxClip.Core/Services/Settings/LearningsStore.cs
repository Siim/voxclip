using System.Collections.Concurrent;
using System.Globalization;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;

namespace VoxClip.Core.Services.Settings;

#pragma warning disable CS1591
/// <summary>
/// The creator's learnings in &lt;data dir&gt;/learnings.json (shared/schemas/learnings.schema.json). Nothing here is sent
/// anywhere; Approve sends one rule and its recipe to the connector that offered it.
/// </summary>
public sealed class LearningsStore(string data)
{
    public const string Schema = "voxclip-learnings/1";
    public const string ReadFailure = "VoxClip couldn’t read your learnings. The file is unchanged.";
    private const string AlreadyApproved = "This rule is already in the skill.";
    private static readonly JsonSerializerOptions Options = new() { WriteIndented = true, Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping };

    public sealed class ReadException(string message) : IOException(message);

    public string Data => data;
    public string FilePath => Path.Combine(data, "learnings.json");

    private static readonly ConcurrentDictionary<string, object> Locks = new(StringComparer.OrdinalIgnoreCase);

    /// <summary>
    /// Runs <paramref name="body"/> as this library's only store caller in the process: every store on the same learnings file
    /// shares one lock (keyed by its full path), so each write reads the file, checks the row and replaces it without another
    /// caller in between. Another process writing the same file isn't guarded against, as with the rest of the same-user data dir.
    /// </summary>
    internal T Serialized<T>(Func<T> body)
    {
        lock (Locks.GetOrAdd(Path.GetFullPath(FilePath), _ => new object())) return body();
    }

    public static int OfferedCount(IEnumerable<Learning> learnings) => learnings.Count(learning => learning.State == LearningState.Offered);

    public IReadOnlyList<Learning> Load()
    {
        if (!File.Exists(FilePath)) return [];
        try
        {
            if (JsonNode.Parse(File.ReadAllText(FilePath)) is not JsonObject root || Text(root["schema"]) != Schema ||
                root["learnings"] is not JsonArray items) throw new ReadException(ReadFailure);
            return [.. items.Select(Read)];
        }
        catch (Exception error) when (error is JsonException or FormatException or InvalidOperationException or ArgumentException)
        {
            throw new ReadException(ReadFailure);
        }
    }

    public void Save(IReadOnlyList<Learning> learnings) => Serialized(() =>
    {
        Write(learnings);
        return true;
    });

    private void Write(IReadOnlyList<Learning> learnings)
    {
        Directory.CreateDirectory(data);
        var root = new JsonObject { ["schema"] = Schema, ["learnings"] = new JsonArray([.. learnings.Select(Write)]) };
        var temporary = $"{FilePath}.{Guid.NewGuid():N}.tmp";
        File.WriteAllText(temporary, root.ToJsonString(Options) + "\n");
        File.Move(temporary, FilePath, overwrite: true);
    }

    public Learning Add(AgentLearning.Offer offer, string projectId, string turnId, string connector, string model, DateTimeOffset at) =>
        Serialized(() => Append(offer, projectId, turnId, connector, model, at));

    private Learning Append(AgentLearning.Offer offer, string projectId, string turnId, string connector, string model, DateTimeOffset at)
    {
        var learnings = Load().ToList();
        var learning = new Learning(Guid.NewGuid().ToString(), offer.Rule, offer.Skill, offer.Evidence, projectId, turnId, connector, model,
            DateTimeOffset.FromUnixTimeSeconds(at.ToUnixTimeSeconds()));
        learnings.Add(learning);
        Write(learnings);
        return learning;
    }

    public Learning Update(string id, Func<Learning, Learning> change) => Serialized(() => Replace(id, change));

    private Learning Replace(string id, Func<Learning, Learning> change)
    {
        var learnings = Load().ToList();
        var index = learnings.FindIndex(learning => learning.Id == id);
        if (index < 0) throw new SkillEditorStore.EditException("This rule is no longer in your learnings.");
        learnings[index] = change(learnings[index]);
        Write(learnings);
        return learnings[index];
    }

    public const string Changed = "The rule changed. Approve it again.";
    public const string DeclinedReason = "This rule was declined.";
    /// <summary>The skill's text changed after the price was shown: nothing is sent.</summary>
    public const string RecipeChanged = "The skill changed. Approve again to redo it against the new text.";
    /// <summary>The skill's text changed while Claude worked: the reply is kept, and nothing is saved.</summary>
    public const string SkillChanged = "The skill changed while Claude worked. Approve again to redo it against the new text.";

    /// <summary>A reply or failure for a request the creator has since reworded, retargeted, declined or finished. It is discarded.</summary>
    public sealed class SupersededException() : Exception("This Approve request was superseded.");

    public Learning Reword(string id, string rule)
    {
        var trimmed = AgentLearning.Rule(rule) ?? throw new SkillEditorStore.EditException(
            $"Write the rule as one sentence on one line, in at most {AgentLearning.MaxRuleCharacters} characters.");
        return Update(id, learning => Drop(Open(learning) with { Rule = trimmed }));
    }

    public Learning Retarget(string id, string skill, SkillLibrary library)
    {
        if (!library.Entries.Any(entry => entry.Name == skill && entry.Reason is null))
            throw new SkillEditorStore.EditException("Choose a skill in your library.");
        return Update(id, learning => Drop(Open(learning) with { Skill = skill }));
    }

    /// <summary>Decline also ends an approval in flight: its reply is discarded.</summary>
    public Learning Decline(string id) => Update(id, learning => Open(learning) with { State = LearningState.Declined, Reason = null, Request = null, Reply = null });

    /// <summary>Undo for Decline: the rule is offered again.</summary>
    public Learning Restore(string id) => Update(id, learning =>
        learning.State == LearningState.Declined ? learning with { State = LearningState.Offered } : learning);

    /// <summary>
    /// Approve, before anything is dispatched: binds a request to the wording and skill the creator approved and to the recipe it
    /// quotes (<paramref name="recipe"/>, its SHA-256), which must still be the skill's text. A request for the same recipe that already
    /// has a reply, or may still get one, is kept, so a retry reuses what was paid for. If this write fails, nothing may be sent.
    /// </summary>
    public Learning Begin(string id, string rule, string skill, string recipe, SkillEditorStore skills) => Update(id, learning =>
    {
        Open(learning);
        if (learning.State == LearningState.Declined) throw new SkillEditorStore.EditException(DeclinedReason);
        if (learning.Rule != rule || learning.Skill != skill) throw new SkillEditorStore.EditException(Changed);
        if (skills.Library().Entries.FirstOrDefault(entry => entry.Name == skill) is not { } entry || SkillPassages.Hash(entry.Markdown) != recipe)
            throw new SkillEditorStore.EditException(RecipeChanged);
        var keep = learning.Request is not null && learning.State is LearningState.Approving or LearningState.NotSaved && learning.Recipe == recipe;
        return learning with
        {
            State = LearningState.Approving, Reason = null,
            Request = keep ? learning.Request : Guid.NewGuid().ToString(), Reply = keep ? learning.Reply : null,
            Recipe = keep ? learning.Recipe : recipe
        };
    });

    /// <summary>Stores Claude's reply on the offer before the skill is saved. A reply to any other request is discarded.</summary>
    public Learning Record(string id, string request, JsonObject reply) => Update(id, learning =>
        Current(learning, request) with { Reply = (JsonObject)reply.DeepClone() });

    /// <summary>A failed request: only the request the offer is waiting on can mark it Not saved.</summary>
    public Learning NotSaved(string id, string request, string reason) => Update(id, learning =>
        Current(learning, request) with { State = LearningState.NotSaved, Reason = reason, Request = null, Reply = null });

    private static Learning Current(Learning learning, string request) =>
        learning.State == LearningState.Approving && learning.Request == request ? learning : throw new SupersededException();

    /// <summary>A new wording or skill needs a new request.</summary>
    private static Learning Drop(Learning learning) => learning with
    {
        Request = null,
        Reply = null,
        State = learning.State == LearningState.Approving ? LearningState.Offered : learning.State
    };

    /// <summary>
    /// Works the stored reply into the skill through the skill editor, so history, rotation and Reset to shipped still apply.
    /// Only the request the offer is waiting on is saved; any other is discarded. If the skill already holds this reply (saved
    /// before the offer could be marked), it isn't saved twice. A reply that can't be applied leaves the skill unchanged and
    /// marks the rule Not saved with the reason; a failed save also keeps the reply for a retry.
    /// </summary>
    public Learning Approve(string id, string request, SkillEditorStore skills, DateTimeOffset? at = null) =>
        Serialized(() => Commit(id, request, skills, at));

    private Learning Commit(string id, string request, SkillEditorStore skills, DateTimeOffset? at)
    {
        var learning = Current(Load().FirstOrDefault(item => item.Id == id) ??
            throw new SkillEditorStore.EditException("This rule is no longer in your learnings."), request);
        string? reason = null;
        var keep = false;
        try
        {
            var reply = learning.Reply ?? throw new SkillPassages.FailureException(SkillPassages.Failure.Invalid);
            var entry = skills.Library().Entries.FirstOrDefault(item => item.Name == learning.Skill)
                ?? throw new SkillEditorStore.EditException("This skill is no longer in your library.");
            if (SkillPassages.Hash(entry.Markdown) != learning.Recipe)
            {
                keep = true;
                throw new SkillEditorStore.EditException(SkillChanged);
            }
            if (!AlreadySaved(reply, entry, skills))
            {
                var text = SkillPassages.Apply(reply, entry.Markdown);
                keep = true;
                skills.Save(text, editing: learning.Skill);
            }
        }
        catch (SkillPassages.FailureException failure) { reason = failure.Message; }
        catch (SkillEditorStore.EditException error) { reason = error.Message; }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { reason = "VoxClip couldn’t save the skill."; }
        var version = reason is null && skills.History(learning.Skill).FirstOrDefault() is { } newest ? newest.Number + 1 : (int?)null;
        return Update(id, item =>
        {
            var current = Current(item, request) with { State = reason is null ? LearningState.Approved : LearningState.NotSaved, Reason = reason };
            if (reason is null)
                current = current with
                {
                    Version = version, Passage = SkillPassages.Added(current.Reply),
                    ApprovedAt = DateTimeOffset.FromUnixTimeSeconds((at ?? DateTimeOffset.UtcNow).ToUnixTimeSeconds())
                };
            return reason is null || !keep ? current with { Request = null, Reply = null } : current;
        });
    }

    /// <summary>The newest version is the recipe this reply was applied to, and the current recipe is the result.</summary>
    private static bool AlreadySaved(JsonObject reply, SkillLibrary.Entry entry, SkillEditorStore skills)
    {
        if (!entry.IsOverride || skills.History(entry.Name).FirstOrDefault() is not { } previous) return false;
        try { return SkillPassages.Apply(reply, previous.Markdown) == entry.Markdown; }
        catch (SkillPassages.FailureException) { return false; }
    }

    private static Learning Open(Learning learning) =>
        learning.State == LearningState.Approved ? throw new SkillEditorStore.EditException(AlreadyApproved) : learning;

    private static Learning Read(JsonNode? node)
    {
        var item = node as JsonObject ?? throw new FormatException();
        var evidence = (item["evidence"] as JsonArray ?? throw new FormatException()).Select(value => value as JsonObject ?? throw new FormatException())
            .Select(entry => new LearningEvidence(AgentLearning.ReadKind(Text(entry["kind"])) ?? throw new FormatException(), Required(entry["turnId"]),
                Text(entry["changeId"]), Required(entry["summary"]))).ToArray();
        return new(Required(item["id"]), Required(item["rule"]), Required(item["skill"]), evidence, Required(item["projectId"]),
            Required(item["turnId"]), Required(item["connector"]), Required(item["model"]),
            DateTimeOffset.Parse(Required(item["createdAt"]), CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal),
            AgentLearning.ReadState(Text(item["state"])) ?? throw new FormatException(), Text(item["reason"]), Text(item["request"]),
            item["reply"] is JsonObject reply ? (JsonObject)reply.DeepClone() : null,
            item["version"] is JsonValue number && number.TryGetValue<int>(out var version) ? version : null, Text(item["passage"]),
            Text(item["approvedAt"]) is { } approved ? DateTimeOffset.Parse(approved, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal) : null,
            Text(item["recipe"]));
    }

    private static JsonObject Write(Learning learning)
    {
        var json = new JsonObject
        {
            ["id"] = learning.Id, ["rule"] = learning.Rule, ["skill"] = learning.Skill,
            ["evidence"] = new JsonArray([.. learning.Evidence.Select(AgentLearning.ToJson)]),
            ["projectId"] = learning.ProjectId, ["turnId"] = learning.TurnId, ["connector"] = learning.Connector, ["model"] = learning.Model,
            ["createdAt"] = learning.CreatedAt.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture),
            ["state"] = AgentLearning.Wire(learning.State)
        };
        if (learning.Reason is { } reason) json["reason"] = reason;
        if (learning.Request is { } request) json["request"] = request;
        if (learning.Recipe is { } recipe) json["recipe"] = recipe;
        if (learning.Reply is { } reply) json["reply"] = reply.DeepClone();
        if (learning.Version is { } version) json["version"] = version;
        if (learning.Passage is { } passage) json["passage"] = passage;
        if (learning.ApprovedAt is { } approvedAt) json["approvedAt"] = approvedAt.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture);
        return json;
    }

    private static string Required(JsonNode? node) => Text(node) ?? throw new FormatException();
    private static string? Text(JsonNode? node) => node is JsonValue value && value.TryGetValue<string>(out var text) ? text : null;
}

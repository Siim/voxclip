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

    /// <summary>Replaces the file. Only the store's own writes call this, under the lock and after reading the row they change.</summary>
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

    /// <summary>A rule whose approval may already be in its skill: it stays as it is until recovery has checked that skill.</summary>
    public const string Checking = "Checking the saved skill. Try again when Skills are available.";

    public Learning Reword(string id, string rule, SkillEditorStore? skills = null)
    {
        var trimmed = AgentLearning.Rule(rule) ?? throw new SkillEditorStore.EditException(
            $"Write the rule as one sentence on one line, in at most {AgentLearning.MaxRuleCharacters} characters.");
        return Settled(id, skills, learning => Drop(Open(learning) with { Rule = trimmed }));
    }

    public Learning Retarget(string id, string skill, SkillEditorStore skills)
    {
        if (!skills.Library().Entries.Any(entry => entry.Name == skill && entry.Reason is null))
            throw new SkillEditorStore.EditException("Choose a skill in your library.");
        return Settled(id, skills, learning => Drop(Open(learning) with { Skill = skill }));
    }

    /// <summary>Decline also ends an approval in flight: its reply is discarded. An approval already saved into the skill is recovered first, so it can't be declined.</summary>
    public Learning Decline(string id, SkillEditorStore? skills = null) =>
        Settled(id, skills, learning => Open(learning) with { State = LearningState.Declined, Reason = null, Request = null, Reply = null });

    /// <summary>Undo for Decline: the rule is offered again.</summary>
    public Learning Restore(string id, SkillEditorStore? skills = null) => Settled(id, skills, learning =>
        learning.State == LearningState.Declined ? learning with { State = LearningState.Offered } : learning);

    /// <summary>
    /// Changes one row under the lock. A row with a pending mark is settled first: recovery checks it against its skill through
    /// <paramref name="skills"/>. With no skill store, or a mark recovery couldn't check, the row stays as it is.
    /// </summary>
    private Learning Settled(string id, SkillEditorStore? skills, Func<Learning, Learning> change) => Serialized(() =>
    {
        if (Load().Any(item => item.Id == id && item.Pending is not null)) Unsettled(id, skills is null ? null : Recover(skills));
        return Replace(id, change);
    });

    /// <summary>Refuses a change while the row still has a pending mark after recovery (or with no recovery at all).</summary>
    private static void Unsettled(string id, IReadOnlyList<Learning>? recovered)
    {
        if (recovered is null || recovered.Any(item => item.Id == id && item.Pending is not null)) throw new SkillEditorStore.EditException(Checking);
    }

    /// <summary>
    /// Approve, before anything is dispatched: binds a request to the wording and skill the creator approved and to the recipe it
    /// quotes (<paramref name="recipe"/>, its SHA-256), which must still be the skill's text. A request for the same recipe whose reply is
    /// stored is kept, so a retry reuses what was paid for. Any other gets a fresh request: an interrupted one may already have been
    /// charged, and the creator retries it knowingly. If this write fails, nothing may be sent.
    /// </summary>
    public Learning Begin(string id, string rule, string skill, string recipe, SkillEditorStore skills) => Serialized(() =>
    {
        Unsettled(id, Recover(skills));
        return Bind(id, rule, skill, recipe, skills);
    });

    private Learning Bind(string id, string rule, string skill, string recipe, SkillEditorStore skills) => Update(id, learning =>
    {
        Open(learning);
        if (learning.State == LearningState.Declined) throw new SkillEditorStore.EditException(DeclinedReason);
        if (learning.Rule != rule || learning.Skill != skill) throw new SkillEditorStore.EditException(Changed);
        if (skills.Library().Entries.FirstOrDefault(entry => entry.Name == skill) is not { } entry || SkillPassages.Hash(entry.Markdown) != recipe)
            throw new SkillEditorStore.EditException(RecipeChanged);
        var keep = learning.Request is not null && learning.Reply is not null && learning.State is LearningState.Approving or LearningState.NotSaved &&
            learning.Recipe == recipe;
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
    /// Works the stored reply into the skill through the skill editor, so history, rotation and Reset to shipped still apply. Only
    /// the request the offer is waiting on is saved; any other is discarded. The reply is applied to the skill's current text, which
    /// must still be the recipe the request quoted. Before the skill is written, the offer records a pending mark with the SHA-256 of
    /// the text being saved, so an approval cut off after that write is finished by recovery and never saved twice. A reply that
    /// can't be applied leaves the skill unchanged and marks the rule Not saved with the reason; a failed save, or a skill that
    /// changed while Claude worked, keeps the reply.
    /// </summary>
    public Learning Approve(string id, string request, SkillEditorStore skills, DateTimeOffset? at = null) =>
        Serialized(() => Commit(id, request, skills, at ?? DateTimeOffset.UtcNow));

    private Learning Commit(string id, string request, SkillEditorStore skills, DateTimeOffset at)
    {
        var recovered = Recover(skills, at);
        Unsettled(id, recovered);
        var learning = Current(recovered.FirstOrDefault(item => item.Id == id) ??
            throw new SkillEditorStore.EditException("This rule is no longer in your learnings."), request);
        string? reason = null;
        SkillPassages.AppliedEdit? applied = null;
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
            applied = SkillPassages.Applied(reply, entry.Markdown);
        }
        catch (SkillPassages.FailureException failure) { reason = failure.Message; }
        catch (SkillEditorStore.EditException error) { reason = error.Message; }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { reason = "VoxClip couldn’t save the skill."; }
        if (applied is not null)
        {
            // If this write fails, nothing is saved and the reply stays for a retry.
            Replace(id, item => Current(item, request) with
            {
                Pending = new LearningPending(item.Skill, SkillPassages.Hash(applied.Text)), Passage = applied.Passage, Offset = applied.Offset
            });
            keep = true;
            try { skills.Save(applied.Text, editing: learning.Skill); }
            catch (SkillEditorStore.EditException error) { reason = error.Message; }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { reason = "VoxClip couldn’t save the skill."; }
        }
        var version = reason is null ? Version(learning.Skill, skills) : null;
        return Replace(id, item =>
        {
            var current = Current(item, request) with { Pending = null };
            if (reason is null) return Finish(current, version, at);
            current = current with { State = LearningState.NotSaved, Reason = reason, Passage = null, Offset = null };
            return keep ? current : current with { Request = null, Reply = null };
        });
    }

    /// <summary>
    /// Settles approvals cut off between saving the skill and marking the offer. An approving offer whose pending mark matches its
    /// skill's current text is Approved with that version. A mark that doesn't match is dropped: the skill was never written, or has
    /// changed since, and nothing is claimed. A mark whose skill can't be read is kept, and its row waits. Runs when the store loads
    /// and before any change to a row with a mark.
    /// </summary>
    public IReadOnlyList<Learning> Recover(SkillEditorStore skills, DateTimeOffset? at = null) => Serialized(() =>
    {
        var learnings = Load().ToList();
        if (!learnings.Any(learning => learning.Pending is not null)) return (IReadOnlyList<Learning>)learnings;
        var library = skills.Library();
        var changed = false;
        for (var index = 0; index < learnings.Count; index++)
        {
            if (learnings[index].Pending is not { } pending ||
                library.Entries.FirstOrDefault(entry => entry.Name == pending.Skill) is not { } entry) continue;
            changed = true;
            learnings[index] = learnings[index] with { Pending = null };
            if (learnings[index].State != LearningState.Approving || SkillPassages.Hash(entry.Markdown) != pending.Sha256)
            {
                learnings[index] = learnings[index] with { Passage = null, Offset = null };
                continue;
            }
            learnings[index] = Finish(learnings[index], Version(pending.Skill, skills), at ?? DateTimeOffset.UtcNow);
        }
        if (changed) Write(learnings);
        return learnings;
    });

    /// <summary>The version the skill's current text is: one past its newest history entry.</summary>
    private static int? Version(string skill, SkillEditorStore skills) => skills.History(skill).FirstOrDefault() is { } newest ? newest.Number + 1 : null;

    private static Learning Finish(Learning learning, int? version, DateTimeOffset at) => learning with
    {
        State = LearningState.Approved, Reason = null, Version = version,
        ApprovedAt = DateTimeOffset.FromUnixTimeSeconds(at.ToUnixTimeSeconds()), Request = null, Reply = null
    };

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
            Text(item["recipe"]),
            item["pending"] is JsonObject pending ? new LearningPending(Required(pending["skill"]), Required(pending["sha256"])) : null,
            item["offset"] is JsonValue at && at.TryGetValue<int>(out var offset) ? offset : null);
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
        if (learning.Pending is { } pending) json["pending"] = new JsonObject { ["skill"] = pending.Skill, ["sha256"] = pending.Sha256 };
        if (learning.Reply is { } reply) json["reply"] = reply.DeepClone();
        if (learning.Version is { } version) json["version"] = version;
        if (learning.Passage is { } passage) json["passage"] = passage;
        if (learning.Offset is { } offset) json["offset"] = offset;
        if (learning.ApprovedAt is { } approvedAt) json["approvedAt"] = approvedAt.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture);
        return json;
    }

    private static string Required(JsonNode? node) => Text(node) ?? throw new FormatException();
    private static string? Text(JsonNode? node) => node is JsonValue value && value.TryGetValue<string>(out var text) ? text : null;
}

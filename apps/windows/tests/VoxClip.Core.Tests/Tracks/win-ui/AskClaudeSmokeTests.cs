#if WIN_UI_TESTS
using System.Text.Json.Nodes;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using Xunit;
using static VoxClip.Core.Tests.Tracks.WinUi.AskClaudeAppTests;
using static VoxClip.Core.Tests.Tracks.WinUi.MakeItPostableTests;

namespace VoxClip.Core.Tests.Tracks.WinUi;

/// <summary>The Windows chat effects smoke, a headless twin of Mac <c>S-ask-bleep-blur</c> and <c>S-ask-overlay</c>: the user selects words,
/// clicks ✦ Ask Claude to focus Agent Chat with them attached, sends a message, and reviews, adjusts, undoes and redoes effect cards inline.
/// A scripted Claude Code connector answers through <see cref="AgentChatSession"/>; nothing is paid or sent anywhere.</summary>
public sealed class AskClaudeSmokeTests
{
    private sealed class Smoke(EditorViewModel editor, AgentChatViewModel chat, Fake fake)
    {
        internal List<string> Log { get; } = [];
        internal List<string> Failures { get; } = [];
        internal int FocusCalls { get; set; }

        internal void Record(string action, params (string Invariant, bool Passed, string Detail)[] checks)
        {
            Log.Add($"{Log.Count + 1}. {action}");
            foreach (var (invariant, passed, detail) in checks)
            {
                Log.Add($"   {invariant} {(passed ? "pass" : "FAIL")}: {detail}");
                if (!passed) Failures.Add($"{action} · {invariant}: {detail}");
            }
        }

        /// <summary>The preview and export paths resolve the same clip effects.</summary>
        internal (string, bool, string)[] Render()
        {
            var data = Path.Combine(Path.GetTempPath(), "voxclip-ask-claude-smoke");
            var preview = ClipRenderInput.Resolve(editor.Project, "c1", data, Root)?.Effects?.Effects ?? [];
            var export = ClipRenderInput.Resolve(editor.Project, "c1", data, Root)?.Effects?.Effects ?? [];
            var same = preview.Count > 0 && preview.Select(effect => effect.Id).SequenceEqual(export.Select(effect => effect.Id));
            return [("A8", same, "preview and export effects: " + string.Join(", ", preview.Select(effect => effect.Id)))];
        }

        internal async Task RunAsync(int first, int last, string instruction, string[] expected, int expectedZooms, string undoOne, int offers = 0, string? adjust = null)
        {
            var beforeEffects = editor.Project.ClipEffects.Count;
            var beforeZooms = editor.Project.MotionCues.Count;

            // 1. Select words inside clip c1, then click ✦ Ask Claude -> attaches context and focuses Chat.
            editor.SetScope("c1");
            editor.Select(first);
            editor.Select(last, extend: true);
            var opened = editor.OpenAskClaudeOnSelection();
            Record($"select words {first}–{last}, click [✦ Ask Claude]",
                ("A1", opened && FocusCalls == 1, $"chat focused ({FocusCalls})"),
                ("A2", chat.Attachments.Count == 1 && chat.Attachments[0].Kind == AgentContextKind.Words && chat.Attachments[0].StartWordId == editor.Words[first].Id,
                    $"attachments: {string.Join(", ", chat.Attachments.Select(item => item.Kind))}"),
                ("A3", fake.Requests.Count == 0, "nothing is sent before Send"));

            // 2. Send the instruction in Chat.
            await chat.SendAsync(instruction, TestContext.Current.CancellationToken);
            var row = chat.Turns.LastOrDefault();
            var cards = row?.EffectCards ?? [];
            var kinds = editor.Project.ClipEffects.Select(effect => effect.GetProperty("kind").GetString()!).ToArray();
            List<(string, bool, string)> answer =
            [
                ("A4", fake.Requests.Count == 1 && row?.Turn.Request.Text == instruction, $"{fake.Requests.Count} request(s)"),
                ("A5", kinds.Order().SequenceEqual(expected.Order()) && editor.Project.MotionCues.Count == expectedZooms,
                    $"effects: [{string.Join(", ", kinds)}], zooms: {editor.Project.MotionCues.Count}"),
                ("A6", cards.Count == expected.Length + expectedZooms && cards.All(card => card.State == AgentEffectCardState.Preview),
                    "cards: " + string.Join("; ", cards.Select(card => card.Title + " " + card.State))),
                .. Render()
            ];
            if (offers > 0)
            {
                var offered = row?.Turn.Offers.Count(offer => offer.State == AgentOfferState.Offered) ?? 0;
                answer.Add(("A9", offered == offers, $"{offered} offer(s) wait for click; no voice was made"));
            }
            Record($"type '{instruction}', send in Chat", [.. answer]);
            if (row is null) return;

            // 3. Adjust a card inline: nudge its start by 0.1 s.
            if (adjust is not null && cards.FirstOrDefault(card => card.Effect?.Kind == adjust) is { Effect: { } beforeEffect } adjusted)
            {
                var start = beforeEffect.Start;
                chat.BeginEffectAdjustment(adjusted);
                Assert.True(chat.NudgeEffectBoundary(true, 1));
                var moved = chat.AdjustingEffectCard?.Effect?.Start ?? start;
                Record($"click [Adjust] on {adjusted.Title}, nudge its start",
                    [("A10", Math.Abs(moved - start - 0.1) < 1e-6, $"start {start} → {moved}"), .. Render()]);
                chat.EndEffectAdjustment();
            }

            // 4. Undo one card: the others stay.
            if (chat.Turns[^1].EffectCards.FirstOrDefault(card => card.Effect?.Kind == undoOne) is { } undone)
            {
                chat.UndoEffect(undone);
                var left = editor.Project.ClipEffects.Select(effect => effect.GetProperty("kind").GetString()!).ToArray();
                var state = chat.Turns[^1].EffectCards.First(card => card.Path == undone.Path).State;
                Record($"click [Undo] on {undone.Title}",
                    ("A11", !left.Contains(undoOne) && left.Length == expected.Length - 1 && state == AgentEffectCardState.Undone,
                        "left: " + string.Join(", ", left)));
            }

            // 5. Undo all, then Edit › Redo.
            chat.UndoAllEffects(chat.Turns[^1].Turn.Id);
            var afterUndoAll = editor.Project.ClipEffects.Count == beforeEffects && editor.Project.MotionCues.Count == beforeZooms &&
                chat.Turns[^1].EffectCards.All(card => card.State == AgentEffectCardState.Undone);
            Record("click [Undo all]",
                ("A12", afterUndoAll && chat.CanRedoEffectUndo, $"effects left: {editor.Project.ClipEffects.Count}, zooms: {editor.Project.MotionCues.Count}"),
                ("A3", fake.Requests.Count == 1, "undo sent nothing"));
            chat.RedoEffectUndo();
            Record("click [Edit › Redo]",
                ("A13", editor.Project.ClipEffects.Count == expected.Length - 1 && editor.Project.MotionCues.Count == expectedZooms,
                    $"restored effects: {editor.Project.ClipEffects.Count}, zooms: {editor.Project.MotionCues.Count}"));
        }
    }

    private static Smoke Prepare(string say, params JsonNode[] calls)
    {
        var (editor, fake) = Open();
        fake.StructuredReply = new JsonObject { ["say"] = say, ["done"] = true, ["calls"] = new JsonArray(calls) };
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        var smoke = new Smoke(editor, chat, fake);
        editor.OpenAskClaudeInChat = selection =>
        {
            if (chat.ContextFor(selection) is not { } context) return false;
            chat.AttachSelection([context], adding: false);
            smoke.FocusCalls++;
            return true;
        };
        chat.AttachSession(new(editor.Project, Root, fake, "fixture"));
        return smoke;
    }

    private static JsonObject TimelineCall(string reason, params JsonNode[] effects) => new()
    {
        ["tool"] = "propose_timeline",
        ["args"] = new JsonObject { ["clipId"] = "c1", ["reason"] = reason, ["effects"] = new JsonArray(effects) }
    };

    private static void Pass(Smoke smoke) => Assert.True(smoke.Failures.Count == 0, string.Join("\n", smoke.Failures) + "\n" + string.Join("\n", smoke.Log));

    [Fact]
    public async Task SAskBleepBlur()
    {
        var smoke = Prepare("Blurred the invoice and added a pop.",
            TimelineCall("Blur the invoice and accent the beat.",
                new JsonObject
                {
                    ["kind"] = "blur", ["startWord"] = 12, ["endWord"] = 16, ["reason"] = "Blur the invoice",
                    ["rect"] = new JsonObject { ["x"] = 0.55, ["y"] = 0.2, ["width"] = 0.35, ["height"] = 0.3 }
                },
                new JsonObject { ["kind"] = "soundEffect", ["startWord"] = 13, ["endWord"] = 14, ["reason"] = "Accent the beat", ["query"] = "pop" }));
        await smoke.RunAsync(12, 16, "blur the invoice on screen and add a pop", ["blur", "sound"], expectedZooms: 0, undoOne: "blur", adjust: "blur");
        Pass(smoke);
    }

    [Fact]
    public async Task SAskOverlay()
    {
        var words = new JsonArray(Enumerable.Range(15, 5).Select(i => (JsonNode)$"w{i}").ToArray());
        var smoke = Prepare("Added a title, an emoji and a zoom, and offered a rewrite.",
            TimelineCall("Highlight the passage.",
                new JsonObject { ["kind"] = "motionTitle", ["startWord"] = 12, ["endWord"] = 13, ["reason"] = "Add title", ["text"] = "Day 1" },
                new JsonObject { ["kind"] = "emojiPop", ["startWord"] = 15, ["endWord"] = 16, ["reason"] = "Add emoji", ["text"] = "⭐" },
                new JsonObject { ["kind"] = "zoom", ["startWord"] = 12, ["endWord"] = 14, ["reason"] = "Push in", ["scale"] = 1.2 }),
            new JsonObject
            {
                ["tool"] = "offer",
                ["args"] = new JsonObject { ["kind"] = "revoice", ["target"] = "c1", ["words"] = words, ["brief"] = "film a quick clip in one go" }
            });
        await smoke.RunAsync(12, 19, "add a title Day 1, an emoji and a zoom", ["title", "sticker"], expectedZooms: 1, undoOne: "sticker", offers: 1, adjust: "title");
        Pass(smoke);
    }
}
#endif

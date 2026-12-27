# Shared prompts

`agent-chat.json` v12 extends `reviewRule` with versions for taste calls: up to two alternates on one taste-call change (at most three versions in all, once per turn, free changes only; #114; `paidReviewRule` and `paidAlternates` hold the wording for paid versions and are read only while the apps' paid-version switch is on, which it isn't in this release, #129) and the revise guard (v10 in #114); v12 also covers queued and parallel requests: each running request is its own turn and harness session, a queued request is saved as a queued turn in the v10 project step, and its marks, notes and learnings are read when it starts (#112); v11 adds the optional `learn` offer and its rules, the skills and recent Keep and Undo decisions as `learnings` data, and skill recipes sent only as message data (v8 to v10 in #113); v10 moves join/transition taste out of the system prompt into bound skills (#108); v9 extends `reviewRule`: revising one change proposes only its replacement (v8 in #110); v8 adds the `mark` guidance for a picture-mark aim and its marked frame (#111); v7 carries recording notes after the aim (v6 in #102) and style kits as request data (v6 in #103); v4 defines the `agent_step` reply, Check with me guidance, join guidance, and the rules and request
sections for an in-process turn. The reply carries up to six calls; each call's
arguments are validated against the named harness tool before it runs. A paid
action is only an offer, never an instruction to a provider.

`agent-chat.json`'s `scenes` part (`promptVersion` 15) holds the two sentences that say when to ask for `scene_guide`. They are sent, and the prompt is version 15, only while the apps' scene switch is on, which it isn't in any build (scene plan package 5, doc/spec/scenes.md section 19); with the switch off the prompt is version 14, byte for byte. `scene-guide.md` is what `scene_guide` returns: the director's rules, then sections 1 to 10 of doc/spec/scenes.md word for word, written in by `tools/scenes/update_scene_guide.py`.

`voice-rewrite-fit.json` (`schemaVersion: 1`, `promptVersion: 1`) is the bounded,
review-only wording-fit prompt. It contains longer/shorter and measured feedback
templates and a strict `{phrases: [{ordinal, action, text}]}` schema. Only
`action: "keepOriginal"` with empty text keeps the recording. Each request lists
only its unfitted phrases; the service rejects missing, duplicate or unsolicited
ordinals. Neither fit approval nor a fit reply authorizes audio synthesis.
The Mac service consumes it; the Windows automatic-fit behavior/UI twin is owed.
`tools/fixtures/voice-lab/generate_autofit.py` pins its hash and longer, shorter,
measured-longer and measured-shorter requests. The normal LLM generator includes
its SHA-256 in the deliberate voice-rewrite/CLI request hash manifest changes.

The macOS and Windows apps send the same prompts to every LLM connector. The prompt text, presets, limits and output schemas live only in this folder. Neither app may keep a copy of prompt text in source code.

`clip-autopilot.json` includes directional zooms. The canonical reader accepts legacy entries without `direction`; strict output modes require it.

`clip-listen-through.json` (`promptVersion` 1) defines the shared `clip_listen_through` reply. An empty `problems` array means the clip holds together; each problem names its kind and gives a short reason. On a failure, send `repairInstruction` once with the original planner schema, the heard parts, and the reason. `repairContextWords` bounds the nearby source context for the repair. Check the revised clip once and keep it even if the second verdict lists a problem.

| File | Feature | Milestone |
| --- | --- | --- |
| `clip-finder.json` | AI clip finding (`promptVersion` 8): v8 moves editorial clip taste into bound skills alongside v7's saved recording notes; numbered sentence lines, ordered `parts` (`start_line`, `end_line`), and `not_in_take`. V5 permits ordered parts whenever the beats are spread out. Best versions (`bestTakes`) sends labelled recordings and beats and accepts a checked `take_reason` per part. Custom and Best versions allow up to eight parts; other presets allow one and all existing presets retain their v3 request bytes (ai.md §11). | Mac and Windows Core |
| `ai-tighten.json` | AI tighten: system prompt, strength levels, verification limits, output schema `tighten_edits` | M2 |
| `voice-rewrite.json` | Voice Lab passage/full-take proposal (`promptVersion` 3): system prompt, request templates with the length budget (`targetSeconds`, `minChars`, `maxChars`), optional expression annotations and next steps, output schema `voice_rewrite_proposal` | Swift and Windows Core services; Windows annotation behavior owed |
| `patch-rewrite.json` | Voice Lab Fix with AI line edits (`promptVersion` 3): system prompt with the editing rules, transcript block in the clip finder's line format, request templates for each line's range of letters and digits and for the instruction, optional expression annotations and next steps, output schema `patch_edits`, the "Check this" badge copy | Swift and Windows Core services; Windows annotation behavior owed |
| `voice-rewrite-tried.json` | The fix loop's memory (`promptVersion` 2): the header, line and result phrases that list a stuck phrase's tried wordings with their measured results and forbid repeats, appended to every reworded round, and the `bridge` lines that require a measured round's reworded phrase to keep its bridge words (voice-lab.md §8.2.2). Version 2 added `bridge` and the `missingBridge` result. No shared fixture pins it | Swift app; Windows owed |
| `rewrite-next-actions.json` | Rewrite next steps (`promptVersion` 2): scoped and open feedback blocks, phrase line, blocked reasons, the "Change fewer words" and merge instructions (voice-lab.md §8.2.1) | Swift app; Windows owed |
| `clip-autopilot.json` | Make it postable planner (file format 3, `promptVersion` 23): v23 moves editorial shape, look, B-roll and post-copy taste into bound skills while keeping v22's saved recording notes. v20 prefers continuous stretches in short takes and asks for complete thoughts and fewer jumps; the editor also gets the sentence and 8-second minimums for stretch and story parts, except existing selections and showreels. v19 puts the stakes title in the hook and uses a top title for number claims a counter cannot render; v18 uses face-safe counters for numbers; v17 asks for story graphics; v16 uses the tightened Pace line for multi-part clips; v15 starts with the strongest story when the beats are spread out, and prefers that to fragments; shapes, ordered parts, revisions, companion footage, motion templates and the look (one of `shared/looks/clip-looks.json`'s visible looks with `lookAmount`, `lookFix` and `lookAlternatives`). Multi-recording moments add `sections.takes`, labelled beats and per-part `takeReason`. Plans still reply with word indices, carrying the checked reasons locally, and single-recording request data retains its v12 shape (ai.md §16). Its `looks` list is generated: run `tools/looks/generate_prompt_looks.py` after changing the looks file, never edit it by hand. Run `tools/fixtures/autopilot/generate_plan_frames.py` and `generate_plan_looks.py` when changing it; `plan-parts-cases.json` and the existing Autopilot vectors pin the prompt hash. | Mac and Windows Core |
| `clip-autopilot-outline.json` | Optional long-take outline (`promptVersion` 4, ai.md §16): v4 carries bound skill taste alongside v3's saved recording notes. Defines the through-line and beat schema and the delimiters for attaching the outline as untrusted data to the moments request. `clip-autopilot.json` sets the duration and word-count thresholds, so short takes do not load this file. Both requests are replayed in the connector fixtures. | Mac and Windows Core |
| `caption-pick.json` | Caption style per clip while the clip style's captions are Auto (`promptVersion` 1, doc/spec/ai.md §17, design.md §6.6): system prompt, style and clip line templates, limits (24 clips, 600 characters per clip, 120-character reason), effort `xhigh`, output schema `caption_picks`. Vectors: `shared/fixtures/clip-style/caption-pick.json` from `tools/fixtures/clip-style/gen_caption_pick.py` | Swift and Windows Core `CaptionPicker`; Mac App Pick styles; Windows action owed |
| `ask-claude.json` | Ask Claude on a selection, clip or time range (`promptVersion` 1, doc/spec/ai.md §18, design.md §6.8): system prompt, the 20-kind toolbox (Censor, Overlays, Timing, Words, Sound; the same operation set the planner uses), request templates (selection, indexed words, context, clip, frame, what the stretch already has, Vision detections, toolbox lines), limits (12 ops, 20 context words, 24 detections), effort `xhigh`, output schema `ask_claude_ops` with every field required and empty values for unused ones. Vectors: `shared/fixtures/ask-claude/ask-claude-cases.json` from `tools/fixtures/ask-claude/generate_ask_claude.py`, which renders the expected request independently and pins the prompt's SHA-256 | Swift Core `AskClaudeService`; Mac App ✦ Ask Claude; Windows owed |
| `rewrite-followup.json` | Talk back to Claude about one change of a Rewrite proposal (`promptVersion` 1, doc/spec/ai.md §12.10, design.md §6.3 "Talk back to Claude", ADR-R50): a system prompt that reuses `voice-rewrite.json`'s data-not-commands sentence and its "Why the length is fixed" paragraph word for word (the generator asserts both), request templates (the scope's transcript as the passage request's source block, the change's recorded words, every version so far and every message, oldest first, the newest the instruction), two return lines (one new version, or `alternatives` for "3 more versions"), limits (a 20-word note, at most two next steps of at most six words, three alternatives), the steady bubbles and the keep bubble, and two output schemas, `rewrite_followup` `{text, note, nextSteps}` and `rewrite_followup_versions` `{alternatives, note, nextSteps}`. Vectors: `shared/fixtures/rewrite-thread/request-cases.json` from `tools/fixtures/rewrite-thread/generate_request_cases.py`, which renders the expected requests and checked replies independently and pins the prompt's SHA-256 | Swift Core `RewriteFollowupService`; Mac App Rewrite thread; Windows owed |

The connector catalog, including the connection-test request, is `../catalog/llm-providers.json`. The normative behaviour (how requests are built, windowed, validated and finalised) is in [`doc/spec/ai.md`](../../doc/spec/ai.md).

The Swift and Windows Core `VoiceRewriteService` implementations consume `voice-rewrite.json`, and the `PatchRewriteService` implementations consume `patch-rewrite.json`, each with shared review-only behavior fixtures.

## How the apps load these files

Both apps ship these files unchanged, copied at build time. They never download prompts.

- **macOS.** `bundle.sh` copies `shared/` into `VoxClip.app/Contents/Resources/shared/` (architecture §2.4). There are no SwiftPM `resources:`.
- **Windows.** The `Content` item in architecture §2.4 copies `shared/**` (except fixtures) to `<output>\shared\`.
- **At runtime** both apps read `prompts/*.json` and `catalog/llm-providers.json` from `SharedResources.root`. If a file is missing or has an unknown `schemaVersion`, launch fails with `sharedResourcesMissing`.
- **Tests and `voxclip-cli` during development** resolve the same root through `VOXCLIP_SHARED_DIR` or the walk-up rule, so they read this folder directly.

## Parity tests (must fail on drift)

1. **Rendered-request parity.** Both test suites (`VoxClipCoreTests`, `VoxClip.Core.Tests`) render the clip-finder request for the golden transcript in `doc/spec/ai.md` §13.2: every preset, with and without instructions, one window and several. They compare `system`, `cachedBlock` and `instruction` byte for byte with `shared/fixtures/llm/clip-finder-requests.json`. A change to prompt text, templates or either app's rendering code fails both suites until the fixture is regenerated with `npm --prefix tools/fixtures/llm run generate` (an independent producer, not either app) and reviewed. `voxclip-cli find-clips --dry-run` prints the same three strings for manual comparison. AI tighten gets the same test with `ai-tighten-requests.json` in M2. The Voice Lab rewrite gets it with `voice-rewrite-requests.json`, and Fix with AI with `patch-rewrite-requests.json`: each suite sends every case through its `VoiceRewriteService` or `PatchRewriteService` and compares the strings that would be sent.
2. **Behaviour parity.** Both suites run every golden vector in `doc/spec/ai.md` §13: transcript formatting, `toFixed(1)`, `finalizeClips`, the VoxClip extensions, windowing, the AI tighten verifier, and request bodies per connector. They must reproduce the expected values exactly. The vectors live in `shared/fixtures/llm/`, transcribed from the spec.
3. **Bundle parity.** `bundle.sh` (macOS, `diff -r` of every copied `shared/` folder, release.md section 2.3) and a Windows build test (SHA-256 of every file under the output's `shared\prompts\` and `shared\catalog\`) compare the built app's copies with this folder. A stale copy fails the build.
4. **Schema subset.** A test checks every schema in these files and in the catalog against the canonical subset in spec §2.2.
5. **No prompt text in code.** Code review rule, backed by test 1: every string sent to a model is rendered from these files.

## Changing a prompt

1. Edit the JSON here and bump `promptVersion`.
2. Regenerate the request fixtures with `npm --prefix tools/fixtures/llm run generate`, review the diff, and update any affected golden vectors in `doc/spec/ai.md` §13 in the same change.
3. Run both test suites.
4. Keep the canonical schema subset: every object has `additionalProperties: false`, `required` is a subset of its properties (optional additive fields are allowed), and the only keywords are `type`, `properties`, `required`, `additionalProperties`, `items` and string `enum`. Supplied optional fields are validated. HTTP structured outputs and Codex CLI schema files promote optional properties to required at every depth on both platforms; canonical requests, Claude Code, and reply validation retain optionality.

Voice and patch Rewrite are `promptVersion` 3: both replies may add the optional
structured `nextActions` (at most four `{label, instruction, ordinals?}` one-click
fixes for blocked phrases; labels are display only). Mac HTTP strict shaping makes
the field and `ordinals` required, so the reply may give an empty array.
`rewrite-next-actions.json` (`promptVersion` 2) holds the scoped and open feedback
blocks, the per-phrase line and reasons (including `collision`), the built-in "Change fewer words"
and "Merge with phrase {m}" (`mergeInstruction`) instructions that a next step sends back through the request's `feedback`
(voice-lab.md §8.2.1). `tools/fixtures/voice-lab/generate_next_actions.py` pins all
three files' hashes. Windows consumes the new field only as schema; its behaviour is
owed.

Voice and patch Rewrite were `promptVersion` 2 before next steps. Their optional structured
`audioTags` never alter spoken-word fields: source-supported expressions only,
roughly one per eight words. `shared/data/voice-audio-tags.json` is the runtime
whitelist and duration source; keep the prompt's instruction list synchronized
when changing it. Unknown tags are dropped before speech. This version deliberately
updates the voice/patch request hashes and CLI reply goldens with
`npm --prefix tools/fixtures/llm run generate`.

## Relation to VoxConvo

`clip-finder.json` comes from the VoxConvo clip finder (`vox-api/src/services/clipService.ts`). `provenance.changes` records the VoxClip wording, numbered sentence lines and v3 story replies. `provenance.upstreamSystemPromptSha256` is the SHA-256 of the unmodified upstream prompt. VoxConvo and VoxClip have the same owner, Haugas Development OU, which publishes this prompt here under the repository's MIT License (`provenance.license`).

Because the VoxConvo API source is not public, the drift check against it is a manual maintainer step. Extract `SYSTEM_PROMPT` and `CLIP_PRESETS` from a VoxConvo checkout, apply the documented substitution, and compare the result with this file.

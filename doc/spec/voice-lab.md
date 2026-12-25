# Voice Lab

### Rewrite and lip-sync reliability (Mac, 2026-11-21; Windows where named)

On 20 and 21 November most Rewrite runs got stuck or lost what was paid. An autosave, a music track, a caption or colour change, a tab switch, another AI model or Claude mode's own edits made paid takes, a whole clip's voice and lip syncs stale, and Try Again met the same stop on every click. Paid voices lived only in memory until Use, so Esc, Close, Claude mode, Quit or a relaunch dropped them and the next run paid again. One network error ended a paid lip-sync job and could hold every later lip sync for five minutes. Packages A–F changed that:

- Only the user's own edits to what the voice and picture are made from make paid work stale (§8.15 "What counts as an edit").
- Every paid ElevenLabs take is journaled on disk as it arrives and reused without paying for the voice again (only its word check is priced) when the same words are voiced again (§3.4).
- A finished fal.ai lip sync is kept and recoverable through stale offers, late cancels, import errors and poll errors; a free retry is free, and one failure no longer holds the app-wide slot (§9.4, §9.6).
- A whole clip's retries can pass, keep what was paid, and run their free checks before paying (§8.14 items 3, 4 and 6).
- Nothing closes, re-sends, switches the voice, closes the project or quits over unused paid work without an inline question (§8.16), and Claude mode hands paid work back instead of paying for the patch on top (§8.17).
- The automatic fixes treat a failed take by what failed (§8.2.2), Eleven v4 segment timing up to 0.25 s past the audio is kept (§8.5), and Rewrite never starts with another video's voice (§6.13 item 6).

The rules behind them:

- A paid take or lip-sync result is on disk under `VoiceLab/<project>/`, described by a durable record, before any check that can fail, so no in-memory object is the only reference to it. The exception is a take journal entry that can't be written: the take then stays usable only in its run (§3.4 item 1). A whole clip's parts are journaled as takes, and on the Mac the Rewrite's proposal, with what its whole clip paid for, is saved beside them until Use or an explicit discard and comes back after a relaunch or a crash at any step before Use (§3.4 item 10, §3.5); its take plans live only in memory.
- A later failure, a cancel, a stale check, a closed panel or a relaunch never deletes or forgets an earlier paid output.
- Every retry first reuses what was paid. A click never charges more than the price on its button, and the button aims to show exactly what the click charges, with "· free" when nothing new is bought. On Mac, a phrase's lip-sync offer checks for an imported result even after relaunch (§9.6), and the whole-clip card prices adoptable parts at their word checks (§3.4 item 9). A Windows run over several windows prices an adopted take at its word check too (§3.4 item 11).
- A stale check never retires a plan that holds paid work. It says what changed, keeps the takes and offers Undo or an explicit Discard.
- Every stopped or failed card has at least one action that can succeed. Try Again appears only when a retry can pass.
- Free local checks run before the first paid request.

### Eleven v4 timing and the learning fix loop (Mac, 2026-11-04)

MVP18: every Eleven v4 take of a plain phrase failed "The take's word timing could not be validated", the
next phrase stopped with "can't be checked yet", and the automatic fixes retried the same failure. The client
compared the provider's characters with the typed text byte for byte and required each character to start
after the previous one ended. A correct reply can differ in ways that do not change the words, so those
replies were lost with the paid audio unusable.

**Tolerant timing (`VoiceLabProviderTiming.retime`).** Original `alignment` equal to the typed text with ordered
times is used exactly as before. Otherwise the original, then (v4 dialogue) `normalized_alignment`, is mapped to
the typed words:

- Characters are split into Unicode scalars with their times spread evenly. Times may end up to
  `overrunTolerance` (0.25 s) past the PCM and are clamped to it; a later end is `alignment_end_beyond_duration`.
  A character may start up to 1 ms before an earlier one (`alignment_time_order` otherwise) and may overlap the
  one before it.
- Every bracket expression (`[...]` without nested brackets or line breaks) is a direction, never a word: its
  scalars become spaces, whether or not the request carried it.
- Tokens split on Unicode White_Space are compared with `normalizeForMatch(nfc(...))`, so case, punctuation,
  apostrophes (U+0027 and U+2019) and spacing never matter. The longest common subsequence of folded tokens is
  walked forward; a tie drops the provider token first. Equal tokens keep their times (start clamped to the
  previous word's end). A replaced run is accepted only when every typed word in it holds a digit or a symbol
  (number, currency, `%&@#/+`) and the provider said something there; its span is shared by scalar length.
  Typed punctuation-only tokens take the gap where they stand. Any other difference is
  `alignment_words_mismatch`. The result is one timing per typed token with a space between tokens.
- Voice segments keep the shared `dialogue-cases.json` contract (array bound). Since 2026-11-21 a segment may end up
  to `overrunTolerance` (0.25 s) past the PCM, as character timing may (§8.5). A segment refusal beyond that is
  recovered by the take run below.
- Every build logs `voicelab speech timing tolerated|failed check=… index=… typed=U+… provider=U+… route=… model=…`:
  the check, the first differing scalar index and both code points, never text. DEBUG diagnostics are unchanged.

**Timing recovery (`VoiceLabTakeRun`).** A take whose reply decoded but whose timing or segments failed, or whose
timing does not map in take processing, is timed from what it already has, with no new paid request:

1. Its own word check: the take's approved Scribe QA request, sent once on the take's PCM, mapped to the typed
   words by `VoiceLabProviderTiming.recovered` (equal words keep their times; misheard or missed words share the
   span around them). That transcript is then the take's word check; Scribe is not called again.
2. Otherwise (no words heard, or no mapping) the on-device transcriber: Apple Speech when its assets are
   installed, else an installed Whisper model (`VoiceLabLocalTimingSource.onDevice`). It never downloads or prompts.

The take then goes through the normal word, speaker and fit checks and can be chosen. A take whose words really
differ fails the word check, not timing. Only an unrecovered take fails `invalidAlignment`, on its own: timing is
never run-fatal, and later phrases are sent as approved. `v4-timing-cases.json`
(`voxclip-voice-lab-v4-timing-cases/1`, `generate_v4_timing.py`) pins 26 reply variants: 18 accepted with their
word times (exact, normalized and tolerant paths; `segment_end_past_pcm`, a segment 0.12 s past the PCM, is accepted
since 2026-11-21), 1 segment refusal the take run recovers, and 7 refusals with their check. Windows Core replays all 26 through its ElevenLabs client and recovers timing the same way, with installed
Whisper models as its on-device fallback; the Windows App wires it to installed, verified Whisper models.

**The fix loop learns (§8.2.2).** Stuck phrases are classed as wording/fit (length, word check), timing,
provider (key, credit, permission, rate, network, plan) or voice. Only wording and fit failures reword. A provider
failure shows its cause and its one fix ("Add credit to your ElevenLabs account, then choose Price a take.") with
[Price a take] and [Keep original words], never wording chips, and takes no automatic round. A timing failure that
recovery could not fix gets one Try another, then the original words.

Every reworded round (measured fit and "easier words") sends the wordings this phrase already had, oldest first,
each with its measured result (too long or short by N s, the word check heard different words, fit, not checked),
and the AI's wordings that were not used, from `shared/prompts/voice-rewrite-tried.json`; the block forbids
repeats. Variants are compared by `VoiceLabFitTried.key` (folded words, tags removed). An automatic round never
prices a repeat, or a wording whose estimate does not move toward the slot from the measured take's wording
(shorter when too long, longer when too short); it is recorded as "repeated an earlier wording" or "was not
shorter/longer" and the next round hears it. Wording suggestion chips show only for wording and fit failures,
once per variant and never for a tried wording. The phrase card shows "Round k of 3 · tried: “…” (0.6 s long),
“…” (repeat, not used)". Stopped phrases name their fix; the footer's last states are [Price a take for phrase N]
for a phrase with no take and [Keep original words for phrase N] for one with no usable take, never advice
without its control.

### Automatic wording fit and Eleven v4 (Mac, 2026-11-04)

New Rewrite voice phrases use `eleven_v4` at pace 1.00. The model is a fixed
“Eleven v4 · audio tags” label, not a picker. Existing projects, v2/v3 takes,
receipts and saved render recipes remain supported; their playback/export routes
are not migrated or removed.

After the initial Rewrite reply, and after Ask again, Mac reviews each voice
phrase with its tag allowances and the existing natural-pause/video-cut planner.
Before Get Price it fits only the phrases still outside their slots. A round is
one request to the same connector/model. Fitting phrases are frozen, never sent
again, and never replaced by another phrase's reply. At most three rounds run;
all fitting, all kept, Stop, an edit, Ask again, closing, or changed inputs end
the loop. Late replies cannot overwrite the latest proposal. Running proposals
remain visible but read-only. A failed or exhausted fit retains the recovery
actions, including longer/shorter wording, surrounding sentence, original words,
and the explicit price override.

`shared/prompts/voice-rewrite-fit.json` version 1 supplies the feedback block,
longer/shorter phrase lines, measured feedback and the structured reply schema.
Each requested phrase includes its ordinal, original words, current words,
estimate, slot, direction and target word range. A reply must contain each and
only each requested ordinal exactly once. `action: "keepOriginal"` with empty
text means kept as recorded, not synthesized. Free text cannot trigger that
decision. Rewording preserves expression annotations through the same ordered
word-boundary mapping as manual edits. No fit request synthesizes audio.

The pure word-target function is `VoiceLabWordingFit.wordTarget`. Let `w` be the
speaker's words per voiced second, `c` the model's measured/default duration
ratio, `l...u` the planner's estimated fit range, `h` fixed timing/tag overhead,
and `b` the bridge word count, and `s` the calibration's spread (p80 ÷ p50, below). Set
`r = w × 1.2 / c` (the prior's provider multiplier); the inclusive target is
`max(1, ceil(max(0, l − h) × r − b))` through
`max(minimum, floor(max(0, u ÷ s − h) × r − b))`, clamped to 2,000 words. The upper bound
aims at the p80 duration so four takes in five fit the first time; the lower bound aims at
the median. The final planner review, not the word count, decides fit. Measured recovery
uses the same function with the measured/estimated duration adjustment.

Optional `voiceLab.speakingRateSamples` stores, per key, an ordered array of at most ten
`{id, ratio}` samples. A sample is the measured trimmed speech length at pace 1.00 divided
by the uncalibrated estimate, including applicable tags. Samples against the current prior
(ADR-R43) sit under `"<model>@prior2"`. Samples under the bare model ID were measured against
the retired 1.8 prior and are not read; Windows reads and writes only `"<model>@prior2"` too (2026-11-06).
Each measured take contributes once. A ratio outside 0.25–4 is a failed measurement and is
not stored. Old projects omit the field and decode unchanged. Calibration is project data,
not a reason to stale a proposal or its paid take ownership.

Each voice also keeps a calibration across projects, in the app's data folder beside the
consent records: `VoiceLab/calibration/<recordId>.json`, schema
`voxclip-voice-rate-calibration/1`, holding `{schema, recordId, prior, models, seeded}` with,
per model, its last 30 ratios against the current prior. A file with another `prior` reads as
empty. Every take a Rewrite measures updates both the project and its voice.

- **Multiplier.** An estimate's multiplier is the median of the last ten ratios of the
  voice's median (counted as three samples) followed by the project's own samples. Once there
  are five or more, ratios more than three scaled median absolute deviations (× 1.4826) from
  the median are trimmed first. With fewer than two ratios, the multiplier is 1.0. A new
  project therefore starts from its voice, and its own takes outweigh the voice from the
  fourth on.
- **Spread.** The spread is p80 ÷ p50 of the project's robust ratios once it has five, else
  the voice's, kept within 1.05–1.6. Below five it is the prior's 1.15.
- **What uses them.** Estimates, fit checks and word targets use the same multiplier. The
  displayed "≈ x s" stays the median.
- **Seeding.** On the first launch of a build with this store, outside harness sessions, a
  background task seeds the one active voice once from up to 30 of the newest takes written
  after it was created:
  - words from the on-device word check;
  - length from the take's first to last voiced frame, widened by the trim lead and tail;
  - speaker rate from the voice's reference recording;
  - model: the Rewrite model.

  The log gets counts only. With no active voice, or several, nothing is seeded.

No-extra-cost connectors run automatically. If `sendAsksFirst` applies, one
inline Fit/Skip row shows the existing send estimate (or explicitly unknown
API-key cost) and covers at most three requests for this reply only. Skipping
retains the proposal and sends nothing. This approval never authorizes a take.

After a selected v4 take cannot Keep source and Cut is unavailable, Mac requests one
measured-feedback rewording round. An API-key connector still needs inline
send approval. The new wording receives a fresh ordinary take quote. Only its
priced Make Take click can synthesize; Keep Take n cancels that quote and
restores the selected take's original text, tags and input. Each paid take
retains its own input snapshot for selection and publication. Words, voice,
clipping, consent, quote binding, paid-mutation confirmation and render gates
are unchanged.

`autofit-cases.json`, generated by `tools/fixtures/voice-lab/generate_autofit.py`,
pins targets, calibration, round selection and all four prompt request forms.
The LLM request fixture hash manifest also binds the new fit prompt. Windows
behavior and native UI remain owed; its existing shared-fixture suites must
stay green without claiming the new behavior exists there.

### Audio expressions (Mac and Windows, 2026-11-03)

Audio expressions are annotations, not transcript words. A voice hunk and its saved
`text` may carry optional `audioTags: [{beforeToken: 1, tag: "laughs"}]`, ordered by
zero-based whitespace-token boundary in the new words; the word count means the
end. At most 64 annotations are accepted. Nil stays absent on encode, preserving
old project bytes. The transcript, captions, word diff, word budgets, Keep/Undo and
exported words remain words-only. Rewording maps boundaries with the existing
ordered word diff; equal words keep anchors, deleted spans collapse boundaries,
and an end annotation follows the new end.

`shared/data/voice-audio-tags.json` is the only runtime source for the whitelist,
capable model IDs, Scribe event spellings and estimated seconds. The whitelist is
short pause (0.25 s), pause (0.5 s), long pause (1 s), breathes (0.35 s), laughs
(0.8 s), chuckles (0.5 s), sighs (0.6 s), exhales (0.5 s). Unsupported suggestions
are dropped. Rewrite prompt version 2 allows an optional structured array, never
inline directions: source-supported laughter, sighs, breaths or hesitation only,
roughly one annotation per eight words, without changing meaning.

Only `eleven_v3` and `eleven_v4` requests render bracket tags. V2 and unknown models
omit them, retaining the annotations for a later model switch. Approval hashes,
request limits and billing cover the exact rendered request, including bracket
characters. Word QA strips annotations. Only when the synthesis request carried
tags, QA sends `tag_audio_events=true`; Scribe's `audio_event` entries are excluded
by the existing word-only response reader. Untagged QA keeps its exact existing
request bytes (`tag_audio_events=false`) and applies no event-token filtering.
For tagged takes, normalize both recognized tokens and catalog event spellings
with `normalizeForMatch(nfc(...))`, exactly like the word check. Drop only event
occurrences in excess of their count in the expected words, retaining ordered
matches so typed “Ha, got you” and repeated expected “ha” survive even when an
extra “ha” occurs before or after them. Missing words, extra ordinary words,
voice, clipping and consent remain hard gates. Alignment skips bracket-tag
characters whether the provider includes them or omits them; captions retain
typed words. Estimated fit
and pre-pay pace matching add shared tag allowances, with `≈` on the phrase line;
measured takes remain authoritative. Every take uses the normal alignment trim
(`TTS_TRIM_LEAD` / `TTS_TRIM_TAIL`), on every model; tags never retain provider
lead-in or tail silence wholesale. Mid-phrase tags do not change either edge.
On a tag-capable model, tags at boundary 0 extend the first word's acoustic start,
and tags at the word count extend the last word's acoustic end, on hard, gap and
other seam kinds, independently of hard-join smoothing. When alignment includes
the matching bracket text at that boundary, use its character times, extending
only outward. Otherwise use the existing energy/activity refinement outward from
the edge word, widening its 120 ms search by the edge tags' shared duration
allowances. Clamp both extents to the asset. Trim, fit words, recipe micro-pauses,
edge-gain word seconds and generated fades follow those extended word times;
there is no tag-specific renderer branch. The pause follows the expression,
not just its neighboring lexical word. The shared `audio-tag-cases.json`
`edgeExtents` and `eventFilters` sections pin this contract for both platforms.

For v4 only, original `alignment` that is missing, null or does not map to the typed
words falls back to `normalized_alignment`, mapped back to typed words by
`VoiceLabProviderTiming.retime` ("Eleven v4 timing and the learning fix loop" above),
including number/currency expansions, distributing replacement spans proportionally
by typed scalar length. Since 2026-11-04 a replaced span must hold a digit or a symbol;
other different words are refused (they were accepted before). Both missing/null is still
the clear alignment stop, which the take run then recovers from the word check.
Voice-segment indices use raw provider character arrays, not the rebuilt typed
array: the provisional upper bound is `max(original, valid normalized)` because
the provider's indexed array remains unconfirmed. Routes and context policy do
not change: v3 timestamped TTS, v4 timestamped dialogue, neither gets previous/next
text, v4 pace is 1.0. DEBUG failure diagnostics remain redacted and enabled;
`VOXCLIP_DATA_DIR` or a process-specific temporary test directory owns test output,
never the user's real diagnostic directory. A live provider confirmation is owed.

Deterministic vectors are in `audio-tag-cases.json`, separate from the old dialogue
fixture. Windows replays request rendering, whitelist, event normalization,
alignment, normalized fallback, duration and serialization cases. Both rewrite
services retain structured annotations through ordered diff/context propagation.
HTTP provider schemas recursively require every object property for strict mode;
canonical and CLI reply fields remain optional. The Windows catalogue is cached,
and missing catalogue files become typed `InvalidWords` failures. Saved take text
includes annotations only when its model supports tags; review suggestions still
survive switching to an incapable model.

Windows shorter retries retain estimated seconds separately from measured take
seconds. Any measured phrase selects the separate
`voice-rewrite-shorter-measured.json` block and measured line; unmeasured phrases
retain the estimated line. Exact approval binds that template's hash as well as
the canonical rewrite prompt. No Windows DEBUG speech-validation logger existed,
so this change introduces no writes to real-user diagnostic folders.

Windows native listening, Narrator and narrow-window acceptance remain owed.
The pacing twin owns `.cut`/changed-duration video and the missing-duration-choice
footer; expressions do not add those choices.

Status:

- **§4 Clean audio**: normative for M2.
- **§5 to §12 Voice Lab beta**: the Mac beta includes passage Rewrite, clip-audio checkbox consent, scoped voice changing, explicit sentence-context review and per-passage duration choices. The Mac and Windows Core service foundation is described in §2.6. Windows voice creation still waits for the native speaker check (§6.6). Lip-sync provider jobs and local result validation are implemented as services; the editor workflow and lip-sync render route remain unavailable. Native, real-voice, provider and release gates remain open. Unapproved lip-sync settings providers stay hidden in 0.1.0 through the shipped-availability flag.
- **§13**: later capabilities and integration limits.

Voice Lab is every VoxClip feature that sends the user's voice to an AI service and gets new audio or video back. It is separate from transcription (`doc/spec/transcription.md`) and from AI tighten (`doc/spec/ai.md` §12). AI tighten only proposes cuts, never makes synthetic media, and never reuses anything defined here.

Related documents:

| Topic | Owner |
|---|---|
| Edit plan, segment kinds, project file, undo | `doc/spec/editing.md`, `shared/schemas/project.schema.json` |
| Data directories, secrets, logging, error codes | `doc/architecture.md` |
| Voice Lab entry points and right-column panels (§6.3–§6.4), Settings → Voice Lab, copy style | `doc/design.md` |
| Share helpers, VoxConvo publish, caption text | `doc/publishing.md` |
| Caption rendering (the disclosure label is drawn by the same compositor) | the captions spec |

Key words: "must" is a requirement, "should" is a default, and "may" is optional.

### Change-card voice versions (Mac and Windows, issue #129)

Generating one is off in 0.1.0; a take already bought is still placed. Rewrite and the change card share one headless pipeline. On Mac, `VoiceTakeService` builds and runs the take plan, and `VoiceLabPlacement.apply` writes the result onto the project it is given. On Windows, `VoiceTakeService` and `VoiceLabPlacement.Apply` do the same. The Rewrite panel still places on the open project. A paid voice version never opens Rewrite. `PaidVersionService` asks Core for that version's own basis (the row undone, so another version already on the timeline is not in it), the take service places the take on that basis, and Core binds the patch by offer ID. Preview and Keep stay off until that patch is bound. See [paid versions on the change card](agent-chat-proposals.md#paid-versions-on-the-change-card).

---

## 1. Phases and principles

### 1.1 Phases

| Phase | Feature | Synthetic speech or face? | Visible label | Keys |
|---|---|---|---|---|
| M2 | **Clean audio**: ElevenLabs Voice Isolator | No. Noise removal is "standard editing" under the Commission's Art. 50 Guidelines | none | ElevenLabs |
| M3 beta | **My voice**: consent-guarded Instant Voice Clone of the user's own voice | enables synthesis | n/a | ElevenLabs |
| M3 beta | **Voice changer**: speech-to-speech into the user's own clone or a stock voice | yes | AI MODIFIED, for the whole converted range | ElevenLabs |
| M3 beta | **Re-voice a phrase**: patch mode. Replace or insert a few words with TTS in the user's own clone | yes | AI MODIFIED at the start and around each patch | ElevenLabs |
| M3 beta | **Lip sync** of patch windows | yes (face) | as for patch mode | fal.ai or sync.so |
| Voice Lab workflow | AI rewrite and own-voice re-voice of a passage or full take | yes | persistent when the whole take is synthetic | ElevenLabs, with lip sync when selected |
| Later | Own-voice dubbing (translation) | yes | persistent, plus "translated" | ElevenLabs, plus lip sync |

### 1.2 Principles

1. **Prefer real audio.** A deletion is a cut in the word editor, never a synthetic segment. Only insertions and replacements are re-voiced.
2. **Opt in, per action.** Each synthetic segment can be previewed, accepted, turned off or deleted. Nothing synthetic is generated without a click.
3. **Own voice only.** Cloning, and re-voicing with a clone, need a VoxClip consent record (§6) and a speaker match at use time. VoxClip never offers cloning someone else's voice.
4. **Always labelled.** An export with any synthetic segment carries the disclosure outputs in §11. The default build lets the user change only the label's position.
5. **One timeline model.** Synthetic audio and video are segments in the edit plan (§10), never destructive bakes. Undo, restore and captions keep working.
6. **A cost preview before every paid action** (§3). There are no paid background jobs.
7. **Bring your own keys, in the app process.** No VoxConvo server is involved. Keys are handled as in `doc/architecture.md` §11.4.
8. **Runtime discovery.** ElevenLabs models are chosen from `GET /v1/models`, and plan limits from `GET /v1/user/subscription`. Model ids are never hard-coded as the only option, because ElevenLabs removed `scribe_v1` about 16 months after launch.
9. **No telemetry.** Logs follow `doc/architecture.md` §11. They never contain audio, transcript text, consent statements or prompts.

---

## 2. Providers, keys and permissions

### 2.1 Accounts and headers

| Provider | Secret account (Keychain service `com.voxconvo.voxclip` / DPAPI `<data>\Secrets\<account>.bin`) | Header | Base |
|---|---|---|---|
| ElevenLabs | `elevenlabs-api-key` (shared with transcription) | `xi-api-key: <key>` | `https://api.elevenlabs.io`, or the region from `transcription.md` §8.1 |
| fal.ai | `fal-api-key` (*new*) | `Authorization: Key <key>` | `https://queue.fal.run`, `https://rest.fal.ai`, `https://api.fal.ai` |
| sync.so | `syncso-api-key` (*new*) | `x-api-key: <key>` | `https://api.sync.so` |

Every key loaded is registered with the log redactor (`doc/architecture.md` §11.2 rule 1). Keys never appear in project files, provenance files, URLs or logs.

### 2.2 Restricted ElevenLabs key

Settings → Voice Lab explains how to create a dedicated restricted key on elevenlabs.io, with only these permissions and a monthly credit quota. The permission strings below are the ones the ElevenLabs API-key API uses:

| Feature | Milestone | Permissions |
|---|---|---|
| Transcription | M1 | `speech_to_text` |
| Test button, plan gating | M1+ | `user_read` |
| Clean audio | M2 | `audio_isolation` |
| My voice (create, list, delete) | M3 | `create_instant_voice_clone`, `voices_read`, `voices_write`, `speech_to_text` (consent check) |
| Re-voice a phrase | M3 | `text_to_speech`, `models_read`, `speech_to_text` (QA check), `forced_alignment` (optional) |
| Voice changer | M3 | `speech_to_speech`, `voices_read` |

Copy for the guidance panel:

> Create a key just for VoxClip on elevenlabs.io → Developers → API keys. Allow only the permissions listed for the features you use, and set a monthly credit limit. Never enable voice-library publishing, sharing or workspace permissions for this key.

Permissions VoxClip never needs, and which the panel tells the user not to enable:

- `create_professional_voice_clone` (until a later PVC path), `share_voice_externally`, `publish_voice_to_voice_library`;
- all `workspace_*`, `dubbing_*` and `convai_*` permissions;
- `service_account_write` and `create_user_api_key`.

A 401 or 403 whose body names a missing permission maps to `keyPermissionMissing`, with the permission name from this table, for example "This ElevenLabs key can't use the voice isolator. Allow the audio_isolation permission for the key on elevenlabs.io."

### 2.3 Plan gating

`GET {base}/v1/user/subscription` (needs `user_read`) runs when Settings → Voice Lab opens and before cloning. Read these fields:

- `tier`, `status`;
- `character_count`, `character_limit`, `next_character_count_reset_unix`;
- `can_use_instant_voice_cloning`, `voice_slots_used`, `voice_limit`.

Gates:

| Condition | Effect |
|---|---|
| `can_use_instant_voice_cloning == false` | "My voice" is disabled: "Instant voice cloning needs an ElevenLabs Starter plan or higher." |
| `voice_slots_used >= voice_limit` | "My voice" is disabled: "Your ElevenLabs account has no free voice slots." |
| `tier` is `free`, or `status` is `free` | Every Voice Lab row shows "Free ElevenLabs plans allow non-commercial use only." |

`output_format` uses 44.1 kHz PCM only when the tier is Pro or higher. Until the tier names are mapped, the Core service uses `pcm_24000`. A rejected output format is reported without a second paid request. Media integration can resample after validating PCM.

If `user_read` is missing, Core reports the permission failure and leaves clone creation unavailable because its plan and slot gates cannot be checked. Other generation routes still report their own permission or plan failure at action time.

### 2.4 Key tests

| Provider | Test call | Paid? |
|---|---|---|
| ElevenLabs | `GET /v1/user/subscription` (transcription.md §8.5) | no |
| fal.ai | `GET https://api.fal.ai/v1/models/pricing?endpoint_id=fal-ai/latentsync` → 200 with `prices[]` | no |
| sync.so | `POST https://api.sync.so/v2/generations/estimate` `{"model":"lipsync-2","duration":1}` → 200 with `estimatedGenerationCost` | no |

### 2.5 First-use consent per provider

Before the first paid request to each provider, show its consent copy. The answer is stored as `voiceLab.providerConsent.<provider>` in settings. In Rewrite, fal.ai consent is inline above the priced lip-sync button; accepting that button accepts both the displayed consent and that exact job. No additional dialog opens. Other provider entry points retain their existing consent presentation. The copy:

| Provider | Copy |
|---|---|
| ElevenLabs (Clean audio) | "Clean audio sends this take's audio track to ElevenLabs with your key. ElevenLabs bills your account. No video is sent." |
| ElevenLabs (Voice Lab) | "Voice Lab sends audio of your voice and the words to speak to ElevenLabs with your key. Under ElevenLabs' terms, ElevenLabs may use uploaded content, including your voice, to improve its services unless you opt out in your ElevenLabs account. Generated audio can be traced to your account." |
| fal.ai / sync.so | "Lip sync uploads a short video of the edited part (about {n} seconds) and its audio to {provider} with your key. VoxClip asks {provider} to delete the result after download, which your key's permissions must allow; uploads and results expire after one hour." |

Buttons: **Continue**, **Cancel**.

---

### 2.6 Cross-platform Core service foundation

The own-voice dispatch boundary and the withdrawal/deletion journal share a per-record gate. Transport starts synchronously under that gate; a committed withdrawal prevents every later start. If dispatch started first, the journal retains its request ID as ambiguous, without retrying the paid request. A failed withdrawal write also leaves dispatch blocked until recovery.

At transport start, a take's dispatch capability checks both its own-voice permit and its reserved input revision. The app checks project selection, provider consent and region on the main actor and starts the transport in that same non-suspending turn. Run invalidation and transport start share a revision gate. An earlier asynchronous validation is not dispatch authorization. Unapproved quote expiry uses five elapsed minutes on a monotonic clock; wall-clock dates are display metadata only. Exactly five minutes is expired, including after a backward wall-clock adjustment. Execution reserves one owner before any suspension; only that owner discards its quotes.

`ElevenLabsVoiceLab` discovers models (`GET /v1/models`), subscription (`GET /v1/user/subscription`) and paginated voices (`GET /v2/voices`) through the selected ElevenLabs region. The caller on each platform selects a discovered model and voice. `VoiceRewriteService` takes a separate estimate and affirmative authorization for its selected LLM connector/model before sending source words and the user's instruction. It returns an inert proposal with original timed words intact. Rewriting a passage and rewriting the entire selected take are both supported requests. The service does not edit, synthesize, or follow URLs in model output. ADR-R30 adds a length budget to this request (§8.9.1).

Creating an Instant Voice Clone takes a verified own-voice consent record and speaker-match policy input, plus explicit authorization for that operation. The caller passes one clone request (`VoiceLabCloneRequest` on both platforms). It holds the display name, the language, the ordered samples, each marked as the consent statement or a training sample, the creation time and the noise-removal choice. §6.7 lists the request rules and the parts that are sent. Core retains `requires_verification` without treating a pending voice as usable. `listOwnClones` filters owned cloned voices from the paginated voice list; deletion is a separate authorized call. Stock selection allows only `premade`, or owner-created `generated`; `cloned`, `professional`, `famous` and unknown categories are denied. The own path requires a matching active consent identity, speaker match and completed provider verification.

Each paid action starts with preparation on the same service instance that will dispatch it: Swift uses `VoiceEnrollment` for clone preparation through package-internal `prepareEnrollmentClone(_:policy:requestID:)` (the plan gate runs in `validateCreationQuote` at execution); other actions use `prepareDelete`, `prepareSynthesis(text:modelID:voice:language:options:requestID:)` or `prepareConversion(audio:modelID:voice:language:seed:cleanAudioOn:requestID:)`. Windows uses `PrepareClone(VoiceLabCloneRequest, …)`, `PrepareDeletion`, `PrepareSynthesis(…, VoiceLabSpeechOptions, …)` or `PrepareConversion(…, uint seed, bool cleanAudioOn, …)`. `VoiceLabSpeechOptions` carries the seed and the optional previous and next text. Preparation performs no provider call. Its immutable quote binds the operation and caller request ID, provider/region/endpoint, displayed estimate, selected model/voice/language, consent identity and verification state, and all billable text or the SHA-256 of exact audio bytes. It also binds every other request field that can change the paid result:

- **Speech:** the seed and, except for `eleven_v3`, the trimmed `previous_text` and `next_text`. V3 has no stitching: context is neither sent nor bound into its quote.
- **Conversion:** the seed and the Clean audio state.
- **Clone:** the trimmed display name, the `labels` language, the creation time, the noise-removal choice, and each sample's position, role and SHA-256.

The caller shows that quote and authorizes it after an affirmative action, using `VoiceLabAuthorization(quote:approved:)` in Swift or the service’s `Approve` method in Windows. The service validates current inputs against the prepared quote, then consumes it before the first possible billable dispatch. Quotes are instance-scoped, hold at most 32 outstanding entries and cannot be replayed sequentially or concurrently. A changed input, model, region, voice, estimate or consent state needs a new quote and approval. A rewrite proposal's ID is the request ID when preparing synthesis of its approved text.

The macOS passage session keeps its displayed quote when the panel mounts or an unchanged field value is written back. Concurrent preparation for the same inputs cannot replace that quote. Real input changes and explicit fresh-quote actions still discard it; detected sign-in cost presentation remains current.

An unapproved prepared quote expires five minutes after preparation on both platforms; approval must occur strictly before that deadline. For a bounded take run (§8.6, S14), Core prepares the complete immutable set before showing its summed cost cap: up to three TTS quotes, binding seeds and trimmed context, and one bounded Scribe QA quote for each take. One affirmative approval authorizes exactly this set, not subsequent runs or changed inputs. Approved remaining quotes do not expire on the clock while that run is active. Each is consumed immediately before its own dispatch. Completion, early stop, cancellation or a change to inputs, model, region, voice, consent or estimate discards the entire unsent remainder. Cancellation before dispatch sends nothing; an in-flight quote remains consumed and its outcome may be ambiguous. Unsent quotes never enter the spend ledger. The $0.50/unknown-price confirmation and monthly-cap warning apply to the run's total, including Scribe QA.

Both Core implementations select the speech transport from the discovered model capability (§8.5), request raw `pcm_24000`, and require valid original-text character timing. TTS models use `POST /v1/text-to-speech/{voice_id}/with-timestamps` with the §8.5 TTS body: `voice_settings`, `seed`, supported trimmed context and `apply_text_normalization: "auto"`. It sends explicit `language_code` for supported models except `eleven_multilingual_v2`, whose documented behavior is language auto-detection. The quote exposes `explicit(language)` or `autoDetected(expected: language)` so the caller can show which mode will run. The language must be in the discovered model's language list. Eleven v4 uses `POST /v1/text-to-dialogue/with-timestamps` on both platforms, with exactly one input, `settings.stability/similarity`, no context and valid `voice_segments`. V4 Turbo remains unsupported because its websocket transport is outside this cut. Endpoint, model, voice, language, seed and text remain bound to one approval; an approval cannot cross speech routes. Voice conversion uses `POST /v1/voice-changer/{voice_id}` for discovered conversion-capable models and the same PCM output. Its documented request has no language field, so Core requires the chosen language in the model's capability list and marks the quote as auto-detected rather than implying forced language selection. The multipart body is the §7.3 request: `audio`, `model_id`, `voice_settings`, `seed`, and `remove_background_noise`, which is false when Clean audio is on. For the same boundary, both Cores write the same multipart bytes, framed as described in §6.7. Conversion input must be a complete RIFF/WAVE file whose declared RIFF length ends at the actual file boundary. Every chunk length and odd-length pad must fit; ordinary ancillary chunks may appear before, between or after audio chunks. Exactly one unambiguous PCM `fmt ` chunk (16 bytes, or 18 with zero extension length) and one `data` chunk are required. Audio is mono, 16-bit PCM at 8–96 kHz, with byte rate and block alignment matching the format, whole samples, at least 20 ms and at most 290 seconds. The whole upload is limited to 16 MiB and the quote binds its exact bytes. Invalid input is refused before a paid send. Missing or malformed alignment makes timestamped TTS invalid. Empty, odd-length, oversized or structurally encoded output is invalid; raw PCM samples with header-like first bytes remain valid. Encoded conversion content types are invalid. A generation is sent once; the caller must make a new estimate and affirmative authorization before trying again. Estimates retain unknown currency and credit amounts when pricing is unavailable. A cancellation before dispatch sends nothing; after dispatch, cancellation or network loss is ambiguous and the same quote stays consumed. No clone, speech or conversion request is retried automatically. Discovery rejects malformed or duplicate model/voice identities, repeated cursors and more than 20 voice pages.

This Core boundary does not yet record consent, perform speaker embedding, join audio to the timeline, preview or undo a segment, or run lip sync. Those are required before the whole Voice Lab workflow is usable in the app. Both implementations consume the exact `shared/prompts/voice-rewrite.json` and `shared/fixtures/voice-lab/contract.json`, including the 31 conversion-input cases. Both Cores validate clone uploads with the same rules (§6.7) and conversion input with the same parser. Both also consume `shared/fixtures/voice-lab/request-cases.json`, which holds:

- 21 request goldens: the exact method, path, query, headers and body for clone, TTS and voice changer requests. Multipart bodies are pinned byte for byte with a fixed boundary.
- 18 quote mutations, each changing one field after approval.
- 42 clone-input cases.
- The Unicode White_Space set that both Cores trim with.

## 3. Cost preview

### 3.1 Rule

Every action that can bill a provider shows an estimate **before** it runs.

```swift
public struct CostEstimate: Codable, Sendable, Hashable {
    public var provider: String          // "elevenlabs" | selected LLM connector | "fal" | "syncso"
    public var operation: String         // "voiceRewrite", "patchRewrite", "createClone", "deleteClone", "textToSpeech", "voiceChange", plus later media operations
    public var units: Double             // minutes, characters, seconds or tokens, per `unit`
    public var unit: String              // "minute" | "character" | "second" | "call" | "token"
    public var usd: Decimal?             // nil when the price is unknown
    public var credits: Int?             // ElevenLabs credits, when known
    public var basis: String             // "list-<checked>" (§3.2) | "provider-estimate" | "provider-pricing-api" | "unknown"
}
```

An LLM send (`voiceRewrite`, `patchRewrite`) estimates its request in tokens with basis `unknown`. Its presentation depends on who pays:

- A CLI connector signed in on a plan, a loopback local server, a remote local server and Apple on-device present as **inline with no amount**. Their button is just the action, and they do not confirm. The send line says where the words go.
- An API-key connector, and a CLI connector signed in with an API key, present as **confirm** with "VoxClip can't tell what this costs. Check {provider}'s pricing." on every send.

A CLI's sign-in method is one of three, each named by what the detection of ai.md §6.8 item 3 and §6.9 item 4 reads:

- **Plan**: a method ai.md recognises as a plan. That is Claude Code's `claude.ai` or OAuth sign-in (the list in ai.md §6.8 item 3), or Codex's "Logged in using ChatGPT".
- **API key**: Claude Code's `authMethod` is an API key, or Codex's status says "Logged in using an API key".
- **Unknown**: anything else. That includes Claude Code's `third_party` (Bedrock or Vertex, billed to the user's cloud account), `none` or a missing method, and any other successful Codex output. An unknown method sends nothing (ai.md §4.8): no sheet, no confirmation and no inline send.

A method is never a plan just because it is not an API key. The first-use privacy confirmation (ai.md §4.8, inline on Mac) still comes before each connector's first send; a first API-key send combines privacy and billing in that one inline row. `VoiceLabCostPresentation`, or a helper beside it, applies this rule on both platforms from the connector kind and the sign-in method that ai.md §6.8–§6.10 detection already reads; it adds no setting or field. The table below covers every other estimate.

| Estimate | Presentation |
|---|---|
| under $0.50 and known | shown on the button: "Clean audio · ≈ $0.36", "Re-voice · 3 takes · ≈ $0.02". One click runs it |
| $0.50 or more, any lip sync, or unknown | a confirmation: "This will cost about {amount} on your {provider} account." (or "VoxClip can't tell what this costs. Check {provider}'s pricing.") with [Continue] and [Cancel] |

`VoiceLabCostPresentation` in Core applies the table on both platforms:

- `kind(estimate, isLipSync:providerName:cap:)` is inline only when `usd` is known, below 0.50 before rounding, the action is not lip sync, and it does not cross the monthly cap (below). A $0.4999 action stays on the button as "≈ $0.50". Everything else confirms.
- An action whose estimate is exactly $0, such as creating or deleting a voice, shows no amount anywhere: `kind` is inline with empty text, its button is just the action, and the ledger does not record it. Lip sync is the exception and always confirms. A valid lip-sync estimate is never $0 anyway, because zero seconds is invalid input (§3.2).
- In the confirmation, `{amount}` is the formatted amount without "≈ " ("$0.50", "$12", "$1,200"). A known amount below a cent reads "This will cost less than $0.01 on your {provider} account." `{provider}` is the provider's display name ("ElevenLabs", "fal.ai", "sync.so").
- `buttonTitle(action, takes:kind:)` joins the action, the take count ("1 take", "3 takes") and an inline amount with " · ". A button whose action confirms carries no amount: "Clean audio", "Lip sync", "Re-voice · 3 takes".

`format(usd)` writes every amount:

- Below $0.01 it is "< $0.01", with no "≈".
- Otherwise the amount is rounded once, half away from zero, to two significant digits or to the cent, whichever is coarser. Amounts below $10 show two decimals; amounts from $10 show whole dollars with comma thousands. The text starts with "≈ ".
- Examples: 0.0144 → "≈ $0.01", 0.015 → "≈ $0.02", 0.36 → "≈ $0.36", 0.4999 → "≈ $0.50", 1.2 → "≈ $1.20", 9.949 → "≈ $9.90", 9.95 → "≈ $10", 12345.6 → "≈ $12,000".

Spend ledger:

- `<data>/VoiceLab/spend.json` sums the estimates of actions that were run, per provider and calendar month, in the format `voxclip-voice-lab-spend/1`:

  ```json
  {
    "schema": "voxclip-voice-lab-spend/1",
    "months": {
      "2026-10": {
        "elevenlabs": {
          "usd": "0.36",
          "unknownCount": 0
        }
      }
    }
  }
  ```

  `usd` is the sum of the known estimates as a decimal string with at most 10 decimals. `unknownCount` counts the actions whose price was unknown. Months and providers are written in ordinal order, with a two-space indent, LF line ends and a final LF.
- `ElevenLabsVoiceLab` calls `record(estimate, at:)` itself, once for each action the provider accepted. Acceptance is the 2xx status line: once a 2xx status and its headers arrive, the provider has billed. The record of the approved quote's estimate, with the time the request was sent, starts at that point and is never undone. A cancellation after that point does not prevent it.
  - If reading the body then fails, through a cancellation mid-body, a dropped connection, or a body over the size limit (by `Content-Length` or as read), the record still finishes before the error is thrown. The user sees the error and gets no receipt, but the money is counted.
  - Nothing is recorded for a refused authorization, a failed request, a 4xx or 5xx reply, or a cancellation before the status line.
  - The record runs off the caller's actor and thread, in a detached task on macOS and on the thread pool on Windows, never on the main actor or the UI thread. It ignores the caller's cancellation.
  - The App and CLI never record and never call a Voice Lab provider directly.
  - A $0 estimate is not recorded and touches nothing.
  - The month key is the local calendar month at the time the request was sent, in the device's time zone as it is when the action is recorded, not when the ledger was created: an action started at 23:30 on 31 October counts in October even if it finishes in November.
- A recorder takes the advisory lock `spend.json.lock` beside the file: an exclusive `flock` on macOS and an exclusive `FileShare.None` open on Windows. Readers, including the cap check, take a shared lock (`FileShare.Read` on Windows) and wait at most 0.5 seconds, so they never read through a replacement. The lock is polled every 10 ms for up to 5 seconds without blocking a thread: `record` is async on both platforms. Only another holder (`EWOULDBLOCK`, or a sharing or lock violation on Windows) is waited for; any other failure, such as read-only media or a full disk, is `writeFailed` at once. Cancelling the wait gives `cancelled`.
- Under the lock the recorder reads the file, adds the estimate, writes a 0600 temporary file in the same directory and moves it over `spend.json`. macOS flushes the temporary file with `F_FULLFSYNC` and the directory after the rename; Windows flushes it with `Flush(true)` before `File.Replace`. The lock file is never deleted. On macOS, opening it tries again when several writers create it at the same moment, because the system can then answer one of them "no such file"; the asset store's locks do the same (`VoiceLabPaidRoot.openLock`). Two recorders in separate processes never lose an update.
- `<data>/VoiceLab` is created as the paid-asset writer creates it: only its last component, mode 0700, inside an existing data folder. A missing data folder is `writeFailed`, never created.
- A file that is not exactly this format is renamed to `spend.corrupt-<Unix milliseconds>.json` and a fresh ledger starts. This covers invalid UTF-8, a byte-order mark, an extra or repeated key, a bad month or provider key, and a bad amount or count.
- Recording never throws into the provider path. It returns a typed warning instead (`replacedCorruptLedger` with the backup name, `lockTimedOut`, `cancelled`, `writeFailed` or `invalidEstimate`), and the action's result stands. `ElevenLabsVoiceLab` logs the warning and returns it as `spendWarning` on the action's `VoiceLabReceipt`, which the audio and clone results forward. The caller shows it as a notice, never as a failure. When the body failed, the caller gets the error instead, and the warning is only logged. The service's own records ignore cancellation, so `cancelled` reaches only a direct caller of `record` that cancels the wait.
- The ledger is an estimate, not a bill. The provider's own credit quota, such as the restricted key's limit, is the hard stop.

Soft cap:

- Settings → Voice Lab → "Warn me above $__ a month per provider" has no default. It is stored as `voiceLab.monthlyCapUsd.<provider>`: a decimal string with at most two decimals (`"20"`, `"12.5"`), or null or absent for no cap.
- An action crosses the cap when its estimate is known and takes the provider's known total for that month from at most the cap to above it. `kind` takes the cap and that total (`VoiceLabMonthlyCap(limit:spent:)`): an action that crosses always confirms, even under $0.50, and the confirmation adds "This takes you past your ${cap} limit for {provider} this month." The cap is written "$20", "$12.50" or "$1,000".
- `wouldCross(cap:provider:estimate:at:)` and `total(provider:at:)` read the ledger under the shared lock. When the ledger cannot be read in time, the total is unknown and nothing crosses.

### 3.2 Prices (API list prices, USD, checked 2026-10-25)

Prices live in a data file, `shared/catalog/voice-lab.json` (format `voxclip-voice-lab-prices/1`), so they can be updated without code changes. `tools/schemas/validate.py` checks it against `shared/schemas/voice-lab-prices.schema.json`. Each entry is `{provider, operation, model?, endpoint?, unit, formula, usdParameters, creditsParameters?, checked, source}`:

- Prices are decimal strings such as `"0.22"`, never binary floating point. Both platforms compute in decimal and round `usd` half away from zero to 10 decimals.
- `formula` is `perHour`, `perMinute`, `perSecond`, `perThousandCharacters`, `flatThenPerSecond`, `zero` or `estimateApi`. The schema fixes each formula's unit and parameter keys.
- Duration rows take seconds, TTS rows take characters (Unicode scalars), and creating or deleting a voice takes one call. A lip sync of zero seconds is invalid input, with or without a catalog entry: the caller refuses an empty window before it asks.
- An entry applies when provider, operation and endpoint match; an entry without `model` applies to every model. A catalog with two entries that could price the same request, or with any other defect, does not load (`sharedResourcesMissing`).
- `VoiceLabPricing.estimate(operation:model:units:candidates:characterMultiplier:catalog:)`, whose `operation` names the provider, operation, endpoint and unit, gives the basis `list-<checked>`. A model or operation without an entry gives `usd` nil and the basis `unknown`, never a guess. So does an `estimateApi` entry, until a §3.3 live price arrives through `applying(_:to:)`.
- TTS bills each model at its own row's list price. The `model_rates.character_cost_multiplier` that `GET /v1/models` reports is a credit multiplier, so it scales credits only, never dollars. When absent it is 1. Outside 0.01 to 100 it is invalid input to an estimate and a malformed response from discovery.
- Credits: Voice Isolator and Voice Changer cost 1,000 per minute, rounded up to a whole credit. TTS costs ceil(characters × candidates × multiplier × credits per character). Every other operation has unknown credits.
- `shared/fixtures/voice-lab/pricing-cases.json` pins every entry, the format boundaries, the ledger and the cap for both platforms.

Initial values:

| Operation | Price | Formula |
|---|---|---|
| ElevenLabs Scribe v3 (consent check, patch QA) | $0.20 per audio hour (checked 2026-11-19; was $0.22 for Scribe v2) | `seconds / 3600 × 0.20` |
| ElevenLabs Voice Isolator | $0.12 per minute; 1,000 credits per minute on credit plans | `seconds / 60 × 0.12` |
| ElevenLabs Voice Changer | $0.12 per minute; 1,000 credits per minute | `seconds / 60 × 0.12` |
| ElevenLabs TTS `eleven_v4`, `eleven_v3`, `eleven_multilingual_v2` | $0.08 per 1,000 characters; 1 credit per character × multiplier | `characters × candidates / 1000 × 0.08`; credits `ceil(characters × candidates × multiplier)`, with `multiplier = model_rates.character_cost_multiplier` from `GET /v1/models` (default 1) |
| ElevenLabs TTS `eleven_flash_v2_5`, `eleven_v4_turbo` | $0.04 per 1,000 characters, already the half rate; their multiplier (0.5) halves credits, not dollars | `characters × candidates / 1000 × 0.04`; credits as above |
| ElevenLabs Forced Alignment | $0.22 per audio hour | as for Scribe |
| ElevenLabs Instant Voice Clone | no per-call charge (Starter plan or higher) | 0 |
| ElevenLabs voice deletion | no charge (lead decision, 2026-10-27) | 0 |
| fal `fal-ai/latentsync` | $0.20 flat up to 40 s, then $0.005 per second | `0.20 + max(0, s − 40) × 0.005` |
| fal `fal-ai/sync-lipsync/v2`, model `lipsync-2` | $3.00 per minute | `s × 0.05` |
| fal `fal-ai/sync-lipsync/v2`, model `lipsync-2-pro` | $5.00 per minute (shown as 1.67 × lipsync-2, checked 2026-10-26) | `s × 5 / 60` |
| fal `fal-ai/sync-lipsync/v3` (sync-3) | $8.00 per minute (model page, checked 2026-10-26) | `s × 8 / 60` |
| sync.so `lipsync-2`, `lipsync-2-pro`, `sync-3` | $0.04–0.05, $0.067–0.083 and $0.107–0.133 per second, depending on plan | from the estimate API (§3.3) |

### 3.3 Live price sources (preferred when reachable)

| Provider | Call | Use |
|---|---|---|
| sync.so | `POST https://api.sync.so/v2/generations/estimate` with `{model, duration, fps}` | `estimatedGenerationCost` (USD) and `estimatedCredits`; `basis = provider-estimate` |
| fal | `GET https://api.fal.ai/v1/models/pricing?endpoint_id=<id>` | `prices[].unit_price`, `unit`, `currency`. Use it only when `unit` is understood (`second`, `video`, `minute`); otherwise fall back to §3.2 |
| ElevenLabs | no price API | the §3.2 table, plus the credit multiplier from `GET /v1/models` |

### 3.4 Paid takes are kept (Mac, 2026-11-21; Windows where named)

Until 2026-11-21 a paid ElevenLabs take lived only in its take run's memory until Use. Closing Rewrite, quitting, a crash or a relaunch lost it, and the next run over the same words paid again.

1. **Journal** (`VoiceLabTakeJournal`). Every paid take's PCM is written to `VoiceLab/<projectId>/<assetId>.wav`. In the same step, before any check that can fail, it is described by `VoiceLab/<projectId>/takes/<assetId>.json`.
   - The folder is 0700 and the file 0600.
   - The entry is written to `.<assetId>.json.partial`, flushed with `F_FULLFSYNC`, renamed into place, and the folder is synced. A crash leaves the old entry or the new one; a leftover partial is never read.
   - If the entry can't be written, the take stays usable in its run and the log says `voicelab take journal unwritten`.
   - Recovered timing (top of this document) updates the entry's `alignment` with `recovered: true`. Settled checks update its `checks` (`voicelab take journal checks unwritten` on failure).
   - Whole-clip parts go through the take path (§8.14 item 3), so they are journaled like any take. The project format is unchanged.
2. **Format** (`voxclip-take-journal/1`): `schema`, `assetFile`, `assetSha256`, `requestID` (lowercase UUID), `providerRequestID?`, `recordID`, `voiceID`, `modelID`, `language`, `requestText`, `previousText`, `nextText`, `pace`, `seed`, `sampleRate`, `frames`, `alignment?` `{recovered, characters[{character, start, end}]}`, `checks?` `{speaker?, words?, hardFailures[]}`, `receipt` `{provider, region, endpoint}`, `estimateUSD?` (a decimal string) and `createdAt` (ISO 8601, whole seconds). `shared/fixtures/voice-lab/take-journal-cases.json` (`voxclip-take-journal-cases/1`, 35 cases, written by `tools/fixtures/voice-lab/generate_take_journal.py`) pins it, and both platforms replay it.
3. **Adoption.** Preparing a take adopts the newest entry that:
   - has the same consent record, clone voice ID, model, language, request text as sent (audio tags included), previous and next text, and pace rounded to 0.01 (`VoiceLabPace.rounded`); the seed is left out;
   - is at 24 kHz;
   - has an asset that is a regular file of this user, with exactly the canonical 44-byte mono PCM16 header for its frame count and the recorded SHA-256;
   - has no hard failure in `checks` (item 5), except that a selected-voice run may reuse a take whose only hard failure was the generated speaker check and whose word check did not fail (ADR-R51);
   - is not held by another live run in this process, and was not made or adopted by this run, so Try Another buys a new take.

   The set then holds that one take. Its synthesis quote is local, priced at $0 (basis `adopted-take`), and never sent. Only the word check is priced and sent, so **Make Takes · ≈ $X** shows the word check alone. The adopted take still passes the consent and use guard (`authorize`, `bindDispatch`), record and consent revalidation, and the applicable output checks (§8.11, §8.14). The log says `voicelab take adopted timing=provider|recovered|none`. Use publishes the same asset: the row carries `adoptedAsset`, its `receipt` is the paying request's own, and its chunk names that request. An adopted take counts as a made take (one unit, its dollars the word check only), so the questions of §8.16 cover it.
4. **Claims** are per process. A prepared set reserves its entry; an unused reservation is released. A run's claims go when it is invalidated or freed, and a relaunch starts with none.
5. **Checks** (`checks`). `speaker` and `words` are `passed` or `failed`. `speaker` is left out for pooled short takes and selected-voice runs. `words` is left out when the word check never ran. `hardFailures` holds the `VoiceLabTakeQAFailure` raw values other than `loudness`, plus `timing` for timing that couldn't be recovered. A hard failure bars adoption except as specified in item 3. A later run's verdict replaces an earlier one.
6. **Retention (Mac).** `closeProject` never deletes an asset named by a remaining journal entry, or by a `lipsync-attempts/*.json` `importedAsset` (§9.6). Both are read once per close.
   - It drops a journal entry once the project as it closes references its asset (after Use, and not undone), once its asset is gone, or, when deletion is allowed, 60 days after its `createdAt` (`VoiceLabTakeJournal.unusedLifetime`).
   - `VoxClipDocument.close` passes two sets (2026-11-21): `references`, every Voice Lab file the session's project used, undo history included, which are never deletion candidates; and `inUse`, the files the project as it closes uses, which alone end an entry. A take or whole-clip part that Use put in and Undo took out again is only in the history, so its entry stays and a later run over the same words adopts it for its word check (item 3). It used to be settled against the whole history, so after a relaunch the same words were voiced and paid for again.
   - The asset stays, and from then on follows the ordinary 7-day rule. A file `discoverUnlisted` protected at launch stays protected, so the 60 days end only the free adoption, not the file.
7. **Discarding** takes (Discard Takes, §8.15 item 6, or a close's Discard, §8.16) drops them from the Rewrite; their journal entries stay, so a later run over the same words can still adopt them.
8. **Scratch sweep (Mac).** At launch, after `recoverStalePartials` and `discoverUnlisted`, `VoiceLabAssetStore.sweepVoiceLabScratch(root: <data>/VoiceLabScratch)` runs the intent recovery over the scratch root's top level.
   - An `op-<uuid>` folder whose `.voxclip-op-<uuid>.intent.json` names an owner (pid and start time) that is gone is removed, with its intent.
   - It never touches `calibration-timing/`, `timing/`, `heard/`, `lipsync-window-*` or the paid root.
   - On failure it logs a warning and runs again at the next launch.
9. **A whole clip's price** on the card checks the take journal without reserving audio or preparing a provider request. An adoptable part costs its word check; a part without a matching take costs new speech and its word check. If the plan's fresh price is higher at the click, nothing new is sent and Try Again shows the new price. Parts are adopted only for the identical request, including the selected voice, surrounding words and pace. A restored whole clip also prices a new lip sync when a part must be voiced again (§3.5 item 9).
   - Once Fit has matched the picture, Try Again prices the lip sync on that picture (the sped-up output plus the handles, §8.14 item 5), as its step pays it, not on the card's first quote.
   - Parts paid while an edit made the whole clip's plan stale are its own again once an Undo makes it current (`ClipTakePlan.acceptTakesMadeBeforeEdit`): chosen automatically and never paid twice. A phrase plan keeps such takes for the user's click (§8.15 item 5).
   - The paid parts' speaking-rate samples (`voiceLab.speakingRateSamples`) are VoxClip's own calibration writes, not an edit, so Cancel's "Your clip is unchanged" means the clip's `voiceTakeIdentity` (§8.15 item 1) is unchanged.
10. **After a relaunch (Mac, 2026-11-21).** A Rewrite holding unused paid work is saved beside the project's Voice Lab data as it is paid, and the record stays until Use or an explicit discard; after 60 days it is ignored (§3.5). Opening Rewrite again on the same scope, while the scope reads as it did, brings back:
    - the proposal, with no AI call: its changes, their inclusions, the kept wordings and the phrases priced anyway;
    - the patch's paid takes, which Make Takes adopts from the journal (item 3), so only their word checks are priced and sent;
    - a whole clip's paid voice, as a stopped card whose Try Again adopts its parts from the journal for their word checks, and its paid lip sync, which the lip-sync index re-imports (§9.6) without paying again when every part comes back;
    - what was paid before, which stays in the whole clip's Spent so far.

    The take plans themselves are not saved: Make Takes and Try Again make them again. A journaled take still comes back to any later run that voices the same words, voice, model and pace (item 3). Windows saves no Rewrite (item 11).
11. **Windows.** Same file format (the shared fixture), adoption, checks and claims (Media `VoiceLabTakeJournal`, `VoiceLabTakeJournalClaims`).
    - The adopted take's synthesis action is approved with the set, because the client pairs each take's requests, but it is never sent. `VoiceLabTakeRunQuote.Estimate` and `PricedActions` leave it out, and since 2026-11-21 so do Core `VoiceLabTakeBatch` (its estimate and `EstimateOf`) and `VoiceLabTakeRunParts`, so a run over several windows prices an adopted take at its word check too.
    - The journal settles at a project's open and close (`EditorPage.SettleTakeJournal`, through Media `VoiceLabTakeJournalSettlement.Settle` with the project's Voice Lab asset files): an entry whose asset the project uses (after Use), whose asset is gone, or that is 60 days old goes. At launch `AppServices.InitializeAsync` runs `VoiceLabTakeJournalSettlement.SweepStale` over every project folder with a journal, skipping links: entries whose asset is gone or that are 60 days old go, so a project never reopened, or one that crashed before its close, keeps the 60-day rule. A take run still settles its project's journal once before its first adoption. The assets stay, and a folder that can't be read is left as it is.
    - Windows checkpoints a Rewrite's fitted patch review when paid audio is journaled (§3.5 item 11).
    - Owed: a VoiceLabScratch sweep, because Windows' `timing/` and `heard/` scratch have a different owner model.

### 3.5 Saved Rewrite proposals (Mac, 2026-11-21; Windows patch review in item 11)

Using a whole-clip take clears the wording that went into the clip. A phrase automatically skipped because it could not be joined to the recording stays in the draft against the finished project, ready to revisit. This also applies to **Use Voice Only**; it does not bring back wording the creator explicitly left out.

After closing Rewrite, Undo restores the original review if its remaining draft is unchanged. Redo puts that remaining draft back.

If Undo makes a saved draft current while Rewrite Again is sending, a failed send shows that draft in the same panel. A successful send keeps its own result.

Applying a text correction inside a merged phrase keeps its **My words** draft when the rebuilt phrase covers the same pending voice changes.

For a whole clip, **Play Saved Voice** auditions the saved voice parts in order without an AI call, a word check, or any edit. It is available at the restored stop when all parts are present and its own voice is selected. Read the verified local WAVs; recheck active voice consent before playback. This is the generated voice alone, not the final fitted picture.

Before submitting a whole-clip lip sync, the saved proposal may include `wholeClip.pending`: the voice/retime/model key, quote UUID, and the two input SHA-256 hashes (never signed URLs). A quote alone does not establish acceptance. Restore checks the project’s attempt sidecar for that quote and model and a kept, imported or still-fetchable result. If every voice part comes back, price only the word checks and run lip sync in recovery-only mode. While the provider is still working, poll its existing request ID. An old proposal without `pending` still opens.

Until 2026-11-21 a Rewrite's proposal, and a whole clip's voice, ledger and plan, lived only in that Rewrite's memory. A quit, a crash or a relaunch lost them, so the next Rewrite asked the AI again and paid for the voice again (`RewriteSavedProposal.swift`).

1. **Location.** `<data>/VoiceLab/<projectId>/rewrite/<SHA-256 of the scope key, lowercase hex>.json`, never in the .voxclip, so the project format is unchanged.
   - The folder is 0700, set so also when it already exists with other permissions; a link or a file in its place is refused.
   - The file is owner-only from the moment it exists: it is written to `.<name>.<uuid>.partial`, created with `O_CREAT | O_EXCL | O_NOFOLLOW` and mode 0600 (set with `fchmod` before anything is written), fsynced, renamed over the record, and the folder fsynced (`RewriteSavedProposalStore.write`). A failed write leaves no partial behind.
   - A project id that is empty, `.` or `..`, or holds a `/`, gets no record.
   - Asset retention (§3.4 item 6) reads only the project folder's audio and video files, so it never takes a record.
2. **Scope keys** (`RewriteSession.savedProposalScope`): `clip:<clipId>`, `full`, and `selection:<first>-<last>:<clipId>` with the selection's first and last transcript word indices and the clip it sits in (empty when it sits in none). There is one record per scope.
3. **Format** (`voxclip-rewrite-proposal/1`), sorted keys, dates ISO 8601 in whole seconds:
   - `schema`, `projectId`, `scope`, `inputs` (item 4), and `instruction`: what the proposal answered;
   - `changes[]`, the changes as they stand after the wording fit: each one's `hunk` (`kind`, `sourceWordIds`, `newTokens`, `correctedTexts`, `absorbedItemIds`, `bridgeWordIds`, `sourceStartIndex`, `sourceEndIndex`, `anchorSeconds?`, `audioTags`), `insertionAfterItemID?`, `checkThis`, `lines`, `reasons` and `state` (`pending`, `kept` or `excluded`, its inclusion as the creator left it);
   - `kept`, the ordinals the wording fit kept as recorded, and `pricedAnyway`, the ordinals priced anyway;
   - `voiceRecordID?`, the voice chosen;
   - `partialUseRemainingPhrases?`, the number of phrases left in the saved draft after a partial Use on Mac;
   - `patchTakes`, `patchUSD` and `patchRequests`: the patch's paid takes, what they cost, and their journal `requestID`s;
   - `wholeClip?`: `script` and `baseScript` (`sentences[{tokens, sourceWordIds, start, end}]`); `voices[{key {script, recordId, model}, usd}]` and `lipsyncs[{key {voice, retime, model}, usd}]`, what each paid voice and lip sync cost; `billed`, fal.ai's charges for failed lip-sync attempts by request; `parts` and `partRequests`, the voice's part count and the journal request of each part's paid take in part order (`""` for a part with none), so each part can be priced on its own (item 9);
   - `savedAt`.

   The schema is unreleased: `patchRequests` was added, and `partRequests` became one entry per part, with no migration. A record of another schema, or one that can't be read, is ignored and its file left as it is (item 7).
4. **Inputs** (`savedProposalInputs`). `inputs` is the SHA-256 of the scope's `rewriteInputs` (`RewriteSession.inside`), read from the project as its .voxclip gives it back (`asReopened`: `JSONProjectStore.encode`, then `decode`) and encoded with sorted keys and every date as whole milliseconds (`inputsDigest`).
   - So a project imported or transcribed in this session, whose dates in memory are finer than its file keeps, digests the same before the quit and after.
   - It covers the transcript, the media apart from its relative path, the scoped clip, its cuts, pauses and corrections (a selection also its enclosing clip's span and both edge pauses), the pause threshold, `voiceLab.segments` and the whole-clip records.
   - It leaves out what §8.15 item 1 strips, and clean audio, which `voiceTakeIdentity` adds back.
5. **Writes** (`persistPaidWork`, free). The record is written at each proposal show (`showProposal`) and at each whole-clip step that pays or stops (`Backend.persist`: the voice, the lip sync, Review, a stop, Use, Use the Voice Without Lip Sync, a discard). It is compared without its `savedAt` and written only when its content differs from what this Rewrite last wrote, so a restored record is written again at its first show. Nothing is written while Rewrite is closed, after Use put the work in (`paidWorkUsed`), or while the transcript shows no proposal of this Rewrite. The editor's Undo of Use Whole Clip writes it again (item 6).
   - The record stays while the proposal or its take plan is open, whatever the plan holds at that moment. The patch's takes are saved while its plan holds paid takes (`paidTakeCount`). Until then (Make Takes' price waiting for its click, or a plan still adopting them) a restored proposal keeps the takes it was saved with. A crash at any step before Use (after Make Takes is priced, after the takes are paid, during review) brings the proposal back with no AI call, and Make Takes adopts the same takes again (§3.4 item 3). An adopted take's receipt is its journal entry's own, so its request is saved unchanged.
   - The whole clip's voice is saved for the script the card holds, with the lip syncs over it and the amounts restored with it. A voice still being made is saved with what its paid parts cost. A voice let go by Start Over is not.
   - A failed write logs `rewrite proposal save failed` (`voice-lab`, warning).
6. **Forgetting** (`forgetSavedProposal`). The record goes only:
   - on Use: Use Takes (with `paidWorkUsed`), and Use Whole Clip or Use the Voice Without Lip Sync, whose write after `phase = .used` (`Backend.persist`) removes it. A relaunch never offers a used whole clip back, so nothing is put in or paid for twice. The whole clip's commit is Rewrite's own (`RewriteSession.commitOwnEdit`): `follow` doesn't take it for an edit of the scope, and the session moves on to the committed project, so the card shows its done line and never R3 (it used to say "Nothing was applied" over a commit that went in);
   - not on Undo after Use, which never loses the paid work:
     - The editor's Undo (⌘Z) of Use Whole Clip or Use the Voice Without Lip Sync, with Rewrite still open on the card, is the card's own (`followOwnCommit`, `WholeClipRevoiceSession.useUndone`). The card goes back where Use was clicked (Review, or the stop Use the Voice Without Lip Sync was clicked on), its paid voice and lip sync unused again: closing asks first (§8.16), Use puts them in again for free, and the record is written again over the project as it now reads. After a relaunch the whole clip comes back for its parts' word checks with its lip sync re-imported (item 9). Redo puts the commit back (`useRedone`), and the record goes again.
     - On Mac, Undo with Rewrite closed brings back the proposal and its paid takes in review without asking the AI again, or saves a draft if Rewrite is open on another scope. Redo puts the edit back and drops that draft, closing only the restored proposal; the paid files stay in the paid store through both.
   - on an explicit discard: Discard in a paid-work question (§8.16), Discard Takes and Discard Changes (the takes saved before a relaunch go with them, `letGoOfRestoredTakes`), and Undo on a whole clip's Review, Start Over or the patch, which let its voice go;
   - on a new run of the Rewrite that restored or wrote it. Over unused paid work that run asks first (§8.16), and restored takes that wait for Make Takes count as unused paid work (`restoredTakesPending`, item 8);
   - not after 60 days: it is then ignored, and its file stays until a new record replaces it (item 7).

   The journal keeps the takes for their own 60 days (§3.4 items 6 and 7).
   - A record whose inputs don't match is left alone: an Undo that makes the scope read as it did restores it. A Rewrite of the same scope that saves its own paid work replaces it.
   - A close that asks nothing (a Rewrite closed with its clip, §8.16 item 5; Claude mode's close of a settled Rewrite, §8.17 item 1) leaves the record.
7. **60 days.** A record 60 days or more after its last write (`RewriteSavedProposal.lifetime`, the journal's `unusedLifetime`) is ignored: nothing is restored or offered, and it no longer counts as paid work that holds cut edges (`savedPaidRewriteScopes`). A record of another schema, or one that can't be read, is ignored the same way. Nothing removes a record on its own, so no read or launch, in this copy of the app or another, can take a record written meanwhile: its file stays until a new record for the scope replaces it or the project's Voice Lab data is removed. Each launch sweeps only the temporary files a quit or crash left mid-write an hour ago or more in every project's records (`RewriteSavedProposalStore.sweepStale`, run in `AppModel.loadStartup` before the scratch sweep, §3.4 item 8), without following symlinks outside the project.
8. **Restore** (`restoreSavedProposal`). `RewriteSession.start()` tries it before `begin()`, so before any AI call and even with no AI chosen. It restores when the record loads, its project, scope and inputs match, it has changes, and their review builds; otherwise Rewrite starts as before (a run, or R0) and a record that loaded stays.
   - The proposal shows again: its changes, inclusions, kept wordings and phrases priced anyway as saved. The automatic wording fit doesn't run again.
   - The instruction is the saved one. When the Ask field holds another that is neither empty nor the default tone's (`waitingInstruction`), that one waits, with the line "“{instruction}” waits: Rewrite Again asks it, and asks first before your paid work goes." The record keeps the instruction its proposal answered.
   - The note names only the patch takes the journal can still give back: the record's `patchRequests` that are adoptable (§3.4 item 5) and under 60 days old (`adoptableJournalRequests`), counted at restore. "Your paid take from before VoxClip closed is kept: Make Takes uses it again and pays only for the word checks.", "Your {n} paid takes from before VoxClip closed are kept: Make Takes uses them again and pays only for the word checks.", or, when some are gone, "{k} of your {n} paid takes from before VoxClip closed {is | are} kept: Make Takes uses {it | them} again and pays only for the word checks." With none kept there is no note.
   - The note and the waiting line show under the changes with the automatic fixes' notes, and Make Takes clears them. VoiceOver hears the note, or "Your Rewrite from before VoxClip closed is back.", then the waiting line.
   - Make Takes adopts the paid takes from the journal (§3.4 item 3): only their word checks are priced and sent.
   - Until it does, the takes the note names are unused paid work (`restoredTakesPending`: the journal still gives some back and no plan holds paid patch work). Closing, Rewrite Again, another scope, Quit and the other §8.16 closes ask first, naming them ("Close Rewrite and discard 1 paid take (≈ $0.04)?"), and so does a change of the proposal they were made for (`changeNeedsDiscard`). Keep Working keeps the record; Discard removes it.
9. **A restored whole clip** (`restoreWholeClip`, `WholeClipRevoiceSession.restore`). The card takes it when it is first drawn, as a stop at the Voice step with its Script step done, then "Spent so far: {spent}." (`restoredLine`). A restored script is never reworded before the voice. The line says what is kept:
   - every part back from the journal: "Your paid whole-clip voice from before VoxClip closed is kept." or "Your paid whole-clip voice and lip sync from before VoxClip closed are kept.";
   - some parts back: "{k} of the {n} parts of your paid whole-clip voice from before VoxClip closed {is | are} kept.";
   - none: "Your paid whole-clip voice from before VoxClip closed can't be put back."

   - **What Try Again costs** (`restoredVoiceUSD`, `restoredRetryVoiceUSD`), priced before the click, part by part as the fresh plan prices it: a part whose paid take is in the journal, adoptable and under 60 days old, costs its word check; any other part a new `eleven_v4` voice of its words (`script.parts`) and its word check. When that can't be made exact (no prices, or a record whose parts don't line up with its script) it is the voice as new plus a word check per part, which the fresh plan never exceeds. A paid lipsync-2 lip sync over this voice adds nothing only when every part comes back (`restoredVoiceWhole`): the lip-sync step then only re-imports it (`lipsyncMayPay` false). A part voiced again changes the audio the lip sync was made over, so Try Again then prices a new lip sync and the step pays for it.
   - **With its own voice chosen**: the voice record and model it was made with, on `eleven_v4` (`VoiceLabWordingFit.modelID`; `restoredVoiceChosen` reads `Backend.voiceKey`). The line matches the button **Try Again · ≈ $x**:
     - every part back: "Try Again puts it back for its word checks (≈ $x), without voicing it again." ("for free" at $0);
     - none back: "Its paid parts can't be put back, so Try Again voices it again and lip syncs it again (≈ $x).";
     - some back: "Try Again puts back {k} of its {n} paid parts for their word checks, voices the other part (the other {m} parts) again and lip syncs the clip again (≈ $x)."

     Beside it is **Voice Only the Changed Phrases (drops the paid voice)**.
   - **With another voice chosen, or none**: "The voice it was made with isn't chosen now, so it can't be put back. Nothing was sent. Start Over pays for a new voice.", with **Start Over · ≈ $y** (**Add fal.ai Key…** without a key) and **Voice Only the Changed Phrases (drops the paid voice)**. A run stops as voice-switched (`Stop.voiceInputsChanged(voiceSwitched: true)`) and sends nothing. Choosing its voice again brings Try Again back.
   - **The price is checked before paying, as a backstop.** Before anything is sent, the fresh plan's price is compared with the voice price Try Again showed (`restoredRetryVoiceUSD`). When it is higher (a journal entry gone since the card was priced, or another run holding it): "The price to put your paid voice back changed. Nothing new was sent. Review the new price before retrying." (`RewriteSession.holdRestoredVoicePrice`). The card is then priced from the fresh plan (`repriceRestoredVoice(_:partsBack:)`): its voice price, and the parts it adopts (`ClipTakePlan.adoptedPhraseCount`). The reuse smoke checks one word check per part the plan actually dispatched, not per sentence in the initial estimate. With a part voiced again the lip sync can't come back either, so Try Again carries the new voice and a new lip sync, and the line under it says which parts come back ("Try Again puts back {k} of its {n} paid parts …" or "Its paid parts can't be put back, …"). The next click pays no more than that.
   - **What was paid stays counted.** Each restored voice and lip sync moves into the ledger at what it cost then, as it comes back. A restored lip sync the index can't give back is let go, still counted, and the next Try Again prices it. Start Over, Undo on Review and the patch let the restored voice go, and what it cost stays in Spent so far.
10. **Voice choice.** Paid work keeps the voice it was made with (`keepsChosenVoice`): the take rows show the voice's name, not a picker (`DirectorTakeRows.voiceLocked`), and `generation.chooseVoice` refuses another. A restored whole clip whose voice isn't chosen, with no other paid work, holds nothing made with the chosen voice (`restoredVoiceAwaitingChoice`), so the voice can change; once its own voice is chosen it locks again. The first voice offered prefers the restored whole clip's voice, then the record's `voiceRecordID`, then this video's own (§6.13 item 6).
11. **Windows patch review.** Windows keeps one private, atomically written proposal per scope in the same directory layout. Its input hash uses the Windows projection of the persisted project; the sidecar isn't a cross-platform interchange file. It checkpoints the fitted changes, choices, instruction and take requests when audio reaches the journal, before word timing and QA. Reopening the matching scope restores that review without a proposal request. Get Price and Make Takes use the existing journal adoption rules: exact, eligible matches cost their word checks, not a second synthesis. Unused takes count in the inline discard question. Use and explicit discard remove the proposal, not the journal assets; a mismatch leaves it for Undo, and startup and reads expire records after 60 days. This sidecar covers changed-phrase takes, not whole-clip revoice or lip sync.

---

On Windows, a recovered whole-clip take can clear its original Rewrite draft or keep only its skipped changes when the saved draft still matches the checkpoint's draft snapshot. If the draft has changed, or an older checkpoint has no snapshot, Use still applies the paid take and leaves the draft alone.

## 4. M2: Clean audio (ElevenLabs Voice Isolator)

### 4.1 Behaviour

- **Where.** Edit > **Clean Audio…** (and ⋯ > Clean Audio… on Windows) opens a right-column panel shaped like Rewrite (`doc/design.md` §6.4). It has:
  - the button "Clean Audio · ≈ $X";
  - the line "Uses your ElevenLabs credits. Sends the audio track only.";
  - after a run, a **Mix** slider from 0 to 100% (default 100%), an **A/B** toggle (hold to hear the original), and **Remove**.
- **Effect.** Clean audio replaces the audio track. The cuts, timeline, transcript and captions do not change, and no re-transcription happens.
- **Label.** None. Noise removal that does not change the meaning is out of scope of Art. 50. The run is still recorded in the provenance sidecar (§11.8) and in C2PA as `c2pa.filtered`, with no AI `digitalSourceType`.

### 4.2 Input

1. Decode the source audio track at its native rate (capped at 48 kHz; higher rates are resampled to 48 kHz). Downmix to mono with an equal-weight average, keeping the same timeline as `audio-16k.wav` (transcription.md §4).
2. Write 16-bit PCM WAV to `<data>/Cache/<contentKey>/isolate-in-<rate>.wav`. At 48 kHz mono that is 5.76 MB per minute, about 346 MB per hour.
3. Split into requests when the duration exceeds 3 540 s or the size exceeds 480 000 000 bytes:
   - Put each split at the quietest 10 ms frame inside the transcript pause (gap ≥ 0.4 s) nearest to every multiple of 3 300 s.
   - If no such pause lies within ±120 s of the target, split at the quietest frame within ±2 s.
   - Chunks do not overlap.

### 4.3 Request

```
POST {base}/v1/audio-isolation
xi-api-key: <key>
Content-Type: multipart/form-data
  audio = <isolate-in-<rate>.wav or chunk>; filename="audio.wav"; Content-Type: audio/wav
```

- Send no `file_format` part, because the WAV header describes the audio. `pcm_s16le_16` is accepted only for raw 16 kHz input, which this flow does not use.
- Limits (capability page): 500 MB and 1 hour per file. Video containers are accepted too, but are never sent.
- Response: 200 with the audio bytes. The format is undocumented, so sniff it:

  | First bytes | Format |
  |---|---|
  | `RIFF….WAVE` | WAV |
  | `ID3`, or an MPEG frame sync `0xFFE` | MP3 |
  | `fLaC` | FLAC |
  | `OggS` | Ogg |

  Decode with AVFoundation (`AVAudioFile`) on macOS and FFmpeg on Windows.
- Errors:
  - 401 → `keyRejected`; 403 → `keyPermissionMissing` (`audio_isolation`); a quota or credits message → `quotaExceeded`; other errors → `providerError`.
  - 429 and 5xx are retried per `doc/architecture.md` §10.1 rule 5. Other errors are not retried.
- Cancel aborts the request. The UI says "Cancelled. ElevenLabs may still bill audio it already received."

### 4.4 Duration check and alignment (per chunk)

1. Decode the output and resample it to the input rate.
2. `Δ = outputSamples − inputSamples`. If `|Δ| ≤ round(0.020 × rate)`, trim or zero-pad the end to the input length. Done.
3. Otherwise compute 10 ms RMS envelopes of the input and the output: frames of `round_half_up(rate × 0.01)` samples from sample 0, without the partial final frame. Search whole-frame lags up to `floor(round_half_up(0.5 s × rate) ÷ frame)` frames on each side, or ±0.3 s for the voice changer (§7.3).
   - **Score.** Each lag scores the Pearson correlation of the overlapping frames, with both means taken over that overlap, clamped to at most 1. A constant overlap scores 0. So does an overlap shorter than half the shorter envelope, `ceil(min(nIn, nOut) / 2)` frames, because two frames correlate ±1 by construction and would beat the true lag of a one-word chunk.
   - **Choice.** `L` is the first lag with the strictly highest score, searched in the order 0, −1, +1, −2, +2, …. Ties go to the smallest `|L|`, then to the negative lag. A positive `L` means the output is late.
4. If the peak is below 0.5, or `|Δ − L|` is above 20 ms, fail with "Clean audio came back out of sync, so it was not applied. Try again." The cost was spent; say so.
5. Otherwise shift by `L`, then trim or pad to the input length.
6. Join chunks by concatenation. The split points lie in silence, so no crossfade is needed.

### 4.5 Storage

- Write the aligned result as FLAC (24-bit, mono, at the input rate) to `<data>/VoiceLab/<contentKey>/clean-<inputSha8>.flac`.
  - macOS: `ExtAudioFile` with `kAudioFormatFLAC`.
  - Windows: FFmpeg's `flac` encoder.
- This directory is **not** cache. Eviction never touches it, because the file is paid and needed for export. Settings → Voice Lab → Storage lists it, with Remove.
- When the mix is not 100%, render a mixed file `clean-<inputSha8>-mix<pct>.flac` = `mix × clean + (1 − mix) × original` on slider release. Preview and export both use that single file.
- If the file is missing (for example after opening the project on another machine), show "The Clean audio file isn't on this computer." with [Run again · ≈ $X] and [Turn off]. Until then, export uses the original audio and says so in the Export sheet.

### 4.6 Media integration

The Clean audio file replaces the source audio track as the input of the edit plan:

- The same rate, the same `totalSamples`, and the same kept ranges and join fades (`editing.md` §7.4, §7.7).
- macOS: the composition builder takes the audio track from the FLAC `AVURLAsset` instead of the source.
- Windows: the audio decoder reads the FLAC.
- `media.source` is unchanged. Turning Clean audio off restores the original immediately.

### 4.7 Project data (the schema version that ships M2)

`voiceLab.cleanAudio` is `null`, or:

```json
{
  "enabled": true,
  "mix": 1.0,
  "provider": "elevenlabs",
  "endpoint": "audio-isolation",
  "inputSha256": "<sha256 of isolate-in-<rate>.wav>",
  "resultSha256": "<sha256 of clean-<inputSha8>.flac>",
  "resultFile": "<contentKey>/clean-<inputSha8>.flac",
  "sampleRate": 48000,
  "alignmentLagSeconds": 0.0,
  "chunks": 1,
  "estimateUsd": 0.36,
  "createdAt": "2026-10-25T12:00:00Z"
}
```

`resultFile` is relative to `<data>/VoiceLab/`. Turning Clean audio on or off and moving the mix slider are each one undo step.

### 4.8 Acceptance tests

1. **Request.** The multipart body matches a golden file: part `audio`, filename and content type, and no other parts.
2. **Format sniffing.** WAV, MP3, FLAC and Ogg samples are detected.
3. **Alignment.**
   - An output 15 ms longer is trimmed.
   - An output delayed by 120 ms (synthetic envelope) is shifted back to within 1 ms.
   - An unrelated output fails with the out-of-sync error.
4. **Chunking.** A 2 h synthetic take splits at the pauses nearest 3 300 s and 6 600 s, and the reassembled length equals the input length.
5. **Export.**
   - With mix 100%, the exported audio equals the clean file over the kept ranges, sample-exact apart from the join fades.
   - With Clean audio off, the export is bit-identical to an export without Clean audio.
6. **No label.** No disclosure label is drawn. The provenance sidecar lists `cleanAudio`.
7. **Key handling.** The redactor test includes an `xi-api-key` header from this request.

A local, offline alternative (DeepFilterNet or similar) is out of scope until its licence is confirmed.

---

## 5. Voice Lab beta: 0.1.0 gate and settings

0.1.0 ships text Rewrite. Voice Lab is a beta behind its setting: Mac can create your voice, re-voice rewritten words, change the voice of a passage or full take, and lip sync chosen Rewrite takes with fal.ai sync-3; Windows re-voice and lip sync are not available until voice creation is.

- Settings → Voice Lab → **Show Voice Lab (beta)**. It is off by default in release builds; development builds turn it on (below). On Mac, turning it on opens the inline Voice first-use card; Windows retains its one-time presentation:
  - "Voice Lab can create a copy of your own voice and re-voice words you rewrite. Everything it makes is labelled 'AI MODIFIED' in exports, as EU law requires. It uses your ElevenLabs key."
  - Buttons [Turn on] and [Cancel].
- **Rewrite** (the scope bar, the sidebar row's Rewrite, the selection bar and the menus; `doc/design.md` §6.3) does not need Voice Lab. It proposes cuts, text fixes and phrases in your voice. Cuts and fixes apply with Voice Lab off. Phrases in your voice, making your voice, takes, **Insert Words…**, **Change Voice…** and lip sync need `voiceLab.enabled` and `voiceLab.betaNoticeAccepted`. With Voice Lab off, voice changes stay visible but excluded, with "Needs Voice Lab (beta)", and the panel offers **Turn On Voice Lab…**, which opens the inline Voice job on Mac (the one-time presentation on Windows).
  - On Mac, before or after applying text fixes, **Leave Claude's new words out…** asks inline whether to leave the remaining new words out or keep working. Leaving them out applies any pending text fixes in one undo step and closes the panel; reopening Rewrite on the same scope brings the words back without a new request.
- Your voice is made inside Rewrite (§6.5.2). Settings → Voice Lab lists and deletes voices; it no longer creates them.
- Windows appends "Creating your voice isn't available on Windows yet." to the beta notice. Its full notice is "Voice Lab can create a copy of your own voice and re-voice words you rewrite. Everything it makes is labelled 'AI MODIFIED' in exports, as EU law requires. It uses your ElevenLabs key. Creating your voice isn't available on Windows yet." Unshipped lip-sync keys and monthly-cap rows stay hidden on Windows; saved values are preserved.
- Settings → Voice Lab also shows:
  - the ElevenLabs key row (§2); Mac also exposes fal.ai. sync.so remains hidden. Windows lip-sync key rows remain hidden behind its availability constant; stored keys and settings are preserved;
  - **My voices**: the consent records, with their voice name, creation date, ElevenLabs voice id, and [Delete voice];
  - the ElevenLabs spend cap (§3.1) and the label position (§11.2);
  - Content Credentials (C2PA) for Clean-audio-only exports, on or off (§11.7; exports that need disclosure always carry a machine-readable mark);
  - storage.
- None of these features may block the core loop: import, cut, captions, clips, export.

Settings persist the switch as `voiceLab.enabled` (default false), the acknowledged one-time notice as `voiceLab.betaNoticeAccepted` (default false), the label position as `voiceLab.labelPosition` (`top-right` by default; `top-left`, `bottom-right`, `bottom-left` are the other values), and the Clean-audio-only C2PA preference as `voiceLab.c2pa` (default true). Keys and consent records are not settings values. Per-provider caps retain the keys and decimal-string format in §3.1.

Release builds always list the Voice Lab pane.

Development builds turn Voice Lab on by default, because the app is under active development. While the settings file has no `voiceLab.enabled` or no `voiceLab.betaNoticeAccepted`, a development build reads that key as true. The app never writes this value. A value the user sets, true or false, always wins, so turning Voice Lab off sticks. Development builds also let Rewrite's Voice Lab parts skip the beta notice.

- **macOS.** A development build is a DEBUG build: `./bundle.sh` with no mode option. `--release` and `--sign-only` make Release builds. Only the app's own settings file gets the overlay; harness sessions and injected test stores keep the shipped default.
- **Windows.** A development build defines `VOXCLIP_DEVELOPMENT`. Debug defines it by default, and a Release-config test copy opts in with `-p:VoxClipDevelopmentBuild=true`. On Windows, MSBuild ignores an environment variable of that name in any letter case; on macOS and Linux it ignores only the exact name. Self-checks, demo captures and native probes keep the shipped default, and so do test stores.
- Turning Voice Lab back on in a development build skips the beta notice and writes only `voiceLab.enabled`. Acceptance is written only when the user confirms the notice.
- Release pipelines never make a development build. Release-boundary tests check this on both platforms.

---

## 6. My voice: consent-guarded own-voice clone (ElevenLabs IVC)

ElevenLabs' Instant Voice Clone guide requires confirmation of rights and consent. The creation API accepts sample files and returns `requires_verification`; VoxClip must honor that flag. A recorded statement was VoxClip's additional product guard, not a mandatory field of the IVC creation endpoint. ADR-R34 replaces that extra recording for existing project speech with explicit checkbox consent. The read-aloud route retains its recorded-statement flow.

The app is open source, so the guard is good-faith friction and an audit trail, not security. The real backstops are ElevenLabs' terms and the traceability of its output to the user's account.

### 6.1 Preconditions

- The §2.3 gates pass, or cannot be checked.
- **Notice**, shown before anything is recorded. Exact text:
  > Your voice clone is created in your ElevenLabs account and stays there. ElevenLabs' terms let it use uploaded content, including your voice, to improve its services; you can opt out of training in your ElevenLabs account, but the opt-out is not retroactive. You can delete the voice at any time from VoxClip or ElevenLabs. ElevenLabs' Prohibited Use Policy applies, including its rules on political content.

  It links to `https://elevenlabs.io/terms-of-use` and `https://elevenlabs.io/use-policy`.
- **Attestations**: three checkboxes, all required:
  - "I confirm this is my own voice and I consent to creating a voice clone."
  - "I am 18 or older."
  - "I will use it only on videos of myself."
- **Display name**: 1 to 60 Unicode scalars after trimming Unicode whitespace; the trimmed name is stored and used in the statement and the voice name. It must not contain a control character (§6.7). The consent form applies the same count as `addVoiceReference` (§10.5) before the paid clone is created, so a name the reference would refuse never reaches ElevenLabs. Grapheme clusters and UTF-16 units are not the measure: 31 decomposed `õ` (62 scalars) are refused.

### 6.1.1 Existing clip audio: checkbox consent (ADR-R34)

For the project-audio choice, the inline agreement leads to **Use Clip Audio**, enabled only with a valid display name, all three explicit attestations and usable analyzed speech. The checkbox text is the fixed `VoiceConsentRecord.ProjectConsent.text`, saved verbatim as evidence. Explain: "Your agreement is saved with the selected clip audio. You do not need to record a consent statement. ElevenLabs may ask you to verify the voice after creation."

Preparation extracts the selected project spans, takes the first accepted training span as the reference and runs the existing calibrated speaker-consistency checks against that reference. This checks consistency among the selected audio; it does not independently establish the user's identity. At least 30 seconds must pass, up to 120 seconds. The named reference is one of the training uploads, sent exactly once. No microphone, statement nonce, fabricated transcript or Scribe statement request is involved. Project speech may be reused from the full source according to §6.5.1; the scope label is not a promise that a very short clip alone supplies enough training speech.

The ready step shows the selected speech duration, checkbox consent and the actual creation quote. Only **Create My Voice** authorizes the account check and upload. Changing the agreement or audio invalidates the ready plan. A response that requires verification stays unusable until genuine provider verification is completed and checked again. The read-aloud choice remains available when project speech is insufficient or unsuitable.

The Mac implementation uses this route. Windows Core accepts `/2` evidence, private reference storage and creation-only quote binding for compatibility; portable tests cover that contract. Native Windows clone creation remains gated on the speaker check. This does not claim a completed Windows enrollment workflow or relax its speaker gate.

### 6.2 Consent statement (recorded-statement route)

A new statement is generated for each attempt:

| Language | Template |
|---|---|
| en | `My name is {name}. Today is {date}. This is my own voice, and I agree to an AI copy of it being made with ElevenLabs for editing my own videos. {w1} {w2} {w3} {w4}.` |
| et (draft, needs native review before release) | `Minu nimi on {name}. Täna on {date}. See on minu enda hääl ja ma nõustun, et sellest tehakse ElevenLabsi abil tehisintellekti koopia minu enda videote toimetamiseks. {w1} {w2} {w3} {w4}.` |

- **Language.** The statement uses the transcript language of the open project, or else of the most recent project (its primary subtag: `en-GB` is `en`), but only when that language has a calibrated speaker check (§6.6). Otherwise it uses English. Only English is calibrated today, so an Estonian user records an English statement. Training audio from a project (§6.5 a) may be in any language, because the speaker match compares voices, not words. The consent record and the clone's `labels` language stay the statement language.
- **`{date}`.** The local date written out in full. Use fixed month tables, not the OS locale, because the Windows build runs with `InvariantGlobalization`:
  - en: `25 October 2026`, months January … December;
  - et: `25. oktoober 2026`, months jaanuar, veebruar, märts, aprill, mai, juuni, juuli, august, september, oktoober, november, detsember.
- **`{w1..w4}`.** A nonce of four different words drawn with the system CSPRNG from `shared/voice-lab/nonce-words-<lang>.txt`. Create these lists with M3: at least 500 common words each, 4 to 8 letters, easy to pronounce, with no homophones of each other, no profanity and no names. The nonce defeats replaying an old recording.

### 6.3 Live recording

This section applies only to the recorded-statement/read-aloud route; §6.1.1 requires no microphone recording.

- The statement is recorded from the microphone in the app. Imported files are not accepted.
- Recording uses the M2 capture stack: 48 kHz mono, at least 5 s, at most 30 s, with a level meter and a "Read this aloud" teleprompter.
- **macOS callback isolation.** Both AVAudioEngine taps are Sendable callbacks created by the synchronized sample sink, outside the main-actor recorder. They consume each audio buffer on the audio queue without accessing UI state. The main-actor meter reads the sink; stopping closes it before removing the taps, so a late callback cannot change an accepted or discarded take.
- The recording is kept in memory and in `<data>/VoiceLab/consent/<recordId>/statement.wav`.
- **Windows capture.** Windows records the default Console-role WASAPI input in shared mode on its own thread and keeps device-rate mono samples in memory; the session converts them once to 48 kHz with the Core resampler. The statement is validated at 5–30 s; training capture stops at 90 s and is validated at 60–120 s. The temporary 16 kHz Scribe input is removed after verification. The endpoint is fixed for a take: device loss, a stalled input, unplugging, lock or sleep discards the take instead of switching devices. Silence is exact digital zero on every original channel for 2.0 s, or packets flagged silent; opposite-phase stereo is not silence. Closing Settings, turning Voice Lab off, an update restart (reported as busy) and quitting discard and abandon an active capture, and startup removes abandoned statements even with the beta gate off. macOS likewise stops a take after 2.0 s of digital zero on every input channel before the mono mix.

### 6.4 Verification

The statement/Scribe checks below apply to recorded statements. The attested project route has no statement to transcribe and prepares a creation-only quote; its local speaker reference is selected project speech (§6.1.1). Provider-required verification remains separate and mandatory for both routes.

1. **Order.** After the live statement (§6.3), the speaker match (§6.6) runs on device first, against the selected project spans or the read-aloud. Only when enough audio passes does the panel offer **Create My Voice**. Its single approval covers, in order: the plan check (§2.3); then, only if the plan check passes, Scribe transcription of the statement (ElevenLabs Scribe v2, transcription.md §8, with `language_code` set to the statement language; under $0.01); then, only if item 3 passes, the creation (§6.7). The approval binds everything §6.7's quote binds: the trimmed name, the language, the creation time, the noise-removal choice, and each file's position, role and SHA-256 (the statement is the first file). So the file set is final when the user approves, and any change to these needs a new approval. A failed plan check stops before Scribe and spends nothing. A failed statement check creates nothing and spends only the Scribe request.
2. **Normalise.** Tokenise both texts on whitespace and normalise with `normalizeForMatch` (`editing.md` §4.7).
3. **Pass** only if all of these hold:
   - word-level WER (Levenshtein distance / expected word count) ≤ 0.15;
   - all four nonce words appear in the recognised tokens;
   - the recognised language matches the statement language.
4. **Attempts.** Three distinct statement recordings per 10 minutes, identified by statement WAV SHA-256 plus nonce. Rechecking the same saved statement against project audio or a read-aloud, or preparing again after quote expiry, does not consume another attempt. On failure, show "That didn't match the statement. Read it again, clearly, in one take." and generate a new statement for the next attempt. The speaker match reruns on the new recording.

### 6.5 Training samples

The consent statement is always recorded live and verified (§6.2–§6.4); it is what keeps cloning to the user's own voice. The source is chosen automatically: (a) when §6.5.1 selects at least 30 s that pass §6.6; otherwise (b).

- **(a) This project's audio.** Spans of the take in the project open in the editor. Other projects are not offered yet. Spans are read from the source media, so words cut in the edit still count and edits never change the selection. This is the default for a project that has a transcript, including from Rewrite's **Make Your Voice**, which passes the rewrite scope's clip as `preferRange`. §6.5.1 chooses the spans: at most 120 s of clear speech, and at least 30 s before the speaker match. Below that, the steps fall back to (b). The copy says "video", not "project".
- **(b) A fresh read-aloud.** A 90 s script from `shared/voice-lab/scripts-<lang>.txt` (created with M3), recorded like §6.3. It is uploaded in spans of 5 to 30 s, preferring spans between pauses. It is used whenever (a) is unavailable or fails §6.6.

Then process the samples:

1. Normalise each span to −20 dBFS RMS over voiced frames (frames above −45 dBFS), with true peak at most −3 dBTP.
2. Encode each span as mono 16-bit PCM WAV at its source rate (8–96 kHz). Core accepts only WAV until spike S5 (§14) settles the upload format. After S5, the candidate is AAC-LC 256 kbps, 44.1 kHz mono, in M4A: AVAssetWriter on macOS, FFmpeg's native `aac` encoder on Windows. Project spans are cut from the mean of the source's audio channels; a source rate outside 8–96 kHz makes (a) unavailable.
3. Upload 1 to 25 files, counting the consent statement from step 4. Each file lasts 5 to 30 s, and together they last 10 to 240 s (§6.7). The recommended total is 1 to 2 minutes. More than 3 minutes gives little improvement. Project audio sends at most 120 s of spans, so at most 24 spans.
4. **Add the consent statement recording as one of the samples.** This makes the clone provably derived from the consenting speaker.
5. Set `remove_background_noise=false`. It "can make the quality worse" on clean audio. Use `true` only when the SNR is below 20 dB and Clean audio has not been applied to the source take. Project spans always pass 20 dB, so they send `false`; a per-video voice (§6.13) may use pieces down to 8 dB and then sends `true`.

Training WAVs of either source are temporary. They are kept in memory or private temporary files and deleted after the upload, or when the enrollment is explicitly discarded without an upload.

#### 6.5.1 Span selection (project audio)

`VoiceTrainingSpans.select` (Swift) and `VoiceTrainingSpans.Select` (C#) are pure Core functions with the same result on both platforms. Vectors: `shared/fixtures/voice-lab/training-spans.json`.

Inputs:

- **Items.** The project transcript's items in stored order, each with `kind`, `start`, `end`, `conf`, `speaker` and `synthetic`. Times are source seconds, not edited times. `synthetic` is true for every item from `firstWordId` to `lastWordId` of any Voice Lab segment.
- **Excluded ranges.** Source `[start, end]` ranges that must never be used: the `replace` range of every Voice Lab segment, enabled or not, passage or full take. VoxClip never trains on generated audio.
- **Frame levels.** The take's 10 ms levels in dBFS, on the placed source timeline described below. Frame `i` covers mono samples `floor(i × rate / 100)` up to, not including, `floor((i + 1) × rate / 100)`, in integer arithmetic, and the take has `floor(samples × 100 / rate)` frames. A frame's level is `20 × log10(max(rms, 1e-9))`, with `rms` the root mean square of its samples in binary64.
- **Duration.** The take's source duration in seconds.
- **Preferred range** (optional). `preferRange` is a source `[startMs, endMs]`, the scope clip's range from `clipTimes` converted by `ms(t)`. Absent, the selection is unchanged.

Every time is first converted to whole milliseconds, `ms(t) = floor(t × 1000 + 0.5)` in binary64. Everything after that is integer arithmetic, except the SNR.

| Constant | Value |
|---|---|
| `TRAIN_MIN_CONF` | 0.8 (inclusive) |
| `TRAIN_MAX_GAP` | 2,000 ms (inclusive) |
| `TRAIN_SPAN_MIN`, `TRAIN_SPAN_MAX` | 5,000 ms and 30,000 ms (both inclusive) |
| `TRAIN_VOICED` | −45 dBFS (a voiced frame is above it) |
| `TRAIN_MIN_SNR` | 20 dB (inclusive) |
| `TRAIN_TOTAL_MIN`, `TRAIN_TOTAL_MAX` | 30,000 ms and 120,000 ms (both inclusive) |

1. **Usable words.** An item is usable when its `kind` is `word`, `conf` is null or at least `TRAIN_MIN_CONF`, `synthetic` is false, `ms(start) < ms(end) ≤ ms(duration)`, and it overlaps no excluded range (`xs < end` and `xe > start`, in milliseconds).
2. **Runs.** Walk the items in order. A run is a sequence of consecutive usable words, so any other item ends it: an event, unlabeled speech, or a low-confidence, synthetic or excluded word. A usable word joins the current run only when all of these hold; otherwise it starts a new run:
   - its `speaker` equals the run's (null equals only null);
   - it starts at most `TRAIN_MAX_GAP` after the run's end;
   - no excluded range has `xs <` its start and `xe >` the run's end.

   A run starts at its first word's start and ends at the largest end among its words.
3. **Split.** A piece longer than `TRAIN_SPAN_MAX` is split between two of its consecutive words. Each side runs from its first word's start to its largest word end. A boundary is valid when both sides last at least `TRAIN_SPAN_MIN`. Choose the valid boundary with the longest gap (the right side's start minus the left side's end). Break ties by the smallest `|leftEnd + rightStart − pieceStart − pieceEnd|`, the gap nearest the middle, then by the earlier boundary. Split the left side, then the right, again until no piece is longer than `TRAIN_SPAN_MAX`. A long piece with no valid boundary is rejected as `unsplittable`. A piece shorter than `TRAIN_SPAN_MIN` is rejected as `short`.
4. **SNR.** The take's floor is its 10th-percentile frame: sort all `n` levels ascending and take index `floor(n / 10)`. A piece covers frames `floor((startMs + 5) / 10)` up to, not including, `floor((endMs + 5) / 10)`, clamped to `0…n`. Sort its voiced frames ascending and take index `floor(m / 2)` of the `m` frames. `snrDb` is that level minus the floor, in binary64. With no voiced frame, or no frames at all, `snrDb` is null. A piece qualifies when `snrDb ≥ TRAIN_MIN_SNR`; otherwise it is rejected as `lowSnr`.
5. **Minimum.** `availableMs` is the total duration of the qualifying spans. Below `TRAIN_TOTAL_MIN` the status is `belowMinimum` and nothing is selected.
6. **Pick.** Partition the qualifying spans into *preferred* (`startMs < preferRange.end` and `endMs > preferRange.start`) and *other*. Rank each group by `snrDb` descending, then duration descending, then start ascending. Walk the preferred ranking, then the other ranking, and select each span that keeps the total at or below `TRAIN_TOTAL_MAX`. A span that does not fit is skipped, and a later, shorter one may still fit. `selectedMs` is the selected total. The result adds `preferredMs`: the sum, over the selected spans, of each span's overlap with `preferRange`, in milliseconds (0 when absent).

The result has `status` (`ok` or `belowMinimum`), `availableMs`, `selectedMs`, `preferredMs` and the selected spans in source order, each with `startMs`, `endMs` and `snrDb`. For tests and diagnostics it also lists the qualifying spans and the rejected pieces in source order, each rejected piece with its `reason` (`short`, `unsplittable` or `lowSnr`) and `snrDb`.

The vectors in `training-spans.json` must cover `preferRange`: no preference (the existing cases, unchanged); preferred spans alone filling the 120 s cap; preferred spans below the cap, filled from the other spans; a preferred span that partly overlaps the range; a preferred range with no qualifying span (`preferredMs` 0); and ties across the groups.

For the analysis, Media decodes the take once and streams it into the frame levels; it never holds the whole take in memory. The analysis runs on device when a Rewrite proposal needs a voice (§6.5.2), needs no network and is free. Media then cuts each selected span from the same mono mix, at samples `floor((startMs × rate + 500) / 1000)` up to, not including, `floor((endMs × rate + 500) / 1000)` in integer arithmetic. A cut therefore lasts 5 to 30 s in samples, and its WAV records `seconds` as its sample count over the rate.

The levels and the cuts use the same placed source timeline, the one transcript times use. Each decoded frame is placed by the §7.2 extraction rule, with its origin: the first at `round_half_up(position)`, a later one at `previousEnd` when it is within one tick of it. The mono stream starts at source sample 0. Silence fills the time before a late first frame and any timestamp gap, and overlap, including samples before source zero, is skipped. The media's duration bounds the stream: a frame placed at or after sample `ceil(duration × rate)` is dropped, so a corrupt timestamp cannot stretch the take, and the take's Duration is the smaller of the placed length and the media's duration, each floored to whole milliseconds. So mono sample `s` of the levels is mono sample `s` of every cut, and audio that starts late or has a gap stays aligned with its transcript. Unlike a voice-changer chunk, a cut does not refuse a gap: it holds the silence the levels measured.

#### 6.5.2 Making your voice inside Rewrite

**ADR-R34 update:** project audio now follows §6.1.1 without recording a statement. V1 proceeds through **Use Clip Audio**, local consistency checking, then the priced create action. References below to comparing or keeping a live statement apply to the legacy recorded route only. A project mismatch means selected spans are inconsistent with the chosen project-speech reference.

Voices are made only from Rewrite, when a proposal has phrases in your voice and no consented voice exists for the project's language. The steps and copy are `doc/design.md` §6.3.7 "Your voice, from this clip": add a key (if missing), agree (the notice, three attestations, the name and the plan check), read the statement aloud, the on-device check, then **Create My Voice**.

- The analysis starts with the proposal, using `preferRange` = the rewrite's clip (Full take: none; a selection: the clip containing it, if any).
- Below 30 s, unreadable media, or media labelled AI modified switches to the read-aloud with the copy in design.md.
- A speaker mismatch keeps the recorded statement and offers **Record a Read-Aloud**.
- In a project whose language has no calibrated speaker check, voice changes show "Your voice works in English projects only for now." and the voice steps are not offered.
- **Windows.** The flow and copy are the same. Until the Windows speaker check is enabled (§6.6), V1 shows the not-ready callout and offers only the free changes.

The guards of the old sheet carry over unchanged:

- **Amounts.** The speech row's `{t}` is `selectedMs` and `{c}` is `preferredMs` (§6.5.1). Without `preferRange`, the row shows no `{c}` and names no clip (design.md §6.3.7 V1). Below 30 s, `{n}` is `floor(availableMs / 1000)` whole seconds. The `{m}` that V4 and V5 send and the quote binds is the training audio that passed §6.6.
- **Unreadable media.** The source media is missing, cannot be decoded or has a rate outside 8–96 kHz.
- **Media labelled AI modified.** A re-imported export keeps no Voice Lab segments, so its generated speech cannot be excluded. When the source's XMP names a trained-algorithmic `DigitalSourceType` (`trainedAlgorithmicMedia` or `compositeWithTrainedAlgorithmicMedia`, §11.7), in the top-level XMP UUID box or in QuickTime's `moov/udta/XMP_`, project audio is not used. The label is read before any decoding.
- **Speaker mismatch.** §6.6 runs on every selected span right after the statement is recorded, before any request (§6.4 item 1). When fewer than 30 s pass, the steps block with the mismatch copy, and **Record a Read-Aloud** switches to (b). The recorded statement is kept, so it is not recorded again. Project audio is not offered again in that enrollment.
- **Which voices a project lists.** Rewrite lists only voices whose statement language is the project's transcript language, and the statement falls back to English while only English is calibrated (§6.2). A voice made from a project in an uncalibrated language could never be listed there, so the steps are not offered in it.

### 6.6 Speaker match (on device)

For attested project consent, the first accepted project training WAV supplies the owner-reference embedding. The same calibrated model, per-window comparisons, retained-duration minimum and use-time checks apply; references below to the statement mean that chosen reference for this route. Checkbox consent supplies the ownership attestation, not a fabricated speaker-identity verification.

```swift
public protocol SpeakerEmbedder: Sendable {
    var modelID: String { get }                 // catalogue id
    var dimension: Int { get }
    func embed(_ pcm16k: [Float]) async throws -> [Float]   // L2-normalised; input ≥ 3 s of speech
}
```

- **Implementation.** ONNX Runtime on both platforms: the official SwiftPM package on macOS, `Microsoft.ML.OnnxRuntime` on Windows, both with CPU execution. The model is downloaded like a transcription model, through a `voice-lab` catalogue entry (spike S6 picks it). Candidates: WeSpeaker ResNet34, 3D-Speaker CAM++, SpeechBrain ECAPA-TDNN. The model must have an OSI or CC-BY licence and weights that allow commercial use.
- **Embedding.** Use 16 kHz mono input. Embed 3 s windows with a 1.5 s hop over voiced frames only, and average them.
- **Score.** Cosine similarity of the L2-normalised embeddings.
- **Threshold τ.** It comes from calibration (spike S6), not a model-family starting point. Use the 99.9th percentile of clean calibration impostor scores plus `max(0.002, measured cross-runtime drift)`, rounded up to 0.01. Freeze it before speaker-disjoint validation. Every corpus × input-rate condition must have false-accept rate ≤ 0.5% and same-speaker pass ≥ 95%, with at least 200 impostor and 50 same-speaker pairs. τ is stored per model in the catalogue. **M3 does not ship without a calibrated τ.**
- **Clone creation.** §6.6 runs on every selected span right after the statement is recorded, and on a read-aloud right after it is recorded, before any request (§6.4 item 1). Every training sample must score ≥ τ against the consent recording. If any sample fails, or has too little voiced speech to embed, drop it. For a read-aloud, if the remaining total falls under 10 s, block with "Some of these recordings don't sound like the voice in your consent statement." For project spans (§6.5 a) the floor is 30 s, with the mismatch copy of `doc/design.md` §6.3.7 V3 and the switch to a read-aloud. Dropped spans are not replaced from the unselected ones.
- **Project span parts.** Without speaker labels (diarization off), a project span can hold another voice beside the user's, and the mean of its windows can still pass. So a project span is also scored in parts: its windows, in order, are grouped three at a time, about the six seconds of each S6 calibration clip, and a last group of one window joins the group before. Each group's mean, normalised, is compared with the statement like a whole sample. The span's score is the lowest of its parts and its whole mean, and it must be ≥ τ. A read-aloud is scored on its mean only. A shorter stretch of another voice inside one part can still pass; this narrows the gap, it does not close it.
- **Language.** Project spans may be in another language than the statement. They are scored with the statement language's τ; cross-language pairs were not part of the S6 calibration.

**S6 outcome (macOS W2, 2026-10-29).** Use the official WeSpeaker ResNet34-LM VoxCeleb ONNX export, 256 dimensions, at Hugging Face revision `f0c48c298fd835726c27956a5d617bad7115627e`. Its official model card declares CC BY 4.0, and the toolkit repo's licence is Apache-2.0. The exact 26,530,309-byte file and SHA-256 are pinned in `shared/catalog/voice-lab-models.json`, alongside the existing Silero VAD v6.2.0 asset. The Mac uses Microsoft's official ONNX Runtime SwiftPM 1.19.2 package (CPU only); weights remain an explicitly approved download, not a bundled model. Settings → Voice Lab and Local Models use the existing resumable-download, size, licence and verification patterns.

The preprocessing contract `sinc32-blackman94-silero-6.2.0-kaldi80-v2` first converts mono PCM16 WAV to 16 kHz using the shared, deterministic windowed-sinc algorithm in `VoiceConsentAudio`, not the earlier box average. Decode PCM16 to Float32 by dividing by 32768. Native 16 kHz is identity. Otherwise, in binary64 set `c = 0.94 × min(1, 16000 / inputRate)` and `R = ceil(32 / c)`. Output sample `i` is at input position `i × inputRate / 16000`; use taps `-R...R` about its floor with fractional offset `f`. For tap distance `d = tap - f`, use `c × sinc(c × d) × (0.42 + 0.5 × cos(πd/R) + 0.08 × cos(2πd/R))` inside `|d| ≤ R`, zero outside, where `sinc(x) = sin(πx)/(πx)` and its value for `|x| < 1e-12` is 1. Normalize each phase's complete tap sum to unity. Input outside the recording is zero; there is no delay or edge renormalization. Accumulate in binary64, cast each output to Float32, and emit `floor(inputFrames × 16000 / inputRate)` samples. Rational phases repeat every `16000 / gcd(inputRate, 16000)` output samples. Windows must match this contract and the 48 kHz / 44.1 kHz parity WAVs before enabling a threshold for this version.

Then use the existing whisper.cpp Silero VAD on CPU, with threshold 0.5, 250 ms minimum speech, 100 ms minimum silence and no padding/overlap. Concatenate voiced ranges, take the 3 s / 1.5 s windows, compute the official export's 80-bin Kaldi-compatible Hamming log-mel features with mean normalization, normalize each embedding, average and normalize again. The offline Python tool decodes corpus excerpts to realistic 48 kHz and 44.1 kHz PCM16 and calls the DEBUG Swift CLI hook for this exact production resampler, embedding helper, ONNX Runtime and cosine function. Python never substitutes its own scores. The independent NumPy feature vector remains a numerical unit test. `tools/voice-lab/README.md` specifies reproduction commands.

The earlier 16-kHz-only calibration and τ are superseded. The review calibration uses LibriSpeech dev-clean plus test-clean (CC BY 4.0): 80 disjoint speakers, three distinct six-second utterances each, rendered at both 48 kHz and 44.1 kHz. Dev-other plus test-other add 66 speaker-disjoint validation speakers with the same selection. In total there are 146 speakers, 438 distinct source utterances, 876 rate renders, 47,088 impostor pairs and 876 same-speaker pairs. A pair always uses two different utterances within one corpus/rate condition. Speakers, source clips, rate renders and pairs are counted separately; the correlated pairs and rate versions are not independent statistical trials or independent microphone recordings.

The lead-approved margin rule supersedes the earlier maximum-impostor rule, which unnecessarily forced clean FAR to zero. Pool the dev-clean and test-clean impostor scores at both 48 kHz and 44.1 kHz; sort them and linearly interpolate at index `(n − 1) × 0.999`. Add `max(0.002, measured cross-runtime drift)` and use decimal ceiling to the next 0.01 (an exact hundredth stays unchanged). Freeze that candidate before evaluating dev-other and test-other; do not lower it after seeing disjoint validation. All embeddings and cosine scores come from production Swift, so separate Python/runtime drift is not applicable (recorded as 0). The fixed 0.002 margin is ten times the retained 0.0002 parity tolerance, not a measured bound on another runtime or unseen inputs. Every corpus × rate must independently meet FAR ≤ 0.5% and same-speaker pass ≥ 95%.

The 2026-10-29 end-to-end production rerun gives clean P99.9 = 0.44653703263815736, hence `ceil-to-0.01(0.44653703263815736 + 0.002)` = **τ = 0.45**. All predeclared per-condition gates pass:

| Corpus | Input rate | False accepts / impostor pairs | FAR | Same-speaker passes / pairs | Same-speaker pass |
|---|---:|---:|---:|---:|---:|
| dev-clean | 48,000 Hz | 5 / 7,020 | 0.071225% | 120 / 120 | 100% |
| dev-clean | 44,100 Hz | 5 / 7,020 | 0.071225% | 120 / 120 | 100% |
| test-clean | 48,000 Hz | 8 / 7,020 | 0.113960% | 120 / 120 | 100% |
| test-clean | 44,100 Hz | 8 / 7,020 | 0.113960% | 120 / 120 | 100% |
| dev-other | 48,000 Hz | 0 / 4,752 | 0% | 99 / 99 | 100% |
| dev-other | 44,100 Hz | 0 / 4,752 | 0% | 99 / 99 | 100% |
| test-other | 48,000 Hz | 2 / 4,752 | 0.042088% | 98 / 99 | 98.989899% |
| test-other | 44,100 Hz | 2 / 4,752 | 0.042088% | 98 / 99 | 98.989899% |

Pooled results are 30/47,088 false accepts (0.063710%) and 874/876 same-speaker passes (99.771689%); pooling does not replace the per-condition gates. The catalogue publishes `threshold: 0.45` and `outcome: passed`, with date, rule, corpus and separate speaker/clip/render/pair counts. Only English may obtain a production speaker check, and only with installed, hash-verified model/VAD assets and matching calibration/preprocessing evidence. The check is bound to its calibration language at clone preparation, creation and use; passing an English check cannot authorize an Estonian consent record. Estonian remains unavailable. The curves, all pair scores, input/asset hashes and selection policy live in `shared/fixtures/voice-lab/speaker/`. Pairs share speakers and clips and rate renders share source utterances: these are correlated observations, not independent statistical trials, field-accuracy evidence or spoof resistance. **The user's own-voice check on this Mac's microphone is still owed before release.** Estonian has no calibrated check and stays unavailable in this release. Windows must establish parity for this preprocessing version before enabling it.

### 6.7 Create the voice

For recorded statements, creation is reached through the single approval of §6.4 item 1 after its statement check passes. For attested project audio, creation uses the separate explicit creation-only quote in §6.1.1. The request contains only accepted training WAVs (1–24 files, each 5–30 seconds, 30–120 seconds retained in total); there is no consent-statement file. Its description identifies checkbox consent and the project-reference hash, rather than calling it a consent recording. Name, language, exact file order/bytes, reference evidence, complete timestamped attestations and account are bound to the quote. The recorded-statement request below remains byte-compatible.

```
POST {base}/v1/voices/add
xi-api-key: <key>
Content-Type: multipart/form-data; boundary="voxclip-<32 lowercase hex>"
  name                     = "{display name} (VoxClip)"
  files                    = consent-statement.wav          (the consent statement recording; always the first file)
  files                    = sample-02.wav, sample-03.wav …  (the training samples in caller order; project spans in source order)
  remove_background_noise  = false, or true per §6.5 step 5
  description              = "VoxClip own-voice clone. Consent sha256:{statementSha256}. Created {created}."
  labels                   = {"language":"et","voxclip_record_id":"{recordId}"} (a JSON string; the private recovery hint is best-effort, never the only recovery evidence)
→ 200 { "voice_id": "c38kUX8pkfYO2kHyqfFy", "requires_verification": false }
```

Core sends WAV only until spike S5 settles the upload format. Core refuses the request before any provider call unless all of these hold:

- **Display name.** 1 to 60 Unicode scalars after trimming Unicode whitespace (the White_Space property) at both ends. The trimmed name is stored and sent.
  - It must contain no control character (General Category Cc: U+0000–U+001F, U+007F and U+0080–U+009F) anywhere.
  - Trimming runs first, so a line break or U+0085 at either end is removed, while one inside the name is refused.
  - Format characters (Cf) such as U+200B ZERO WIDTH SPACE are not White_Space and are allowed, so they stay.
  - The ElevenLabs API reference documents no length limit for `name`.
- **Language.** Two or three lowercase ASCII letters (`[a-z]{2,3}`), matched against the whole value. It is sent as the `labels` language.
- **Files.** 1 to 25 files, exactly one of them the consent statement. Each file is a complete mono PCM16 WAV at 8–96 kHz, as accepted by the conversion-input parser in §2.6. Each is at most 16 MiB and lasts 5 to 30 seconds; together they last 10 to 240 seconds.
- **Created.** The creation time, floored to whole seconds, falls between 1970-01-01T00:00:00Z and 9999-12-31T23:59:59Z. `{created}` is that time in UTC, written as `YYYY-MM-DDTHH:MM:SSZ`.

`{statementSha256}` is the lowercase hex SHA-256 of the consent statement file as sent. The quote binds:
- the trimmed name;
- the language;
- the creation time;
- the noise-removal choice;
- each file's position, role and SHA-256.

Any change to these needs a new quote and approval.

Both Cores frame multipart parts identically:
- Each part starts with `--`, the boundary and CRLF, then its header lines, each followed by CRLF.
- Names and filenames are quoted, and there is no `filename*`.
- A text part has only `Content-Disposition`. A file part has `Content-Disposition`, then `Content-Type: audio/wav`.
- An empty line follows the headers, then the part's bytes and CRLF.
- The body ends with `--`, the boundary, `--` and CRLF.

The boundary is `voxclip-` plus 32 lowercase hex, quoted in the request's Content-Type.

- `requires_verification == true`: do not use the voice. Show "ElevenLabs needs to verify this voice before it can be used. Finish verification on elevenlabs.io, then come back." Store the record with `status: "verificationRequired"`.
- Errors map as in §4.3, with the permission `create_instant_voice_clone`.

On Mac, a completely observed, typed clone-endpoint `subscriptionRequired`, `featureUnavailable` or missing `create_instant_voice_clone` permission settles the dispatched operation as terminal `refused`. The private operation journal retains sanitized refusal proof and dispatch/account/audit evidence, and the original actionable error stays visible. The private enrollment inputs and reference audio remain available until their original 24-hour expiry for a fresh quote and explicit approval; a consumed quote is never reused. Network loss, cancellation, incomplete refusals, 5xx and malformed accepted responses remain ambiguous and keep the existing remote-reconciliation boundary. A failed refusal-journal write cannot establish settlement across restart and remains ambiguous. Neither outcome automatically repeats creation.


### 6.8 Consent record

Recovery reuses the exact saved clone request. A recorded-statement `/1` recovery uploads its saved statement and training audio, skipping only Scribe. An attested `/2` recovery uploads only saved training audio and retains its original checkbox evidence and reference hash; it never invents a recorded statement. Both require a fresh explicit priced action with the original account and preserve the dispatched-operation boundary against duplicate creation.

The Mac attested route writes `voxclip-consent/2`, with no `statement` field. Its `projectConsent` object has `{language, text, audioFile: "reference.wav", audioSha256}`. The fixed text must match the displayed checkbox exactly; the first training sample has the same audio hash, every sample is sourced from `project`, and all timestamped attestations are required. It retains the model/threshold/reference embedding, training hashes, creator account, status and app fields. A reference mismatch, substituted sample, changed consent text, mixed evidence type or incomplete attestation refuses creation/recovery/use. Its private audit records `consentMethod: "projectAttestation"` and `referenceAudioSha256`, with no false `statementSha256`. Cancellation and deletion remove the reference audio using the same durable cleanup boundary.

The synthetic shared record `shared/fixtures/voice-lab/consent-record-project.json` pins the attested format for both Cores and schema validation. `tools/fixtures/voice-lab/generate_creator.py` derives it from the unchanged recorded fixture, with one 30-second project sample and the fixed reference hash. It contains no real voice audio or provider asset.

Existing `voxclip-consent/1` files remain strict recorded-statement records. Their JSON fields, validation and historical evidence are preserved; they are not silently migrated into attestations. The example below is this recorded format.

Windows Core/Media also preserve project-attestation records with schema `voxclip-consent/2`. These records omit `statement` and contain `projectConsent: {language, text, audioFile: "reference.wav", audioSha256}`. The exact text is "I confirm this is my own voice and I consent to creating a voice clone." The first accepted training WAV is the reference, every sample is from `project`, each lasts 5–30 seconds and the retained sum is 30–120 seconds in whole milliseconds. A `/1` record must not contain project consent, and a `/2` record must not contain a recorded statement. No legacy record is silently migrated.

The project route binds the timestamped attestations, exact ordered WAVs, reference hash, name, language, nonce and creation settings to a creation-only quote. It neither prepares nor sends Scribe and never marks a statement verified. Recovery validates the saved WAV durations/hashes, evidence, creator and original deadline; it reuses a current creation quote or offers a fresh creation-only quote after expiry, without extending the 24-hour journal lifetime. Its minimal private audit records `consentMethod: "projectAttestation"` and `referenceAudioSha256`, omitting `statementSha256`. Withdrawal, deletion and abandoned-journal cleanup remove `reference.wav` through the existing private durable store. `/1` JSON and request fingerprint shape remain unchanged.

This is Windows metadata/service compatibility, not an enabled paid clone path. `VoiceSpeakerCheck.WindowsNativeParityVerified` remains false; shipping preparation and use refuse before provider access. Native x64/ARM64 ONNX/speaker parity is verified (2026-11-07: ARM64 on a native VM, x64 in every CI run; apps/windows/CONTRACTS.md). An interactive Windows pass of the inline consent UI and the paid voice flows remains the prerequisite. See [Windows project-consent compatibility](../windows-project-consent.md) for the service compatibility boundary.

Stored locally in `<data>/VoiceLab/consent/<recordId>/record.json`, never uploaded, and never inside a project file:

```json
{
  "schema": "voxclip-consent/1",
  "recordId": "6f0c2c1e-8a0e-4c5e-9d1f-0b9d4a7f2e11",
  "provider": "elevenlabs",
  "type": "ivc",
  "voiceId": "c38kUX8pkfYO2kHyqfFy",
  "voiceName": "Siim (VoxClip)",
  "status": "active",
  "createdAt": "2026-10-25T12:00:00Z",
  "deletedAt": null,
  "creator": { "region": "eu", "keyFingerprint": "0123456789abcdef" },
  "statement": { "language": "et", "text": "Minu nimi on …", "nonce": ["…", "…", "…", "…"],
                 "audioFile": "statement.wav", "audioSha256": "…", "stt": { "wer": 0.04, "transcriptionId": "…" } },
  "attestations": { "ownVoice": true, "adult": true, "ownVideosOnly": true, "acceptedAt": "2026-10-25T11:58:10Z" },
  "samples": [ { "sha256": "…", "seconds": 14.2, "source": "project", "speakerScore": 0.81 } ],
  "speaker": { "model": "<embedder id>", "threshold": 0.62, "embedding": "<base64 little-endian Float32 × dimension>" },
  "app": { "version": "0.3.0", "platform": "macos" }
}
```

After the on-device match, macOS `VoiceEnrollment.preparePlan` returns an `EnrollmentQuote(verify, create)` without provider calls. The inline Voice job shows the statement playback, send line and **Create My Voice · {quote price}**. That single click approves `execute(approved:)`, which runs the plan check, Scribe verification and creation in that order. A speaker mismatch sends no request. A statement mismatch clears the recording and returns to recording, creating nothing. The former sheet and its compatibility `verify`, `prepare` and `create` APIs have been deleted; tests exercise the combined job and its Core plan. A verified crash boundary offers **Resume Creation** to prepare a creation-only quote, followed by an explicit priced click. Recovery never automatically replays Scribe or creation.

Windows W4 mirrors the combined plan through `PreparePlanAsync` → one reviewed `EnrollmentQuote.Estimate` → `ExecuteAsync`; recovery uses `RecoverPlanAsync` followed by an explicit priced click. The existing `CreateVoiceSession` / `VoiceCreationFlow` legacy entry points remain compatibility paths until W8/WV10 replaces their UI. The native speaker parity gate remains closed, so the shipping app cannot reach a paid enrollment.

A passed Scribe verification is atomically journaled at `<data>/VoiceLab/consent/<recordId>/enrollment.json` before the creation intent. This private, temporary journal holds the combined quote, exact WAV file set, verified consent draft and training duration. It is separate from the minimal remote-operation journal below. Startup preserves this verified enrollment only before the original creation time plus 24 hours, and exposes it for **Create again**, never an automatic paid retry. At the 24-hour boundary it removes the temporary journal, statement and training audio. An undecodable, invalid-bound or stale journal is abandoned and reported by count, without preventing other valid journals or saved voices from loading. Recovery binds the original key fingerprint and region, statement hash, file roles and bytes, name, language, creation time and speaker model/threshold. It reuses the original unsent create quote only within its original five-minute lifetime; otherwise it prepares a new creation quote and requires a new click. A recovered `EnrollmentQuote.verify` is absent and its `estimate` counts creation alone, matching exactly what `execute` will send. It does not prepare another verification quote or resend the already verified statement to Scribe. An uncertain dispatched creation cannot use this path and follows remote reconciliation instead. A durably settled typed refusal may recover its retained inputs only through a new quote and explicit approval, retaining the previous operation audit. Cancellation clears the temporary journal before attempting withdrawal or statement removal; successful creation and ambiguous dispatched-operation reconciliation also remove it. A settled refusal preserves its private retry inputs until their original expiry, and reconciliation only cleans its local pending draft without provider calls.

- Sample audio is deleted after a successful upload. Only the hashes stay.
- `samples[].source` is `project` for spans of the open project's audio (§6.5 a) and `readAloud` for a read-aloud (§6.5 b). Each entry keeps the SHA-256 and `seconds` of the WAV as sent and its speaker score. The record stores no project path, span times or transcript text.
- The statement audio stays until the voice is deleted.
- The project file only references the record by `recordId` (§10.1).
- New records include `creator` with a settings region raw value (`default`, `us`, `eu`, `in`, `sg`) and the first 16 lowercase hex characters of SHA-256 over the API key's UTF-8 bytes. Never persist the key. Legacy records omit `creator` and match on their recorded region or operation journal's region only, with `default` when neither records one. Both operation kinds carry the same fingerprint as `creatorKeyFingerprint`.

Each create or delete operation has one private, atomically written journal at `<data>/VoiceLab/voice-ops/<operationId>.json`. It contains only the operation and record IDs, kind, state, provider recovery label/nonce, exact expected provider name, region, remote voice ID once known, timestamps, verification requirement, retry metadata and a minimal audit object. The audit contains the record ID, statement-audio SHA-256, training-recording SHA-256 values, creation and attestation timestamps, language and remote ID once known. It contains no audio, statement text or embedding. The audit is durable in the initial creation intent. A journal without audit data cannot authorize generation; cleanup still runs. A create's full consent draft uses the normal `record.json` above, not a second copy in the journal; it cannot authorize generation while the operation is unfinished.

Recovery lists owned voices of category `cloned`. It matches the recovery label OR the exact expected provider name with `created_at_unix` inside the journal's 24-hour creation window (rounded down to the provider's seconds precision at the start). The label is a best-effort hint, not the sole recovery evidence. Multiple candidates, or a same-name candidate without a creation timestamp and without the label, require user review in Settings; no voice is deleted. That obligation stays visible even if a later listing is empty. Retry can resolve it only with one unambiguous match.

A candidate carrying a different recovery nonce is not ours, even if its name and creation time match. It is never deleted by fallback matching. An ambiguous or unprovable candidate keeps the obligation visible for user review.

Completing or recovering a successful creation resets the enrollment session to a new record ID. Discarding a later enrollment cannot withdraw a saved active voice. Withdrawal without an unfinished creation refuses active and verification-required records. Startup cleanup removes only absent records or pending drafts; a non-pending record that fails validation is preserved and reported, never inferred to be abandoned.

The transcript keeps clip boundaries inside an atomic accepted replacement visible: interior start badges map to its leading edge and interior end brackets to its trailing edge, each in source order. Source clip ranges are unchanged. Disabling, undoing and redoing the replacement rebuilds those markers from the same source IDs.

Remote reconciliation starts in a background task after settings load, never in the import or quit critical path. It is cancelled on quit and follows persisted retry backoff, including withdrawal deletes. With the beta off and no consent records or obligations, it does not start provider or Keychain work. Existing cleanup obligations can finish in the background even while the beta is off; turning the beta off does not abandon a deletion.

Before Record or any paid enrollment step, the same own-voice predicate requires an available local speaker check, a finite calibrated threshold and a calibrated language (English in 0.1.0). Unavailable checks refuse with `speakerUnavailable` before Scribe receives audio. The model's verified files are rechecked at the recording and paid-action boundaries.

On macOS, production speaker-check construction has a private initializer and one factory. The factory takes the verified ONNX model handle and catalogue entry, checks the entry against the trusted shipped catalogue, revalidates model identity and files, and derives the language-bound threshold itself. No Release initializer exposes a numeric threshold or arbitrary embedder, including inside the Media module. Unavailable checks are a non-authorizing singleton; fake embedder injection exists only in DEBUG Testing SPI. Release boundary checks include same-module negative compilation against the production declaration.

Creation proceeds `intent` → `dispatched` → `created` → `saved`, then removes the journal. `dispatched` is flushed immediately before the POST, after key and speaker/consent checks. A restart from an undispatched intent with a C7 verified-enrollment journal removes the unsent operation intent and offers **Create again** without a provider call. Legacy intents without that journal remove the statement and unsent draft. An uncertain dispatch also removes the statement and unresolved draft at once, retaining only the recovery metadata needed to list owned voices by the original label; it never repeats the create POST. Listings use persisted exponential backoff from 30 seconds to one hour. The 24-hour deadline only bounds creation blocking: after it, an operation no longer blocks a new creation, regardless of listing outcome. Cleanup remains open after a failed listing, with a future retry and Settings copy “Checking your ElevenLabs account for an unfinished voice…” plus Retry. Only a successful empty listing after the deadline marks the operation `abandoned` and stops retrying. A late match is withdrawn, including after the blocking deadline.

Creation can instead move to `withdrawing` → `withdrawn`; the journal is removed only after the local statement and any known remote voice are gone. A known creation with valid consent can finish a failed local save without another create request. The Voice job also offers **Remove This Voice**, which durably requests withdrawal before removing the statement. Settings lists every unfinished operation with its plain state and Retry, including the unfinished-account check described above. Only live `dispatched` and `created` operations before the 24-hour deadline block a new creation; withdrawing and abandoned operations do not. One reconciler runs at launch, when Voice Lab opens and when a persisted retry becomes due. The store actor writes and claims a live creation intent in one call, before another task can observe it. The creator releases the claim on every outcome, including local cleanup failures; operation claims prevent concurrent reconciliation and dispatch of the same operation.

### 6.9 Use-time guard

Mac Make Takes pins the observed creator key and region through discovery, quote preparation, approval, synthesis and QA transcription dispatch. Changing the credential refuses the existing approval before sending. A legacy record with no historical creator remains usable only when its recorded region and owned-voice discovery match; the run pins the account actually observed without inventing historical creator evidence.

Before generating anything with the clone for a project, run the guard:

- **Patch mode:** embed the transcript words' own audio nearest the patch, from the original source:
  - Only word spans (`kind == word`) count, and each word gives at most its 2 s nearest the patch.
  - The spans are joined in source order, up to 10 s, with no silence, room tone or noise between them.
  - The selection widens outward word by word from the patch.
  - Where the transcript labels speakers, only the patch speaker's words count: first that speaker's turn around the patch, then their other turns by distance. Another speaker's words are never taken.
  - A transcript with no timed words gives the patch's own 10 s of source, centred on it.
- **Voice changer:** embed the first 30 s of speech in the range.

The embedding runs the same VAD, features and 3 s windows as the enrollment statement's. The speech passes when its cosine is ≥ τ against the record's own embedding, or against one of the record's usable learned references (below), at the same τ. Otherwise block with "This doesn't sound like the voice owner. Voice Lab is only for your own videos." The default build has no override.

**Learned references ("let a video teach your voice", [ADR-R41](../adr/R41-voice-references-from-your-videos.md), Mac since 2026-11-05).** The statement is often recorded on another microphone than the videos, so the creator's own car or street speech can fall below τ against it.
- **What is stored.** The consent record's `speaker.references` (additive, absent until the first): each has the guard embedding (base64 Float32, as `speaker.embedding`), the source project's media `contentKey`, `addedAt`, its cosine against the record's own embedding (`statementScore`) and the speaker `model`. No audio, no path, no transcript text.
- **One hop.** A reference is learned only from speech that passes against the record's own embedding at τ, and it is never checked against another reference. At use, a reference counts only when its model is the record's model and its own cosine against the record's embedding, recomputed from the two stored embeddings, is still ≥ τ. A stored score alone is never trusted.
- **Bound.** One reference per project `contentKey`, the better-scoring kept. At most 16 per voice; over that, the reference closest to another one (highest cosine to any other) goes first, then the lower score, so the set stays diverse. Learning with another speaker model drops every reference of the old model.
- **When Rewrite prices.** Get Price (and the same step inside ✦ Make it postable and ✦ Claude does it all) runs the guard first, on this Mac and free, for every phrase, before any quote:
  1. the phrases that pass against the record's own embedding teach this project's reference (the best-scoring one);
  2. the remaining phrases are checked against the record's embedding and every usable reference;
  3. what still fails is settled as blocked (design.md R2 "Not your voice here"), so no quote, price or approval ever covers it.

  A check that can't run there (no model, another language) leaves the decision to the run's own guard at dispatch, as before.
- **Learn from my videos.** Settings › Voices, and automatically after a project is transcribed: each recent project and each `.voxclip` at the top of the export folder is read on this Mac; up to six stretches of its transcribed speech (each the words nearest an evenly spaced word, in that word's speaker's turns only, 6–10 s) are embedded; the best one that passes against the record's embedding becomes that project's reference. Media labelled AI modified never teaches. Nothing is sent anywhere.
- **Speaker turns.** ADR-R40 still applies: each phrase is judged on its own speaker's words. A guest's phrase needs its own match, and a reference learned from the creator never makes it pass.
- **Forget learned references** (Settings › Voices) removes them all; the guard then judges against the record's own embedding only. A record's `withoutReferences` is what an approved run is bound to, so learning or forgetting never invalidates a priced run; the guard reads the references when it judges a phrase, and its cache keys include them.

Too little speech to embed blocks the same way, with "There isn't enough speech near this phrase to check that it's your voice." Either block happens before anything is sent. It settles the phrase for the Rewrite: the run's other phrases go on, and nothing prices that phrase again (design.md R2 "Not your voice here").

The result is cached per (project `contentKey`, the guard's speech, `recordId`, the learned references). The same phrase is not embedded twice, but a pass on one phrase never covers another, so a guest's phrase in the creator's video stays blocked ([ADR-R40](../adr/R40-guard-hears-the-patch-speech.md)).

**Windows (2026-11-06).** `VoiceLabGuardSpeech` (Core) selects the same word spans, and `VoiceLabTakeRun.PrepareAsync` embeds them (`GuardSpeech`); `RewriteSource` decodes them with the window's regions. A guard refusal before anything is sent ends the run `VoiceLabTakeRunEnd.Blocked`, and the batch goes on. The phrase is settled for the Rewrite: its change ordinals are remembered, so a later plan of the same Rewrite blocks it before pricing. Learned references (ADR-R41) are in the Windows Core since 2026-11-06: `VoiceConsentSpeaker.References` validated as on Mac, `VoiceSpeakerReferences` (both Cores replay `voice-references-cases.json`), `ValidateUse` comparing records without references, the tombstone dropping them, `VoiceConsentStore.LearnReference`/`ForgetReferences`, `VoiceUseGuard` matching through usable references with the references in its cache key, and `VoiceUseGuard.ScreenAsync`, the free screen. Since parity 3 the App calls the screen at Get Price (`RewriteSession.ScreenWindowsAsync`, through `IVoiceLabTakeRunner.ScreenGuardAsync` with each phrase's `GuardSpeech`), after the per-phrase quotes and before any price shows; a blocked phrase is settled first. Media `VoiceReferenceLearner` is Learn from my videos (the ADR-R41 projects, one hop, labelled or other-language media skipped), Settings › Voices shows "Learned from {n} of your videos" with Learn from my videos and Forget learned references, and a newly transcribed project is learned from. All of it stays inert while `VoiceSpeakerCheck.WindowsNativeParityVerified` is false: the App builds no available speaker check, so `VoiceSpeakerProbe.From` gives none, the screen returns every phrase unchecked, Learn is not offered and nothing is learned.

### 6.10 Deletion

[Delete voice] runs:

1. Verify the current key fingerprint and region against the creator binding, then `DELETE {base}/v1/voices/{voice_id}` → `{"status":"ok"}`. A 404 counts as deleted only after that match.
2. Delete the local statement audio.
3. Set `status: "deleted"` and `deletedAt`, keeping the record and its hashes as the audit trail. The learned `speaker.references` are removed with it: a deleted record holds none, and withdrawal and Remove from VoxClip only end the same way (ADR-R41).

The same operation journal records `intent` → `remoteDeleted` → `audioRemoved` → `tombstoned`, then is removed. The reconciler enumerates `voice-ops/` independently of consent records, so a missing `record.json` cannot strand deletion or its local audio. Each boundary is independently resumable; repeating a DELETE after an uncertain response is safe because a creator-matched 404 is success. Withdrawal of a creation uses its existing journal, not a second deletion journal. Existing rendered assets are never deleted by this recovery.

On a creator mismatch, refuse with: "This voice was created with a different ElevenLabs key or region. Use that key to delete it, or remove it from VoxClip only; the voice may stay in that ElevenLabs account." **Remove from VoxClip only** makes no remote request and writes a non-authorizing tombstone with `remoteStateUnknown: true`.

If an uncertain creation's unresolved draft was discarded and the remote voice appears later, deletion writes the journal's minimal audit to `<data>/VoiceLab/consent/<recordId>/audit.json`, adding the remote ID and deletion timestamp before removing the operation. It does not fabricate a full consent record or retain its statement text, name or embedding. This private, non-authorizing tombstone survives startup cleanup and keeps the original hashes and timestamps. Existing full consent records are still tombstoned as above. Journals from older versions whose draft and audit were already lost can finish remote cleanup but cannot reconstruct missing historical hashes.

Projects with segments that used the voice keep their rendered assets, which stay playable and labelled. They cannot generate new takes with the voice.

### 6.11 Which voices appear

Only voices with an active VoxClip consent record appear as "My voice". Other cloned or professional voices in the user's ElevenLabs account are never offered for re-voicing or voice changing.

A Professional Voice Clone path, where ElevenLabs runs its own voice-captcha verification, is a later upgrade and not part of the M3 beta.

### 6.12 Rebuild from my videos (Mac since 2026-11-06, ADR-R44)

Settings › Voices offers **Rebuild from my videos** on each active `/2` (attested project) voice. It makes a new instant clone from the owner's clearest speech across their projects, so a voice first made from one noisy clip can be remade from more and better speech. It uses the existing attested creation (§6.1.1, §6.7, §6.8); there is no new consent route. The decision and its measurement are in [ADR-R44](../adr/R44-rebuild-from-your-videos-and-tone-match.md).

1. **Find (free, on this Mac).** The projects are those of ADR-R41's learning: recent projects and the export folder, never Desktop or Documents. A project is skipped when its media is missing, it is untranscribed or in another language than the record, or its media is labelled AI modified. For each video, §6.5.1 runs on the project's own items with `TRAIN_MIN_SNR`. Its six cleanest qualifying spans (SNR descending, then start) are cut as in §6.5 (a) and embedded with the record's speaker model. A span's score is the lowest of its whole cosine and its part cosines (§6.6 "Project span parts") against the **record's own embedding**.
2. **Pick** (`VoiceRebuild.pick`, pure Core):
   - **One hop.** A span counts only with a score ≥ τ against the record's own embedding. It is never checked against, or admitted through, a learned reference (ADR-R41).
   - **Clean.** `snrDb ≥ TRAIN_MIN_SNR` and 5–30 s.
   - **Each video once first.** The cleanest span of each video (SNR, then score, then the earlier start), with the videos ordered by that span's score.
   - **Then the most different.** Each further span is the one whose highest cosine to the spans already chosen is lowest. Ties go to SNR, score, video, then start.
   - **Limits.** Picking stops at 24 files or `TRAIN_TOTAL_MAX`. A span that would pass 120 s is skipped, and a later, shorter one may still fit. ElevenLabs recommends 1–2 minutes (§6.5 step 3).
3. **The statement stays the same.** The voice's stored `reference.wav` (the first sample of its creation, whose embedding is the record's) is sent first and counts toward both limits. The new record's embedding is therefore the old one, so the one-hop bound does not move.
4. **Too little.** Below `TRAIN_TOTAL_MIN` nothing is offered. The row says how much clean speech was found, how many stretches were too noisy, and the next step: "Only {n} of clean speech that's clearly yours in {v} videos, and {k} stretches were too noisy to train a voice. A rebuild needs 30 s. Transcribe a video recorded somewhere quiet, then try again."
5. **Show, then ask.** Before any click is paid, the row reads "Rebuild with {amount} from {v} videos and your consent clip", with ▶ for the first three pieces. The three §6.1.1 attestations are inline. Ticking them drafts the plan (`prepareProjectPlan`, free). **Rebuild · {price}** is the only paid click. It runs `execute` through the journal, with the record's name and its own provider consent, bound to the same account.
6. **Keep what was learned.** After creation each old `speaker.references` entry is re-learned into the new record with `VoiceSpeakerReferences.learning`, so it is one hop from the new embedding. A reference that no longer passes is dropped.
7. **Switch, then remove.** The old voice is untouched until the user acts. **Use the new voice for Rewrite** writes the setting `voiceLab.rewriteVoice` (a consent record id), which Rewrite's voice choice starts with. **Remove the old voice** asks inline ([Keep it] [Remove old voice]) and then runs the existing deletion (§6.10). Existing takes stay playable and labelled.

**Windows (2026-11-06).** The same flow: Core `VoiceRebuild` (both Cores replay `voice-rebuild-cases.json`) and `VoiceConsentStore.CarryReferences`; Media `VoiceRebuildFinder` (the kept `reference.wav` first, then §6.5.1 spans scored one hop by their lowest part); the App's Settings › Voices rows (found speech with ▶, the three attestations inline, **Rebuild · {price}** as the only paid click through `PrepareProjectPlanAsync` → `ExecuteAsync`, then **Use the new voice for Rewrite** and **Remove the old voice** with its inline confirmation), and Rewrite starting with `voiceLab.rewriteVoice` when that voice is listed. It is inert while `VoiceSpeakerCheck.WindowsNativeParityVerified` is false: no speaker check means the row is not offered, a find refuses before reading any media, and the shipping enrollment refuses the plan (`SpeakerUnavailable`) before any provider access.

### 6.13 A matching voice for each video (Mac since 2026-11-06, ADR-R45)

A clone made from many recordings sounds like none of them: the user's scores about 0.54 against the speech beside its takes, while that speech scores 0.81–0.90 against the consent recording. So each video can get its own voice, made from that video's own owner-verified speech and used for every Rewrite take of that video. The consent voice (the **anchor**, an attested `/2` voice) stays as the fallback, and the previous video's voice is removed. The decision and its measurement are in [ADR-R45](../adr/R45-a-matching-voice-for-each-video.md).

1. **The answer.** The setting `voiceLab.matchEachVideo` has no default. Unset, the first Rewrite, ✦ Make it postable or ✦ Claude does it all run on a video asks once, inline in the Rewrite panel (design.md R2 "A matching voice for this video"): **Match this video · {price}** (the catalogue's `createClone` price, "free" today; with no catalogue row the card says so and shows no price) or **Use {anchor}**. The answer is remembered; Settings › Voices shows it and can change it (match, the anchor, or ask again). Claude mode never answers it and only reads it.
2. **Per video, not per clip.** Clips of one video share its microphone, room and noise, and a 20–45 s clip is too little speech. The voice belongs to the project's media `contentKey`. It is stored in app data, `<data>/VoiceLab/per-video.json` (`voxclip-voice-per-video/1`: each video's voice, its anchor's id and consent clip's SHA-256, the title, the video's own seconds and whether noise was removed; the removals still owed; the videos told they keep the anchor; the take-match diagnostics). It is never stored in the project file.
3. **Find (free, on this Mac).** `VoiceRebuildFinder` with `Rules.perVideo` reads this project's source only. It takes §6.5.1's pieces (5–30 s, one speaker's run, ended by any event such as music), adds those §6.5.1 rejected only as `lowSnr` down to **8 dB** (`VoicePerVideo.minimumSnrDb`), and embeds up to 24 of the cleanest. Each must pass **one hop** against the anchor's own embedding by its lowest part score (§6.6, ADR-R41). The floor is for cleanliness only, never identity. `VoiceRebuild.pick` then picks within the client's limits (24 files, 120 s), with the anchor's consent clip counted.
4. **Too little.** The video's own speech must reach **30 s** (`VoicePerVideo.minimumVideoMs`) without the consent clip. Below that, nothing is sent, the takes use the anchor, and the panel says so once: "This video has only {n} of your own clear speech, so takes use {anchor}. A matching voice needs 30 s." The video is remembered, so later runs don't say it again.
5. **Make (one creation).** With the answer "match", the video's voice is made before Rewrite's first price in that video. The opt-in click is the approval for this and later videos. The anchor's consent clip is the first file, so the new record's embedding is the anchor's own. The record carries the anchor's attestations and creator binding, through the existing attested creation (§6.1.1, §6.7, §6.8: the quote, the journal, the creator check). It is named "{anchor} · {video title} (VoxClip)", within §6.7's 60 scalars. `remove_background_noise` is `true` when a piece is under 20 dB. The tone match and room tone at render (§8.7) put the room back. Learned references are carried over through `carryReferences`, re-checked one hop. The length calibration (§8.2.2) is seeded from the anchor's, and the voice's own takes then take over.
6. **Use.** Every Rewrite take in that video uses its voice, every clip included. Another video starts with the anchor, never with a previous video's voice. The guard (§6.9) and references work as before. A run that already has paid takes keeps its voice.
   - **Paid whole-clip work keeps it too** (2026-11-21). Match this video, the video-voice card and the per-video voice cleanup never switch or remove the voice under a whole clip's paid voice or lip sync (`RewriteSession.holdsPaidVoice`). A whole clip running with nothing paid yet still lets its own run choose the video's voice first. The manual voice picker and `generation.chooseVoice` lock over any paid work too, except a whole clip restored after a relaunch whose voice isn't chosen (§3.5 item 10).
   - **Rewrite's first voice** (2026-11-21, Mac and Windows). `initialVoice(voices, preferred, anchor, otherVideos)` chooses among the listed voices that are not another video's: the preferred voice (this video's own), else the anchor, else the first listed voice. With none it is nil, and the panel's existing "choose a voice" state shows. Before, the fallback was the first listed voice even when it was another video's own.
     - Other videos' voices are the per-video book's videos and pending removals, minus this video's own voice.
     - Voice Lab assigns its records before the per-video book loads. When the book loads, the first choice is made again, but only while it is still the automatic choice and no take is paid or running. Mac: observation of `voicePreference`, skipped while `keepsVoice` (`keepsChosenVoice`: `hasPaidTakes || holdsPaidVoice`, unless a restored whole clip waits for its own voice), once rows exist, and while generating or accepting. Windows: `VideoVoiceLabChanged` calls `RefreshInitialVoiceAsync`, guarded by `!HasPaidTakes`, not running and not accepting.
7. **Remove the previous one.** After the new voice is saved, each previous video's voice is deleted through §6.10 (creator binding, journal, tombstone). The anchor is never deleted. A voice whose project still holds paid takes nobody used or discarded waits until they are ("The voice for {title} is removed once its unused takes are used or discarded."). Takes already rendered into a project never keep it: they stay playable and labelled. A failed deletion stays owed. Settings › Voices shows "Couldn't remove the voice for {title} yet. VoxClip retries in the background." with **Retry now**, and VoxClip retries in the background, backing off from 30 s to an hour.
8. **Did matching help.** After the first take with a video's voice, its speaker cosine against the original speech beside it (the guard's speech) is measured on this Mac and kept for that video. The anchor's takes in the video are pooled the same way. Settings › Voices lists them ("{title}: its own voice 0.81 · siim 0.54"), and the log carries the numbers. Nothing is sent.
9. **The anchor's baseline** (Mac since 2026-11-06). So the first take with a video's voice has something to compare with, the anchor's takes already accepted into the owner's projects are scored the same way, on this Mac and read only.
   - **Sources.** The projects Learn from my videos reads (§6.9: the recent list, then `.voxclip` files at the top of the export folder). A take counts when it is an enabled text-to-speech segment whose `provenance.consentRecordId` is the anchor's. A recorded take, a voice-changed one, a take turned off and another voice's take don't.
   - **Bound.** At most 12 takes (`VoicePerVideo.maximumBaselineTakes`), newest first by `provenance.createdAt`, with one project open at a time: each project is read once to list its takes, then again only if it holds one of the newest 12. A take whose paid file or source media is missing, altered or unreadable is skipped silently, and so is a source labelled AI-modified. Nothing in a project, its media or the paid store is written: the paid file is read through §10.1's hash-checked private snapshot.
   - **Score.** The same as item 8 (`VoicePerVideoMatch`): the take's speech is the paid file mixed to mono through the segment's tone match from its first frame and cut to its trim, as Rewrite measured it. The original speech is the guard's for the segment's window (`VoiceLabGuardSpeech.forTake`, which a new take uses too, with its 10 s fallback). It uses the same speaker model. A take with under 3 s of voiced speech can't be embedded and is skipped, as in item 8. The baseline is the mean.
   - **When.** In the background, when Settings › Voices first shows the comparison (a video has its own voice or a take was measured) or after the first take with a video's own voice, whichever comes first. One measurement runs at a time.
   - **Stored.** The result is stored as the book's `anchorBaseline` (anchor id, speaker model id, score, number of takes, time). It is measured again when the anchor or the speaker model changes: the old one is dropped first.
   - **Shown.** In the comparison, "siim · 0.54 across 8 earlier takes". While it runs, the quiet line "Measuring siim's earlier takes…", with nothing to press. With none readable: "No earlier takes of siim on this Mac to compare with." The log carries the baseline and, once a video's voice has a score, both numbers (`per-video match compared … own=… anchor_baseline=… earlier_takes=…`).


**Windows (2026-11-06), Core, Media and App.** Core: `VoicePerVideo`, `VoicePerVideoBook` (`voxclip-voice-per-video/1`, the Mac's keys, sorted, absent optionals omitted) and `VoicePerVideoStore` (`<data>/VoiceLab/per-video.json`, 0700/0600, a damaged file reads empty); `voiceLab.matchEachVideo` validated as true, false or null. Media: `VoiceRebuildFinder.Rules.PerVideo` with §6.5.1's `lowSnr` pieces down to 8 dB, identity still one hop; `PrepareProjectPlanAsync(…, removeBackgroundNoise)`; `VoicePerVideoMatch`, the take-match score. App, twin of the Mac session and Rewrite: `VoiceLabSession.PerVideo` (the answer, the anchor, make through the attested creation with the anchor's attestations and its consent clip first, use, remove through the existing deletion with a 30 s to 1 h backoff, pending takes kept, the removal note, the seeded calibration, the match line), `RewriteSession.VideoVoice` (the card, `EnsureVideoVoiceAsync` at the start of Get Price, the take-match observer) and Settings › Voices "Each video". All of it is behind the closed speaker check: the App's speaker probe is null, so nothing is offered, found, made, used, removed, scored or paid for, and the shipping backend refuses finding and creating before any store, media or key is read. The real-speech check and real-window rows are owed to hosted Windows CI (apps/windows/CONTRACTS.md). **The anchor's baseline (item 9, 2026-11-07)**: `VoicePerVideo.AnchorTakes` (the same takes, newest first, at most 12), the book's `anchorBaseline` (the Mac's keys; a book without it still reads), `VoiceLabGuardSpeech.ForTake` with its 10 s fallback, Media `VoiceAnchorBaseline` (one project open at a time, paid files through the hash-checked snapshot, nothing written) and `VoiceLabSession.AnchorBaseline` (measured once per anchor and speaker model, dropped on a model change, the Settings line with "on this PC"). It is inert behind the same gate: there is no speaker model, so nothing is measured and no line shows.
---

## 7. Voice changer (speech-to-speech)

Mac conversion planning reads a bounded source-audio RMS envelope on the original source clock and omits the partial final 10 ms bucket. Regions without audio have zero planning energy, so an otherwise valid passage can be selected when the video's audio track starts later or ends earlier. This planning envelope never supplies provider audio: each upload still requires continuous decoded samples across its exact reviewed range and real overlap handles. Voice discovery does not require an unused subscription-read permission. Clone creation still checks its required paid plan.

### 7.1 Targets

- **My studio voice**: the user's own consented clone (§6.11). This turns a noisy or tired take into the clone. The §6.9 guard applies.
- **Stock voices**, for anonymity or characters: `GET {base}/v2/voices?category=premade&page_size=100`, plus `category=generated` voices with `is_owner == true` (voices the user designed).
- Voices with `category` of `cloned`, `professional` or `famous` are never offered unless they are the user's consented clone.

### 7.2 Scope and chunking

- The scope is a selection of words, or the whole take. The converted range runs from the selection's first word start minus 0.1 s to its last word end plus 0.1 s, clamped to the neighbouring gaps.
- The voice changer accepts at most 5 minutes of audio per request, and the uploaded file must be smaller than 50 MB, on every plan ([Voice changer guide](https://elevenlabs.io/docs/eleven-creative/playground/voice-changer)). Core's voice-changer upload cap is therefore 50,000,000 bytes, exclusive. It replaces the shared 16 MiB cap for this endpoint only; the other endpoints keep their own caps.
- A chunk holds at most `maxFrames = min(290 × sourceRate, floor((50,000,000 − 1 − 44) / 2))` source frames: 44 bytes of WAV header and 2 bytes per mono PCM16 frame. That is 290 s up to a source rate of 86.2 kHz, 283.4 s at 88.2 kHz and 260.4 s at 96 kHz. Split at the quietest 10 ms frame of the transcript pause (gap ≥ 0.4 s) nearest each `maxFrames − 10 s` mark (280 s at 48 kHz).
- One request at a time. All chunks use one random `seed` from 0 to 4294967295, stored with the segment.
- **Extraction from the take, both platforms.** Decode exactly the half-open source-grid range `[startSample, endSample)` at the native source rate, with an equal-weight mono downmix, no resampling, and mono PCM16 WAV output. `position` is the frame's timestamp in source seconds × rate, using the origin already used by preview and export: the AVFoundation asset timeline on macOS, and the container start time (DecodeSession's origin) on Windows. `tickSamples` is rate × that frame's own timestamp resolution: `rate / CMTime.timescale` on macOS, and `rate × streamTimeBase` on Windows, in binary64. The first decoded frame is placed at `round_half_up(position)`, never compared with the requested start. Only between decoded frames, `|position − previousEnd| < max(1, tickSamples)`, strictly, places a frame at `previousEnd`; otherwise use `round_half_up(position)`. Advance `previousEnd` by the full decoded sample count, including skipped overlap, so drift cannot accumulate past one tick. Refuse a gap inside the requested range with `rangeOutsideMedia`; skip overlap, including samples before the requested range or before source zero. Negative finite positions are allowed within the overflow guard; nonfinite or absurdly large positions are `unreadable`. A missing timestamp (an invalid presentation time on macOS) is `unreadable` before the first placed frame and sequential at `previousEnd` after it. Evaluate placement in binary64 in this order: `seconds = Double(value) × (Double(num) ÷ Double(den))`, `position = (seconds − origin) × Double(rate)`, and `tickSamples = Double(rate) × Double(num) ÷ Double(den)` left to right, followed by half-up `floor(position + 0.5)`; for CMTime, `num = 1`, `den = timescale` and `origin = 0.0`, while Windows uses DecodeSession's origin; half-sample ties are decided by that binary64 evaluation, not exact arithmetic. Sample-accurate containers (MP4, MOV and WAV at a sample-rate timescale) are exact. Coarse containers, such as the 1 ms of Matroska, WebM and FLV, anchor the first frame after a seek at its own timestamp, the same anchor DecodeSession and the rest of the Windows media pipeline use for preview, export and render; post-seek positions lie within one tick of sequential decoding. Gaps shorter than one container tick are undetectable. Shared production-placement vectors are in `shared/fixtures/voice-lab/continuity-cases.json`.

### 7.3 Request

```
POST {base}/v1/voice-changer/{voice_id}?output_format=pcm_24000
xi-api-key: <key>
Content-Type: multipart/form-data
  audio                    = <chunk as 16-bit WAV at the source rate, mono>; filename="audio.wav"
  model_id                 = eleven_multilingual_sts_v2     (or the GET /v1/models entry with can_do_voice_conversion that lists the language)
  voice_settings           = {"stability":0.5,"similarity_boost":0.75}
  seed                     = <seed>
  remove_background_noise  = true, or false when Clean audio is on
→ 200 raw 16-bit little-endian mono PCM at 24 kHz (output_format=pcm_24000); WAV, MP3 and other encoded or container replies are refused
```

The parts are framed as in §6.7.

- **Duration check per chunk.** As in §4.4, but with a cross-correlation search of ±300 ms. The docs do not promise that timing is preserved.
- **Language.** The voice changer lists 29 languages, and Estonian is not among them. For a language not in the model's `languages`, require a 10 s preview first: "ElevenLabs doesn't list {language} for the voice changer. Listen to a 10-second preview before converting."
- **Preview.** "Preview 10 s" converts the first 10 s of speech in the scope. The cost is shown on the button.
- **Result.** Transcript words keep their source times, and captions are unchanged. The segment is stored as `kind: "voiceChanger"` (§10.1).
- **Label.** AI MODIFIED for the whole converted range, and for the whole clip when §11.1 makes it persistent (a converted range covering at least 50% of the exported clip).

---

## 8. Re-voice a phrase (patch mode)

### 8.1 Entry points

All of these end in the Rewrite review (`doc/design.md` §6.3): tracked changes in the transcript and a checklist in the panel.

1. **Rewrite a scope.** The scope is the selected kept or suggested clip, or Full take. The scope bar's field supplies the instruction, or "Fix slips and repeats. Keep my words and my voice; change as little as possible." when it is empty. This is "Fix with AI" over the scope through `PatchRewriteService`:
   - `entries` are the scope's kept items, in source order. Each uses the ai.md §11.2 item format, with corrections applied, but unlike §11.2, which includes every item, cut items are left out.
   - Items an enabled replacement of the scope already re-voices (§8.4 replaced items) are left out too. Their cuts and corrections are dormant (§10.2) and no window may overlap them, so no edit to them could apply, and the model never edits words the video no longer has. Turning the replacement off brings its source words back into the next plan. Each line flags the items such a run precedes, back to the entry before (`revoicedBefore`), because no window may span the run (§8.4 step 6).
   - `ranges` come from `VoiceLabLengthBudget`, with each `formatTranscript` line as one replace hunk.
   - `ScopeRewritePlan` (`Domain/VoiceLab/`) builds the entries, lines and ranges for the scope (Swift `make`). It first reads the take, the source envelope when there is one, and the scope's render scope as `place` reads them. One it cannot read is invalid input for the whole plan, and so is a scope `VoiceLabOutputPlanner` does not render (§10.2), such as a clip boundary through a replacement.
   - A line's window runs from its first to its last word item in the scope's render scope (§8.4, with a clip's `clipTimes` head and tail), at the §8.9.1 rate: the stored candidates the caller passes for the voice, model and language key, or else the take's transcript with corrections applied. When `place` refuses that window, or the source envelope is missing, the line takes `fullTake` of its own items instead (advisory, first word start to last word end). A refusal that says the scope does not render as it stands (`invalidInput` naming a replacement, §8.4 step 6) is invalid input for the whole plan instead.
   - The model returns a line's whole text, echoing its event labels, and Core counts every letter of it (Validation below). So both bounds add the `VoiceLabTextLength` of the line's non-word entries, and keeping a label never pushes an edit out of range. A line with no word item gets that length, at least 1, on both bounds. Both bounds are capped at 5,000.
   - The request limits are unchanged (1 to 3,000 entries; 20,000 bytes). Above 3,000 entries the panel says "Rewrite works on up to 3,000 words at a time." with the entry count; within that but above 20,000 bytes it gives the too-much-text copy of `doc/design.md` §6.3.6 R1x, which names no count.
   - Each returned line edit becomes new text for that line. `ScopeRewriteDiff` (`Domain/VoiceLab/`) turns the edits into review hunks in transcript order (Swift `hunks(plan:proposal:)`). A line without an edit is unchanged. An edit for a line the plan does not have, or a second edit for one line, is invalid input.
     - **Echoed labels.** The model reads a line's events as their labels and unlabeled speech as `…`, and may return them. Core pairs the edit's tokens with the line as the model read it: the §8.2 steps 1–3 diff over the line's entry texts, every entry tokenised as a word. A non-word entry is echoed when each of its tokens pairs with an `equal` and no inserted token falls between them. Echoed tokens are dropped and never spoken. Each echoed entry splits the line into stretches: the items and new tokens between two echoed entries, or between one and the line's edge. A label the model left out or changed is not echoed. Its entry stays in its stretch, where a voice hunk across it absorbs it (§8.2 step 6), and a changed label's tokens are new words.
     - **Re-voiced runs.** A run of items an enabled replacement already re-voices is not in the plan, but no window may span it, so it splits its line into stretches too. The model never saw the run, so each new token joins the stretch of the source token the pairing walked last, or the first stretch before any. A change the model made on both sides of the run therefore becomes two changes beside it, never one hunk across it.
     - **Per line.** `VoiceLabWordDiff` runs on each stretch alone, against its items as the transcript holds them, corrections applied, so every DP stays within one line. An empty edit cuts the line's words; its events and unlabeled speech stay (§8.2 step 5).
     - **Across lines.** §8.2 step 6 then runs across stretches in transcript order: each stretch's first voice hunk may merge with the last voice hunk before it, by the same rule. The counts, times and barriers read the plan's items. An echoed entry is a barrier, and so is a re-voiced run between the two hunks, which would put the merged window over a replacement (§8.4 step 6). A cut item is not among the plan's items and never stops a merge, as within one line. An insertion's time is its stretch's anchor, and its barrier position is the item of the next word token in its stretch, or of the stretch's last word for an insertion at the stretch's end. An insertion into a stretch with no word item anchors at the start of the stretch's first item, else at the start of the echoed entry after it, else at the end of the one before it, and is never merged. A hunk's source token indices address the word tokens of all the plan's lines in order. They order the hunks, but they cannot say on which side of an event or an echoed label an insertion lies.
     - **Carried per hunk.** Each hunk carries the line labels and reasons of the edits it comes from, several after a merge across lines. It carries `checkThis` when one of its own new tokens is a token the rule below flags in its edit, with the edit's whole text giving each token's sentence start; a merged hunk carries it when one part does. A cut never carries it. An insertion has no source item, so it carries the ID of the plan item it follows instead (none before the plan's first item): it lies between that item and the plan's next one, at its anchor. Two insertions merged with nothing between keep the earlier one's anchor and item.
     - **Budget and header.** The §8.2 patch budget and header read these hunks after every merge, against the whole transcript, as they read a passage's (Swift `VoiceLabPatchBudget.evaluate(hunks:transcript:)` and `VoiceLabDiffSummary.make(hunks:meters:…)`).
     - The prompt file, schema, validation and `checkThis` below are unchanged.
2. **Rewrite a selection.** A word selection uses `VoiceRewriteService` (passage) with the field's instruction, as before.
3. **Type New Words…** on a selection. The user types the new words in the edit popover; an empty field means "delete" and becomes a cut. No AI is involved.
4. **Insert Words…** at a caret between two words. This is an insertion.

Several voice hunks may be included in one review. `VoiceLabWindowPlanner.placeAll` (§8.4) places them together. Takes for all of them run under one approval (§8.6), and **Use Takes** accepts them as one undo step (§8.12). Consent, the shared run lease and the request rules follow `ai.md` §4.7–§4.8.

**Fix with AI over a scope (item 1).** The user's LLM (`doc/spec/ai.md` connectors) proposes line edits for the instruction, for example "I said 2024; it's 2025".

Fix with AI has its own prompt file, `shared/prompts/patch-rewrite.json` (`promptVersion` 1), and its own schema name, `patch_edits`. It never reuses `tighten_edits` (`ai.md` §12.8). Its schema:

```json
{ "type": "object", "additionalProperties": false, "required": ["edits"],
  "properties": { "edits": { "type": "array", "items": {
    "type": "object", "additionalProperties": false, "required": ["line", "text", "reason"],
    "properties": { "line": { "type": "string" }, "text": { "type": "string" }, "reason": { "type": "string" } } } } } }
```

The transcript block uses the clip finder's line format (`ai.md` §11.3). The system prompt tells the model:
- every added word is spoken by an AI copy of the speaker's voice and labelled, so it must change as little as possible;
- deleting is preferred;
- keep the speaker's register;
- never add facts, numbers, names or claims that are not in the transcript or the instruction;
- keep each edited line inside its character range; deleting a whole line is allowed, with empty text;
- return an empty list when nothing should change.

Each line's character range comes from the length budget (§8.9.1), with the line's words treated as one replace hunk: the same `LENGTH_AIM_MIN` to `LENGTH_AIM_MAX` aim and the same `minChars` and `maxChars` formulas, plus the length of the event labels the line holds (item 1). The caller computes the ranges and Core takes them as given. The request states the range for every line.

**Request.** Each Core's `PatchRewriteService` (`Services/VoiceLab/`) has the shape of `VoiceRewriteService`: prepare a quote, approve it, then propose. A `PatchRewriteRequest` holds:
- `entries`: the in-scope transcript items `{index, text, start, end}` (`ai.md` §11.2). There are 1 to 3,000 of them, with indices of 0 or more in strictly increasing order, finite times with 0 ≤ `start` ≤ `end`, and text that is not empty after `jsTrim` (`editing.md` §4.5). Their text joined with spaces is at most 20,000 UTF-8 bytes.
- `ranges`: one `{line, minChars, maxChars}` for each line `formatTranscript` makes of the entries, in line order. `line` is that line's `[a-b]`, and 1 ≤ `minChars` ≤ `maxChars` ≤ 5,000.
- `instruction`: not empty after `jsTrim`, and at most 1,000 UTF-8 bytes.
- `language`: a tag of the form `[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*`.

Any other value fails with the service's invalid-input error (`VoiceLabError.invalidInput`, `VoiceLabErrorKind.InvalidInput`) before a quote or a send. The quote binds the entries with their times, the ranges, the instruction, the language, the connector, the model and the prompt file, so any change needs a new quote and approval. Both Cores bind the prompt file as the SHA-256 of its bytes after CRLF→LF: any edit to the file refuses an earlier quote, but a checkout's line endings do not. A declined approval or a used quote sends nothing.

The quote's estimate is `est()` (`ai.md` §11.5) of the whole rendered request, `system + cachedBlock + instruction`, in the unit `token`, with basis `unknown` and no price or credits. Both Cores check the request before they estimate it.

**Rendering.** All request text comes from the prompt file.
- `cachedBlock` is `transcriptBlock.prefix + rendered + transcriptBlock.suffix`, where `rendered` is `formatTranscript` of the entries (`ai.md` §11.3).
- `instruction` is `request.rangesLine`, then one `request.rangeLine` per line in line order, each on its own line, with `{line}` and with `{minChars}` and `{maxChars}` as decimal integers. A blank line follows, then `request.instructionLine` with `{instruction}`, the instruction after `jsTrim`.

For three lines it reads:

```text
Letters and digits allowed in the new text of each line, not counting spaces and punctuation:
[40-48] 27 to 31
[49-53] 17 to 21
[54-57] 12 to 15

Instruction: I said 2024; it's 2025.
```

The send is a `voiceRewrite` request (`ai.md` §2.1) with `xhigh` effort (`ai.md` §4.4.1), the schema `patch_edits` and the tag `patch-rewrite`, so, as for the passage rewrite, the connector makes one attempt, never resends it and names no fallback model (`ai.md` §12.8). Both suites send the 5 cases of `shared/fixtures/llm/patch-rewrite-requests.json` through `PatchRewriteService`, compare `system`, `cachedBlock` and `instruction` byte for byte, compare the quote's estimate with `expected.estimate`, and check the preflight of `ai.md` §12.8 with `expected.preflight`.

**Answer.** The answering model must be the quoted one, by the rule of `ai.md` §12.8, where a Claude Code alias accepts the model it names. A reply from any other model fails with the invalid-output error (`LLMError.invalidOutput`, `LlmErrorKind.InvalidOutput`). Then a truncated reply fails with the truncated error, and a refusal with the refused error (`LLMError.refused`, `LlmErrorKind.Refused`), which keeps the passage rewrite's copy: "The model declined to rewrite this recording."

**Strict JSON.** Both Cores read the reply by the strict JSON rule of `ai.md` §4.5, so a reply that one rejects the other rejects too, as a typed invalid-output error and never a crash.

**Validation.** The reply then passes the structural validation of `ai.md` §2.3.
- A reply with no JSON object, or with no `edits` array, fails with the invalid-output error.
- An item is malformed when it lacks a string `line`, `text` or `reason`, when its `text` or `reason` holds a control character (Cc) other than tab, or when its `text` is over 2,000 UTF-8 bytes. A malformed item is dropped and counted in `malformedItems`; it never fails the reply.
- Keys outside the schema are ignored.

Each remaining item is then checked in order:
- `line`, after `jsTrim`, must match an emitted `[a-b]`, compared as scalar sequences. Otherwise the item is dropped and counted in `unknownLines`.
- Duplicates are dropped. Only the first item for a line is kept, and each later one is counted in `duplicateLines`.
- Core counts each edit's letters and digits itself: `length` is the `VoiceLabTextLength` of `text`, and `inRange` says whether it lies in the line's range. An edit outside its line's range is kept and shown as it is, with the fit meter (§8.9.1).
- A `text` that is empty after `jsTrim` deletes the whole line. Such an edit has `isDeletion` true, `length` 0 and `inRange` true. A text of punctuation alone deletes nothing; its length is 0, so it is out of range.
- `checkThis` marks an edit that adds something found nowhere in the transcript or the instruction (the rules below). Such an edit gets a warning badge with the copy in `messages.checkThis`: "Check this: it adds something you didn't say."
- An empty `edits` list is a valid result: nothing needs to change.

The whole reply keeps the 20,000-byte rule: the kept edits' `text` values may hold at most 20,000 UTF-8 bytes together. A reply with more fails with the invalid-output error.

The `checkThis` rules:
- Texts are compared after NFC. The sources are the entry texts and the instruction.
- A *digit run* is a maximal run of Nd scalars. An edit adds one when its text holds a run that no source holds: `2025` is new next to `2024`, and so is `٢٠٢٥` next to `2025`.
- Tokens come from `splitWords` (`editing.md` §4.5). A token's *key* is its text without the scalars that are not letters (L*) or numbers (N*). This is `normalizeForMatch` (`editing.md` §4.7) without its lowercase step, so case counts. A token *appears* when some source token has the same key. Keys and digit runs compare as scalar sequences, never by canonical equivalence: a key that keeps two conjoining jamo differs from the precomposed Hangul syllable they spell.
- A token is a *URL* when it contains `://`, or when it starts with `www.` in any ASCII case once its leading scalars that are not letters or numbers are skipped.
- A token is *capitalised* when its first letter is Lu or Lt. It is *at a sentence start* when it is the edit's first token, or when the token before it ends a sentence by the `ai.md` §11.3 rule (`.`, `!`, `?`, `。`, `！` or `？`, followed only by `"`, `'`, `”`, `’` or `)`).
- `checkThis` is set when the edit adds a digit run, or holds a URL or a capitalised token not at a sentence start that does not appear.

These rules are a heuristic. They can badge an edit that adds no fact, for example a word capitalised after a colon that the transcript has in lower case, and they miss a new fact written in lower case. The badge only asks the user to look; it blocks nothing.

`PatchRewriteProposal` lists the edits in arrival order. Each edit carries `line`, `text` exactly as returned, `reason`, `length`, `inRange`, `checkThis` and `isDeletion`. The proposal also carries `unknownLines`, `duplicateLines`, `malformedItems`, the badge copy, and `model`, the model that answered. It is review data only: it changes no project and starts no generation.

There is no automatic retry (S15). Asking again, including Shorter or Longer, is a new send with its own quote and approval. Both suites replay the 72 cases of `shared/fixtures/voice-lab/patch-rewrite-cases.json`, written by `tools/fixtures/voice-lab/generate_patch_rewrite.py` from canned replies. 35 of them also go through `VoiceRewriteService`, so both services read the same replies alike.

Every path ends in the word diff (§8.2).

### 8.2 Word diff (LCS)

For each edited line, or each selected range plus its new text:

1. **Tokenise** both sides on whitespace (`editing.md` §4.5). Only source items of kind `word` are tokenised; retain events and unlabeled speech in source order for merge barriers and explicit absorption. Each source token retains its item ID and timing, even when one item holds several tokens. Display keeps the surface forms. Refuse more than 2,000 tokens on either side with a typed `tokenLimit` error naming the side, count and limit, before allocating the DP.
2. **Normalise** for comparison with `normalizeForMatch` (`editing.md` §4.7).
3. **LCS.** Run a longest common subsequence over the normalised arrays with the O(n·m) suffix DP. Walk forward from `(0, 0)`: a match emits `equal` and advances both sides; otherwise delete when the new side is exhausted or `L[i+1,j] >= L[i,j+1]`, and insert otherwise. Thus equal-length alternatives choose deletion. Stably partition every maximal non-`equal` run into its deletes followed by its inserts, retaining source order and new-text order within each group. "Ties prefer `delete` before `insert`" is also an output-order property: **every delete precedes every insert within a replace region**, including regions where the DP first encountered an insertion. Emit `equal`, `delete` and `insert` operations with both surface tokens on an equal, only the source token on a delete and only the new token on an insert. Comparison runs through NFC before `normalizeForMatch`; surface differences are ordinal, including a decomposed spelling of the same NFC text.
4. **Whole-item hunks.** Form regions from adjacent `delete`/`insert` runs and surface-only changes. Before classification, widen each region to whole source items: any deleted/replaced token, surface correction, or insertion between an item's tokens includes the entire item. Include its kept new-side surface tokens in their original positions on both sides of the edit. Merge widened regions that share an item or touch. Insertions between items remain insert-only hunks with their anchor. Raw LCS operations stay token-level.
5. **Classify** each hunk:
   - **cut**: every source token is deleted and nothing is inserted. Its whole word items join `edits.cutWordIds`. No AI.
   - **textOnly**: the whole region's normalised token arrays are equal but the surface differs (case or punctuation). Its `correctedTexts` supplies one full corrected text per source word item in source-ID order, joining that item's new surface tokens positionally with single spaces. It becomes `edits.corrections`. No AI.
   - **voice**: anything else. It needs TTS; a partial deletion such as a timed item `hello world` becoming `hello` re-voices the whole item with its kept words.
6. **Merge voice hunks** separated only by `equal` operations when there are at most 2 equal source `word` items (not tokens), **or** at most 0.35 s of source time between the hunks. The time is the later hunk's first source word start minus the earlier hunk's last source word end, not the duration of the intervening equal words. An insert-only hunk uses its anchor: the next source token's start, or the final source token's end for an end insertion, or 0 for an empty source. Use binary64 subtraction and an inclusive `<= 0.35` comparison, without an epsilon. Merge transitively in source order. A cut between voice hunks prevents merging. The intervening equal words become bridge words and are re-voiced: their new-side surface tokens join the patch text in order, and their IDs join both the hunk's covered source IDs and its distinct bridge IDs. A text-only correction among these equal words is absorbed, with its new surface retained, not returned as a second overlapping hunk. Never merge across an `event` or `unlabeledSpeech` item between the hunks, regardless of word count or time; insert-only hunks use their anchor position in source order. A single user-edit voice hunk whose own source words straddle non-word items keeps its shape and reports their IDs, strictly between its first and last source word, in `absorbedItemIds`. Accepting it replaces those items with the new voice (§8.4 step 4); the App shows each absorbed item as removed in the read-only diff line. Cuts and textOnly corrections affect only their word IDs and never non-word items.
7. **Display.** The review shows each hunk as a tracked change in the transcript (`doc/design.md` §6.3.5): its removed words, its new words, its re-voiced bridge words, and the events or unlabeled speech it absorbs (`absorbedItemIds`), each marked as such. It also shows one checklist row per hunk. A cut-only or text-only review applies with **Apply {c} Changes**: one undo step, no AI. Voice hunks need an active voice; without one, the panel offers **Make Your Voice**.
8. **Header.** A live summary. The clip-first panel words it by `doc/design.md` §6.3.6 R2 (the sub-line and the meta line). `VoiceLabDiffSummary` returns the distinct cut word count, merged voice-hunk count, sum of the per-hunk duration estimates and TTS cost estimate, plus the passage panel's copy, "3 cuts · 2 re-voiced phrases (4.1 s of AI voice) · ≈ $0.02" (singular `cut` and `re-voiced phrase` for 1), which goes when design.md §6.3 replaces that panel. The estimate is summed once per hunk, not once per candidate. Inject `VoiceLabPricing`'s catalog, selected model, candidate count and optional credit multiplier; price the total Unicode scalars of each complete patch text, including spaces, punctuation and bridges, with no separator charged between separate hunks. This is billing length, not `VoiceLabTextLength`. The cost uses the existing pricing and presentation rules (§3.2); omit the amount when the catalog is absent or its price is unknown, and return nil cost when there are no voice hunks. Nothing is sent. Each voice hunk also shows the fit meter (§8.9.1). Supply an optional complete patch text for each voice hunk in order: left window bridge + new words + right window bridge (§8.4 step 4). Price only when every hunk has complete text. Any missing text (including no placed window or a refused window) returns nil cost and omits the amount suffix; never fall back to hunk tokens. A supplied text count different from the voice-hunk count is typed `invalidInput`.

**Patch budget.** Re-voicing is for small fixes. Count the new-side tokens of **every voice hunk after merging, including the bridge words**, because all of them will be spoken by the AI voice. Let `wordItems` be the number of items of kind `word` in the whole transcript, not the selection; events and unlabeled speech never enlarge that denominator. The budget is exceeded exactly when `count × 100 > 15 × wordItems` or `count > 60`, using integer arithmetic. Both boundaries are inclusive for acceptance: exactly 15% and exactly 60 tokens pass. `VoiceLabPatchBudget` returns the typed flag `allowed` or `reRecordInstead`, counts and optional copy. The clip-first panel shows the advisory over-budget callout of `doc/design.md` §6.3.6 R2 from these counts; it never blocks Make Takes. The optional copy is the passage panel's "That's a lot to re-voice. Re-record these sentences instead.", which goes when design.md §6.3 replaces that panel. Cuts and text-only corrections remain available.

On Mac's clip-first panel the budget is **advisory, not blocking** (lead decision, 2026-11-04). Over it, `doc/design.md` §6.3.6 R2 shows the callout "These changes re-voice {v} words, a lot for a {n}-word {clip | video}. Long stretches in your voice can sound stitched." as a note, and Rewrite goes on exactly as if the phrases were in the budget (Get Price, Make Your Voice or Make Takes; amended 2026-11-04, §8.2.2). The next steps (§8.2.1) wait under "Choose yourself…": **Change fewer words** (an AI re-ask), the AI's suggestions, and **Keep text fixes only** while free changes wait. Paid approval, disclosure and AI MODIFIED rules are unchanged. The Mac passage panel still refuses over the budget. The Windows panel (2026-11-04) no longer refuses: over the budget it shows the same callout as a card with [Re-voice all {v}], Change fewer words, Keep text fixes only and the AI's suggestions, and takes wait for [Re-voice all {v}], as the brief for the Windows twin asked; Mac has since dropped that click.

#### 8.2.1 Next steps for stuck phrases

Rewrite never dead-ends (Mac, 2026-11-04). Every stuck state of the Rewrite panel shows a row of chips (`doc/design.md` §6.3.6 R2 "Next steps"): over the voice budget; a phrase that still does not fit after the automatic rounds; a phrase whose takes all failed the checks; a refused surrounding sentence; a failed Rewrite reply; and a stale reply. **Built-in** chips run existing actions only: Keep original words (for a takes-plan phrase: no take of it is used and every take stays), Price it anyway, Voice just the changed words, Leave out this change, Use surrounding sentence, Try another, Keep text fixes only, Back to the changes, Ask again. A step that cannot act is not shown. The stuck area ends with exactly one free-text field, scoped to every stuck phrase; a chip acting on one of several phrases or changes names it. Since §8.2.2 these are the fallback: while automatic fixes run they wait under "Choose yourself…". **AI** chips, marked ✦, come from the reply.

- **Reply field.** `voice-rewrite.json` and `patch-rewrite.json` (`promptVersion` 3) add the optional `nextActions: [{label, instruction, ordinals?}]`. The prompt asks for them only when the feedback names a blocked phrase (fit, budget, a failed take). The canonical schema keeps the field and `ordinals` optional; Mac HTTP strict shaping makes both required, so an empty array is allowed. Core `RewriteNextAction.parse` keeps at most 4 valid entries in reply order. It drops an entry with an empty label, more than 6 words or 80 bytes, a control character or a link; an empty instruction, more than 1,000 bytes, a link or a control character other than a line break; an ordinal that is not a whole number from 1 to 999; or a label repeated case-insensitively. Ordinals are sorted and deduplicated; empty means the phrases blocked when the chip is clicked. The app drops ordinals the proposal does not hold. Labels are display text only; the instruction is what is sent.
- **Re-ask.** An AI chip, **Change fewer words** and "Tell the AI what to do instead…" re-ask in the same session. The session's Rewrite request (same instruction, connector and model) goes again with `feedback` rendered from `shared/prompts/rewrite-next-actions.json`: the step's instruction, then one line per asked phrase with its ordinal, why it is blocked (`reasons`), and its original and proposed words. Placeholders are filled in one pass, so user and AI words are never read as placeholders. The usual consent route applies to each re-ask: the privacy consent, then the inline cost row on a key.
- **Freezing.** Only the asked phrases can change (`RewriteScopedReply.assign`). Spans are the hunks' half-open source-token ranges over the same source. An asked phrase takes the reply's one hunk that overlaps it, or that is an insertion inside or at its edge. A reply that leaves it as recorded keeps the original words: the change is left out. A reply hunk that also reaches another change, or two hunks for one phrase, leave the phrase as it was. Every other change, its review, edit, quote and take stays as it is. A reply that lands nothing is not used.
- **Running and Stop.** While a re-ask runs, the panel reads "Asking {AI}: “{label}”" with Stop; the list waits, and takes cannot start. Stop sends nothing more and changes nothing; its chip can Ask again. A reply that arrives after an edit, a connector change or Stop is not used ("… changed while {AI} answered, so its reply was not used. Nothing changed."). A chip that would discard paid takes uses the existing inline Discard Changes / Keep Working confirmation first.
- **A refused takes plan.** `ClipTakePlan.preparePlan` no longer refuses over the budget. A placement refusal carries the refused hunk's index; a collision reads "Phrase {n} is too close to phrase {m} to voice separately." with [Keep original words for {n}], [Keep text fixes only] while free changes wait, ✦ [Merge with phrase {m}] (a re-ask of both phrases with `mergeInstruction`, the `collision` reason) and the field. A forced "voice as one phrase" chip is not offered: placement already merges whenever the joined phrase can be placed. A reply hunk that spans both asked phrases and no frozen change lands as one phrase (`absorbed`): the later change leaves the proposal and later changes move up a number. Other plan failures (stale, no duration choice, the spending limit, a spend that can't be checked, other geometry) each show at least one acting chip: Get a fresh price, Choose durations, Spending limit…, Use {k} Takes, Keep original words or Review Changes. While a plan is refused or unusable the footer names the blocker ("Phrase {n} needs a fix above.") and offers no price. A geometry refusal no longer stops the plan (MVP48, 2026-11-09): the review places each change without the rewrite's own cuts, so a change beside a cut the rewrite proposes can pass it and be refused only here. That change keeps its original words, one automatic note says so ("Change {n} keeps your original words: it can't be joined to the recording there."), and the other changes are priced again, one change per round. After Stop, or with paid takes, the chips above show as before; a collision still goes to the AI.
- **Failed or stale Rewrite.** R1x (a message error) and R3 show "Tell the AI what to do instead…", which sends the whole scope again with the open feedback block. A failed re-run offers **Back to the changes**, the proposal it replaced.

#### 8.2.2 Automatic fixes of stuck phrases (Mac, 2026-11-04)

The approved Get Price arms the resolver for that takes plan (`RewriteAutoFix.swift`). Each time the takes settle it takes at most one step for the first stuck phrase, through existing paths only. Which step (2026-11-21, Mac `RewriteSession.stuckReason`, Windows `RewriteSession.StuckReason`):

- **A selected passing take** is reworded shorter only when it runs longer than its slot and no video duration carries it. A take too short settles as recorded (`settleTakesThatFitNoDuration`, ADR-R42).
- **No take selectable:** the first of these that applies.
  1. **Provider failures** (key, credit, permission, rate, network, plan) on every take: no automatic step; the cause and its one fix show with [Price a take] and [Keep original words].
  2. **Timing** a take's recovery could not fix: one Try another, then the original words.
  3. **Too short to check** (insufficient generated speech or an unmeasured voice): the phrase's whole sentence (the surrounding-sentence review, accepted automatically), then a take of it. Its failed short takes are replaced, as a manual Use surrounding sentence does.
  4. **Length.** The closest measured take (a failed take is measured from its own fit) runs longer than its slot, its own failed checks are none or only the word check (loudness is advice, not a failure), and no video duration carries it: keep source, a cut, or the matched speed within 0.80–1.25× (Mac `durationCarries(_:plan:)`, Windows `RewriteGeneration.DurationCarries`, both measured from the take's own fit whether it passed or not). One measured shorter reword from that take's length (the fit prompt's measured round), then a take of the new wording. A take that also failed its voice or clipping check is fixed by that check first.
  5. **Word check.** A homophone of an asked word passes (§8.11). Otherwise one automatic Try another; if that fails too, a scoped reword of that phrase alone with "Avoid words that are hard to say or hear; keep the meaning.", landed in the takes plan (as a measured reword is) so no other phrase's takes change, then a take of it.
  6. **Voice check**, then **other failed checks**: Try another.

A take shorter than its slot is never reworded longer from here. A take that skipped words runs short, so it gets one retake of the same words and no wording round. `.length(tooLong: false)` comes only from a phrase the estimate holds back before takes (`estimateBlockedReason`). When every take is too long and failed its word check (MVP13's first cause), the fix costs 2 paid takes and 1 round. Before 2026-11-21 length came first, by `lengthFits`, which leaves out the matched speed, so a short take that dropped words was asked for a longer, padded wording. Mac counts a cut or the matched speed only once `prepareDurationRender` is wired, which every Rewrite plan does; Windows renders Cut and Match natively.

Only wording and fit failures (4, 5) reword. Each reworded round carries the phrase's tried wordings and results, never prices a repeat or a wording that does not move toward the slot, and the card shows "Round k of 3 · tried: …" (top of this document).

**Bridge words (2026-11-04).** A measured round rewords the whole phrase, its bridge words included (the unchanged words joining the change to the source around it, §8.4). The request names them as required, from `voice-rewrite-tried.json` `bridge` ("Required: the text must begin with “{leading}” and end with “{trailing}”, exactly these words. …", or the leading-only or trailing-only line), as `VoiceLabFitPhrase.bridge` (absent when the window has none; the template's SHA then joins the fit fingerprint). Each reply is checked before it counts as a round with `VoiceLabFitBridge.keeps`, the take preflight's own check (`VoiceLabTakeProcessing.keepsBridgeWords`: the first and last words compared as the word check compares words). A reply without them can't be placed or priced:
- it gets one free automatic re-ask in the same round, with the dropped wording added to the tried history as "dropped the joining words, not used" (`missingBridge`). The re-ask is an AI send only, charged against the cap when billed to a key; no speech is priced or paid for the dropped wording;
- only a valid reply goes on to the repeat and direction checks, a quote and a take;
- a re-ask that still drops them ends the round, with the reason on the card ("“…” (dropped “I use … as”, not used)"); the phrase keeps its words.

`ClipTakePlan.prepareRewording` also refuses a wording without the bridge words and leaves the phrase's text unchanged. A manual measured suggestion that drops them shows "{AI} left out “…”, the words that join phrase N to your recording, so its wording wasn't used." with no re-ask. The "easier words" reword builds its text from the bridge words, so it can't drop them.

**A reword waits for the take's own video (2026-11-09; widened 2026-11-10).** The take a measured round starts from has its video duration chosen as it lands (match or cut, below), and that video is prepared while the AI rewords. Lip sync's offers are made after it, and they publish the take again when that video isn't prepared (the preparation failed, or only kept-source durations are chosen). `ClipTakePlan.prepareRewording` waits for all of the plan's own background work to settle before it prices the new wording, which replaces that work's result:
- a video preparation, and any newer choices prepared after it;
- any publish of the selection (lip sync's offers or preview, Use, a preparation queued after lip sync's publish);
- a quote being prepared.

It does not wait for a paid run. It then checks again that the round still applies. It never refuses a wording because the take it measured is still being published or prepared (the "The new wording couldn't be priced." a long take showed on a slow Mac and on hosted CI). A round that the settled plan superseded, for example because the preparation left the phrase as recorded, ends with no line. Lip sync offers that the new wording made stale also end with no line, and the refresh after its take makes fresh ones.

Before takes: a collision's merge re-ask is sent once; a refused surrounding sentence (while armed) is voiced on the changed words when their own window is valid, else re-asked "Rewrite this change without changing any words outside it.", else left out with its text fixes kept; a failed or stale re-ask is sent once more; over the budget Rewrite goes on.

- **Rounds.** At most 3 per phrase (`RewriteAutoFixState.maximumRounds`). After the last the phrase keeps its original words (`ClipTakePlan.leaveOut`): no take is used, every take stays, Undo restores the best passing take.
- **Money.** Automatic spend is capped at X = max($0.10, the approved quote) and shown under the price. Each take step counts its quote; an AI send counts only when billed to a key (`sendAsksFirst`); subscription and local AIs count nothing. A step past X (or with an unknown price) waits for [Keep fixing · ≈ $y], which raises X by max(y, $0.10). The monthly cap and consent routes are unchanged. Automatic runs set `ClipTakePlan.keepsEveryTake`, so a fourth take never replaces a paid one; no step discards a paid take.
- **Stop** ends the resolver, stops running takes and keeps everything made. A spending-limit failure stops it the same way.
- **Durations.** A selected passing take gets the first valid video duration (source, cut, match) chosen automatically.

`tools/fixtures/voice-lab/generate_next_actions.py` writes `rewrite-next-actions-cases.json` (`voxclip-voice-lab-next-actions-cases/1`): parsing, feedback rendering and landing vectors, pinned to the three prompt hashes. Both Cores replay it: Windows Core parses `nextActions` in both Rewrite services (a malformed entry is dropped on its own, never refusing the reply or counting as a malformed edit), renders the feedback from the shared templates and lands scoped replies (`RewriteScopedReply`). The Windows App (2026-11-04, `RewriteSession.AutoFix.cs`, `.Reask.cs`, `.Steps.cs`) twins the resolver, the chips, the one free-text field, "Asking {AI}: “{label}”" with Stop, scoped landing and the footer's next step. Its phrase is a take window (one `RewriteGeneration` per priced voice phrase); automatic runs keep every take through Core `VoiceLabGenerationSession.KeepsEarlierTakes` and Media `VoiceLabTakeRun.KeepsEarlierTakes`, numbering later takes on from the earlier ones. A re-ask sends the session's own request with the feedback block in the request's `Feedback` field, appended after the instruction on both Cores. Windows has no ADR-R37 pooled voice check yet, so its automatic choice never meets an unmeasured take and [Choose Take N] is not built; it has no offscreen matched-video preparation, so Cut and Match are recipe choices with nothing to re-prepare.

`VoiceLabWordDiff` in both Cores (`Domain/VoiceLab/`) returns ordered `ops` and `hunks`. A hunk holds `kind` (`cut`, `textOnly`, `voice`), distinct source IDs in source order, new surface tokens, bridge IDs, a half-open source-token index range and, for insert-only hunks, its anchor seconds. The indices address the word-only token array, not transcript item indices. Shared `word-diff-cases.json`, written by `tools/fixtures/voice-lab/generate_word_diff.py`, pins equal-length alternatives, surface-only edits, insert anchors, merge and patch-budget boundaries and the DP limit; both Core suites replay every case.

### 8.3 Constants

```text
SEAM_MIN_GAP          = 0.12 s    a seam may sit in an inter-word gap at least this long
SEAM_SEARCH_WORDS     = 3         widen the window by up to 3 words on each side to find such a gap
SEAM_FADE             = 20 ms     equal-power crossfade at a seam in a gap
HARD_SEAM_FADE        = 12 ms     at a seam on a word boundary with no gap
TTS_TRIM_LEAD         = 0.03 s    keep before the first aligned character
TTS_TRIM_TAIL         = 0.06 s    keep after the last aligned character
STRETCH_OK            = [0.92, 1.08]   validation bound for a stored fit factor only; rendering refuses any value but 1 (§10.5)
PAUSE_SLACK_KEEP      = 0.15 s    silence kept next to a word when a seam borrows pause time
SEAM_PAD_MAX          = 0.3 s     room tone (or silence) padded at a gap seam or take edge, per side
HARD_SEAM_PAD_MAX     = 60 ms     room tone (or silence) padded at a hard seam, per seam
PAUSE_FLOOR_PHRASE    = 60 ms     shortest an intra-phrase pause inside a take may become
PAUSE_FLOOR_PUNCT     = 150 ms    shortest a pause at punctuation inside a take may become
PAUSE_GROWTH_MAX      = 0.25 s    most any one pause inside a take may grow
LENGTH_AIM_MIN        = 0.92      new wording aims at 92% to 97% of its window (§8.9.1)
LENGTH_AIM_MAX        = 0.97
RETIME_VIDEO_OK       = [0.80, 1.25]   video retime range for zoomCover
LOUDNESS_NEIGHBOURHOOD= 3.0 s     on each side of the window
VOICED_FRAME          = −45 dBFS  10 ms RMS
GAIN_CLAMP            = ±12 dB, then a true-peak limit of −1 dBTP
ROOM_TONE_MIN_RUN     = 0.5 s     searched inside gaps of at least 0.5 s
ROOM_TONE_XFADE       = 50 ms
CANDIDATES            = 3         most sequential takes per generation run (§8.6)
PREV_TEXT_MAX         = 100 characters (Text to Dialogue, API limit), 300 Unicode scalars (Text to Speech, VoxClip limit; §8.5 trimming)
```

The six silence-fit constants (`PAUSE_SLACK_KEEP`, `SEAM_PAD_MAX`, `HARD_SEAM_PAD_MAX`, `PAUSE_FLOOR_PHRASE`, `PAUSE_FLOOR_PUNCT` and `PAUSE_GROWTH_MAX`) are tuned by ear after the listening check (§8.9.4). `PAUSE_SLACK_KEEP` and `SEAM_PAD_MAX` keep the values of the earlier seam step, and the three pause constants are proposals from the duration-fit research. `HARD_SEAM_PAD_MAX` starts at the intra-phrase pause floor, because a hard seam sits in connected speech, where a longer inserted silence is heard as an artifact.

### 8.4 Window and join placement

For each accepted voice hunk replacing source words `[a..b]`, or inserting between `k` and `k+1`, the window is placed for the render scope (the full take or one clip) exactly as `VoiceLabOutputPlanner` builds that scope (§10.2), beside the replacements already in the project:

- The **replacements** are the scope's enabled segments, selected as the output planner selects them: enabled and, in a clip scope, overlapping the clip's range (`clipTimes`). An enabled segment outside the take, or a replacement that crosses that range, has no synth samples, has no selected recipe or overlaps another, leaves the scope unrenderable, and the hunk is refused with `invalidInput`. Each replacement's fades come from its selected recipe's seams. An item wholly inside a replacement is a **replaced item**: it is already re-voiced.
- **Kept source** is the complement of the scope's edit-plan cuts (`buildSegments` and `buildEditPlan`, `editing.md` §7.2–§7.3, with a clip's head and tail ranges) and of every synth range. It is computed after the words and pauses inside every replacement and inside the window are dropped, as the output planner drops them, so nested and overlapping items, cut pauses, clip edges and other replacements all count.
- A **kept item** is a transcript item (word, event or unlabeled speech) that the scope does not cut: it is not in `cutWordIds`, and in a clip scope it lies inside the clip.
- The **gap** before an item runs from the latest end of the items before it to the earliest start of that item and the items after it.
- The transcript must follow the project rule (finite times, `0 ≤ start < end`, starts in transcript order, unique IDs). Otherwise the hunk is refused with `invalidInput`.

1. **Left seam.** Look left from `a`, over up to `SEAM_SEARCH_WORDS` words, for a gap of at least `SEAM_MIN_GAP`. Only kept words bridge: the search stops at a cut word, a word outside the clip, a replaced item, an event or unlabeled speech.
   - If one is found, place the seam at the **centre of the quietest 10 ms frame inside that gap**, sample `i·F + ceil(F/2)` of frame `i`. Choose only among frames whose centred fade lies wholly in kept source (step 5) and clear of each replacement's own outer fade halves: `floor(N/2)` samples before its start and `ceil(N/2)` after its end. Ties go to the frame nearest the gap centre, then the earlier one. A gap with no such frame is skipped, and the search goes on. The words between the gap and `a` become left bridge words.
   - A cut's reach depends on which items the window drops. The left search therefore measures kept source against the widest window the right side could reach: its farthest bridge, or the take end when the right side could extend to it. The right search mirrors this, and step 5 checks the final window.
   - Otherwise, place the seam at `a.start − min(0.03, max(0, gapBefore) / 2)` and use `HARD_SEAM_FADE`. Overlapping items leave no gap, so the reach is clamped at zero, as `editing.md` §7.3 clamps a cut's reach.
   - A replacement R that ends no later than the end of `gapBefore` moves the gap's start to the later of its own start and `(jsRound(R.end × rate) + ceil(N_R/2) + floor(N_hard/2)) / rate`, where `N_R` is R's outgoing fade and `N_hard` is `HARD_SEAM_FADE` in samples. The hard seam then leaves the outer halves of both fades in the kept source between R and `a` whenever the silence holds them. When it does not, step 6 refuses the hunk.
   - **Take start.** Take edges count kept and replaced items only. When no kept or replaced item lies before the window's first word, the window instead extends to the take start (sample 0), and the seam has kind `none` (§10.5). There is no fade. This covers a passage with no item before it and one where every earlier item is cut. Earlier cut items are absorbed into the window and replaced with it, so a cut filler at 0.0 s before a rewrite of the first sentence leaves no fade across the cut. The rule applies whatever the gap, and whether or not a fade would cross the edge. In a clip scope the window extends only when the clip's range (`clipTimes`) starts at 0, because the output plan refuses a replacement outside the clip (§10.2).
   - **A clip's own start (2026-11-08).** A clip often starts mid-take on a word that touches the one before it, because Whisper word ends are back to back (`transcription.md` §5.5): `clipTimes` then opens the clip exactly at that word, with no silence for a seam. In a clip scope, when the passage lies inside the clip and no kept or replaced item of the clip lies before the window's first word, the window opens the clip's output. Its seam keeps the kind and fade found above, because the segment is project-level and also renders in the full take and in other clips, where the source before the clip comes out beside it. When the clip's kept source right beside the seam cannot hold the fade's outer half (no silence, a sliver of one, or cut items at the clip's start), the seam moves to the clip's own start, `clipTimes(…).start` on the source grid. The window then absorbs that sliver and any cut items in it, and nothing renders before the seam in the clip. Such a seam is the clip's **output edge**: step 5's outer-half rule is checked in the full take instead, by prepare's rule (step 6), and §10.5 plays it as a take edge in the clip. This applies only to a window that lies inside the clip's range; any other is refused as before.
2. **Right seam.** The mirror image: look right from `b`. A replacement R that starts no earlier than the start of the gap after `b` moves the hard seam's gap end to the earlier of its own end and `(jsRound(R.start × rate) − floor(N_R/2) − ceil(N_hard/2)) / rate`, with `N_R` R's incoming fade. When no kept or replaced item lies after the window's last word, the window extends to the take end with kind `none` and absorbs any later cut items. The take end is exactly `media.source.durationSeconds`, on sample `jsRound(durationSeconds × rate)`, never `totalSamples / rate`. In a clip scope the window extends only when the clip's range ends at or after `durationSeconds`. A clip's own end mirrors its start: with no kept or replaced item of the clip after the window's last word, a seam whose outer half the clip cannot hold moves to `clipTimes(…).end` and closes the clip's output.
3. **Insertions.** If the gap between `k` and `k+1` is at least `SEAM_MIN_GAP`, both seams lie inside it, `PAUSE_SLACK_KEEP` from each word. Otherwise treat it as a replace of `k+1` with bridging.
4. **Window.** `W = [seamIn, seamOut]`, and the patch text is left bridge + new words + right bridge. The replace range's first and last word IDs are the first and last items wholly inside `W` on the source sample grid (§10.1), absorbed cut items included. `W` also absorbs an event or unlabeled speech wholly inside it, such as an event that starts with the passage or one nested in its last word. An item that crosses a seam on that grid refuses the hunk with `windowCrossesWord`, and so does a kept word wholly inside `W` that is neither a passage nor a bridge word, because its speech would be lost.
5. **Fades.** A seam's centred fade of `N` source samples (`SEAM_FADE` or `HARD_SEAM_FADE`) has a left half of `floor(N/2)` and a right half of `ceil(N/2)`, with `seam` on the source sample grid. §10.5 never shortens a fade, so every seam with a fade must meet three rules:
   - **Inside the take.** `seam − floor(N/2) ≥ 0` and `seam + ceil(N/2) ≤ totalSamples`. A hard seam that breaks this refuses the hunk with `seamFadeOutsideTake`.
   - **Outer half in kept source.** The kept source contiguous with the seam, measured for the final window, must hold `floor(N/2)` samples before an incoming seam and `ceil(N/2)` after an outgoing one. Otherwise the hunk is refused with `seamFadeCrossesCut`, which reports the side and the needed and available samples. A clip's output edge (step 1) is measured in the full take instead, by prepare's rule: the source piece that comes out beside the seam there holds the outer half, possibly across a cut, and a replacement across that piece leaves room for both outer halves. When the full take cannot, the hunk is refused with the full take's `seamFadeCrossesCut` numbers, or `adjacentReplacement` and that replacement's ID; for example when every item before the clip is cut and the take opens on them, so nothing comes out before the seam in the full take either. The window never absorbs a cut word, because that would undo the user's cut timing and lengthen the take.
   - **A seam at a cut (2026-11-09).** A hard seam often lands where a cut ends: the cut word touches the passage, as Whisper's back-to-back word ends make usual, or the cut's reach takes the whole gap once the passage's words are dropped. Then no kept source, or a sliver shorter than the outer half, lies between the cut and the seam. When the side does not open or close the clip (step 1), the seam moves to the cut's edge, the start (end) of that kept sliver: the window absorbs the sliver of silence, never a cut item, so the generated piece starts exactly where the cut ends. The outer half is then checked by prepare's rule (step 6): the output piece on the far side of the cut is source and holds it, and a replacement across that piece leaves room for both outer halves. Otherwise the hunk is refused with that piece's `seamFadeCrossesCut` numbers, or `adjacentReplacement` and the replacement's ID; for example when every item before the cut is cut too and the take opens on them. The fit plan and the recipe store each window edge as its sample over the rate (§8.9.2). That stored edge meets a touching boundary off the source grid on the grid (§10.1), so such a seam places too (2026-11-10; it was refused with `windowCrossesWord` before). A clip's edge is not a cut: a window outside the clip's range is still refused there.
   - **Fades fit the window.** `ceil(Nin/2) + floor(Nout/2) ≤ seamOut − seamIn` in samples, which is the render validator's `overlappingFades` rule (§10.5). A shorter window refuses the hunk with `windowTooShort`, which reports the needed and available samples. Nothing bridges it automatically.
6. **Replacements.** A window that overlaps a replacement, by the validator's `overlappingReplacement` rule in seconds, refuses the hunk with `overlapsReplacement` and that segment's ID. The final check measures the pieces the output plan builds with the window as one more replacement, and the pieces it builds without the window:
   - A window that touches a replacement, with no kept source between them, refuses with `adjacentReplacement` and that segment's ID. So does a single kept piece between them shorter than `ceil(Nout/2) + floor(Nin/2)`, prepare's `overlappingFades` rule across one piece.
   - Every replacement's seams are checked as the window's are: each fade's outer half lies in the kept source right beside its seam, and a single kept piece between two replacements holds both outer halves. The window's dropped items can lengthen a cut's reach (`editing.md` §7.3), for example when no kept word follows a cut pause any more. A check that holds without the window and fails with it refuses the hunk with `adjacentReplacement` and that replacement's ID.
   - A check that already fails without the window is not the window's doing. An edit after acceptance, such as cutting the pause that a replacement's seam lies in, can leave its fade across a cut, and prepare still renders it. Such a seam is judged by prepare's own rule: the neighbouring output piece is source and holds the fade's outer half, and the kept source between this replacement and the next one, the window included, holds both fades' outer halves. If the rule holds with the window, the check passes. If it fails with the window but holds without it, the hunk is refused with `adjacentReplacement`. If it fails without the window too, the scope does not render today, and the hunk is refused with `invalidInput` and that replacement's ID.
   - `place` never emits `synthToSynth` seams, because changing the recipe of an accepted, paid segment is out of scope. A later UX can offer to re-voice touching passages together.

**Why an output edge, not a fade inside the window (2026-11-08).** Two placements could render a clip that opens on a touching word. Shifting the hard fade inside the window would need a one-sided fade kind in the recipe, the validator, both mixers and the take checks, and it would blend the first milliseconds of the original word into the new voice in every scope. Treating the clip's own edge as an output edge keeps the recipe's ordinary hard seam: the full take renders it as any hard seam, crossfading from the word before the clip, and in the clip both mixers already start a generated piece that has no piece before it at its trim, as at a take edge (the hard join's micro-pause holds the voice down until its first word, §8.10). The only contract change is in prepare (§10.5). Every accepted clip-scope window in the property fuzz, and every window of the clip-edge vectors, validates and prepares in its clip and in the full take.

**Why a seam at a cut fades across it (2026-11-09).** MVP48 stopped "Voice Only the Changed Phrases" at `seamFadeCrossesCut` after the AI's rewrite: on the user's 31 s clip, 197 of 288 reviews that cut one word and change the words beside it were refused, because a cut word almost always touches its neighbour. Shortening the fade would need a variable fade in the recipe, the validator and both mixers, and absorbing the cut word would lengthen the take. Neither is needed. Both mixers build a seam's outer half from the neighbouring output piece, never from the source across the cut (`VoiceLabAudioRenderer.makeSeam`: the hard join fades that piece's own tail out over at most 20 ms into the micro-pause, and a crossfade reads `left.sourceEndSample − ⌊N/2⌋`). That tail already plays at the cut's join, where an ordinary source join fades it over 5 ms, so the seam only swaps what follows the join for the generated piece's lead-in: no cut audio is heard and no new edge is made. The window starts at the cut's edge on the source grid, so the output keeps the cut's length, and the video cut and every later piece sit on the same samples as before. Every accepted window of the property fuzz validates and prepares in its scope and in the full take (0 render failures; refusals `seamFadeCrossesCut` 4,706 → 1,870 of 20,000), and so does every phrase of 1–6 words on the user's clip.

When several rules fail, the first in this order is reported: `invalidInput` for the window's own samples, `overlapsReplacement`, `windowCrossesWord` (a crossing item, then a lost word), `seamFadeOutsideTake`, then for the incoming side `adjacentReplacement` (or `invalidInput` naming that replacement), `seamFadeCrossesCut` and a seam at a cut's `windowCrossesWord`, then the same for the outgoing side, `windowTooShort`, and finally each replacement in source order, its incoming seam, outgoing seam and then the kept piece after it, with `adjacentReplacement` or `invalidInput` and its ID.

**Several hunks.** `placeAll(project:scope:envelope:hunks:)` places a review's voice hunks in source order. Before either single-window placement or placement beside reservations, a temporary local project adds every review cut hunk's word IDs to `edits.cutWordIds`. Seam search therefore sees those deletions, never kept bridge words; the caller's project is not changed. Each placed window counts as a replacement for the later hunks, under the same `overlapsReplacement`, `adjacentReplacement` and fade rules.

When a window would overlap or touch an earlier window of the same review, the two hunks are merged into one: the words between them become bridges, re-voiced. The merge is kept only if the merged hunk still passes this section; the §8.2 patch budget no longer refuses it (2026-11-04: the budget is advisory, and the Rewrite panel advises over it). Otherwise the later hunk is refused with `collidesWithChange(index)`, copy "Too close to the change before it to voice separately. Edit them together or leave one out." `place` itself is unchanged.

The Swift input is `[VoiceLabDiffHunk]` (a scope review maps its `ScopeRewriteDiff.Hunk.hunk`). Only voice hunks produce `PlacedOrRefused` results. A placed result holds the merged hunk, its window and the original input `indices`, in source order; a refusal holds the original hunk, its original input `index` and `VoiceLabWindowRefusal`. A geometry refusal wraps the unchanged `VoiceLabGeometryError`. A collision's index names the first original voice hunk of the earlier placed group, not its sorted row number. Absorbed text-only hunks also join `indices`, so the caller removes their separate rows and combines the original lines, reasons and `checkThis` flags. Cuts and unabsorbed text-only hunks remain with the caller.

Placement first checks the unchanged single-window geometry, then places beside every earlier accepted window using their exact seam kinds and fades. A collision includes touching source-sample ranges and insufficient kept source for both windows' fades, not just overlapping seconds. Merging is transitive: every expanded window is placed again, and can collide with another earlier group. Intervening kept word items become bridges with project corrections and any review text-only correction applied. A cut word, a cut hunk, an event or unlabeled speech between the changes prevents a merge. An existing project replacement is never merged or edited. A failed merge restores every earlier group unchanged; only the later original hunk is refused.

A merge over the patch budget goes ahead: placement checks geometry only, so a collision refusal that remains means the joined phrase itself cannot be placed (an event, unlabeled speech or a cut between them, or a merged window that fails this section). `window-all-cases.json` pins the over-15%, over-60-token and bridge-crossing merges as one placed phrase. Planning writes no project edits or paid recipes; its temporary reservations are not renderable assets and must never be saved. Insert-only hunks keep `place`'s `insertionUnsupported` refusal.

Its vectors are the separate `window-all-cases.json` file (schema `voxclip-voice-lab-window-all-cases/1`), generated by standalone `generate_window_all.py`. The legacy `window-cases.json` keeps its keys and case count; the clip-edge rule of §8.4 step 1 (2026-11-08) changed 42 of its expectations (40 refusals at a clip's own edge now place, and 2 refusals now report a later rule) and one multi-segment take, whose earlier replacement now places; its vectors are the separate `window-clip-edge-cases.json`. All three files require exact regeneration, not float tolerance. Swift `placeAll` and C# `VoiceLabWindowPlanner.PlaceAll` share this contract; both Core suites replay every case and validate and prepare each accepted union beside existing segments with the review cuts applied locally. The separate C# `VoiceLabWindowAllTests` replay leaves its legacy window reader untouched and checks the same outcomes, input-index identities, bridge surfaces, seconds, samples and seam fades exactly, including double bits and odd fade halves. Both use binary64 arithmetic, inclusive comparisons and the existing jsRound conversion; neither introduces an epsilon or recomputes take-edge seconds from sample counts.

### 8.5 TTS request

The model comes from `GET {base}/v1/models`. Keep entries with `can_do_text_to_speech` whose `languages[].language_id` include the take's language. The selected model must support the selected endpoint. These are examples for future A/B testing, not sole choices:

1. `eleven_v4`
2. `eleven_v3`
3. `eleven_multilingual_v2`, for its 29 languages, when the user picks it in the per-voice A/B preview

On first use of a voice in a language, the user hears a 10 s A/B preview of the candidate models and the choice is remembered per voice.

**Default on macOS and Windows (2026-11-03).** The Speech model picker lists discovered models that can make timestamped takes, in the account's order and under their account display names. `VoiceLabModel.speechRoute` classifies `can_do_text_to_speech` models as `textToSpeech`, except `eleven_v4` uses `textToDialogue` and `eleven_v4_turbo` has no supported route (websocket out of scope). Models without that capability have no route. `supportsTimestampedTTS` means a take can be made on either route. Multilingual v2 remains the default when listed (`patchDefault`), otherwise the first model sent context, otherwise the first `textToSpeech` model, with v4 as the fallback only when no other take model is available. V4 stays explicit-only when a TTS model is available, including v3. Instant clones use their existing `voice_id` on either route. No new picker controls or approval flow are introduced.

**Dialogue request (eleven_v4, explicitly selected).** The models page says v4 is available "via the Text to Dialogue API":

```
POST {base}/v1/text-to-dialogue/with-timestamps?output_format=pcm_24000
xi-api-key: <key>
Content-Type: application/json
{
  "inputs": [ { "text": "<patch text>", "voice_id": "<clone voice id>" } ],
  "model_id": "eleven_v4",
  "language_code": "et",
  "settings": { "stability": 0.5, "similarity": 0.8 },
  "seed": <candidate seed>,
  "apply_text_normalization": "auto"
}
→ 200 { "audio_base64": "…", "alignment": { "characters": […], "character_start_times_seconds": […],
        "character_end_times_seconds": […] } | null, "normalized_alignment": … | null, "voice_segments": […] }
```

V4 sends exactly one input and no context in this cut: `sendsSpeechContext == false`, and neither the quote nor the request binds previous/next text. The API spells the optional context fields `previous_text` and `future_text` (at most 100 characters each, not supported by every model); `next_text` is not a dialogue field. A later, separately validated context policy can enable them. Refuse dialogue text above min(model maximum, 2,000 Unicode scalars), before any paid send; TTS keeps min(model maximum, 5,000). Seed remains UInt32. The quote/claim binds region, endpoint, model, voice, language, seed and exact text, so approval cannot cross routes. Own-voice authorization requires the service-issued quote’s explicit `voiceID` to equal the consent record’s `voiceId` on both speech routes; the dialogue endpoint alone carries no voice identity. Send once, with the existing cancellation and ambiguous-dispatch rules. Pricing uses the existing `eleven_v4` per-character catalog rate and discovered character-cost multiplier; missing prices remain unknown.

The dialogue response requires nonempty `voice_segments`. Every segment must name the requested voice and dialogue input 0, have integral character indices with start ≥ 0 and start ≤ exclusive end, with end bounded by `max(alignment.characters.count, normalized_alignment.characters.count)` when `normalized_alignment` is a valid alignment object (otherwise use the original array count), and finite times with start ≥ 0, start ≤ end, and end ≤ PCM duration + `VoiceLabProviderTiming.overrunTolerance` (0.25 s, the same tolerance as character timing; 0.05 s until 2026-11-21). Beyond that it is still `segment_end_beyond_duration`, a `malformedResponse`, which the take run recovers; the voice, input-index and character-range checks are unchanged. In `dialogue-cases.json`, `segments_past_audio` ends 0.28 s past the PCM and is still refused, and `segments_within_tolerance` ends 0.12 s past and is accepted with its alignment kept. This array-length bound is provisional pending the lead’s live probe: the provider documents indices as being in the characters array without specifying original versus normalized alignment, while this request uses `apply_text_normalization: "auto"`. Validate the normalized object with the existing character/timing rules over its own joined text; a missing, null or malformed normalized object cannot widen the bound and never replaces original alignment. Missing or invalid segments fail `malformedResponse`. Fault order is normative: decode `audio_base64` → validate PCM → validate original `alignment` → validate `voice_segments`. With null alignment and a wrong segment voice, the outcome is `invalidAlignment`, not `malformedResponse`. Original `alignment` is used exactly when it equals the typed text with ordered times; otherwise it, then a valid `normalized_alignment`, is mapped tolerantly to the typed words (top of this document); no usable timing fails `invalidAlignment`. Never retry the paid call automatically. A permission-missing 403 on either speech route identifies `text_to_speech`. Valid decoded PCM and its provider receipt are retained even when alignment or voice-segment validation fails. Since 2026-11-04 the take run recovers its timing from the take's own word check or on device; only an unrecovered row stays playable as unchecked paid audio that cannot be selected.

Shared contract: `shared/fixtures/voice-lab/dialogue-cases.json` (`voxclip-voice-lab-dialogue-cases/1`), generated by `tools/fixtures/voice-lab/generate_dialogue.py`. Request framing matches existing TTS cases and adds canonical sorted compact UTF-8 JSON bytes/length/SHA-256. Both Cores replay all request, response and route cases. Existing TTS goldens remain unchanged.

**TTS request (eleven_v3 or multilingual v2, selected with its own estimate):**

```
POST {base}/v1/text-to-speech/{voice_id}/with-timestamps?output_format=pcm_24000
{
  "text": "<patch text>",
  "model_id": "eleven_v3",
  "language_code": "et",                      // omit for eleven_multilingual_v2
  "voice_settings": { "stability": 0.5, "similarity_boost": 0.8 },
  "seed": <candidate seed, UInt32>,
  "previous_text": "<≤300 Unicode scalars before; see below>",   // omitted when empty
  "next_text": "<≤300 Unicode scalars after; see below>",        // omitted when empty
  "apply_text_normalization": "auto"
}
→ 200 { "audio_base64": "…", "alignment": … | null, "normalized_alignment": … | null }
```

For `eleven_v3` and `eleven_v4`, `sendsSpeechContext` is false. V3 omits `previous_text` and `next_text`; v4 omits all context as above. Other TTS models use the following context rules. Core removes Unicode White_Space at both ends of `previous_text` and `next_text`. A trimmed text of at most 300 Unicode scalars is sent as it is. A longer `previous_text` keeps its last 300 scalars and a longer `next_text` its first 300, and two steps then adjust the cut:

1. **Word rule.** If the kept scalars contain at least one White_Space character, a word split by the cut is dropped. White_Space beside the cut is kept.
2. **Clean cut.** The cut then moves until it splits no cluster.
   - A scalar *extends* a cluster when it is a combining mark (General Category M: Mn, Mc or Me), U+200D ZERO WIDTH JOINER, or a variation selector (U+FE00–U+FE0F, U+E0100–U+E01EF).
   - A cut before scalar *i* is clean when scalar *i* does not extend a cluster and scalar *i* − 1 is not U+200D.
   - `next_text` keeps scalars [0, *k*). While the cut at *k* is not clean, *k* decreases, so a partial cluster is dropped back to and including its base. A complete cluster before a clean cut is kept whole.
   - `previous_text` keeps [*j*, *n*). While the cut at *j* is not clean, *j* increases, so orphaned marks and joiners are dropped.

A field that is empty after this is omitted. The quote binds the seed and the trimmed strings.

- **Audio.** With `pcm_*` formats, `audio_base64` is raw 16-bit little-endian mono PCM at that rate. Resample to the source rate.
- **Alignment.** Prefer valid original `alignment` so captions equal typed text. Mac and Windows v4 recover missing/null original alignment from valid normalized timing, mapped back to typed words as specified in Audio expressions. Timing that maps to no typed words in either field is recovered from the take's own Scribe word check, otherwise on device; an unrecovered take fails alone and never stops the run (top of this document).
- **Pronunciation.** The user may type a respelling for a word ("say it like"). eleven_v4 also accepts IPA wrapped in `/…/`. The respelling is sent as the text; the caption keeps the typed word.
- **Pace (the one caller voice-setting choice).** `VoiceLabSpeechOptions.pace` / `VoiceLabTakeInput.pace` is optional; nil means 1.0. TTS accepts finite values in **[0.7, 1.2]**, validates before quoting or sending (before rounding, never clamping), and sends `voice_settings.speed` rounded to two decimals, nearest with halfway values away from zero, only for a raw pace other than 1.0. Nil/1.0 leaves the existing request bytes/settings unchanged. All other voice settings remain the constants above. The quote/claim/review binds the unrounded pace; nil/1.0 are equivalent, but any other change needs a new approval, even if it rounds to the same speed. Receipts and persisted recipe/segment `provenance.pace` record the effective rounded pace, 1.0 when omitted. The project field is optional, so old projects remain valid without a schema-version change or migration. Pricing remains per character. `VoiceLabPace.clamp` is a pure caller helper with range constants, not provider validation; NaN maps to 1.0 and infinities to their boundary. No pace selection UI or automatic fitting policy is added here.

  Documentation checked read-only on 3 November 2026: [TTS with timestamps](https://elevenlabs.io/docs/api-reference/text-to-speech/convert-with-timestamps) accepts `VoiceSettingsResponseModel.speed`; [voice settings](https://elevenlabs.io/docs/api-reference/voices/settings/update) documents default 1.0 and slower/faster semantics; the [TTS guide](https://elevenlabs.io/docs/eleven-creative/playground/text-to-speech) gives minimum 0.7 and maximum 1.2. [Text to Dialogue](https://elevenlabs.io/docs/api-reference/text-to-dialogue/convert)'s settings list stability, similarity and clone strength, **not speed**. Dialogue therefore accepts only nil/1.0 pace and refuses non-default pace as `invalidInput` before quote or send, including values that round to 1.0. It never sends a speed field or silently ignores a requested pace.
- **Retries.** Synthesis, voice conversion, clone creation and deletion are never retried automatically: a timeout can mean ElevenLabs already billed or completed the request. A different endpoint or model needs a new estimate, review and affirmative authorization. Both Core implementations offer Eleven v4 through Text to Dialogue with the validation and route-bound approval above. A reply without usable timing never triggers a fallback request: its timing is recovered from the take's own approved word check or on device. V4 Turbo remains hidden.

### 8.6 Candidates

Mac review authorization pins the editor project, pending local edit commands, complete review hunks and proposal change content/states, included voice ordinals, scope/session revision, selected voice/model and region. Changing only a pending correction or its inclusion invalidates both the old displayed quote and acceptance, including corrected bridge speech. Focus-only movement does not. An unpaid plan needs fresh preparation and an explicit new approval; a paid plan remains guarded by the existing discard question and is never silently replaced. Dispatched work retains that owner while accepted charges are still pending delivery to the plan. Invalidation drains the operation before clearing its busy state and retains all accepted-charge accounting.

An explicit selectable take UUID survives progress, failed or better retries, Stop and three-slot eviction. Automatic ranking applies only until the user chooses a take. Row audition pauses source preview; source Play, Space and playback shortcuts stop audition, including a pending scratch startup. Selection, Stop, leaving and invalidation still tear down audition. Accepted-charge updates refresh the local monthly spend cache even after Stop/cancellation or a late obsolete/unpriced response. This reads the local ledger only, never a provider refresh. Daily transcription and monthly Voice Lab amounts share one status slot with distinct labels, not one combined ledger.

Paid plain Return uses the original AppKit event timestamp, not a delayed handler's time, for the 500 ms appearance guard. Key repeat and Space cannot spend; explicit Command-Return retains its existing policy, and inline questions choose the safe answer.

- The Mac first run generates one candidate per phrase. Each separately approved Try another makes one more candidate. On both platforms the review keeps takes from all rounds, newest first, with stable take numbers. The bounded low-level runner still supports up to `CANDIDATES` takes for an explicitly prepared set, with seeds `s`, `s+1` and `s+2` modulo 2^32, where `s` is a random UInt32 per hunk stored with the segment. Prepare all per-take quotes before the run. One affirmative approval covers exactly this bounded set and its summed TTS plus Scribe QA cap (S14, §2.6). Every new run requires a new approval. Provider auth, quota or consent failures stop the run; a non-fatal failed take remains a row and the next independently quoted seed may run.

Windows keeps its bounded multi-candidate runner; missing or malformed timestamp alignment stops that run because a candidate cannot be accepted without it (§2.6).
- Each candidate goes through §8.7 to §8.11, and the fit planner (§8.9.2) runs before QA. Words, clipping, speaker and consent failures remain hard refusals. A join-loudness-only failure is **passed with advisory**, not rejected: it can be auditioned, and it is chosen automatically when it ranks best (ADR-R39, §8.11).
- **Early stop.** Generation stops at the first take that passes QA and that the fit planner fits exactly (`exact`, §8.9.2). The already-prepared unsent quotes are discarded, never dispatched or recorded.
- **Pace.** ElevenLabs has no target-duration parameter. The provider/take layer supports an explicitly supplied per-phrase pace under §8.5; all candidates retain it while their seeds change. A fit-selection package can choose an estimate against the slot and must obtain a fresh quote when changing pace. Automatic calibration/feedback adjustment remains future work (§14 S13), not a hidden provider retry. Dialogue/v4 remains default-pace only; do not assume that an undocumented setting is supported or that the provider will produce an exact target duration.
- Rank clean passes before advisory passes, then rank within each group by `score = 0.6 × (1 − fitCost) + 0.3 × matchRatio + 0.1 × flatness`, where:
  - `fitCost` is 0 when the planner fits the take exactly; otherwise it is `min(1, |residualSeconds| / (0.25 × w))`, rising with the residual that `changedDuration` reports (§8.9.2);
  - `matchRatio` is the word check's `transcriptMatch` from §8.11 (numbers matched however they are written);
  - `flatness = 1 − min(1, stdev / 6)`, where `stdev` is the population standard deviation of the candidate's momentary loudness (§8.11 item 3). Measure the trimmed take every `round_half_up(0.1 × rate)` samples from its first sample, with 400 ms windows, keeping whole windows only. Drop windows below −70 LUFS, so silence between words does not count as variation. With fewer than two windows left, flatness is 1.
- Show the best candidate: clean takes rank before advisories of the same rank, and an advisory that ranks best among the fitting takes is chosen automatically, its acceptance recorded at that moment (ADR-R39, 5 November 2026). Choosing an advisory by its take number accepts it too. Auditioning a take with audio and picking a passing take, including from an earlier round, are free. Early stop still requires a clean pass.
- If every take is rejected, the phrase shows the copy and actions of `doc/design.md` §6.3.8 T3 for a phrase with no passing take.
- Another run (Try Another or Try Again, design.md §6.3.8) needs a new user action and its own quote; no take is generated automatically. The estimate shown before a run covers exactly its held plan: one take per phrase initially and one per separately approved retry (§3.2), and the spend ledger records only the takes that were sent (§3.1).

With several hunks, all per-take quotes for all hunks are prepared before the run. One affirmative approval covers the union of the bounded sets and their summed TTS plus Scribe QA cap. The run takes one hunk at a time, in source order, with early stop per hunk. Try Another on one phrase is a new approval for that phrase's set.

**Long runs (Mac).** A take batch holds at most `maximumWindows` (5) windows, because the client keeps at most 32 outstanding quotes (§2.6). A Mac Rewrite of up to 100 phrases (a full take) is priced and approved once as consecutive parts of at most five phrases in source order. The later parts are priced first and release their quotes, so only the first part holds quotes until the approval, and it is quoted last. The one price and approval cover the sum of every part's estimate. Each later part is quoted again just before it runs and runs under that approval only when the new quote has exactly the inputs and estimate that were priced; otherwise nothing more is sent, finished takes are kept and the panel asks for a fresh price. The cap checks weigh the unsent rest of the whole run. More than 100 phrases is refused with that limit and a step that voices the first 100 changes. The surrounding-sentence review (`VoiceLabSpeechContextPlan`) allows the same 100-phrase run (2026-11-05); past it, it refuses with `tooManyPhrases`, and its patch budget (at most 60 voiced words and 15% of the take) has its own line. Both name the next steps beside them: voice just the changed words or leave the change out.

**Long runs (Windows, 2026-11-05).** The Windows twin prices up to 100 phrases once (`VoiceLabTakeRunParts`: parts of at most five windows, one estimate, one approval). Each phrase keeps its own quote, so later parts need no release; each later part is quoted again just before it runs and runs under the approval only when every window's inputs (by value) and estimate equal the priced ones (`VoiceLabTakeRunParts.SamePrice`); otherwise nothing more is sent and the panel says the price of the next phrases changed. More than 100 phrases states the limit.

The Mac clip takes engine (V18a, UI integration in V18) places the entire included review with
`placeAll` before decoding source audio or preparing any take quote. It preflights all pending
windows together against the final review cuts, using the same output-piece and seam checks as
`acceptAll`; one invalid member refuses the set without payment. The engine exposes one summed
estimate and approval, then runs phrases in source order. Stop drains the active operation and
keeps completed takes and selections; later phrases remain waiting. Its configured spending cap
is checked against the ledger and the unsent remainder before execution, between phrases and
immediately before every paid request. An unreadable ledger, unknown price with a cap, or a
cap overrun stops the next request and preserves completed work. This engine does not override
the cap under an earlier approval; the single-passage compatibility workflow retains §3.1's
soft-cap confirmation until its UI is replaced.

The phrase rows retain three selectable slots. V18a's Try Another prepares and prices one new
candidate for that phrase only (one TTS plus its Scribe QA), under its own affirmative action.
It uses a fresh seed beyond that phrase's previously quoted candidates and preserves the old
playable takes. A deferred approval is bound to the displayed quote ID, never a newer quote.
It fills an unused slot, or replaces the lowest-ranked unselected slot when all three are full;
the selected take and other phrases stay intact. A length-changed take can be selected for
audition and length comparison but is left out of Phase 0 acceptance. The engine publishes
selected exact-fit, QA-passing takes as a segment/asset list and voice reference; V19 passes
that list, the final cuts/fixes and the actual scope to C4 `acceptAll` once (§8.12).

### 8.7 Trim, level, room tone

1. **Trim** the TTS audio to `[firstCharStart − TTS_TRIM_LEAD, lastCharEnd + TTS_TRIM_TAIL]` using `alignment`, clamped to the asset. Character times are first clamped to the asset's last frame: to the latest binary64 time `t ≤ frames / rate` with `ceil(t × rate) ≤ frames`, the rounding the fit planner gives a word's end. The client accepts a last end up to 50 ms past the PCM, and Eleven v3 times its last character to the end of the audio, where `ceil(1.36 × 24,000)` is already one frame past a 1.36 s asset (Mac since 2026-11-03; before that such takes failed as `invalidAlignment`). When alignment is null, the trim runs from the start of the first to the end of the last 10 ms frame above `VOICED_FRAME`, widened by `TTS_TRIM_LEAD` before and `TTS_TRIM_TAIL` after, and clamped to the asset.
2. **Level.** The TTS gets one static gain, stored as `audio.gainDb`. Nothing limits dynamically, and the voice itself is not altered.
   - **Frames.** A frame is 10 ms, `round_half_up(rate × 0.01)` samples. It is voiced when its RMS is above `VOICED_FRAME`. A voiced RMS is taken over every sample of the voiced frames: 20·log10 of the square root of their pooled mean square.
   - **Source level.** Take the source audio (or the Clean audio when it is on) in `[start − LOUDNESS_NEIGHBOURHOOD, start)` and `[end, end + LOUDNESS_NEIGHBOURHOOD)` around `W = [start, end)`, each side clamped to the take. `W` itself is excluded, because it is the audio being replaced. Frame each side on its own grid from its first sample, and ignore a trailing partial frame. Pool the voiced frames of both sides into one mean square.
   - **TTS level.** Take the voiced frames of the trimmed TTS (item 1) in the same way, framed from its first sample.
   - **Gain.** `min(clamp(sourceLevel − ttsLevel, −GAIN_CLAMP, +GAIN_CLAMP), −1 dBTP − ttsTruePeak)`. The −1 dBTP limit is a cap on this one gain.
   - **True peak.** Measure it as in ITU-R BS.1770-4 Annex 2, with the 48-tap, 4-phase interpolating filter: 4× below 96 kHz, 2× below 192 kHz using the filter's even phases 0 and 2, and the sample peak from 192 kHz. The audio is silent outside the trimmed TTS, so the ringing of an abrupt start or end counts. The true peak is the larger of the interpolated peak and the sample peak, because no Annex 2 phase lands on an input sample. Both rules can only lower the gain, which is the safe direction.
   - **Failure.** The source level depends only on the source and `W`, so it is measured when `W` is placed. If neither side of `W` has a voiced frame, the window is refused with `noVoicedAudio` before any paid take, as for `roomToneUnavailable`. A take with no voiced frame of its own is rejected as `noVoicedAudio`.
2b. **Tone match** (Mac since 2026-11-06, ADR-R44; vectors `shared/fixtures/voice-lab/tilt-cases.json`, rules in its `tilt-README.md`). A generated take is tilted gently towards the spectral slope of the original speech beside it. The user's own recorded take is never tilted.
   - **Measure.** Both measurements use one-third-octave band levels over voiced, periodic-Hann frames. The frame is the smallest power of two at least 40 ms long, framed every half frame, and a frame is voiced above −45 dBFS. The source is measured on the two `LOUDNESS_NEIGHBOURHOOD` sides of item 2 (`W` excluded) and the take on the whole asset. There are twenty bands, centred at `1000 × 2^(b/3)` Hz for `b = −10…9`, each present below Nyquist.
   - **Slope.** The least-squares slope of the levels against octaves, over the bands present in both, needs at least four bands.
   - **Tilt.** The tilt is the source slope less the take slope, clamped to ±2 dB/octave and rounded to 0.1 half away from zero. 0, or no measurement, is no tilt.
   - **Filter.** Three first-order bilinear high shelves at 250 Hz, 1 kHz and 4 kHz (those below 0.45 × rate), each `2t` dB, normalised to 0 dB at 1 kHz. The cascade runs in binary64 from zero state at the **asset's first frame**, before the trim, so preview, export and the take QA hear the same samples. The render warms it up from frame 0 when it starts mid-asset.
   - **Order.** The tilt is applied before item 2's level is measured, so the gain meets the speech beside the tilted take.
   - **Stored.** As optional `audio.tiltDbPerOctave` (a finite number in [−2, 2], never 0) on the segment and its candidate recipe. Absent means no tilt, so older projects render unchanged. The export fingerprint covers it.
   - **Windows (2026-11-06)** does the same: Core `VoiceLabTilt` replays `tilt-cases.json`; `VoiceLabTakeProcessing.Process(…, matchTone: true)` tilts a generated take from its first frame before the trim and the gain; the preflight measures `SourceTone` beside the window; the take's own mix (`VoiceLabTakeRenderer.TiltedChannels`) and `VoiceLabAudioMixer`'s reader run the cascade from frame 0, warming up when a read starts mid-asset. A recorded take is never tilted.
3. **Room tone** (only when Clean audio is off):
   - Find the quietest 0.5 s run inside source gaps of at least 0.5 s between items of any kind: the lowest summed power over 50 whole 10 ms frames. A run must hold both 50 whole frames and `jsRound(0.5 × rate)` samples, and the stored range is the second. Ties go to the earliest run.
   - Loop it under the patch with 50 ms crossfades between loops, at the background level beside the window (Mac since 2026-11-03; Windows and earlier recipes keep the natural level, `gainDb` 0). The level is the RMS pooled over the unvoiced 10 ms frames (at or below `VOICED_FRAME`) that touch each seam from outside `W`, framed outward from the seam and stopping at the first voiced frame or after 0.4 s, the window QA reads there (`VoiceLabLoudness.seamBackgroundRmsDb`). `roomTone.gainDb` is that level less the run's RMS, clamped to `GAIN_CLAMP` (`roomToneGainDb`). With fewer than 10 such frames, as at hard seams in connected speech, the gain is 0. The quietest half second of a whole take can sit far under the noise around the window: in a live car vlog it was −66 dBFS against −50 to −64 dBFS in the pauses beside four windows, so the patch's pads and pauses dipped audibly.
   - **Two levels (Mac since 2026-11-03).** The background is also measured on each side on its own (`seamBackgroundSidesRmsDb`): before the incoming seam and after the outgoing one, each needing 10 unvoiced frames. When both sides are measured and differ by at least 1 dB (`roomToneRampMinimumDb`), `roomTone.gainDb` is the left side's level less the run's RMS and `roomTone.endGainDb` the right side's, each clamped to `GAIN_CLAMP`, and the bed's gain moves linearly in dB between them across the window: at output frame `p` of a window `L` frames long it is `gainDb + (endGainDb − gainDb) × clamp(p / L, 0, 1)` (`VoiceLabRoomTone.gainDb(atFrame:of:)`, Windows `GainDbAt`), so a seam handle outside the window keeps its side's level. The final render takes `L = outDuration × rate`; the take QA mix takes the planned output frames. Otherwise, including equal backgrounds and a side without enough pause, the bed keeps the single pooled level above and `endGainDb` is omitted. A live window with 8 LU between its two backgrounds (−58 and −50 LUFS) could not meet both joins with one level.
   - Store the room-tone source range with the segment. With Clean audio on, skip room tone: both sides are already clean.
   - If no source gap holds a whole `ROOM_TONE_MIN_RUN`, passage TTS with Clean audio off is refused with `roomToneUnavailable` before any paid take, and the UI offers Clean audio (§4) instead.

### 8.8 Synthetic word times

Convert character alignment to words:

```
words = []; buf = ""; s = nil; e = 0
for i in characters.indices:
    ch = characters[i]
    if ch is whitespace: if s != nil && buf != "": words.append((buf, s, e)); buf = ""; s = nil
    else: if s == nil: s = starts[i]; buf += ch; e = ends[i]
if s != nil && buf != "": words.append((buf, s, e))
```

Then:

1. **Check.** Each derived token and each patch-text token is NFC-normalised, then normalised with `normalizeForMatch` (`editing.md` §4.7, which is defined on NFC text). The results must be equal, compared ordinally. A token that holds a lone surrogate or a noncharacter (U+FDD0–U+FDEF, or U+xFFFE or U+xFFFF in any plane) fails the check. Every platform tests for both before NFC and never relies on normalisation throwing. Words keep the provider's characters as their text.
2. **Fallback, in order**, when the check fails or the alignment is null:
   1. Forced Alignment, but only when the language is in `eleven_multilingual_v2`'s `languages`. That list does not include Estonian.
      ```
      POST {base}/v1/forced-alignment
      multipart: file = <candidate WAV>, text = <patch text>
      → { "characters": [{text,start,end}], "words": [{text,start,end,loss}], "loss": … }
      ```
   2. Otherwise, the Scribe words from the QA pass (§8.11), LCS-matched to the patch tokens. Their times are copied. Unmatched tokens are interpolated between neighbours in proportion to character count.
3. **Times.** Word times are relative to the output start of the window. The fit planner returns them (§8.9.2): each word keeps its aligned duration and moves by the pads and silence edits before it. Every word, bridge words included, is marked `synthetic: true`.

### 8.9 Duration fit

#### Hard-join reserve (3 November 2026)

New take processing enables `hardJoinSmoothing`. Each hard side reserves
`max(0, min(HARD_JOIN_PAUSE, 0.20 × window duration) − aligned edge silence)`.
The shared helper in each Core uses `HARD_JOIN_PAUSE = 0.140 s` and a named
`windowPauseFraction = 0.20`. A 0.3 s hard window reserves 60 ms per side,
leaving 180 ms of speech; a 1.1 s window reserves 140 ms, leaving 820 ms.
The reserve reaches the legacy 60 ms pad whenever the window is at least 0.3 s;
smaller windows retain the 20% cap rather than losing their entire slot.
The window is the source window the recipe covers: when a gap seam lends samples,
the planner repeats with the widened duration until the reserve stops growing, and
render validation recomputes it from `video.sourceStartSample`/`sourceEndSample`.
Planner, pre-pay preview and measured pace matching require an explicit smoothing
flag, so a caller cannot accidentally compare different reserve policies.
Legacy fixtures explicitly pass false; production passes the take's policy.
The reserve precedes all internal pause edits; no extra hard padding follows it.
The shared `natural-pacing-cases.json` replays both short-window examples.

Before trimming a new hard side, refine its first/last aligned word outward with
5 ms energy frames, at most 120 ms beyond the alignment. Use a relative −30 dB
power threshold with an absolute −80 dBFS floor. Never discard aligned speech,
extend beyond the PCM, or refine a non-hard side. A provider-truncated word has
no recoverable decay: padding/fades cannot recreate missing speech. The new
render-time edge fade replaces the legacy baked 5 ms file-edge fade for these
plans. Missing take handles are silent; source audio is never borrowed to invent
generated speech.

#### Pre-pay phrase fit (3 November 2026)

Rewrite checks every included voice change before **Get Price**. The local-length sentence in
`shared/prompts/voice-rewrite.json` applies to selection and scope rewrites. A passage-wide
character budget does not permit any single changed phrase to grow unchecked.

The estimator counts Unicode letters and digits in the complete synthesized patch (including
bridge words). Measure the clip's corrected transcript letters and digits per voiced second
using the union of its word spans (no inter-word pauses), excluding cut words. Multiply
this user rate by the calibrated provider cadence multiplier **1.2**, not a 20 characters/s
floor: slower users still get slower estimates. Add the trim allowance
`TTS_TRIM_LEAD + TTS_TRIM_TAIL` and a fixed take onset of 0.4 s. Add 0.1 s for each comma,
semicolon, colon or dash group and 0.5 s for each sentence-ending group, each only when more
speech follows it: a final group adds nothing, because the trim cuts after the last word. A
hyphen between two letters or digits ("A-10") is part of a word, not a pause. Punctuation
runs count once, at their largest pause. Estimates are advisory, never speech-check evidence.

The 1.2, the 0.4 s onset and the pauses were measured on 78 of the user's real Eleven v4
takes (ADR-R43, `tools/voice-lab/measure_tts_takes.py`). Against them, the mean absolute
error fell from 0.89 s (33%; 5% within ±15%) under the 1.8 prior to 0.35 s (14%; 63% within
±15%). Vectors: `shared/fixtures/voice-lab/tts-estimator-cases.json`
(`voxclip-tts-estimator/1`). The 3 November calibration below fixed the retired 1.8 prior
and is kept as that prior's record and the Windows twin's vectors.
`ClipTakePlan.validateSpeechAvailability` retains its conservative generated-speech rule;
the fit estimate must not enable a short-phrase speaker check.

Calibration uses the app's `SpeakerVAD.ranges` and `VoiceConsentAudio.pcm16k`, the pinned
Silero 6.2.0 model, CPU, threshold 0.5, minimum speech 250 ms, silence 100 ms, no padding.
The supplied 3 November casual clip has 9.988221436984691 letters/digits per word-span
second. Phrase 2 (45 letters/digits) measured 2.6799375 voiced seconds from 2.7399375 raw;
its estimate is 2.832948… s (5.71% high). Phrase 3 (20 letters/digits, two commas and a
stop) measured 1.63 voiced seconds from 1.9504375 raw; its estimate is 1.662421… s and
cannot fit the 1.1 s source window, even at 0.80× source-video speed. Phrase 1's two
supplied takes measured 11.02 and 12.2148125 voiced seconds. Deterministic calibration
vectors live in the new `phrase-timing-cases.json`, not an existing replay category.

The slot is the longest usable take: evaluate the same silence-only fit planner and video
duration gate as a paid take, with lendable source silence and the existing 0.80×–1.25×
source-video speed range. Borrowed silence expands the fit window before testing retiming;
the maximum slot is that maximally borrowed window divided by 0.80, minus required
incoming/outgoing edge padding (all sample-rounded by the planner). This follows the
existing post-take gate, rather than independently capping retiming at the unborrowed window.
do not invent an independent speed or pause gate in the UI. A fully voiced hypothetical
take is conservative: no unmeasured generated internal silence is assumed shrinkable.
Before pricing, “fits” means that at least one post-take video option permits a hypothetical
take of exactly the estimated length. Slot and estimate are displayed in seconds to one decimal.

Rows read `≈ {estimate} s · slot {slot} s · fits` when usable, otherwise omit `· fits` and
show **Too long for its slot. A take won't fit the video.**, **Ask for shorter**,
**Keep original words**, and the quiet **Price it anyway** override. Only included phrases
that fit or have that explicit override enter the quote. The footer reads
`{n} phrase(s) need(s) a shorter wording.` and **Get Price · {k} phrase(s)**;
omit the priced button when k is zero. With no blocked phrases, read **Nothing paid yet.**
The same gate can reject wording that is too short to pad or retime safely. In that case
say **Too short for its slot. A take won't fit the video.**, offer **Use surrounding sentence** instead of
asking for fewer words, and use `{n} phrase(s) need(s) wording that fits.` in the footer.
The original-words and explicit pricing override remain available.

**Pace matching (3 November 2026).** The calibrated estimate above is the 1.0× baseline.
Automatic pace stays on the hundredth grid within `NATURAL_PACE_MIN = 0.90`
and `NATURAL_PACE_MAX = 1.10`, preferring 1.00. Move away from 1.00 only
when that alone produces an exact **Keep source video duration** fit. The provider's
0.70–1.20 range remains valid for explicit retry requests, never automatic selection.
First shrink generated pauses to the clip speaker's p25 floors, or grow existing
punctuation/aligned pauses and clause gaps up to their class's p75 (also bounded
by p90). Measure within-sentence and between-sentence distributions from the
scope's source transcript and quiet 10 ms envelope frames. Empty distributions
conservatively allow no growth and shrink only to the legacy fixed floors (150 ms
after punctuation, 60 ms otherwise), never to the 45 ms fade minimum. No inserted pause splits a word. Room-tone inserts
use the existing fit-edit mechanism with 25 ms equal-power out and 20 ms in fades,
on the constant source room-tone bed. No speech is stretched.

If natural pauses cannot fill a shorter take's window, offer **Cut the video to this
take** when a source span has quiet boundaries (two spans only if no single span works).
Both boundaries must be in wordless quiet runs of at least 40 ms, inside the first/last
0.3 s guards. The removed interior may contain speech: its audio is replaced by the take.
Step start candidates by envelope block; minimize the sum of the two boundary blocks'
squared levels, tie-breaking by earliest start. A span wholly inside one quiet run
remains valid, including its terminal boundary. Audio plays
continuously; after the first hard video cut, use a 1.06× centered punch-in.
The row reads `≈ 3.1 s · slot 3.9 s · fits`, or `≈ 3.1 s · slot 4.9 s · fits with a
video cut`; include `at 1.05× pace` only away from 1.00. Slot means the actual
source window, not the larger retime limit; the separate maximum gates too-long copy.
Keep **Match video to this take's duration** as the explicit retime alternative
with its factor and existing 1.12× crop. Duration choices are inline and none is
preselected (ADR-R36). See ADR-R38 for the natural-pacing decision.
The row's per-hunk pace is approximate; complete-phrase pricing also accounts for kept
cuts and merged hunks. The edit popover uses the selected speech model's pace capability.
VoiceOver reads the timing line for fitting rows too. With a current take plan, timing
always uses that plan's current model, including during generation and after a model
change that keeps paid takes. Without a current plan it uses the picker. Paid-plan
membership stays bound to its reviewed ordinals; changing models never silently adds
or removes a phrase or invalidates another phrase's paid takes.
Pace scales the whole predicted trimmed take, not the source video. The estimate remains
advisory. Dialogue/v4 has no supported non-default speed and uses the same gate at 1.0×.

If no permitted pace fits, retain the too-long warning and **Ask for shorter**, or the
too-short warning and **Use surrounding sentence / Keep original words** (replacing Ask
again for short wording). Sentence expansion uses the existing full-sentence inline review,
scope/reservation checks and fresh separate paid quote; selecting the action is not a pricing
override or a send approval. The unchanged generated-speech floor still governs speaker
measurement eligibility, not this timing decision.

On **Try another** for a selected take that cannot keep the source duration, recalibrate
from its measured trimmed audio duration before fitting edits, borrowing, padding or retiming:
`naturalSeconds = oldPace × measuredSeconds`, then use the same natural-first
exact-fit policy and 0.90–1.10 grid, with the input's supported tagged pauses held as
in the paid fit. Use the selected take's receipt pace, not an
unused retry quote's pace. Do not slow a retry merely to reach Match video. Preparing or
re-preparing a retry sends nothing and creates a new pace-bound quote/approval. Include the
non-default phrase paces beside the priced action. Older paid takes keep their receipt pace.
Before a retry quote is held, the next-take pace label computes the same measured retry
pace that pricing will use; with a held quote it shows that quote's input pace. Re-decoding
an expanded surrounding sentence uses the plan's current model: exactly 1.0 for v4,
otherwise a fresh exact-fit-first pace calculation, not the initial model's old pace.
Shared sample-exact regression observations live in `pace-matching-cases.json`, separate
from both the provider request fixtures and the original calibration vectors.

**Ask for shorter** uses the same scope and normal text-only Rewrite send, with fresh
consent/approval checks, never a previous send authorization. Append the shared
`shorterFeedbackBlock`, rendering `shorterPhraseLine` for each blocked phrase with its
original/proposed words and estimate/slot seconds. The new proposal replaces the old one
and resets timing overrides. **Keep original words** uses the existing per-change exclusion.
The optional `feedback` field is distinct from the user's instruction: preserve the existing
1,000-byte instruction limit and bound feedback to 20,000 UTF-8 bytes. Both passage and
scope request fingerprints bind feedback to the fresh send quote; nil retains the existing
request and fixture shape. Render template placeholders once, never inside substituted words.
Paid takes with neither video option available also offer both recovery actions; further
audio generation always goes through the usual fresh price and approval.
After payment, shorter-wording feedback uses the selected take's measured output duration
(`outputFrames / sampleRate`), falling back to the best measured take. It includes all
reviewed ordinals of a merged phrase, not only the first hunk. The shared
`prompts/voice-rewrite-shorter-measured.json` keys `shorterMeasuredFeedbackBlock` and
`shorterMeasuredPhraseLine` distinguish these readings from the unchanged pre-pay
estimate templates and leave the existing request fixtures' source hashes intact.

While paid takes exist, Price it anyway, Keep original words, Keep, Undo, Keep All and
editing proposal words use the same inline Discard Changes / Keep Working confirmation
as Ask for shorter. Before confirmation, no proposal state, inclusion override, quote,
selection or paid plan changes. Keep Working leaves all of them untouched. Confirmation
retires the old plan before applying the requested review action; no provider call is made.
Failed surrounding-sentence review clears its redirect ordinal but keeps the inline failure.
Price it anyway also clears that redirect; an ordinal no longer in the reviewed voice set
cannot redirect Get Price. The compatibility single-take session announces fitting progress
only for automatically selectable takes, never advisory takes it cannot accept.

Voiced speech is never time-stretched (ADR-R30). A take reaches the length of its window in this order: length-budgeted wording before any paid call (§8.9.1); one initial take followed by separately approved one-take retries (§8.6); silence-only fit (steps 1 and 2 below); and otherwise a changed duration with the ADR-R28 video choice, after as much silence fit as the limits allow (step 3).

Let `D = duration(trimmed TTS)` (§8.7 step 1). At a take edge (seam kind `none`, §8.4) the planner keeps the source edge silence with an edge pad `e` (§8.9.2); elsewhere `e = 0`. Let `w = duration(W) − e`, the part of the window the take must fill, and `ρ = D − w`. A positive `ρ` means the take is too long.

1. **Natural silence fit.** After the bounded hard-side micro-pauses, the fit planner (§8.9.2) grows existing punctuation/aligned pauses and eligible clause-boundary gaps, distributing added time evenly. Within-sentence and between-sentence limits come from the source clip's own pauses: grow to class p75, never above p90; shrink no further than class p25. Source room tone fills insertions with the hard-join 25 ms out / 20 ms in quiet handles over the shared constant bed. It edits silence only, and every voiced sample is copied bit-exactly. An `exact` result writes the fitted WAV (§8.9.3), keeps the output timeline unchanged and uses fit factor 1. The older fixed-floor/proportional rules below remain only the profile-less compatibility contract for existing fixtures.
2. **Borrow pause time.** Whatever step 1 cannot place goes to the seams, in the same plan:
   - If the TTS is longer, widen `W` into the neighbouring gaps, keeping at least `PAUSE_SLACK_KEEP` of silence next to each kept word.
   - If the TTS is shorter, new profiled plans do not add arbitrary seam padding beyond their hard-side reserve and retained source-edge silence. Whatever the natural pause capacity cannot hold becomes a changed duration (step 3). Profile-less compatibility vectors retain `SEAM_PAD_MAX` / `HARD_SEAM_PAD_MAX` padding.
3. **Choose video duration inline.** `outDuration = duration(W) + residualSeconds`, with fit factor 1. Offer **Keep source video duration**, an eligible **Cut the video to this take**, and **Match video to this take's duration** (ADR-R36/R38). None is preselected or reused from another take. Keep source and Match video explain their unavailable state; show Cut only when safe source boundaries exist and its renderer is ready. Do not silently fall back after a failure.
   - **Cut (`cut`)** removes `windowSamples − spokenTakeSamples` from one source span with quiet endpoints (two only when no single span works). Each endpoint's quiet run is at least 40 ms, below `VOICED_FRAME_LEVEL`, and has no word or unlabeled-speech overlap. The interior may contain speech; both endpoints keep the 0.3 s edge guards. Minimize summed boundary-block squared levels; ties use the earliest start. Take audio stays continuous at the planner-selected provider pace; do not grow pauses to reduce the cut. Keep mandatory seam reserves. An exact natural-pause fit still keeps source duration. For a non-exact fit with a valid cut, discard partial pause growth and use the as-spoken plan for both changed-duration choices; when no cut exists, retain the original partial-fit plan. Source video has a centered 1.06× punch-in after the first jump. Both platforms render it: the video splits at each cut, the span before the first cut keeps the plain aspect crop and every later span uses the punch-in, while take audio stays continuous (Mac `CompositionVideoSpan`, Windows `VoiceLabVideoFraming`).
   - **Retimed source video (`zoomCover`)**: a jump cut to 1.12× around the face during the replaced range, with source frames retimed by `duration(W) / outDuration`. Explain the speed change and slight crop before selection. Only allowed when that factor is in `RETIME_VIDEO_OK`.
     - Face centre: Vision `VNDetectFaceRectanglesRequest` on macOS, `Windows.Media.FaceAnalysis.FaceDetector` on Windows, sampled every 0.5 s and averaged.
     - With no face, use the frame centre.
     - Both apps currently store the frame centre (0.5, 0.5) for Match video; face sampling is not wired yet. Both renderers crop the aspect crop by 1.12× around the stored point, kept inside the oriented source (Mac `CompositionFrameGeometry.faceCrop`, Windows `VoiceLabVideoFraming.FaceCrop` in top-left coordinates), and map each output frame to `source start + (output offset × duration(W) / outDuration)`.
     - Shared vectors: `shared/fixtures/voice-lab/video-framing-cases.json` (`voxclip-video-framing/1`) pins frame source times, span zoom and anchor, and crop rectangles for both choices. Windows replays every row; Mac replays the source times and crops.
     - Windows lists the same three rows with Mac's copy and no preselection. Its footer reads "Choose the video duration for phrase N." (or the "phrases 1, 2 and 4" list) only while a take that some duration carries has no choice, with that phrase's first valid duration as the primary ([Keep Source Duration / Cut the Video / Match the Video for Phrase N]). A phrase priced as "fits with a video cut" is offered that Cut once paid. Since 2026-11-06 a take no duration can carry keeps its phrase's original audio by itself, said once, as on Mac (`RewriteSession.SettleTakesThatFitNoDuration`); a take too short is never reworded longer.
   - **Lip sync (`lipsync`)** remains the separately gated future route in §9, not another current duration row. Show the provider, what is sent and the current cost before any future separate paid-action approval.
   - If neither approach can handle the range, the hunk is rejected: "This change is too long to patch. Re-record this sentence instead."

`STRETCH_OK` remains only as a validation bound for stored recipes (§10.5). It no longer selects a fit step, and rendering refuses any fit factor other than 1. A micro-stretch of at most ±3% is an optional later experiment (§8.9.5). What was tried before ADR-R30, and why it was rejected, is recorded in [`doc/archive/voice-lab-stretch-history.md`](../archive/voice-lab-stretch-history.md).

#### 8.9.1 Length budget and fit meter

`VoiceLabLengthBudget` in each Core (`Domain/VoiceLab/`) is free, pure and identical on both platforms.

- **Length.** The length of a text is its number of letters and digits after Unicode NFC normalisation: scalars of general category L or Nd. Spaces, punctuation, symbols such as emoji, combining marks (M) and other number forms (No, Nl) do not count, and Estonian õ, ä, ö and ü count as one letter each, precomposed or not. Each Core computes it with one function, `VoiceLabTextLength` in `Domain/VoiceLab/` (Swift `length(_:)`, C# `Length(string)`), which the budget, the meter and every proposal check use. NFC is each Core's one exact helper, Swift `EditingPrimitives.nfc` and C# `EditingAlgorithms.Nfc` (`editing.md` §4.8; ADR-R19 keeps NFC working on Windows). Foundation's NSString canonical-mapping methods leave a precomposed syllable and a trailing jamo apart; the Swift helper composes them. .NET's normaliser rejects an unpaired surrogate and U+FFFE, so the C# helper makes an unpaired surrogate U+FFFD, as a Swift string holds it, and keeps U+FFFE, normalising the runs around it on their own. Neither U+FFFE nor U+FFFD is a letter or digit, so the length is the same on both platforms. Both suites replay the 39 cases of `shared/fixtures/voice-lab/text-length-cases.json`, written by `tools/fixtures/voice-lab/generate_text_length.py`.
- **Rate.** Letters and digits per second, kept per voice ID, model ID and language. Until the project stores a candidate for that key, the rate comes from the take's own transcript: the length of its `word` items divided by the total duration of its voiced word spans. A voiced word span is a run of `word` items with no detected pause between them (editing.md §5.7), timed from its first word's start to its last word's end. Call the existing Core pause detector on **all** transcript items with the take's pause threshold; an event or unlabeled-speech item also ends a voiced word run. Once stored candidates exist for the key, the rate is their total text length divided by the total of their aligned spans, each from the first character's start to the last character's end. The pure API takes a list of `(text, firstCharStart, lastCharEnd)` for one caller-selected key; it neither searches project state nor pools keys. Empty candidate lists fall back to the transcript; malformed candidate spans are `invalidInput`, never a silent fallback. No positive text length or voiced duration is `rateUnavailable`. Add lengths and durations in input order, with one binary64 subtraction per span, then divide once. The rate is learned only from candidates stored in the project; for privacy, there is no rate store shared across projects.
- **Estimate.** A text of length `n` is expected to give a trimmed take (§8.7 step 1) of `n / rate + TTS_TRIM_LEAD + TTS_TRIM_TAIL` seconds. Evaluate in binary64 as `speech = Double(n) / rate`, `lead = speech + TTS_TRIM_LEAD`, `estimate = lead + TTS_TRIM_TAIL`, in that order.
- **Target.** New wording aims at `LENGTH_AIM_MIN` to `LENGTH_AIM_MAX` of `w` (§8.9), so it comes out 3–8% short: the silence fit lengthens a take easily, but it can shorten one only by the pause time the take has. The character range for the words to be written, where `f` is the length of the bridge words the window already holds:

  ```text
  minChars = max(1, floor((LENGTH_AIM_MIN × w − TTS_TRIM_LEAD − TTS_TRIM_TAIL) × rate) − f)
  maxChars = max(minChars, ceil((LENGTH_AIM_MAX × w − TTS_TRIM_LEAD − TTS_TRIM_TAIL) × rate) − f)
  ```

  **Evaluation order.** For each bound, separately compute `aim = LENGTH_AIM_* × w`, `lead = aim − TTS_TRIM_LEAD`, `tail = lead − TTS_TRIM_TAIL`, `scaled = tail × rate`, then `floor(scaled)` for the minimum or `ceil(scaled)` for the maximum, then subtract `f`, then clamp as above. Every operation is binary64; do not combine trims, reassociate, fuse operations or add rounding tolerances. Returned character counts must fit a signed 32-bit integer; otherwise return `invalidInput` rather than clamp to the request's 5,000-character limit. That request validation remains separate.

  **Take edges.** Take `incomingSilence` and `outgoingSilence` from `VoiceLabWindowPlanner.lendableSilence` (§8.9.2). Before a take exists, an incoming `none` seam contributes `max(0, incomingSilence − TTS_TRIM_LEAD)` to `e`, and an outgoing `none` seam contributes `max(0, outgoingSilence − TTS_TRIM_TAIL)`. Other seam kinds contribute 0. Add the incoming and outgoing pads, then evaluate `w = (W.end − W.start) − e`. A hard seam takes nil silence; a gap or none seam requires finite, non-negative silence. Refuse unsupported `synthToSynth` seams, non-positive `w` and non-positive or non-finite rates with `invalidInput`. `passage` resolves the window's bridge IDs and sums their `VoiceLabTextLength` for `f`; the caller places the **whole selection as one replace hunk**, and does the same for each Fix-with-AI line. `fullTake` is advisory, takes first-word start through last-word end, and uses `e = f = 0`.

- **Rewrite request.** `VoiceRewriteRequest` carries `targetSeconds`, which is `w`, and `minChars` and `maxChars` from the range above, as required members on both platforms. `targetSeconds` must be finite, above 0 and at most 600, and the range must satisfy 1 ≤ `minChars` ≤ `maxChars` ≤ 5,000. Any other value fails with the service's invalid-input error (`VoiceLabError.invalidInput`, `VoiceLabErrorKind.InvalidInput`) before a quote or a send. Core takes the three values from the caller and computes no window or rate itself. For a passage, `W` is the §8.4 window of the whole selection treated as one replace hunk, and `f` is the length of that window's bridge words. For a full take the budget is advisory, because the timeline follows each chunk's natural length (§13): `w` runs from the take's first word start to its last word end, and `f` is 0. `shared/prompts/voice-rewrite.json` (`promptVersion` 1, its first versioned form) holds all the request text, in `request`:
  - `cachedBlock` is `sourceBlock` with `{scope}` (`passage` or `fullTake`), `{language}`, and `{source}`, the source words joined with single spaces.
  - `instruction` is `instructionBlock` with `{instruction}`, the user's request after `jsTrim` (`editing.md` §4.5), followed by a blank line; this part is left out when the trimmed request is empty. Then come `returnLine`, a line break, and `lengthLine` with `{targetSeconds}` written by `toFixed1` (`ai.md` §11.3) and `{minChars}` and `{maxChars}` as decimal integers.

  A 4.1 s gap with the range 52–55 renders "Length: the selected words take about 4.1 seconds in the video, and the new words get no more time than that: at most 55 letters and digits (spaces and punctuation are not counted). Fewer is fine; about 52 keeps the same length. Never pad to reach a length." On the Mac, `slots` (`ai.md` §12.9) then adds the `slotsBlock` with one `slotLine` per span; a request without slots, as in every shared case, renders none. Both suites send the 7 cases of `shared/fixtures/llm/voice-rewrite-requests.json` (passage and full take, with and without a request, six budgets including `minChars` = `maxChars`) through `VoiceRewriteService`, compare `system`, `cachedBlock` and `instruction` byte for byte, and check the preflight of `ai.md` §12.8 with `expected.preflight`. The rewrite quote binds the three fields like the rest of the request, so a changed budget needs a new quote and approval; `contract.json` has a `rewriteMutations` row for each. Like the Fix with AI quote (§8.1), it binds the prompt file as the SHA-256 of its bytes after CRLF→LF, and its estimate is `est()` of the whole rendered request, `system + cachedBlock + instruction`, in the unit `token`, with basis `unknown` and no price or credits; each case's `expected.estimate` pins it. Both Cores check the request, budget included, before they estimate it.
- **Check.** LLMs miscount length, so Core counts the proposal itself: `VoiceRewriteProposal` carries `proposedLength` (C# `ProposedLength`), the `VoiceLabTextLength` of the proposed text, and `inRange` (`InRange`). A proposal outside the range is shown as it is, with the meter. Shorter or Longer is always a new send with its own quote and approval (`doc/spec/ai.md`, S15); there is no automatic length retry.
- **Fit meter.** `VoiceLabFitMeter` costs nothing and updates live as the user edits New words, including text they type. It is computed per voice hunk, for that hunk's complete patch text (window bridges included) and window, with the same pre-take `w` and `e`. Return `estimateSeconds`, `gapSeconds = w`, the bounds, typed verdict `fits` or `willChangeLength`, and copy. For each gap seam, `borrow = max(0, outsideSilence − PAUSE_SLACK_KEEP)`; hard and none seams borrow 0, following §8.9.2. Thus the meter never counts the protected 0.15 s or take-edge silence as borrowable. `pad = HARD_SEAM_PAD_MAX` at a hard seam and `SEAM_PAD_MAX` at a gap seam or take edge. Evaluate `lower = (w − padIn) − padOut` and `upper = (w + borrowIn) + borrowOut`, in binary64. **fits** means `lower <= estimate <= upper`, inclusive at both bounds, without an epsilon; otherwise it means **will change length**. The copy is "about 4.3 s for a 4.1 s gap: fits" or "about 4.3 s for a 4.1 s gap: will change length", with both numbers formatted by the existing `toFixed1` (not locale formatting). With more than one voice hunk, prefix its new words in curly quotes and ` · `, as in "“on Sunday” · about 1.2 s for a 1.1 s gap: fits" (design.md). The pauses inside a take are unknown until it exists, so a take can still fit when the meter says it will change length. The planner decides (§8.9.2). The `newWords` input is required: the hunk's new-side tokens (`newTokens`) joined with single spaces. They include the diff-merge bridge words a merged hunk re-voices (§8.2 step 6), which the diff line also marks, and never the window-search bridges (§8.4 step 4). Multi-hunk quotes always use `newWords`, never the complete patch text used for duration.

Shared `length-budget-cases.json`, written by `tools/fixtures/voice-lab/generate_length_budget.py`, pins every pair of gap/hard/none seams, take-edge pads, transcript and stored-candidate rates, full-take scope, floor/ceil values within 1e-9 of an integer, and both meter verdicts immediately inside and outside the inclusive bounds. Both Core suites replay every case.

#### 8.9.2 Fit planner

**Natural-profile plans (3 November 2026).** New paid takes supply the clip's
source pause profile. The legacy table below remains the compatibility contract
for explicitly profile-less fixtures. Profiled plans use p25 shrink floors (the legacy
fixed floors for a class with no measured pauses) and
p75/p90 total-pause ceilings; grow punctuation pauses first, then aligned/clause
gaps, spreading allocations evenly. A gap must leave 25 ms out / 20 ms in quiet
handles. Source room-tone insert edits may exceed the original quiet run length;
zero-filled intermediate PCM receives the source bed, not a repeated speech tail.
No arbitrary extra seam padding is used with a profile. A profile is a snapshot
of the complete clip context, not just the replaced words.

**Tagged gaps.** Callers explicitly pass the take's validated audio tags only for a
tag-capable model. A gap before token `i` is protected when any whitelisted tag has
`beforeToken = i`: neither shortening nor growth may edit it, regardless of tag
kind. Unsupported models pass no tags because they did not speak those expressions.
The paid-input snapshot preserves this list. Advisory pre-pay fitting uses the same
exclusions. Untagged and profile-less callers retain their existing defaults.


`VoiceLabFitPlanner` in each Core (`Domain/VoiceLab/`) is free, pure and deterministic, and gives the same result on both platforms. Its shared vectors are `shared/fixtures/voice-lab/fit-cases.json`, written by `tools/fixtures/voice-lab/generate.py` through its standard-library reference planner `tools/fixtures/voice-lab/generate_fit.py`.

- **Inputs.** The window `W` and the kind of each seam (§8.4). For each `gap` seam, its lendable silence: the kept source contiguous with the seam on its outer side, measured as §8.4 step 5 measures it for the final window, with every replacement's outer fade halves taken out, up to the nearest kept transcript item outside `W`. So it stops at that item, a cut item's reach, a cut pause, a clip edge or another replacement's outer fade half, and borrowing never widens `W` over a cut or into another replacement's fade. The caller computes it with `VoiceLabWindowPlanner.lendableSilence(project:scope:window:)` (C# `LendableSilence`) from the project, scope and window that `place` used. That helper builds the scope's kept source with the code `place` uses. It returns each gap seam's lendable silence in seconds (source samples over the source rate), each `none` seam's source silence between the take edge and the window's nearest word in transcript seconds, and nil (C# null) only for a `hard` seam. Its pair feeds the fit planner directly; a take-edge value is for padding, never borrowing. The trimmed take (§8.7 step 1), its words from the character alignment (§8.8) and its 10 ms RMS envelope. The patch tokens, and the §8.3 constants.
- **Take edges.** At a `none` seam the planner pads the take with silence so that its first aligned word starts where the window's first source word started; at the take end, its last aligned word ends as far from the end as the window's last source word did. This edge pad `e` is never negative; when the window reaches both edges, `e` is the sum of both pads. Before a take exists, the length budget and the meter compute `e` with the default trims. A `none` seam has no outside silence to borrow.
- **Pauses.** An internal pause lies between two consecutive aligned words of the take. Its editable run is the longest run of whole 10 ms frames, counted from the paid asset's first sample, that lies after the earlier word's last character end and before the later word's first character start, with every frame below `VOICED_FRAME`. The pause's length is the length of that run. It is a **punctuation pause** when the patch token before it ends with a Unicode punctuation character (general category P), and an **intra-phrase pause** otherwise.
- **Limits** (§8.3, tuned by ear after the listening check in §8.9.4):

  | Pause | May shorten to | May lengthen by |
  |---|---|---|
  | intra-phrase | `PAUSE_FLOOR_PHRASE` (60 ms) | the smaller of `PAUSE_GROWTH_MAX` (0.25 s) and its run less `SEAM_FADE` |
  | punctuation | `PAUSE_FLOOR_PUNCT` (150 ms) | the smaller of `PAUSE_GROWTH_MAX` and its run less `SEAM_FADE` |

  A pause already at or below its floor is not shortened. Lengthening repeats frames of the run once, and the repeat and its one join must fit inside the run, so a 100 ms pause lengthens by at most 80 ms and a run no longer than `SEAM_FADE` is not lengthened. Both floors exceed `SEAM_FADE`, so such a run is not edited at all.
- **Distribution.** A positive `ρ` shortens pauses and a negative `ρ` lengthens them.
  1. Spread `|ρ|` over the punctuation pauses in proportion to their lengths. A pause that would pass its limit stops at the limit, and the remainder is spread again over the punctuation pauses that can still change, until nothing remains or none can change.
  2. Spread what remains over the intra-phrase pauses in the same way.
  3. Place what still remains at the seams (§8.9 step 2), split equally between them. A seam that reaches its limit passes the rest to the other seam. When borrowing, the limit is `PAUSE_SLACK_KEEP` kept next to the kept word. When padding, it is `SEAM_PAD_MAX` at a gap seam or take edge and `HARD_SEAM_PAD_MAX` at a hard seam.
  4. If anything remains after that, the result is `changedDuration`. The edits from steps 1 to 3 stay, every one of them at its limit, and only the remainder changes the output length.
- **Rounding.** Edits are whole frames of the paid asset, and borrowing moves a seam by whole source samples, each rounded with the JavaScript half-up rule. An `exact` output has `jsRound(n × assetRate / sourceRate)` frames, where `n` is the returned window's length in source samples, so it matches the window within one asset sample (§10.1). A `changedDuration` output adds its signed residual frames to that count: `outputFrames = jsRound(n × assetRate / sourceRate) + residualFrames`, with `residualSeconds = residualFrames / assetRate` (§8.9.3). The final sub-millisecond residual left by rounding goes into the pad at a seam that sits in a gap or at a take edge, the incoming seam first, as long as that pad stays non-negative. Otherwise, as at hard seams, it goes into the TTS tail trim, then the lead trim (§8.7 step 1).
- **Edits.** Each edit lies inside its pause's editable run, centred in it. Shortening removes samples; lengthening inserts samples repeated from the same run. Every edit has equal-power joins of `SEAM_FADE` that lie wholly inside the run, so no edit touches an aligned word span or a 10 ms frame at or above `VOICED_FRAME`.
- **Output** (`VoiceLabFitResult`, whose `VoiceLabFitPlan` holds the fields below). Either of:
  - `exact(editList, newWordTimes)`: the edits in paid-asset frames, the pad and the borrowed source samples at each seam, the final trims and window bounds, and the word times relative to the output start. Each word keeps its aligned duration and moves by the pads and edits before it.
  - `changedDuration(partialEditList, naturalOut, residualSeconds)` when the limits cannot hold `ρ`. `partialEditList` has the same fields as `editList`, word times included, and holds the edits that fill the limits. `naturalOut` is `e + D`, the take's length before any edit. `residualSeconds` is the part of `ρ` that the limits could not hold, with the sign of `ρ`, so the partially fitted take lasts `duration(W) + residualSeconds`. §8.9 step 3 applies.
- **Pinned readings.** Where the rules above leave a choice, both Cores and the reference planner take the most literal reading, and the named vectors in `fit-cases.json` pin it. Frames are paid-asset frames, `jsRound` is editing §4.1, `n` is the window's length in source samples, `t0` and `t1` are the trims in frames, and `N = jsRound(SEAM_FADE × assetRate)`.
  - **Words and pauses.** A word covers frames `floor(start × assetRate)` to `ceil(end × assetRate)`, exclusive. A frame is voiced when its level, read as binary64, is at least `VOICED_FRAME_LEVEL`. Of two equally long runs the earlier is the pause. Punctuation is judged on the last Unicode scalar of the patch token. General Category comes from the platform (Swift `Unicode.Scalar.Properties.generalCategory`, C# `Rune.GetUnicodeCategory`). Both follow the UCD; the fixtures cover the characters that matter. The take's lead and tail are not pauses. Vectors: `pause-threshold-above`, `pause-threshold-below`, `pause-longest-run`, `pause-longest-run-tie`, `pause-frames-from-asset-start`, `pause-take-edges-are-not-pauses`, `punctuation-categories`.
  - **Edge pads.** Each `none` seam has its own pad, `max(0, jsRound(silence × assetRate) − f)`, where `f` is the frames between the trim and the nearest word span. Each pad stays at its own edge, `e` is their sum, and step 3 pads add to it. The window holds `jsRound(n × assetRate / sourceRate)` frames, and `ρ` is `e + t1 − t0` minus that. Vectors: `edge-start`, `edge-end`, `edge-both`, `edge-never-negative`, `edge-pads-beyond`, `edge-too-long`, `limit-pad-edge`.
  - **Limits.** A pause whose run is `L` frames may shorten by `max(0, L − jsRound(floor × assetRate))` frames. Lengthening repeats frames of the run once, so the repeated frames and one join must fit inside it: a pause may lengthen by `min(jsRound(PAUSE_GROWTH_MAX × assetRate), L − N)` frames when `L > N`, and not at all otherwise. Both floors exceed `SEAM_FADE`, so a shortened pause always holds its join. Vectors: `limit-punctuation-floor`, `limit-phrase-floor`, `limit-growth-max`, `limit-growth-run`, `pause-at-floor`, `pause-at-floor-lengthens`, `pause-run-shorter-than-fade`, `pause-run-equal-to-fade`, `pause-run-just-longer-than-fade`.
  - **Proportion.** In each round, every pause whose exact share (`amount × L / ΣL`, over the pauses still changing) passes its limit stops at the limit, all of them at once. When none passes, each pause takes the floor of its share, and the frames left over go one each to the largest remainders, ties to the earlier pause. An amount at least the group's total room fills every pause to its limit. Vectors: `redistribute-punctuation`, `redistribute-to-phrase`, `redistribute-together`, `redistribute-largest-remainder`, `redistribute-tie-earlier`, `pause-punctuation-first`, `pause-punctuation-versus-phrase`.
  - **Seams.** The incoming seam takes the odd frame or sample. A `gap` seam can lend `max(0, jsRound(silence × sourceRate) − jsRound(PAUSE_SLACK_KEEP × sourceRate))` source samples; `hard` and `none` seams lend nothing. Borrowing is exact when the window widened by both lends holds at least `jsRound(n × assetRate / sourceRate)` frames plus the remainder. The seams then borrow `jsRound(remainder × sourceRate / assetRate)` samples between them, at most what both can lend (Residual below may raise it); otherwise each lends all it can and the result is `changedDuration`. Pads are whole frames: up to `jsRound(SEAM_PAD_MAX × assetRate)` at a gap seam or take edge and `jsRound(HARD_SEAM_PAD_MAX × assetRate)` at a hard seam, beyond the edge pad. Vectors: `seam-borrow-both-gaps`, `seam-borrow-odd-sample`, `seam-borrow-passes-to-other`, `seam-borrow-hard-incoming`, `seam-borrow-none-incoming`, `seam-silence-within-slack`, `seam-pad-both-gaps`, `seam-pad-odd-frame`, `seam-pad-hard-passes`, `seam-pad-gap-to-hard`, `limit-pad-gap`, `limit-pad-hard`, `limit-borrow-slack`, `changed-borrow-at-limit`.
  - **Residual.** Only the borrowing step leaves a rounding residual, including when its first borrow rounds to zero: the widened window's frames minus the planned frames. It goes to the incoming pad unless that seam is hard or the pad would turn negative, then to the outgoing pad on the same terms. Next it goes to the tail trim, while the last word span stays inside the trim and the trim inside the asset, and then to the lead trim on the same terms. When none can take it, the residual is negative: the widened window is short of the planned frames. The seams then borrow the fewest more source samples whose widened window holds the planned frames, at most what both can lend and split again as above, and the residual, now zero or more, goes into the pad of the gap seam that borrowed, the incoming one first. Borrowing is exact only when the widest window holds the planned frames, so such a borrow always exists and a residual never refuses a take. A residual still negative is a planner fault, `fitTouchesVoice`. Vectors: `residual-incoming-pad`, `residual-incoming-edge-pad`, `residual-outgoing-pad`, `residual-outgoing-edge-pad`, `residual-tail-trim`, `residual-lead-trim`, `residual-unplaced`, `residual-raise-outgoing-borrow` and `residual-zero-borrow` (48 kHz asset, 16 kHz source, incoming pad 2 frames and borrow 1 sample).
  - **Edits.** An edit of `c` frames in a run that starts at frame `s` starts at `s + floor((L − c) / 2)`. A removal drops frames `[start, start + c)`, and an insertion plays them twice. The playhead jumps once, and the one join is centred on the jump: `floor(N / 2)` frames before it and `ceil(N / 2)` after. Edit and join cover `[start − floor(N / 2), start + c + ceil(N / 2))`, which lies inside the run.
  - **Times.** Each word moves by the incoming pad minus `t0`, plus the frames the edits before it add or remove. That offset is divided by `assetRate` and added to the word's aligned start and end in binary64. The word keeps its provider text and is `synthetic: true`. Both seam times are on the source grid, whether or not the seam borrowed: `windowStart = windowStartSample / sourceRate` and `windowEnd = windowEndSample / sourceRate`, in binary64. This makes an exact fit's `jsRound(outDuration × sourceRate)` equal the window's source-sample length, as required to render source video without changing the timeline (§8.9 step 1). `naturalOut` is `(e + t1 − t0) / assetRate`, and `residualSeconds` is the planned frames minus the widened window's frames, divided by `assetRate`. Last, each word's start and end `t` are clamped in binary64 to the output duration the recipe states (`outDuration`, §8.9.3): `min(t, windowEnd − windowStart)` for `exact` and `min(t, windowEnd − windowStart + residualSeconds)` for `changedDuration`, with the seam times above. The output's `jsRound(n × assetRate / sourceRate)` frames can last up to half a frame longer than the window, and without the clamp the last word could end after `outDuration`, which §10.5 refuses. An aligned word shorter than one source sample is invalid timing of the take and is refused before fitting with `invalidWordTiming`. Before constructing any plan, validation also checks the clamped words against all of §10.5: `end ≤ outDuration`, `samples(end) ≤ out`, `end > start`, `samples(end) > samples(start)` and `start ≥ previous end`. A clamp that would collapse the final word is refused with `invalidWordTiming`, never `fitTouchesVoice`. Vectors: `refuse-word-below-source-sample`, `refuse-word-straddles-source-sample`, `refuse-final-word-clamp-collapse`, `seam-times-off-grid`, `seam-times-borrowed`, `changed-longer`, `changed-shorter`, `changed-offgrid-hard-residual-eight`, `round-word-end-clamped`.
  - **Ties.** Every rounded quantity is non-negative, so each tie rounds up. The vectors put a tie in a take that is too long and in one that is too short, and in a borrow, an edge pad and the 22.05 kHz growth and punctuation-floor limits: the six `round-tie-*` cases. `round-unity-recipe-half-frame` also pins the unity recipe's asset-frame equation (§8.9.3, §10.5) at a half-frame tie.
  - **Inputs.** A `hard` seam has no outside silence, and every other seam has a finite, non-negative one. These are `invalidInput`:
    - a source rate below 1 Hz or above 1 MHz, so that no borrow overflows a 64-bit sample count;
    - a `synthToSynth` seam;
    - an empty window, or a seam sample off the window;
    - a left `none` seam whose window does not start at source sample 0;
    - an incoming gap silence that reaches before source sample 0;
    - a silence whose source samples or asset frames reach 2^53, or a widened window end whose source sample times the asset rate reaches 2^53;
    - an envelope at another rate, or with another count than the asset's whole 10 ms frames;
    - trims outside the asset, a tail trim at or before the lead trim, or a trim at 2^53 asset frames or more;
    - an asset of 2^31 frames or more.

    A take with no words refuses with `alignmentUnavailable`. A token count that differs from the word count, an empty token, or empty aligned word text refuses with `alignmentMismatch` (`refuse-empty-word-text`). Word spans out of order, empty, ending at 2^53 asset frames or more, or outside the trims refuse with `invalidWordTiming`. Each Core refuses these inputs with typed errors and never traps. Other input-refusal vectors: `refuse-synth-to-synth`, `refuse-gap-without-silence`, `refuse-hard-with-silence`, `refuse-negative-silence`, `refuse-take-start-off-zero`, `refuse-silence-before-take`, `refuse-empty-window`, `refuse-envelope-rate`, `refuse-envelope-length`, `refuse-asset-too-long`, `refuse-trim-outside-asset`, `refuse-trim-end-before-start`, `refuse-source-rate-too-low`, `refuse-source-rate-too-high`, `refuse-no-words`, `refuse-token-count`, `refuse-empty-token`, `refuse-word-before-trim`, `refuse-words-overlap` and `refuse-empty-word`. The three word-span refusals are cited under Times; the empty aligned-text refusal is cited above.
  - **Voice invariant.** Each Core and the reference check every plan before returning it:
    - both pads are non-negative;
    - the edits are in order and apart, inside the trims;
    - no edit or join overlaps a word span or a frame at or above `VOICED_FRAME`;
    - the pads, trims and edits add up to the output's frames.

    A failure is the typed `fitTouchesVoice`: a planner fault, never a property of the take. So every output sample outside the edits and their joins is a copy of its paid frame.
- **Vectors.** `fit-cases.json` (schema `voxclip-voice-lab-fit-cases/1`) holds named cases in eleven categories: pauses, limits, redistribution, seams, edges, changedDuration, rounding, residual, rates, spec15 (§15 test 4) and refusals. The rates cases put 22.05, 44.1 and 48 kHz assets against 8, 16, 22.05, 44.1 and 48 kHz sources: `rates-22050-in-8000`, `rates-22050-in-16000`, `rates-22050-in-22050`, `rates-22050-in-44100`, `rates-22050-in-48000`, `rates-44100-in-8000`, `rates-44100-in-16000`, `rates-44100-in-22050`, `rates-44100-in-44100`, `rates-44100-in-48000`, `rates-48000-in-8000`, `rates-48000-in-16000`, `rates-48000-in-22050`, `rates-48000-in-44100` and `rates-48000-in-48000`. The §15 test 4 cases are `s15-five-percent-longer`, `s15-five-percent-shorter`, `s15-one-word-hard-seams`, `s15-borrow-beside-pause`, `s15-forty-percent-longer`, `s15-partial-at-limits` and `s15-take-edge`. The property picks include those low source rates too. The file also holds 2,000 property cases from seed 20261027. Both Cores replay every case. For each plan they check again:
  - the voice invariant;
  - the centring and limits of each edit;
  - the seam limits;
  - the word and window times;
  - the full §10.5 word rule: `end ≤ outDuration`, `samples(end) ≤ out`, `end > start`, `samples(end) > samples(start)` and `start ≥ previous end`;
  - the output length: for an `exact` plan, `jsRound(n × assetRate / sourceRate)` frames and `jsRound(outDuration × sourceRate) == windowEndSample − windowStartSample` for the window it returns.

  `generate.py` writes the file byte-identically on every run.

#### 8.9.3 Fitted asset

At accept time, `VoiceLabSilenceFit` in each Media (`apps/macos/Sources/VoxClipMedia/VoiceLab/VoiceLabSilenceFit.swift`, `apps/windows/src/VoxClip.Media/VoiceLab/VoiceLabSilenceFit.cs`) writes a derived fitted WAV for each unrejected candidate whose plan pads or edits the take's audio. Before accept, Media renders the same audio to scratch for audition and for the QA pass (§8.11). The renderers do not change.

- **Source.** The SHA-256-verified private snapshot of the paid asset (§10.4). The fitted WAV has the paid asset's sample rate, channel count and sample format.
- **Content.** In order: the incoming handle, the incoming pad, the edited take, the outgoing pad and the outgoing handle. Every sample outside the edits, their joins and the pads is a bit-exact copy of the paid frames. On Mac since 2026-11-03, one exception: when the take's trim starts at the paid asset's first frame or ends at its last, and that frame is not silent (Eleven v3 stops mid-word), the take's own edge gets an equal-power fade of `min(jsRound(0.005 × a), L / 2)` frames, `L` being the take's frames between the pads: sin(π/2 · k/n) in, cos(π/2 · (k + 1)/n) out, so the edge sample is 0 and does not click against the silence beside it. Such a candidate is derived. Source frames are never shaped. Pads are silence; room tone is mixed under the whole window at render time (§8.7 step 3). The handles meet §10.5: they copy the paid frames beyond the trim, or continue the silence where a pad meets the seam. A provider take can end on its last aligned frame (Eleven v3 does) or start within a handle of its first one. TTS is silent outside its trim (§8.7 item 2), so the frames a handle needs beyond the paid asset are written as silence, and such a candidate is derived even when its plan neither pads nor edits. Mac since 2026-11-03; before that the fit read past the paid file and the take failed as `invalidAudio`.
- **Storage.** `<data>/VoiceLab/<projectId>/<assetId>.wav`, next to the paid assets. The file is immutable and SHA-256-bound, and `voiceLab.assets` lists it like any v3 audio asset. Undo and delete never remove it (§10.3).
- **Recipe.** `audio.assetId` names the fitted asset, `audio.trimStart` and `audio.trimEnd` bound the content between the handles, `audio.stretch = 1`, and `outDuration = plan.windowEnd − plan.windowStart`, plus `residualSeconds` for `changedDuration`. This subtraction and optional addition use binary64 exactly as §8.9.2 Times pins them, never samples divided by the source rate. The trims lie on the fitted asset's frame grid and satisfy `jsRound(trimEnd × a) − jsRound(trimStart × a) == plan.outputFrames`, where `a` is its rate. `recipe.chunks` keep the paid asset: each chunk's `assetId`, `assetSha256`, `requestId` and `seed` name the paid generation, while its assembled frames lie on the fitted asset's grid between the trims. The §10.5 unity frame-grid validation accepts this shape, and both renderers play it through their verified unity path. A candidate whose plan neither pads nor edits the take points `audio.assetId` at the paid asset itself. Either way, when a seam borrowed, the segment's replaced range and the chunk source bounds use the widened window.

**Proposed schema change (not adopted).** An optional audit record `recipe.fit = {"kind": "silence", "edits": [...]}` would keep the planner's edits, pads and borrowed samples with the recipe. A reviewer could then see what changed, and a missing fitted WAV could be rebuilt from the paid asset if both platforms write identical bytes. `shared/schemas/project.schema.json` has no such field: the recipe's `audio` object holds only the asset, trims, fit factor and gain, and the recipe allows no other properties. Adding it needs a schema revision. Until then, the fitted WAV's SHA-256 and the paid chunks are the record.

**Mac W4 boundary (2026-10-29).** Core returns only trim, gain, room-tone and fit analysis; it no longer carries a second fit/mix implementation. Media's `VoiceLabSilenceFit.prepare` takes `VoiceLabAssets.preparePaid`'s SHA-verified private snapshot, preserves integer PCM16/24/32 or IEEE float32/64 WAV frames and channels, and produces the fitted bytes once. `VoiceLabAudioRenderer.stageTake` writes those bytes to private scratch and composes the audition/QA mix at the paid take's rate using the renderer's existing equal-power and 50 ms room-loop math. Its unity export path is unchanged. `VoiceLabTakeRun.scratch(for:)` exposes the lease; `reject` and cancellation invalidate its scratch files, never the paid asset. `VoiceLabAudition` exposes play, stop, position refresh and completion, plus take/selection-change, rejection and session-end hooks for W6. No panel UI is added here.

`VoiceLabFittedAudio.publish` returns verified asset records and the unity audio, words, exact duration, widened source bounds and paid-identity chunks that W5 applies to its recipe. The project transaction belongs to W5; Media never lists a half-written file. The immutable writer uses exclusive partial files, file sync, exclusive rename, directory sync and SHA-256 readback. Injected failures after directory creation, partial creation, header, each PCM block, file sync, rename, directory sync and verification leave no final asset or a complete one. A post-rename failure preserves the complete file but returns no record to list. `shared/fixtures/voice-lab/fitted-asset-cases.json` and its README pin the cross-platform byte contract; both Media suites replay all cases.

#### 8.9.4 Listening check (release gate)

The fit policy ships only after the user's listening check passes (§14 S16). It uses the same setup as the earlier comparisons, and its pass criteria, below, are written down before any file is generated.

- **Material.** Six real passages in the user's own clone, in both languages if the user vlogs in both. Each language has at least one take that is too long (the fit shortens its pauses) and one that is too short (the fit lengthens them). At least one item must be a one-word patch with hard seams in connected speech, so that `HARD_SEAM_PAD_MAX` is heard.
- **Presentation.** Each passage plays in its full context: 2 s before and after, with the final seams and room tone, loudness-matched, in random order with hidden labels.
- **Variants.** X is the natural-length take (changed duration, no fit). Y is the silence fit to the exact window. Z is the ±3% micro-stretch, included only if that experiment is approved (§8.9.5).
- **Listening.** On the Mac's speakers and on headphones. For each item the user answers: natural or not; any metallic, robotic or echo sound; pauses natural or not; seam audible or not.
- **Pass.** Y has no reported artifact on any item, and its pacing is judged natural on at least 5 of the 6. Any failure names the pause rule to fix, and the §8.3 constants are tuned from the answers. Z is adopted only if the user cannot tell it from X and calls it artifact-free on every item.

#### 8.9.5 Micro-stretch (optional later experiment)

A micro-stretch of at most ±3% on the dry TTS, before room tone is added, with Signalsmith Stretch (MIT) or Sonic (Apache-2.0), may be tried later. It needs the user's approval, the blinded listening check (variant Z in §8.9.4) and a later ADR. Until then the §10.5 refusal stays. FFmpeg `atempo`, SoundTouch, Apple `AVAudioUnitTimePitch` and Rubber Band are not fit candidates.

Private take invalidation is explicit and idempotent: first stop every registered consumer, then remove both the fitted/mixed scratch directory and its private paid-snapshot directory. Retaining a stale take or snapshot handle never retains those files after invalidation completes. Every audition instance subscribes to its lease, including players in other windows; invalidation awaits their stop on the main actor without polling position. Published paid and fitted assets are untouched.

### 8.10 Seams

- Legacy recipes apply equal-power crossfades of `SEAM_FADE` at both seams, or `HARD_SEAM_FADE` at hard seams, centred on the seam. Gap and other non-hard seams keep this rule.
- New hard OUT joins fade generated audio out over 25 ms, ending at the last word's acoustic end. Matched source room tone fills the bounded reserve from that end to the join: min(140 ms, 20% of the source window's duration). Source fades in over 20 ms **starting at** the join. IN joins mirror this: source fades out over 20 ms ending at the join; generated audio fades in over 25 ms ending at the first word's acoustic onset, one bounded reserve after the join. Curves are equal-power sine/cosine. Source timing and video sync do not change.
- Store optional `seams.in/out.microPause: {wordStartSeconds, wordEndSeconds}` and `edgeGain: {in?, out?}`, whose entries are `{gainDb, wordSeconds: {wordStartSeconds, wordEndSeconds}}`. All times are output seconds relative to that side's join (positive IN, negative OUT), not 24 kHz asset frames. Both Cores preserve and validate them; both Media renderers replay them at the output rate, including 48 kHz. Omit absent fields. Recipes without them retain their old render path and bytes.
- Metadata is hard-only, finite, bounded by the patch duration (at most 290 s), and must match the recipe's first/last word within 1 µs. Require at least min(140 ms, 20% of the source window's duration) of edge silence with a 1 ms rounding allowance, unity stretch, gains from 0 through 6 dB, and matching gain-word/pause coordinates. Reject gains without the corresponding micro-pause and empty gain objects. The source-side fade is at most 20 ms and at most half the contiguous source run beside that join, rounded down to whole source frames; require at least 2 ms. Both joins sharing a short source run use this rule, so neither swallows the other's context. Less than 4 ms of shared source cannot hold both minimum fades and is refused. QA staging uses the same frame-count and equal-power curve against its available source context; final render resolves the actual kept source pieces.
- When Clean audio is off, inspect the closest unvoiced, non-word 100 ms source pause within 3 s of each join; tie-break by earliest start. Only when hard-join smoothing is on and at least one of those pauses has nonzero energy must the room-tone run exclude exactly-zero 10 ms frames. Otherwise retain legacy quietest-run selection: a noise-gated recording keeps a digitally silent bed, with zero gain and no ramp, rather than borrowing a breath or refusing the take. Excerpt decoding and preflight use the same flag-gated decision and closest-pause search. Match a finite run's K-weighted level to the finite neighbouring targets. The two targets can ramp linearly in dB across the patch. The gain limit is ±48 dB, not the legacy +12 dB ceiling. Targets stay at least 12 dB below speech; if only one side is measurable, use it for both sides. Without either, retain the run's measured level subject to that speech ceiling. A missing usable run remains the existing Clean audio recovery, not invented noise.
- Fill should match neighbouring source pauses within ±2 LU. The bed stays at weight 1 through the whole generated patch: clean generated speech, its 25 ms edge envelopes, and short inter-word gaps do not already carry the source background. The 20 ms source-side fades alone use complementary room-tone weights, `sqrt(1 − sourceWeight²)`, so there is no second bed under un-faded **source** speech. Do not duck the background during generated edge fades: that would create a new dip and a discontinuity at the word onset. Clean audio retains its explicit no-bed choice. The 50 ms loop crossfade is equal-power on both platforms for recipes with micro-pause metadata; Windows recipes without that metadata retain their historical linear loop and render bytes.
- Newly fitted Windows takes with the existing `hardJoinSmoothing` flag retain a 5 ms equal-power take-edge fade at each non-hard side whose paid PCM starts or ends on a nonzero sample, matching Mac. A hard side gives ownership to its micro-pause's 25 ms generated fade. Apply the short fade to derived PCM before publication, never to an old stored asset while rendering it. Flag-off Windows fits retain the legacy path and bytes.
- The plan's 5 ms join fades (`editing.md` §7.7) still apply at cut joins elsewhere.

### 8.11 QA checks (hard gates and advisory joins)

**Selected own voice (ADR-R51).** Both apps explicitly set the take input's generated-speaker policy for the selected, authorized own voice. Phrase patches and whole-clip revoice do not compare the generated speaker, wait for a short-take pool, or retry over speaker similarity. ADR-R40 still checks the source speech; consent, account ownership, pricing, word verification, clipping and join checks also stay. A matching paid take rejected solely by the old speaker check can be adopted at no synthesis charge, with a paid word check and fresh acoustic checks. A passing recipe stores `qa.outputSpeakerCheckSkipped: true`, with no speaker score, threshold, model, pass flag or `shortSpeech`. That is neither a measured pass nor an under-length exception. Both apps can automatically choose a passing selected-voice take and can reopen and render its recipe (`selected-voice-render-v3.voxclip`).

**Homophones of the asked words (2026-11-04).** Before the word check, a recognized token that is not itself expected is written as one of the phrase's replacement words (expected tokens the window's recorded words don't say) when both have the same letters-only Soundex key, at least three letters and at most two letters' difference in length (`VoiceLabTakeQuality.normalizingHomophones`). Scribe writes a brand it doesn't know as the word it sounds like ("Claude Code" as "cloud code"); such a take said what it was asked. The stored `transcriptMatch` / `transcriptExact` are the normalized ones, so the render validator agrees. A word check that fails for any other reason stays a hard gate; there is no "Use anyway" for it, because the recipe validator (both platforms) refuses a failed word check. Both Cores apply it (Windows `VoiceLabTakeQuality.NormalizingHomophones`, passed the window's replacement words by the take run) and replay `shared/fixtures/voice-lab/homophone-word-check-cases.json` (`voxclip-homophone-word-check/1`).

**Numbers however they are written (2026-11-08).** The word check aligns the script with what the recognizer heard on `SpokenNumbers` (`VoiceLabTakeQuality.wordMatch`): a numeral token on one side matches a run of English number words on the other when both say the same number. The readings are cardinals ("three hundred" 300, "two thousand and twenty six" 2026, "a hundred" 100, "one point five" 1.5), years read in pairs ("twenty twenty six" 2026, "nineteen oh five" 1905), digits read one by one ("one two three" 123), ordinals ("third" 3rd, "twenty first" 21st), and numerals with thousands commas and a decimal point. "$", "€", "£" and "%" match "dollar(s)", "euro(s)", "pound(s)" and "percent" / "per cent"; the unit word is optional on either side ("$300 bill" heard as "three hundred dollar bill"), and a different unit word stays unmatched. Two numerals match when they have the same value, so "1.5" is not "15" and "$300" is not "$30". The alignment maximizes the matched tokens on both sides (a plain pair counts 2, a numeral against n words 1 + n), and without numbers it is exactly the old longest common subsequence. `transcriptMatch` is (matched expected + matched recognized tokens) ÷ (all tokens), which is 2 × LCS ÷ (expected + recognized) when no number is involved. The short-phrase exact rule (5 tokens or fewer) passes when every token on both sides is matched. **Other languages** have no spelled-number tables: a numeral alone in a gap of the alignment facing 1–4 tokens on the other side, none of them a numeral or an English number word, is matched-unverified. It is neither matched nor a mismatch: its tokens leave both sides of the ratio, the exact rule accepts them, and the result counts them (`unverifiedNumbers`). Both Cores apply it and replay `shared/fixtures/spoken-numbers/number-cases.json` (`voxclip-spoken-numbers-cases/1`).

**New hard-join measurement.** For a micro-pause seam, compare voiced RMS of the
generated edge word (at most the closest 400 ms) with voiced source speech on
the other side (at most 400 ms). Exclude the reserved pause. Subtract the
unedited source's own voiced step in the same direction; tolerance remains
2 LU. A plain 400 ms momentary window crossing a longer pause is not this check.
Gap/non-hard/legacy joins retain their existing pause-aware loudness rules.

Also measure the reserved generated pause independently of the voiced edge:
IN covers the join through the start of the 25 ms generated fade; OUT covers
the acoustic word end through the join. Use K-weighted `generatedPauseLufs`
over that explicit span (at least 100 ms), floored at −70 LUFS, against the
closest neighbouring source-pause target on its own sample grid. Record the
larger of the speech-step excess and the absolute pause-level difference at
each seam. A difference above 2 LU is a join advisory, never a hard failure;
edge-word gain cannot conceal it. Without a measurable source pause there is
no invented pause target, and the voiced-edge check still applies.

Only if the new check exceeds 2 LU, match the edge word to the source speech it
meets: `G = clamp(source voiced RMS − edge voiced RMS, 0, 6)` dB, reduced so the
word's true peak cannot exceed −1 dBTP. Keep G flat except for a 20 ms
linear-in-dB ramp at the word's inner edge. Single-word two-sided gains combine
by maximum, never addition. Re-mix and re-check all affected seams after both
corrections. Gain lives in the recipe, never in fitted PCM. A remaining join
failure is still advisory; words, clipping, speaker and consent remain hard
gates. This local correction makes no provider request.

**Join advisory (3 November 2026).** Only a finite measured excess above 2 LU at a join is advisory. Such a take is **passed with advisory**. Amended 5 November 2026 (ADR-R39, user: "claude code should make the best decisions"): it is **chosen automatically** when it ranks best among the fitting takes, in the normal Rewrite flow as well as autopilot, and choosing it by its take number accepts it as well. The row reads `Take {n} · join may sound slightly louder` beside its ▶, without an alert or sheet. Playback does not select or accept it. The choice records that take's measured seams and the acceptance time, selects it, and leaves the normal per-take video-duration choice and **Use Takes** transaction unchanged. It does not claim that playback finished or that the joins passed. Clean passes still win best-take ordering at the same rank, even at a lower score. A later retry preserves the acceptance only for the same take ID and identical measured seams; changed seams drop it and the choice is made again. **Use anyway** stays only for one's own take whose length changes the video's duration.

Words/Scribe, clipping, speaker/voice (including pooled short-speech rules), alignment, consent, quote approval and use-time guards remain hard gates exactly as before. Missing or invalid loudness measurements remain failures; this policy does not waive incomplete checks or a hard failure accompanied by a join advisory.

Eleven v4 dialogue replies may omit `alignment` or return null. Both platforms use validated normalized timing mapped back to typed words in that case (Audio expressions). With both fields absent/null, the paid request remains recorded and valid PCM stays playable as unchecked audio, with no automatic retry. A take proceeds to QA only after validated typed-word timing and voice-segment bounds. Saved `.tts` recipes accept the exact dialogue endpoint `v1/text-to-dialogue/with-timestamps` only with `eleven_v4`; v4 on a TTS endpoint is `endpointUnsupported`. Other models keep the existing timestamped TTS endpoint contract.

Mac DEBUG/profile builds write redacted speech-validation JSON under the app log location, `Diagnostics/VoiceLab/speech-validation-<request-id>.json` (normally `~/Library/Logs/VoxClip/Diagnostics/VoiceLab/`; an isolated `VOXCLIP_DATA_DIR` uses its `Logs/` directory). Both speech routes record the route, model, typed text, joined original/normalized alignment text, character counts, first/last five original start/end times, PCM duration and all non-secret segment fields. The exact failed rule includes a zero-based Unicode-scalar index and both `U+` values for text mismatch, or the original alignment/segment entry index for timing/range failures. Audio, headers and credentials are excluded; registered secrets are redacted before encoding. A single INFO event says `voicelab dialogue validation failed check=<name>` without text. Diagnostic I/O cannot change the validation result or paid-audio retention. Release contains neither the evidence writer nor its destination override. This diagnostic does not relax alignment or substitute normalized metadata.

**Run continuation.** Ordinary failed takes, including QA rejection and malformed dialogue segments (`malformedResponse`), remain failed rows and the next independently quoted phrase proceeds. Missing/malformed original alignment (`invalidAlignment`) is the existing route-blocking exception: end the approved batch after that paid take because the current timestamped path has no alignment recovery. Account/auth, quota and consent failures also stop it. Retain completed rows and playable valid PCM/receipts, discard unused authorizations, and require a fresh quote and explicit approval for any later retry. Mac marks every remaining phrase in that batch **Stopped**, with the actual cause, rather than leaving it **Waiting**. Alignment copy names the model, for example `Stopped: Eleven v4 replies can't be checked yet. Nothing sent for this phrase. Try again after the timing issue is resolved.` Existing takes use `No new take sent for this phrase.` See the [probe analysis](../voice-lab-validation-probe.md); no comparison relaxation is enabled.

On Windows, a phrase's paid take counts toward retry completion and can be selected automatically only when it was made with the selected voice. Changing voices keeps earlier audio even when a replacement fails. Cancel stops the active batch without changing finished phrases' selections or readiness for **Use All**; a retry prices only unfinished phrases.

On Mac the inline phrase rows read `RewriteSession.takePlan` (`ClipTakePlan`), not the compatibility passage generator. The displayed action captures the held `approvalID` and passes it as `quoteID` to deferred start or phrase-only retry. Replacing, expiring or invalidating that quote requires fresh preparation and another explicit approval. A retry prepares one candidate for its phrase; it never regenerates another phrase. Stop drains the operation and ends audition without discarding completed takes. Every failure remains visible. A QA-passing changed-duration take is auditionable but left out of Phase 0 acceptance: no nonunity fitting or video-mode fallback is enabled. Future changed-duration rendering still requires an explicit, unremembered choice for each rewrite (§8.9).

Scribe QA is separately priced as `speechToText`/`scribe_v3`, but its bounded quote is included inside the approved run total, not approved after synthesis. The run reserves at most 290 seconds per QA request, including the half-second source context on each available side. A candidate whose final QA buffer exceeds that cap is invalid and is not sent to Scribe. The spend ledger retains the conservative quoted estimate only for accepted sends; it is not an actual provider invoice. Mac W4 reads back the private float32 scratch WAV containing the fitted audio, static gain, room-tone loop and centred seams. Scribe's PCM16 upload is encoded from that readback; mixed sample peak and seam loudness jump measure the same readback. Speaker matching and flatness still measure the ungained trimmed paid take, not source context or room tone. Scribe dispatch uses the same voice and current-input gates as TTS. Missing or malformed alignment remains invalid under §2.6. The §8.8 fallback is not enabled until its LCS tie-breaking and interpolation bounds at missing leading/trailing neighbours are defined precisely; no alignment repair is silently purchased.

The W3 input holds decoded source audio on the source sample grid, an already-placed window and complete patch text including bridge words. W4 owns bounded media extraction and scratch sizing; W3 bounds each paid candidate and its QA buffer as above. Source level and room tone are checked before any paid request.

**Short phrases when a generated-speaker check is requested (ADR-R37).** Scribe, clipping and loudness checks run for every completed take, including short ones, except that a take already rejected by generated-speaker extraction skips the paid Scribe request. Extract generated voiced samples using the same VAD. A take with at least three seconds of voiced speech keeps its per-take speaker check. Short takes wait for the run's voice check and cannot be selected while waiting. At the end of the approved run, or on Stop over completed takes, split the run's short generated VAD outputs into consecutive groups for the same consent record, closing each group at the first take reaching three seconds. Attach a leftover tail below three seconds to the preceding group. For each complete group, use the unchanged 3 s windows / 1.5 s hops and consent threshold. A measured mismatch adds `.speaker` only to its own group’s takes, retaining any independent words or acoustic failure. Never use source speech, pad or repeat a take, or generate extra audio to fill a pool.

If the completed pool still contains less than three seconds of voiced speech, record an unavailable measurement with absent speaker score. Its takes remain selectable only for an active own clone with `recordedStatement` or `projectAttestation` consent, after words and acoustic QA pass. Any measured mismatch for that record in the plan (a group or a long take) blocks this exception, including previously completed unmeasured rows, until a later approved run passes a measured check. A passing check in the failing run cannot clear it. Unmeasured takes require an explicit click and never displace a selected take automatically; automatic selection considers only measured passing takes. Inline copy is `Short phrase · words checked · voice checked across 3 takes` (actual count) or `voice couldn't be measured (under 3 s of speech)`; the latter also identifies the own-clone exception. Show successful pooled copy once per phrase, only for a take whose words and speaker checks passed. Waiting copy is `waiting for the voice check`. Preserve specific fatal errors when finalizing the local checks, and name consent/provider errors using their actual cause. This policy replaces the old short-speech refusal, without lowering the calibrated threshold.

The first plan quotes one take per phrase. `Try another` quotes exactly one more synthesis and its bounded Scribe request for that phrase, and needs a fresh priced approval. A short retry borrows only earlier generated voiced samples for the same consent record in this plan: that phrase's takes most recent first, then the plan's other takes most recent first. Stop at three seconds, truncating the final donor to the remaining frames. The new take receives that pool's verdict; donor takes retain theirs. Duration estimates are advisory for optional `Use surrounding sentence`; the short text and original reviewed source window remain allowed. The advisory uses `max(userRate, 20)` characters per second, subtracts the 0.03 s lead and 0.06 s tail allowance, and retains 80% as estimated voiced time. These conservative planning assumptions are not speaker thresholds. Existing accepted TTS word alignments supply `VoiceLabRateCandidate` measurements when available.

Windows uses the same pooled policy when requested (`VoiceLabShortTakePool`, `VoiceLabVoiceCheckSession`). The separate native Windows speaker-parity gate for consent and source verification stays in place.

If a measured generated-speaker score has already failed, skip the separate paid transcript check. Keep the speaker score and synthesis receipt; leave transcript evidence absent. Scribe used earlier to recover missing word timing is unchanged.

For the W3 transcript comparison, assign a Scribe word to the fitted patch when the midpoint of its recognised interval lies in the half-open fitted patch interval. The extra source context remains in the acoustical checks and upload but does not enter the intended-text token comparison.

1. **Re-transcribe** the final patched window, `[seamIn − 0.5 s, seamOut + 0.5 s]` of the mixed audio with the silence fit applied (§8.9), with Scribe v3 and `language_code`. A reply with a null or missing `language_code` takes the requested language; a different language still fails the check. Compare the normalised recognised tokens inside the window with the intended text, bridge words included:
   - for 5 tokens or fewer, require exact equality;
   - otherwise require an LCS ratio of at least 0.9 (`2 × LCS / (expected + recognised)`).
2. **No clipping.** The sample peak of the final mixed window, with the static gain of §8.7 item 2 applied, is below 0 dBFS. The window is the same span as item 1. The sample peak is 20·log10(max |x|) and is stored as `qa.peakDbfs`. There is no dynamic limiter: the true-peak cap in §8.7 item 2 is the only limit.
3. **Loudness jump (advisory).** A finite measured excess over 2 LU at either seam is a note on the take's row, not rejection; the take is chosen like a clean one when it ranks best (ADR-R39). The measurement and 2 LU threshold remain unchanged.
   - **Momentary loudness.** Momentary loudness is BS.1770-4: −0.691 + 10·log10 of the K-weighted mean square, with channel weight 1, over `round_half_up(0.4 × rate)` samples. The K-weighting runs over the mixed audio from its first sample, with zero filter state, so the audio before a window sets the filter state. Its biquads follow libebur128's bilinear-transform derivation (MIT), prewarped at each f0: the shelf at f0 1681.974450955533 Hz, gain 3.999843853973347 dB and Q 0.7071752369554196 with the mid-band numerator term Vh^0.4996667741545416, and the RLB high-pass at f0 38.13547087602444 Hz and Q 0.5003270373238773 with the numerator [1, −2, 1] not divided by a0. At 48 kHz this meets the published BS.1770 coefficients within 1e-6, and those coefficients are the normative anchor.
   - **Windows.** Measure `[seam − 0.4 s, seam)` and `[seam, seam + 0.4 s)` on the mixed audio's own sample grid. A window cut short by the audio's edge is shortened. If either window is then shorter than 0.1 s, the seam fails with `insufficientContext`.
   - **Floor.** Floor each window's loudness at −70 LUFS, the BS.1770 absolute gate. The jump is `|max(M_after, −70) − max(M_before, −70)|`. It is always finite, and two windows at the floor give 0. A cut from room tone to digital silence is audible, so it reads the room tone's distance from −70 LUFS, and QA can catch it.
   - **Against the source (Mac, 2026-11-03).** A seam sits in a pause or at a word edge, so one 400 ms side usually holds more speech than the other, and the unedited source steps there too: at the four seams of a live car-vlog review the source alone jumped 5 to 38 LU, so no take could pass. The take QA therefore also measures the two windows on the unedited source, over the same lead, window and tail on the same grid (`VoiceLabTakeAudio.sourceSeamSteps`). Both sides use the signed step `S = max(M_after, −70) − max(M_before, −70)` (`VoiceLabLoudness.seamStepsLu`; the jump above is `|S|`). A seam's value is how far the mixed step lies outside the interval between 0 and the source's own step: `max(0, min(0, S_source) − S_mixed, S_mixed − max(0, S_source))` (`VoiceLabLoudness.seamExcessLu`). So a seam passes when its jump is no larger than the source's natural jump at that point, in the same direction, plus the unchanged 2 LU limit. A step in the opposite direction counts in full, so a take far louder than the speech it replaces cannot pass by mirroring the source's step. A take louder than the speech it replaces, or room tone that stops where the source has background on both sides, still fails; a take whose speech starts a few frames later than the source's does not. **Pause joins (Mac, 2026-11-03).** The 400 ms windows read where speech falls, so a take that ends in a longer pause than the source leaves a quieter window before the outgoing seam and failed with no audible join (live take 3, 7.1 LU; a casual take ending 0.4 s before the source's next word, 31.6 LU). Pooled pause levels misread too: the unvoiced frames beside a join also hold inhales, a word's decay and the take's own onset, all below `VOICED_FRAME` (live casual takes, 3.0 to 5.0 LU with a continuous trace at the join). A seam whose **generated side** (after the incoming seam, before the outgoing one; `VoiceLabTakeAudio.generatedAfter`) is in a pause is therefore a pause join. That side is framed in 10 ms frames outward from the seam and keeps the unvoiced frames (RMS at or below `VOICED_FRAME`) up to the first voiced frame or 0.4 s; a run stopped by the take's speech leaves out the take's trimmed lead (`TTS_TRIM_LEAD`) before its first word, or tail (`TTS_TRIM_TAIL`) after its last. With at least 0.1 s kept, its level `L` is the K-weighted loudness of just those frames, floored at −70 LUFS (`VoiceLabLoudness.generatedPauseLufs`). The reference is the unedited source's own pauses at the seam, each framed the same way but read whole, to the first voiced frame or the edge of the audio QA holds, and counted when it holds at least 0.1 s: on the source side, which the join meets, and on the window side, the pause the take's pause stands in for. Their range `[P_min, P_max]` runs over the K-weighted loudness, each floored at −70 LUFS, of the 0.1 s spans stepping frame by frame through those pauses and of each pause's 30 ms next to the seam (`VoiceLabLoudness.sourcePausesLufs`, `VoiceLabTakeAudio.sourceSeamPauses`), so a breath that decays to the floor at the join, or the source's own step from its floor into an inhale, stays inside it (live 16:16 run, 3.6 and 6.4 LU with continuous traces). The seam's value is `max(0, P_min − L, L − P_max)`, with the same 2 LU limit (`VoiceLabLoudness.seamExcessLu`). Where the source side is not in a pause, the take's pause meets source speech and the onset or end of that speech is the join: the seam then also passes when the rule above passes for its 400 ms windows (live 16:16 run, 2.6 LU against the pause replaced, 0 by its windows). Room tone that stops, or sits louder or quieter than every part of the source pauses at the seam, still fails; a longer take pause, an inhale or a word's decay in the source does not. A take whose last word trails off before a hard seam inside connected speech is a real step and still fails (live 16:16 phrase 1, the take's last 0.4 s 7.7 LU under the speech it replaces). A seam whose generated side is not in a pause, or whose source has no pause beside it, keeps the rule above. Windows still compares the plain jump.
   - **Recipe value.** `qa.lufsJumpLu` is the largest jump over the seams whose kind is not `none`, and 0 when there is no such seam; on Mac takes it is the largest seam value, as above.
   - The shared vectors `shared/fixtures/voice-lab/audio-math-cases.json` pin every rule in §4.4 step 3, §8.6 flatness, §8.7 item 2 and this item; `shared/fixtures/voice-lab/audio-math-README.md` names the case for each.
4. **Speaker (only when requested by the take input).** A long take or short-take pool scores ≥ τ against the consent embedding. The explicitly recorded own-clone under-length exception above carries no measured score. The selected-voice flow runs no output speaker check under ADR-R51.

QA results are stored with the segment (§10.1). A candidate that fails is not offered. Newly accepted short takes add optional `recipe.qa.shortSpeech` evidence: `mode` (`pooled` or `unmeasured`), `recordId`, `consentMethod`, `voicedFrames` at 16 kHz, and `takeCount`. Pooled evidence requires at least 48,000 frames and a measured passing score. Unmeasured evidence requires fewer than 48,000 frames, own-clone consent, an absent score and `speakerPassed: false`. The evidence binds to the recipe's consent record; ordinary recipes without it retain the measured-score rule. Existing encoded recipes omit the optional field unchanged.

### 8.12 Accept

macOS take review retains at most three private scratches per phrase plus one staged/in-flight attempt across the serialized set runner. Evicting an unselected retry slot awaits its consumer-aware retirement before another attempt proceeds; the selected and other visible slots survive. Stop and invalidation drain that cleanup. Original/published paid assets remain retained. Late results from stale inputs cannot restore rows or playback; actual accepted request costs remain accounted.

macOS V19 routes the inline **Use Takes** action through `RewriteSession.acceptTakes` and the scoped C4 list overload. Publication of every selected fitting phrase finishes and is revalidated before one snapshot mutation includes the pending cuts and corrections. A stopped run may deliberately use only its finished fitting subset; a transaction never commits a prefix of the selected set. Refused/stale publication shows neither success feedback nor an undo entry. Changed-duration rows still cannot be accepted; the explicit future per-rewrite video-choice policy is unchanged.

After success, a six-second announced toast and the same host's in-use Voice rows show the actual accepted count. The footer reports actual take spend (including paid failed/retried attempts), or "Spend unavailable", and **Undo Voice**. This restores all voice segments, assets, cuts and fixes with the one scoped native undo; charges are not refunded. Feedback is in-memory and valid only for the accepted project/revision, with Undo also checking the top native action. It does not mislabel a later unrelated undo, survive a changed project, or fabricate success on redo. AI transcript tint/underline, viewer **AI voice**, export disclosure and optional post disclosure OFF by default reuse the existing implementations.

Accepting stores the segment (`kind: "tts"`, or `kind: "recorded"` for the user's own take, §8.13) with its assets, words, provenance and QA, as one undo step. `acceptAll`'s voice reference is optional: a set of only recorded segments adds none.

- While the segment is enabled, the source words inside `[firstWordId, lastWordId]` are covered (§10.2).
- [Turn off] keeps the segment but plays the source.
- [Delete] removes it.

`VoiceLabEditCommand.acceptAll(segments:assets:voice:)` validates the nonempty set (no overlaps, each recipe valid in the output scope) and applies it, with the review's cut and correction commands, as one undo step named "Rewrite clip {n}" (or "Rewrite {w} words", "Rewrite full take").

C4 stages all members before validation; a touching pair or full-take group need not be valid one member at a time. Any overlap among new members, or with an enabled stored replacement, refuses the whole review. The command reconciles identical stored assets, refuses conflicting or duplicate supplied IDs, and checks active consent for every unrejected own-voice candidate. `VoiceLabProject.validate(_:scope:accepting:)` prepares the completed output (including the review's cuts and corrections), requires every new segment to be enabled and wholly inside that output, and checks the alternatives' scope seams as well as the selected recipes. An empty list throws `invalidSegment` before any upgrade or consent-reference change. A failure records no edit or undo step. The single `accept` API is the one-element form.

On Mac, `EditorModel.applyVoiceLab(_:assets:voice:scope:localCommands:)` takes the complete list and its `RewriteScope`. Clip numbers follow the sidebar's kept-then-suggested order; selection counts include spoken words, and Full take uses its own name. It reduces the review's local commands in memory before acceptance, then calls `replace` once. AppKit receives that name through `setActionName`, so Edit > Undo, redo, segments, assets, cuts, corrections and document dirty state share one snapshot transaction. The single-command overload remains available for the passage workflow until V15/V19 switch their Keep path to the scoped list; it refuses `.acceptAll`. Sets must use the list overload with an explicit scope. Core's scope-free `acceptAll.actionName` is "Accept Voice Lab takes"; the app caller supplies the scoped Rewrite name above, including on Windows. C# W2b now implements the same `AcceptAll` transition, output-scope/alternative checks, and scoped-list history transaction. `EditorViewModel.ApplyVoiceLab(segments, assets, voice, scope, actionName, expectedProject, localOperations)` reduces local review operations and snapshots the original project once; its command overload refuses `AcceptAll`. `UndoActionName` / `RedoActionName` carry the caller's Rewrite title. `RewriteSession.GenerationInputAsync` runs the shared geometry-only `ValidatePlacement` against the locally edited project before reading source audio or preparing a takes quote; a predictable refusal appears inline. The returned fitted window is checked again before any take is published. Provider QA, generated alignment/duration and the resulting asset/recipe data can only be checked after generation. Take provenance stores the endpoint as a relative `v1/...` path so a provider receipt's leading slash does not cause a later acceptance refusal.

### 8.13 The user's own words and own takes (Mac, 4 November 2026)

A Rewrite phrase can take its words from the AI's suggestion, from the user's typed words, or from the user's own recording (design.md §6.3.8 "Your own words").

- **Typed words.** The text is the phrase's bridge words around the user's words. It is quoted, approved and voiced by the existing take path (§8.5–§8.11): the word check expects these words, and the automatic fixes (§8.2.2) never reword a phrase whose words are the user's own, or that the user is recording. Typing drops a held quote that is not paid; paid takes are kept.
- **Own takes.** A microphone take is a take source (`ClipTakePlan.Take.Source.microphone`) in the same plan, so selection, Use, Undo, video duration, lip sync, export and the paid-take rules are unchanged.
  - Recording: `VoiceMicrophoneRecorder`, mono 48 kHz, stopped at the gap plus 1.5 s or by the user.
  - Checks, all on this Mac (`MicrophoneTakeMaker`): on-device recognition (`AppleSpeechTranscriber` when its assets are installed, else the project's Whisper model; nothing downloads) gives the words and timings; they are timed as character alignment (`VoiceLabRecordedTake.alignment`) and the take is trimmed to the speech, level-matched to the source (§8.7), fitted (§8.9) and staged with the window's room tone and seams. The word check passes by construction (the words are what was heard); clipping and the join check (§8.11) are measured. There is no speaker check: it is the user's live voice.
  - The take has no receipt, quote or spend, and is never selected automatically.
  - Privacy: the recording stays on this Mac, in the project's Voice Lab asset folder, and is never uploaded, except to fal.ai when the user chooses lip sync for that phrase (§9). It needs no voice consent record: consent covers a clone of the voice, and this is the user speaking. Lip sync runs under the plan's own voice consent record, as for a cloned take.
- **Stored as `kind: "recorded"`** (project schema v3). Its recipe has `voiceSource: "own"`, `voiceRefId: null`, `consentVerifiedAt: null`; provenance `provider: "microphone"`, `endpoint: "local"`, `voiceId: "own-microphone"`, `region: "local"`, `consentRecordId: null`, no pace, the recognizer as `model`, and `cost.usd: 0`. Its recipe and caption words are the recognized words with `synthetic: false`; its QA has no speaker fields and passes the word rule of a `tts` recipe. A passage still needs its room tone. Accepting only recorded segments adds no voice reference.
- **Disclosure.** A recorded segment is real speech: it is not counted as AI-modified output, and alone it needs no AI MODIFIED label. Its lip sync, if any, is disclosed as `lipsync`.
- **Windows (4 November 2026).** Windows Core opens, validates, renders, saves and discloses a Mac project with a `recorded` segment unchanged (`recorded-take-cases.json`, `voxclip-voice-lab-recorded-take-cases/1`, `generate_render_recorded.py`). The Windows App has My words and Say it myself too (WASAPI recording, installed Whisper for the word check, the same take line and footers); Windows Rewrite has no lip sync, so its copy leaves that clause out. Native Windows runs are owed.

---

### 8.14 Revoice the whole clip (Mac since 2026-11-07, ADR-R46)

When a Rewrite changes much of a clip, patching each phrase into the recording sounds stitched. The whole clip can instead be said again in one AI voice, fitted to the clip's length and lip synced, so there are no seams. The decision and its rule are in [ADR-R46](../adr/R46-revoice-the-whole-clip.md); the panel is design.md R2 "How should it sound?".

Reopening Rewrite on a clip with a used whole-clip revoice starts from the recording's words. If the new whole-clip plan can replace all the earlier parts, it checks their replacement geometry before showing a price. The earlier voice and lip sync stay in the clip through pricing, generation and review. **Use Whole Clip** swaps them in one undo step; the earlier paid assets stay on disk. If Rewrite cannot replace the earlier revoice as a unit, it shows “This part was already revoiced. Undo that revoice to rewrite it.” with a free **Undo**. That action disables the overlapping revoice (all parts of a whole-clip revoice together), preserves its paid assets, and does not send a request.

1. **When.** Patching sounds stitched when the included voice changes re-voice at least 40% of the clip's spoken words, or at least 2 phrases can't fit their slot (`WholeClipRevoice.reason`). The Rewrite panel asks once per clip at the price step; ✦ Claude does it all decides by itself within its cap (ai.md §16.11).
2. **Script** (free). The clip's words in transcript order with every cut, correction and included rewrite applied (`WholeClipScript.assemble`). An insertion with no source words is left out (ADR-R42).
3. **Voice.** One voice for the whole script: this video's own voice (§6.13), else the anchor. The script is split at sentence boundaries into parts of at most 12 s of source and 1,000 characters, and the parts go through the take path as phrases. Since 2026-11-21 a part under 4 s of source (`minimumPartSeconds`) joins the part before it, else the one after, when the two stay within 1,000 characters (the joined part may pass 12 s), to keep small fragments together. Windows Core has the same rule (`WholeClipRevoice.MinimumPartSeconds`, `WholeClipScript.Parts`), and `whole-clip-revoice-cases.json` pins it. That covers placement (§8.4), the use-time guard before any price (§6.9, ADR-R40), length calibration (§8.2.2, ADR-R43), the take checks (§8.11) and the take journals. Placement joins touching windows, so contiguous parts are said as one take. The patch's own unpaid plan lets go of its quotes first.
   - **A clip that starts or ends mid-take** (2026-11-08). The first part holds the clip's first item and the last part its last, so whenever the clip opens or closes on a word that touches the one outside it, which Whisper's back-to-back word ends make the usual case, the part's seam is the clip's output edge (§8.4 step 1). Before that rule such a part was refused with `seamFadeCrossesCut(available: 0)`, and so was a patch-path change of the clip's first or last word.
   - **Parts tile the clip** (`WholeClipScript.hunks(words:cutWordIds:cutPauseIds:)`, 2026-11-08). Every spoken word is replaced, so no part may start or end beside a cut, where its seam's fade would have no kept audio (`seamFadeCrossesCut` until 2026-11-09; a seam at a cut now places, §8.4 step 5, and the tiling still keeps both seams on kept audio). The first part starts at the clip's first item and the last ends at its last, so cut words and events at the clip's edges go into them. Between two parts, from the last kept source word of one to the first kept source word of the next, the items in between (cut fillers, a rewrite's cut source words, events) go to the side of the widest gap, the earliest on a tie, so both seams sit in that gap on kept audio. A cut pause counts as no gap, because it keeps its breath only beside kept words and both of its neighbours are replaced. When the widest gap is narrower than `SEAM_MIN_GAP` (0.12 s), the two parts become one change. Two parts whose kept words touch keep their split, as before. Each hunk's spoken indices tile the clip's spoken words. The window geometry (§8.4) is unchanged; only the hunks the whole clip hands it change. Like any patch, the take is levelled against the speech beside the clip (§8.7 item 2), so a clip that is the whole recording stops here with that reason.
   - **Use the selected voice (ADR-R51).** Whole-clip parts follow the same selected-voice rule as phrase patches on both platforms (§8.11), independent of their edited layout. On Mac keep the picture and lip-sync preflight; the price covers one take and one word check per part, plus lip sync, with no retry reserve. Windows keeps its existing availability gates for whole-clip revoice and lip sync.
4. **Fit** (free, 2026-11-08: one timeline, ADR-R46). The voice as said (each take's speech between its trims) against the clip **as edited**: each part's window without the clip's own cuts inside it, the length the user sees. Clip speed scales both. Source time under the parts is never the measure: it includes every cut word and tightened pause.
   - **The layout.** Each part's take is fitted to its window as edited (`VoiceLabEditedLayout` on the take input, `VoiceLabNaturalPacing.layout`), at its natural pace. It keeps its own speech and pauses, from the clip's first word. When it is shorter, the difference becomes pause at sentence ends, each growing to at most the project's pause threshold (`edits.pauseThresholdSeconds`, the length the clip's own Tighten would cut). Then the voice may end on the clip's own last pause, up to the same bound, and the picture's end after that is trimmed. A voice a little longer shrinks its sentence pauses (to 150 ms at least) and gives back cut picture, from the latest cut. The picture is a `cut` recipe of the clip's own cuts at zoom 1, with no punch-in and no edge guard (§10, `EDITED_CUT_ZOOM`; up to 512 cuts). The render plays the clip's edited length, and nothing is retimed.
   - **Your own pace** (2026-11-08, MVP45, the user's decision). The voice is kept as generated (`eleven_v4` at provider pace 1.0, never stretched). A shorter take first speeds the picture up evenly by the clip as edited ÷ the take's natural length, from 1× to at most 1.2× (`WholeClipRevoice.pictureSpeed`, `maximumPictureSpeed`, `VoiceLabEditedLayout.maximumPictureSpeed`); the take is laid out on the sped-up length, so the bounded pauses and then the trim take only the rest. The picture is the same `cut` recipe at zoom 1 with `retimeFactor` = kept source ÷ output (above 1, at most 1.2, within 1e-6, `validEditedCuts`), and every mapping of the piece scales its kept offset by output ÷ kept (`VoiceLabOutputPlan.cutScale`; the lip-sync window, the Mac's `CompositionVideoSpan` and Windows' `VoiceLabVideoFraming`). A sped picture with no cut to carry it is laid out at 1×. A pause's jump cut never speeds up. Both Cores replay `whole-clip-speed-cases.json` (`voxclip-whole-clip-speed/1`). On the user's clip, a 20.2 s take for 31.2 s as edited plays the picture 1.20×: 24.1 s of output over 28.9 s of picture, 2.2 s trimmed (7.0 s at 1×).
   - **The verdict** (`WholeClipRevoice.fit`). Within ±8%: "video matched (−1.3%)". Shorter: "laid out on the clip's pauses (−14.0%)", never a longer wording. Once the picture is sped up, the line names the speed instead: "picture 1.20× and laid out on the clip's pauses", or "picture 1.12× to fit" when the speed-up alone fills the clip (`spedCopy`; under 1.005× the plain verdict stays). More than 8% longer: the measured-wording round (`voice-rewrite-shorter-measured.json`, the whole clip as one line with its measured take and video seconds) asks for a **shorter** wording of about `words ÷ factor` words, at most twice.
   - **Check before paying.** The free checks run before the first voice of every script, after Start Over or a paid lip sync too; only parts already paid for that script skip them (2026-11-21). The card offers **Add fal.ai Key…** in place of a price without a fal.ai key. A run then checks, in order: the source and the clip's length (`LipsyncWindowPreparation.preflight`, §9.4 item 1); the script's calibrated estimate against the clip as edited; and, at the Voice step, the fal.ai key again, before any voice is paid. An estimate more than 8% over asks for a free shorter wording first, which counts as the Fit's first round ("Fit · ≈ 0:35 for 0:31 of video · asking for a shorter wording before the voice (≈ {n} words)"); with no AI connected the script is voiced as it is and Fit decides. When no shorter wording comes back, nothing is paid: "The script would run about {m:ss.s} for {m:ss.s} of video, and no shorter wording came back, so no voice was made." A reworded script is voiced only when its speaking-rate estimate, scaled by the measured voice, comes in at or under the clip as edited plus 8% (`rewordFits`). Otherwise the step stops with no new voice: "The shorter wording would still run about {m:ss.s} for {m:ss.s} of video, so no new voice was made." After two rounds the panel says "The new voice runs {m:ss} for {m:ss} of video, longer than the clip can hold."
   - **The picture is checked at Fit** (2026-11-08, MVP45). Fit passes only when every part's picture can be matched to its laid-out take through Rewrite's duration path (source or the sped cut, prepared) and the lip sync's free checks pass on this Mac: the source's upload size (`LipsyncWindowPreparation.uploadSize`), a fal.ai key, a merged window of 3–300 s and its price. Otherwise it stops at Fit with that reason and no lip-sync call: "Part {n}'s picture can't be matched to its voice on the clip as edited. Nothing was sent for lip sync.", "The picture couldn't be matched to the voice: {reason} Nothing was sent for lip sync.", or "Couldn't lip sync: {reason} Nothing was sent to fal.ai.". Each match first forgets an earlier failed preparation, so a retry prepares the picture again. Without a fal.ai key no voice is paid for.
   - The user's MVP44 clip is the shared vector: 49 words, 0:31.4 as edited over 48.6 s of source, a 27 s voice. It is laid out, where it used to ask for about 88 words, then about 124, and stop after three paid voices (`whole-clip-fit-cases.json`, `usersClip`).
5. **Lip sync.** One job over the merged window, quoted on the clip as edited plus Rewrite's one-second handles and, once Fit has the picture, priced on the sped-up picture's output plus the handles, through §9 and Rewrite's lip-sync session, with `fal-ai/sync-lipsync/v3` only (sync-3, $8 a minute from `shared/catalog/voice-lab.json`). The recipe records the model the job ran, and the record's `videoRetime` the picture's speed (0.92–1.2). The window is sent at the source's oriented size scaled to the compositor's 1920-pixel bound (a 4K camera file at 1920 × 1080; before MVP45 every 4K source was refused here as `unsupportedVideo`), without the clip's controls, effects, captions or music, which the compositor applies once over the lip-synced frames (§9).
6. **Reuse completed work.** A completed voice is reused while its script, voice and model are unchanged; a completed lip sync while its voice, retime and model are. On a partial voice failure, keep the verified parts for that same plan and quote only the parts still missing a verified take. A fresh quote above the displayed voice price stops before dispatch and requires another click at the updated price. Cancel or a failure keeps the clip unchanged and shows total spend separately from the retry price. A rejected paid take still counts as spend. On Mac a picture-only retry keeps the paid voice in this editor session: it cannot reword or buy more speech, and a changed source word map invalidates reuse even if the spoken text is identical. While the whole clip is running, stopped, or in review, its card owns the actions; starting phrase takes is a separate, explicit choice. An upload or definitive refusal before queue acceptance is not a paid job. A lost submission receipt leaves billing unknown: check the fal.ai request history. The editor does not add the quote to known spend; only the user's **I Checked fal.ai · Lip Sync Again** starts another job (2026-11-21). It is priced "(fal.ai may charge twice)", or "free" when that lip sync is already in the ledger over this voice and picture, and then it only puts that lip sync back. Claude mode stops its batch rather than buying phrase voices against a budget with an unknown charge.
   - **Repeated word check failure (Mac).** Two distinct takes for the same part or changed phrase, with the same words and selected voice, fail the word check: stop quoting that wording for that voice in this Rewrite. Keep both paid takes and any verified parts; a provider failure or another check does not count. The whole-clip card names the failed part and offers **Voice Only the Changed Phrases** and **Edit the Words**, with no priced retry. An affected patch phrase offers **Edit the Words** and **Keep original words** instead of buying another take or automatically rewording it.
   - **Stale means a real edit** (2026-11-21). The whole clip's voice and lip sync are current while Rewrite's `voiceSpendCurrent` holds, the clip's `voiceTakeIdentity` is the one the plan was made over (`RewriteSession.wholeClipInputsCurrency`, §8.15), and the chosen voice is the one it was made with. A save, music, captions, colour, the tab or the AI never make them stale. Before, the plan compared the raw project, so after an autosave every Try Again stopped on "The rewrite changed".
   - **What a retry keeps.** The voice is kept for a retry after a lip-sync stop, or after a Fit stop once the picture was matched. A plain stale stop means the plan was let go with nothing paid in it: the session drops that voice, and Try Again makes a fresh one. A paid lip sync survives Try Again and the sync-3 upgrade: the plan's applied entries are put back (`RewriteLipsyncSession.restore`). Use puts a paid lip sync back first, or puts nothing in and stops with "The paid lip sync is no longer on the clip's parts, so nothing was put in. Try Again puts it back for free." (`Stop.lipsyncMissing`). A cancel keeps billed results: "Cancelled. fal.ai finished the lip sync (≈ $x); it's kept, so Try Again is free."
   - **A paid voice is never "not sent".** When the user edits what the paid voice was made from (its words, cuts, pauses or corrections, the source or clean audio), or chooses another voice, the stop is `Stop.voiceInputsChanged` and says so (design.md R2 "How should it sound?", Stopped). Undo, or that voice again, brings Try Again back. Otherwise **Start Over · ≈ $y** prices the clip as it is before it runs: over the clicked price nothing is let go or paid and the stop shows the new price for its own click; within it, the voice that no longer matches is let go, its cost staying in Spent so far. The card prices a stopped clip again when its script changes.
   - **Spend.** `spent` and `voiceSpent` add the current plan's paid parts of an unfinished voice (`unsettledVoiceSpend`) and what was let go (`retiredVoiceSpend`). `heldVoiceSpent` is the voice still held; "(drops the paid voice)" on the patch and the inputs-changed check read it, so a voice let go by Start Over counts only in Spent so far.
   - **A shorter wording waits for its own click.** A manual run voices a shorter wording under the click's approval only before any voice was paid (the check before paying) and only when it costs no more than the clicked voice. After a paid voice, the shorter wording waits (`Stop.shorterWordingReady`) for **Voice the Shorter Wording · ≈ $y**. An automatic run voices one only when its price, with the lip sync still due, fits what is left of its budget. A Fit stop a shorter wording could pass offers **Shorter Wording · free** while a round is left, and only when an AI is connected.
   - **Use the Voice Without Lip Sync** (lead decision, 2026-11-21). A paid voice for this script whose lip sync can't run (the run stopped at the lip sync, or at Fit on the lip sync's own check) can go in for free as ordinary Voice Lab segments over the matched picture: the source, a cut or VoxClip's own retime. No `wholeClipRevoices` record is written, so the project format is unchanged, and the mouth won't match the words. Only the user's click takes it.
   - **A failure says why.** A part that can't be placed names itself: the refusal's own copy (`VoiceLabWindowRefusal.copy`) after "Part {n}:", or "Part {n} can't be joined to the recording there." (with "it is too close to the start/end of the take" at a take edge), then "Nothing was sent." Other errors use Rewrite's copy (`RewriteSession.refusal`, which falls back to `UserMessages.message`); only lip-sync errors use the lip-sync line, with the job's own reason (`RewriteLipsyncSession.reason`, which now names a window that can't be prepared and one outside the provider's limits). A stop carries the error that actually failed (`Unmatched`, `LipsyncFailed`, `Stop.pictureUnmatched`), so its log line names that case, never `noVoice`: `whole clip failure step=lipsync type=LipsyncPreparationError case=unsupportedVideo`. Each failure writes one `voice-lab` log line: `whole clip failure step=voice type=ClipTakePlan.Failure case=placement.geometry.seamFadeCrossesCut part=2`, with no transcript text.
   - **Try Again only when it can succeed.** A stop that would only repeat (a part that can't be placed, nothing to voice, too many parts, or any other stop before a paid request: the Script step, the take plan, the use-time guard) offers **Voice Only the Changed Phrases** and no priced Try Again. A picture that can't be matched, a lip sync that failed on this Mac (its window couldn't be prepared, outside the provider's limits), a lip-sync submit fal.ai refused for its media (HTTP 422), a lost submit answer and a paid voice that no longer matches repeat too. A missing fal.ai key offers **Add fal.ai Key…**. Four Voice-step stops wait for their cause to change instead (2026-11-21, `waitsForReadiness`, `Backend.voiceReadiness`): no voice chosen (`voiceMissing`), Voice Lab not ready (`unavailable`), a project that can't be edited now (`locked`), and an edit of the clip since the Rewrite (`rewriteChanged`). Until the cause clears the card offers the patch only, then Try Again comes back. A network or provider failure and Cancel keep **Try Again · ≈ $x** as the primary, until the same stop comes twice in a row: then the patch leads and Try Again comes second (`Failure.again`).
   - **A Fit stop doesn't repeat** (2026-11-08). After a voice that can't fit or a reword that came back too long, while the clip's script is unchanged, the primary is **Voice Only the Changed Phrases** and **Try Again · ≈ $x** comes second (`WholeClipRevoiceSession.repeatsFit`). A changed script puts Try Again first again.
   - **Claude mode** patches the changed phrases on its own after such a stop only when nothing was paid. A stop that holds a paid voice or lip sync stays in Rewrite for the creator, and nothing is voiced on top (§8.17, 2026-11-21; this replaces "a Fit stop patches too, its voice's cost charged to the run").
7. **Review and Use.** ▶ Play the result, A / B with the recording, and the match line: "Sounds like you: 0.81 · siim's earlier takes 0.54 · your real speech 0.86". It shows the voice's take-match score (`VoicePerVideoMatch`, §6.13 item 8, averaged over its takes), the anchor's baseline (§6.13 item 9) and, when measured, the real speech. **Use Whole Clip** is one undo step: Rewrite's commit of the segments plus the project's `voiceLab.wholeClipRevoices` record (ADR-R46 item 6). Removing that clip or one of its segments, or replacing the transcript, drops the record in the same edit, so the project keeps validating, saving and rendering; the segments stay as voiced patches. **Undo** on Review keeps the original audio and video.
8. **Disclosure.** A revoiced segment adds the kind `revoice`: the chip reads "Voice and lip movement generated with AI" and the post text "Voice and lip movement generated with AI." (§11). The stage's AI voice tag covers the whole clip.

**Windows (2026-11-24).** Rewrite has an inline manual whole-clip card with the full script, a priced approval for the voice and edited picture, progress and Stop. Core assembles and places the script, fits natural-speed speech to the edited timeline and plans merged lip-sync windows. Media reuses the guarded take runner and journals, saves the completed voice draft by clip inputs and script, and keeps accepted fal.ai jobs and their downloads. Recover saved whole-clip voice brings back an unused matching voice, even after reopening the project; continuing recovers accepted jobs without another submit. An unconfirmed submit is never retried blindly. A/B compares with the recording; Use applies the edits, segments and whole-clip record in one undo step. Use the voice without lip sync omits that record. Redo Lip Sync Only prices only a new sync-3 picture and keeps the voice. Under ADR-R51, a take in the authorized selected voice is never rejected or retried for generated-speaker similarity, and its recipe records `qa.outputSpeakerCheckSkipped: true` instead of a score or a pass. Consent, provider account ownership, source-use verification, and word and acoustic checks still apply. The native gate for source-speaker verification remains closed until its Windows VM pass. The manual Windows path stops on wording that cannot fit; it does not run Mac's shorter-wording rounds or Claude mode's automatic switch. See [the Windows contracts](../../apps/windows/CONTRACTS.md) for the native checks and remaining differences.

**Redo a used take (Mac and Windows).** The used version stays in the project until Use on the candidate. Redo Voice and Lip Sync quotes fresh synthesis, word checks and lip sync. Redo Lip Sync Only rebuilds the input from the project's saved voice and picture recipe, and prices and runs sync-3 without another speech request. A saved lipsync-2 take still opens, plays and exports unchanged; only a deliberate redo creates a sync-3 candidate. A redo from a used version is distinct from Try Again: the journals keep the new attempt apart from its predecessor, and retries can recover its paid work without buying it again. The same actions are available in Full Take and clips after reopening, with no AI request needed to open Voice.

### 8.15 What counts as an edit (Mac and Windows, 2026-11-21)

Paid voice work stays current until the user changes what it is made from. Before, a takes plan compared the whole project, so a save (its `modifiedAt`), a music track, a caption, colour or clip-control change, a tab switch, another AI model or Claude mode's own edits made paid takes stale, and Use then retired them.

1. **What paid voice work is made from.** Patch takes, an accepted surrounding sentence, a whole clip's voice and lip sync are made from `Project.voiceTakeIdentity(scope:enclosingClipID:)`. That is `rewriteInputs` with `voiceLab.cleanAudio` kept, a missing value read as off, because clean audio changes the source a take is fitted to.
   - It keeps the transcript; the media apart from its relative path; the scoped clip; its cuts, pauses and corrections (a selection also keeps its edge pauses); the pause threshold; `voiceLab.segments` and the whole-clip records.
   - It counts only cut edges that change the scope’s own cut intervals (editing.md §5.10). It compares the planned boundaries on the source sample grid, not the stored times. A key held for another scope does not count while it is inactive here. If an edit activates that key and moves this scope’s edge, the paid work goes stale. Windows writes whole-clip checkpoints with the current identity and can recover checkpoints keyed by stored times when their scoped cut plan matches. The Mac saved-proposal digest still uses the text Rewrite inputs.
   - It strips `modifiedAt`, `savedBy`, the media's `relativePath`, `title`, `schemaVersion`, `extensions`, `activeClipId`, `music`, `captions`, `clipStyle`, `motionCues`, `clipControls`, `clipEffects`, `captionTranslations`, `contextDemo`, `agentThread` (an agent turn's changes count by what they change, never by the chat that records them), `export`, `share`, `ai`, the Voice Lab `assets`, `voices` and `videoAssets` catalogs, and `speakingRateSamples` (VoxClip's own calibration writes). `rewriteInputs` now strips `clipStyle` as well.
   - Lip sync never reads clip controls, effects, captions or music: `LipsyncWindowPreparation.uploadRequest` takes them off the upload, and the compositor applies them once over the lip-synced frames.
2. **When a takes plan is current** (`RewriteSession.staleCause` against the plan's `TakePlanBasis`), all of these hold:
   - Rewrite is open and the project is editable;
   - `voiceSpendCurrent`: the scope's inputs are unchanged, and the AI connector is not read;
   - the voice identity, the session's revision, its pending free changes and the reviewed changes are as at plan time;
   - the takes' windows have not moved (item 4);
   - the inclusions and the proposal's changes are as at plan time;
   - the voice is the same, and the model is the plan's own model, including one set by `changeModel`;
   - no wording fit or re-ask is running;
   - Voice Lab Rewrite is on, ElevenLabs consent is given, and the region is unchanged.

   The AI connector is read only by `current`, for proposals, consent and asking again.
3. **An accepted surrounding sentence** keeps the project it was reviewed with while the voice identities match. The rest of its request (scope, hunks, inclusions, reservations, revision, voice, model, region, contentKey) compares as before.
4. **An edit outside the scope** keeps a plan that holds paid patch work, with its lip sync and sentence, and a running lip sync goes on. The review is rebuilt off the main actor. When that moves the plan's windows, the takes are stale (`takeWindowsMoved`) and the footer asks Keep Working or Discard Takes (item 6); an undo that moves them back makes them current again. A plan with nothing paid is priced again, as before. A whole clip's paid voice alone is not paid patch work (`hasPaidPatchWork`), so it never makes the patch ask about takes that don't exist.
5. **A stale check never retires paid work.**
   - A stale Use (`acceptance()`) throws without invalidating the plan.
   - A paid row that lands while the plan is stale is kept (`madeBeforeEdit`): listed with the phrase's takes, never chosen automatically, never evicting another take, and selectable by a click once the plan is current again. A line under the phrase's take buttons names it (`DirectorTakeRows.madeBeforeEditLine`): "Take {n} made before your edit", or "Takes 1 and 3 made before your edit". Its VoiceOver label ends ", made before your edit" (`takeLabel`), and its tooltip adds "It was made before your edit: undo the edit to use it." (`takeHelp`). A whole clip's plan takes such parts as its own once current (`acceptTakesMadeBeforeEdit`, §3.4 item 9).
   - Stale paid takes still play: listening is free, and `playTake` refuses only a retired plan's takes. Buying another take (the priced take button needs the plan's `stillCurrent`) and the phrase's lip sync (`mutateLipsync`, `playLipsync`) wait until an undo makes the plan current again.
   - A row is retired only on a revision mismatch or a retired plan. A publish while lip sync is busy throws `lipsyncBusy`.
   - Leaving out a voiced change that has paid takes makes the plan stale and asks; including the change again makes it current.
   - A named stop (`ClipTakePlan.StaleStop`, causes words, beside, inclusion, voice, model, settings, busy and locked) says what changed and the way back (design.md R2 "Stale paid takes"). The plain `Failure.stale`, for the plan's own checks and for a plan no session names, claims no paid takes and no edit: "The words, cuts, voice or model changed after these takes were planned, so nothing more was sent for them."
6. **Discard Takes** is the one way paid takes go apart from closing (§8.16). It is asked on a stale Use, on a change left out, on moved windows and on a Make Takes refused over stale paid takes, never in R3. It stops a running plan, drops the plan with its takes, lip sync and sentence, invalidates the generation and prepares a fresh price. The takes' journal entries stay (§3.4 item 7).
7. **A whole clip** is current while `voiceSpendCurrent` holds, `voiceTakeIdentity` over the clip is the one it was made from, and the chosen voice is the one it was made with (§8.14 item 6).
8. **Windows.**
   - Core `ProjectVoiceTakeIdentity` (`RewriteInputs`, `Of`, `Key`, `IdentityKey`, `RewriteInputsKey`) replays `shared/fixtures/voice-lab/voice-take-identity-cases.json` (`voxclip-voice-take-identity/1`, 39 cases built on `fixtures/music/music-project.voxclip`; the six `cut-edge-*` cases pin the cut edge rule and `agent-thread` the thread rule).
   - `EditorChanged` closes the Rewrite only when `RewriteInputsKey` changes. Otherwise it moves the session to the edited project. With no paid takes the review is rebuilt and every window whose phrase did not move is kept. With paid takes, `TakeWindowsMoved = !SameWindows()`, and the review line reads "The words beside {these words | clip N | the full take} changed after these takes were made, so they can't go in as they are. {Your paid take is kept | Your N paid takes are kept}: undo the edit to use {it|them}."
   - `GenerationIsCurrent` is `VoiceSpendCurrent && !TakeWindowsMoved && …` and doesn't read the connector. `SettingsChanged` closes the session on a connector change only when there are no paid takes. A Windows save does not replace `Editor.Project`.
   - Windows has no Discard Takes button yet.

### 8.16 Nothing closes over paid work (Mac, 2026-11-21)

Close, Esc, the panel's X, a scope switch, Rewrite Again, closing the project and Quit used to drop unused or running paid takes, a whole clip's voice or a lip sync without asking, and the next run paid again. The questions and their copy are design.md R2 "Closing Rewrite".

1. **What counts** (`RewriteSession.hasUnusedPaidWork`): `hasPaidWork`, less a used whole clip's lip sync, which its plan still lists as applied after Use, plus the paid takes a restored proposal saved before VoxClip closed while they wait for Make Takes (`restoredTakesPending`, §3.5 item 8). `hasPaidWork` is:
   - the patch's running or paid takes while its plan is not retired, the generation's takes, and the plan's lip syncs, running or applied (`hasPaidPatchWork`);
   - a whole clip's lip sync, running or applied;
   - a whole clip's voice that is running, or paid (spent > 0) and not used.

   Nothing counts once Use put the work in the project (`paidWorkUsed`). A whole clip holding only a voice adopted for free (spent 0) holds no paid work.
2. **Closing asks.** `EditorModel.closeRewrite(returnFocus:) -> Bool` asks inline and returns false while `asksBeforeClosing` (`isOpen && hasUnusedPaidWork && canAskAboutPaidWork`); Discard and Close then closes. `discardRewrite(returnFocus:)` closes without asking: a close the user already confirmed, the editor closing, and DEBUG scenes that discard on purpose. Any new code that closes a Rewrite calls `closeRewrite` and checks its result. These ask:
   - Close Rewrite, Esc in the panel or the transcript, the panel's X, Done, Stop, R3's Close and a tab's ×;
   - choosing a relink or starting re-transcription: neither goes ahead under an open Rewrite. Keep Working leaves the media or transcript unchanged. Re-transcription suspends an unpaid review and restores it on cancellation or failure. A video that goes missing or is unreadable instead stops Rewrite without asking or removing its saved paid work;
   - Remove or Dismiss on the Rewrite's own clip (its tab, or the clip it rewrites); nothing is removed before the answer;
   - Rewrite on another scope, and Rewrite Again or R0's Use {name} after the AI changed, ask "Start a new Rewrite and discard {summary}?" when they would replace paid work. With the same AI, Rewrite Again asks about the changes only when they hold paid phrase work or user-edited wording. When only a whole clip's paid work would go, the question names that work. An untouched reply with no unused paid work never asks;
   - Close Project, and opening, importing or recovering another project, before anything freezes, saves or closes;
   - Quit, which cancels the termination and asks before the unsaved-documents review.
3. **Keep Working** is the default for Return and Esc and changes nothing. Discard and Close (Remove, Dismiss, Rewrite, Quit) discards the Rewrite at once and goes on with the same action.
4. **The question shows where it can be answered.** The viewer is shown, the project comes out of Home or Recent, the session's own tab comes forward, then the Rewrite job, and VoiceOver announces the question. A close the app starts never replaces a question already up (a price to approve, a provider to allow): that question stays and comes forward, and the close waits.
5. **A Rewrite on no tab.** A session whose clip went away without Remove or Dismiss (an Undo, a Make-it inverse) can't show a question, so it closes, the status bar says "Rewrite closed with its clip, discarding {summary}.", and one `voice-lab` line without text is logged. Nothing waits on it: not another Rewrite, Make it postable, Close Project or Quit.
6. **Leaving the project.** The project that would replace the open one waits open for the answer, even an untitled one with no file or autosave (`WorkspaceShell.holdsForPaidWork`). Keep Working keeps everything and refuses the waiting project as its caller would: it closes it, or keeps a recovered autosave for later. Discard and Close discards the Rewrite at once, then the same close or open goes on; its own save prompt can still cancel the leave, with the Rewrite already discarded.
7. **Quit** asks in the first open Rewrite holding paid work, in the main window or any open project (`rewriteHoldingPaidWork`). Discard and Quit discards that Rewrite and quits again; a Rewrite with paid work in another open project then asks in turn.
8. **Revert** (2026-11-21). File › Revert, a version from Browse All Versions and a change on disk go through `VoxClipDocument.revert(toContentsOf:ofType:)`, which asks "Revert the project and discard {summary}?" (`CloseReason.revert`, [Discard and Revert]) while `asksBeforeClosing`, and cancels the revert until the answer. With another question up in Rewrite, that one comes forward, the status bar shows `revertWaitsNotice` as the editor's Rewrite notice (`EditorModel.rewriteNotice`) and VoiceOver hears it, and once the question is answered the notice goes and the revert runs again (`whenQuestionAnswered`). `reloadFromDocument` then discards only what the creator let go. The manual voice picker and `generation.chooseVoice` lock over any paid work (§3.5 item 10).
9. **The AI changed.** A change to `llm.connector`, `llm.model.*`, `llm.baseUrl.*` or `llm.cliPath.*` (Settings, the AI picker) closes Rewrite only when it holds no paid work: `AppModel` calls `EditorModel.rewriteConnectorChanged()`, which reads `asksBeforeClosing` and never asks (a Settings change is no close). Otherwise Rewrite stays open as it is and the status bar says `rewriteConnectorKeptNotice(paidWorkKept.kept)`: "The AI changed. {kept}; Rewrite Again uses the new AI and asks first.", {kept} being "Your {n} paid takes (≈ ${x}) are kept", "Your paid take (≈ ${x}) is kept", "Your paid takes are kept" while the first are still being made, or "Your paid whole-clip voice is kept" when the whole clip holds the only paid work. A reply still coming from the old AI is set aside as R3 "AI changed". Rewrite Again, and R0's Use {name}, then ask "Start a new Rewrite and discard {summary}?" before starting over with the new AI (`EditorModel.sendRewriteAgain`, `restartRewrite`).
   - What keeps working reads `voiceSpendCurrent`: Use Takes and Use Whole Clip, the take rows (the priced take button, Try Another), lip sync's controls (`RewriteLipsyncWiring`), the automatic fixes' voice steps (`advanceAutoFix`), the speech-context review and the calibration. Playing a take reads neither (§8.15 item 5).
   - What waits for Rewrite Again reads the connector-aware `current`: a step that asks the AI (a re-ask, the automatic fixes' Easier words, a measured reword) and the whole clip's Shorter Wording (`canReword`). Keep All, a phrase's timing choices and the automatic wording fit read it too.
10. **Windows.** `ProjectLeaveBoundary.BeginAsync` reads `HoldsPaidWork` before anything freezes, saves or closes, and throws `ProjectLeaveHeldException`, whose `Copy` is "Rewrite has paid takes you haven't used. Use or discard them in Rewrite, then leave this project. They are kept." Since 2026-11-21 `EditorPage` sets `HoldsPaidWork` (an open Rewrite with paid takes) and shows the copy as a Warning notice, focusing the Rewrite panel (`TrySaveBeforeLeavingAsync` returns false). Restart now over paid takes goes through `MainWindow.PrepareForRestartAsync`, which reads `EditorPage.LeaveHeldByPaidWork` after the refused leave and returns `RestartPreparation.HeldByPaidWork`; `UpdateRestartCoordinator` returns `RestartResult.HeldByPaidWork`, and the window's notice is a Warning, `RestartNotice.HeldByPaidWork`: "VoxClip didn't restart: Rewrite has paid takes you haven't used. Use or discard them in Rewrite, then restart. Your projects are still open with their edits.", beside the editor's. Nothing was saved, so nothing says a save failed. The panel's X and Esc call `RewritePanel.RequestClose`: over paid takes `RewriteSession.RequestClose` returns false and sets `CloseAsked`, and the footer asks `RewriteSession.CloseQuestion(n)` with Keep Working (`KeepWorking`, focused; Esc) and Discard and Close (design.md R2 "Closing Rewrite"). Opening another Rewrite (the toolbar, the menu, a shell job, a tone: `OpenRewriteAsync`, `RewriteAsAsync`) over paid takes no longer retires them unasked: `EditorPage.AskBeforeReplacingRewrite` brings the open Rewrite's panel forward (`RightColumn.RevealRewrite`, which never closes it for a job) and `RewritePanel.AskBeforeReplacing` asks `CloseQuestion(n, newRewrite: true)`, "Start a new Rewrite and discard {n} paid takes?", with Keep Working and Discard and Rewrite, which disposes the takes and runs the press again. When the panel can't come forward (a job that stays), nothing opens and the editor's notice is `RewriteSession.ReplaceHeldNotice`. Windows has no whole-clip runner.

### 8.17 Claude mode hands paid work back (Mac, 2026-11-21)

✦ Make it postable and ✦ Claude does it all used to close a Rewrite over paid takes or a paid whole clip, then pay for the patch on top. Now they finish within their cap, or stop with "needs you" and leave Rewrite open. Claude mode never discards paid work. The review rows are design.md §6.7.

1. **The phrase driver** (`MakeItRewriteDriver`) never presses Keep My Original Audio, Discard Takes or a close's Discard. A question it may not answer stops it with that question's line.
   - An open Rewrite holding paid work it can show stops the run before it starts: "Finish the open Rewrite first. {Your 3 paid takes (≈ $0.12) are kept | Your paid whole-clip voice is kept}."
   - Use that couldn't put paid takes in (the footer offers Keep My Original Audio) stops with "Use couldn't put the takes in: {why}. Your paid takes are kept in Rewrite."
   - A settled Rewrite, where every phrase keeps its recorded audio by Rewrite's own rules so no take can go in, applies its text fixes (Apply N text fixes) or presses Done and closes with no question (`EditorModel.closingUnasked`), kept as recorded. Its unusable paid takes go; they are already charged to the run.
2. **The whole clip** (`WholeClipRevoiceSession.runAutomatically`) runs once, then takes at most one automatic Try Again (`automaticRetryUSD`):
   - free when the lip-sync result is kept (`lipsyncKept`, retry price 0);
   - otherwise only after a Voice-step stop that doesn't repeat, re-voicing the unfinished part, when that price fits what is left of the budget;
   - never after a stale stop, a `StaleStop` or a paid voice that no longer matches (`retriesOnItsOwn`), an unconfirmed submission, or a stop that waits for something outside the card (`waitsForReadiness`: a voice chosen, Voice Lab ready, an editable project, an Undo). It never presses I Checked fal.ai, Start Over or Use the Voice Without Lip Sync.
3. **What it comes to** (`WholeClipAutoOutcome`). Whether Rewrite stays open and whether the run needs the creator follow one predicate, `RewriteSession.hasUnusedPaidWork`.
   - `revoiced`: the whole clip went in.
   - `submissionUnconfirmed`: a lost lip-sync submit answer; the run is cancelled and no phrase is voiced.
   - `needsYou`: it stopped holding unused paid work. Rewrite stays open, the cost is charged to the run, no phrase is voiced on top, and music still runs.
   - `patchInstead` or `failed`, only when nothing is held: its phrases are voiced on their own. A stop that would only repeat, or a Fit stop, gives `patchInstead`. A voice adopted for free (spent 0) is not paid work, so it patches and Rewrite closes.
   - The patch writes no whole-clip pick (2026-11-21). A pick is kept with the proposal it answered (`EditorModel.WholeClipPick`), and the patch closes that Rewrite, so this clip's later Rewrites offer the whole clip from the default again.
4. **The budget** (2026-11-21). `liveRevoiceWholeClip` checks it before the run (the whole clip's price must fit it), and both starts get it: `startWholeClip(automatic: true, budget:)`, which `WholeClipRevoiceSession.start(automatic:budget:)` keeps for the run. A shorter wording is voiced with no click only when its voice fits what is left of the budget after what was spent and the lip sync still due (`approveVoice`); otherwise it waits at Fit for its priced click (`shorterWordingReady`), which Claude mode never gives: after a paid voice that is `needsYou`, and with nothing paid it patches. The budget is checked again before the one Try Again (`automaticRetryUSD`). `WholeClipRevoiceSession.needsYou` is read only by tests; the outcome follows `hasUnusedPaidWork`.

## 9. Lip sync

ElevenLabs has no video-to-video lip-sync API. Its `POST /v1/flows/video` takes only image-driven and generative models. Lip sync therefore uses a second provider.

### 9.1 Provider interface

```swift
public enum LipsyncTier: String, Codable, Sendable { case fast, quality, best }
public struct LipsyncModel: Codable, Hashable, Sendable {
    public var provider: String          // "fal" | "syncso"
    public var id: String                // "fal-ai/latentsync", "fal-ai/sync-lipsync/v2:lipsync-2", "syncso:sync-3", …
    public var tier: LipsyncTier
    public var supportsRemap: Bool       // can handle audio/video duration mismatch
}
public enum SyncMode: String, Codable, Sendable { case cutOff = "cut_off", remap }
public struct LipsyncOptions: Codable, Sendable { public var syncMode: SyncMode; public var seed: UInt32? }
public struct LipsyncJob: Codable, Sendable {
    public var model: LipsyncModel
    public var remoteID: String
    public var statusURL: URL?; public var responseURL: URL?; public var cancelURL: URL?   // fal
    public var uploadedAssetIDs: [String]                                                  // sync.so cleanup
    public var submittedAt: Date
}
public enum LipsyncState: Sendable { case queued(position: Int?), running(progress: Double?), done(URL), failed(code: String, message: String) }

public protocol LipsyncProvider: Sendable {
    var id: String { get }
    var models: [LipsyncModel] { get }
    func estimate(_ model: LipsyncModel, seconds: Double, fps: Double) async throws -> CostEstimate
    func submit(_ model: LipsyncModel, video: URL, audio: URL, options: LipsyncOptions) async throws -> LipsyncJob
    func poll(_ job: LipsyncJob) async throws -> LipsyncState
    func cancel(_ job: LipsyncJob) async
    func download(_ result: URL, to file: URL) async throws
    func cleanup(_ job: LipsyncJob) async          // delete uploads where the API allows; never throws
}
```

```csharp
public enum LipsyncTier { Fast, Quality, Best }
public sealed record LipsyncModel(string Provider, string Id, LipsyncTier Tier, bool SupportsRemap);
public enum SyncMode { CutOff, Remap }
public sealed record LipsyncOptions(SyncMode SyncMode, uint? Seed);
public sealed record LipsyncJob(LipsyncModel Model, string RemoteId, Uri? StatusUrl, Uri? ResponseUrl, Uri? CancelUrl,
                                IReadOnlyList<string> UploadedAssetIds, DateTimeOffset SubmittedAt);
public abstract record LipsyncState {
    public sealed record Queued(int? Position) : LipsyncState; public sealed record Running(double? Progress) : LipsyncState;
    public sealed record Done(Uri Result) : LipsyncState;     public sealed record Failed(string Code, string Message) : LipsyncState; }
public interface ILipsyncProvider {
    string Id { get; }
    IReadOnlyList<LipsyncModel> Models { get; }
    Task<CostEstimate> EstimateAsync(LipsyncModel model, double seconds, double fps, CancellationToken ct);
    Task<LipsyncJob> SubmitAsync(LipsyncModel model, string videoPath, string audioPath, LipsyncOptions options, CancellationToken ct);
    Task<LipsyncState> PollAsync(LipsyncJob job, CancellationToken ct);
    Task CancelAsync(LipsyncJob job);
    Task DownloadAsync(Uri result, string path, CancellationToken ct);
    Task CleanupAsync(LipsyncJob job);
}
```

### 9.2 Models

| Tier | fal.ai (default provider: one key covers every model) | sync.so (direct) |
|---|---|---|
| **fast** (default) | `fal-ai/latentsync`: ByteDance LatentSync, Apache-2.0. Equal durations only (`supportsRemap = false`) | — |
| **quality** | `fal-ai/sync-lipsync/v2` with `model: "lipsync-2"` | `lipsync-2` |
| quality+ | `fal-ai/sync-lipsync/v2` with `model: "lipsync-2-pro"` | `lipsync-2-pro` |
| **best** | `fal-ai/sync-lipsync/v3` (sync-3) | `sync-3` |

Rewrite's phrases and whole-clip revoice (§8.14, ADR-R46) use **only sync-3**, `fal-ai/sync-lipsync/v3`, at the catalog price of $8/minute of the prepared window. Saved records and recipes still accept `fal-ai/sync-lipsync/v2:lipsync-2`. There is no provider or tier picker. The other models remain service contracts, not editor choices. The user's fal.ai key stays in Keychain on Mac or DPAPI on Windows. A lip-synced recipe keeps `mode = lipsync` with the source, cut or Match video fields of the video it was made over and the `syncMode` actually used, `remap` or `cut_off`. Windows previews and exports selected lip-synced recipes when their local video assets are available; it does not offer standalone phrase lip-sync generation. Both Cores replay `lipsync-render-v3.voxclip` and `lipsync-project-cases.json` (`voxclip-lipsync-project/1`).

The inline **Lip Sync · ≈ $x** click is the paid approval (user decision, 1 November 2026), beside a description of the video/audio transfer and export disclosure. First-use provider consent and monthly cap warnings appear above that button, not in a sheet. **Lip Sync All** merges overlapping or touching windows before pricing; the merged window is charged once.

### 9.3 Window procedure

1. **Window.** `L = [seamIn − 1.0 s, seamOut + 1.0 s]`, clamped to the take and at least 3 s long. Map through the chosen duration policy, expanding again if the mapped window is shorter than 3 s. Lip Sync All merges overlapping/touching expanded windows before pricing. Each job is at most 300 s; unsupported windows refuse locally.
2. **Face check.**
   - Sample one frame every 0.5 s across `L`. Detect faces with Vision on macOS or `FaceDetector` on Windows.
   - Require a face in at least 80% of the samples, with the largest face at least 8% of the frame height.
   - Otherwise lip sync is unavailable: "No clear face in this part." No upload or billed submit takes place.
3. **Mezzanine.**
   - Video: H.264 High at the source-oriented resolution and frame rate, with a bitrate of `0.33 bits × pixels × fps` (≈ 20 Mbps at 1080p30) and a keyframe every second. Only when that upload would outgrow `LipsyncLimits.uploadBudgetBytes` is the bitrate stepped down, just enough to fit, and the log says `lipsync upload bitrate=<n> from=<natural> reason=size` (2026-11-21). The budget is 0.9 × min(512 MiB, (3,600 − 1,800 − 120 − 60) s × 250 kB/s), about 364.5 MB: small enough to upload at 2 Mbit/s while the one-hour signed URL outlives the job's 30-minute deadline. The step-down is the size check; `LipsyncUploadFile` checks the encoded file against 512 MiB again before it is sent. Use AVAssetWriter on macOS and the encoder ladder on Windows. There is no audio track. Mac currently refuses source dimensions above its compositor's 1920-pixel bound, odd dimensions and rates above 60 fps before upload. A fractional final video frame may extend by less than one frame beyond the sample-exact WAV.
   - Audio: 16-bit WAV, 48 kHz mono, of the **final mixed audio** of `L`: the source handles plus the patch. A window that runs to the timeline's end may find the mix up to 10 ms short; that tail is silence.
   - **Tail margin (2026-11-09, MVP46).** sync-3 keeps the start and drops frames at the end, so both uploads run `LipsyncLimits.tailMarginSeconds` = max(0.4 s, 2 % of `L`) past `L`: the video into the next frames where the timeline has them, else holding its last frame; the audio in silence. The quote, the phrase offer and the whole clip's prices are for `L` plus the margin. With equal video and audio lengths, `cut_off` (min of the two) and `remap` (the audio's) both expect the whole upload back. An upload with its margin is at most 300 s, so a window is at most about 294 s.
4. **Submit.** Use `sync_mode = "cut_off"` when the window duration is unchanged, and `"remap"` when it changed.
5. **Download** the result immediately, because result URLs expire. Then conform it:
   - **Length** (`LipsyncResultLength`, measured on the video track). The needed length is `L`, the voice's. A result at least `L` long is cut back to `L` from its start (frames are aligned at the start: output frame k is input frame k). A result short of `L` by at most `LipsyncLimits.heldFrames` = 3 frames holds its last frame. Shorter, or more than a frame longer than what was sent, fails.
   - **Only the picture is kept.** The result's audio (fal.ai resamples it to 24 kHz AAC) is never used; the stored asset has no audio track and the take keeps its own voice.
   - **Named checks.** Each failure is a `LipsyncResultCheck` (`container`, `tracks`, `codec`, `transform`, `start`, `size`, `fps`, `duration`) with one log line of its name and numbers, such as `lipsync result check=duration got=25.75 expected=25.92 uploaded=25.92 fps=30 short_frames=5 dropped_frames=5 outcome=short`, and plain copy ("fal.ai's video came back 0.2 s shorter than the voice."). Every import logs its duration line, so the size of fal.ai's tail drop stays visible as windows grow. No URLs, keys or file names.
   - Probe the result, and scale it to the window's size if it differs.
   - Compare the mean luma of the first frame with the source frame at the same time. If it differs by more than 8 code values on average, try a full/limited range conversion. If it still differs, show the warning "The lip-sync clip's colours differ slightly."
6. **Replace frames** only inside `[seamIn − 0.2 s, seamOut + 0.2 s]`, with a 3-frame crossfade to the source frames at both ends.
7. **Store** the result as the segment's `video.mode = "lipsync"` with its asset and provenance (§10.1), the source window bounds and the actual `cut_off`/`remap` used. Preserve the underlying source/Match/Cut recipe fields; the renderer builds that base video before overlaying the generated frames. Merged phrases reference one immutable video asset. Then call `cleanup`.

### 9.4 fal.ai flow

1. **Upload** the mezzanine and the WAV:
   - `POST https://rest.fal.ai/storage/upload/initiate?storage_type=fal-cdn-v3` with header `Authorization: Key <key>` and body `{"file_name":"window.mp4","content_type":"video/mp4"}`. The response is `{upload_url, file_url}`.
   - At or below 90 MiB, `PUT <upload_url>` with the bytes and the same `Content-Type`.
   - Over 90 MiB, use `POST https://rest.fal.ai/storage/upload/initiate-multipart?storage_type=fal-cdn-v3` with the same body, key and lifecycle header. `PUT` numbered 10 MiB parts (the last may be shorter), appending `/1`, `/2`, and so on to the signed path before its unchanged query. Keep each response's JSON `etag`, or its `ETag` header. Retry a network error, 408, 429 or 5xx at most twice; other client errors stop immediately. `POST` `{"parts":[{"partNumber":1,"etag":"…"}]}` to the signed path plus `/complete` with the same query, then use `file_url`.
   - Every signed request stays on the validated upload host, never follows a redirect and is registered with the log redactor. Advance progress for each acknowledged part. A failed part or completion logs `upload-part n` or `upload-complete` and the status; no job is submitted or charged for that window.
   - Uploads and media downloads get a whole-transfer timeout of 60 s plus their bytes at 2 Mbit/s (`LipsyncLimits.transferSeconds`), not a fixed 120 s. JSON requests send `Accept-Encoding: gzip, deflate`; downloads ask for identity. A refused redirect stays `unsafeURL`.
   - **Free checks first** (`LipsyncWindowPreparation.preflight(video:outputSeconds:)`, 2026-11-21): the source's upload size (at most 1920 px, 1 to 60 fps) and the voice plus its tail margin within 3 s to 5 min, before anything is paid. A whole clip runs it before its voice (§8.14 item 4). A local `invalidInput`, `unsafeFile`, `missingKey` or `LipsyncPreparationError` is never wrapped as "not submitted".
   - Both paths follow fal's official JavaScript client's `storage.ts`. Initiation uses **`X-Fal-Object-Lifecycle`**, with JSON `{"expiration_duration_seconds":3600}`. This is distinct from **`X-Fal-Object-Lifecycle-Preference`**, which goes on queue submission and controls generated objects. The latter is also set to one hour. Never send the API key to the returned upload URL. Follow-up redirects are refused.
2. **Submit** with `POST https://queue.fal.run/<endpoint>` and a JSON body. The response is `{request_id, status_url, response_url, cancel_url, queue_position}`.

   | Endpoint | Body |
   |---|---|
   | `fal-ai/latentsync` | `{"video_url": …, "audio_url": …, "guidance_scale": 1.0, "seed": <seed>}` |
   | `fal-ai/sync-lipsync/v2` | `{"video_url": …, "audio_url": …, "model": "lipsync-2" \| "lipsync-2-pro", "sync_mode": "cut_off" \| "remap"}` |
   | `fal-ai/sync-lipsync/v3` | `{"video_url": …, "audio_url": …, "sync_mode": "cut_off" \| "remap"}` |

   Always use the returned URLs. Follow-up paths contain only `owner/app`, and building a path from the full model id returns 405. A receipt with a valid `request_id` keeps its job even when a returned follow-up URL fails the path check; that URL is then built from the queue path (2026-11-21).
3. **Poll** `GET <status_url>` every 5 s. After 2 minutes, poll every 15 s.
   - Statuses are `IN_QUEUE` (with `queue_position`), `IN_PROGRESS` and `COMPLETED`.
   - `error` or `error_type` means the job failed: `LipsyncError.providerFailed(<sanitized type>)`, "fal.ai failed the lip-sync job ({type}) and may still charge for it."
   - The deadline is 30 minutes and 140 polls, then cancel.
   - **A passing error doesn't end the job** (2026-11-21). A status or result fetch that fails with a network error, a timeout, an unreadable body, 408, 429 or 5xx is tried again after 5, 10, 20, 40, then 60 s (or `Retry-After` when longer), up to 6 times in a row, within the deadline and the poll budget. Polling stops on 401, 403, 404, 422, a provider error or a cancel. Each failure logs `lipsync provider=fal event=poll-failed stage=status|result status=<n> reason=<case>`, with no URLs or keys. Before, one blip ended a paid job.
   - A null `content_type`, `file_size` or `file_name` in the result counts as absent.
4. **Fetch the result** with `GET <response_url>` and read `video.url`.
5. **Cancel** with `PUT <cancel_url>`:

   | Response | Meaning |
   |---|---|
   | 200 `OK` | removed |
   | 202 `CANCELLATION_REQUESTED` | the job may still finish and bill |
   | 400 `ALREADY_COMPLETED` | it already finished |

6. **Retries** (2026-11-21, replacing "retried only after an explicit 429 or 5xx"). fal.ai answers 429 and 503 before it queues anything: those are tried again at most twice, after 1 s and 2 s or the answer's `Retry-After` (up to 30 s), then stop as not submitted. Any other 4xx (408 and 499 aside) is final and free. A lost answer, a timeout after the body was sent, 500, 502, 504 or any other reply can't prove fal.ai didn't queue a billed job: the charge is unknown (`submissionUncertain`). The only way on from there is the user's own **I Checked fal.ai · Lip Sync Again · ≈ $X (fal.ai may charge twice)**; Claude mode never presses it.
7. **Cleanup** after the result is safe on this Mac (imported and indexed, or kept beside its attempt), or after a terminal failure or cancel. A job fal.ai has finished is never cancelled or deleted before that. A download or scratch failure leaves fal.ai's copy so Try Again can fetch it again.
   - `DELETE https://api.fal.ai/v1/models/requests/{request_id}/payloads` (Platform API, checked 2026-11-09) deletes the request's payloads and its **output** files. A 200 answers `{"cdn_delete_results":[{"link":…,"exception":null},…]}`; the delete is confirmed only when every `exception` is null. It never deletes a request's input files. The key needs `models:requests:write` and `assets:write` (fal.ai's FULL preset). If deleting a finished result returns 401 or 403, **Settings → AI** shows one inline notice for the affected key: "This fal.ai key can't delete finished results. Your video stays on fal.ai until it expires. Use a key with the FULL preset to delete it." The notice applies only to the key used for that DELETE and is remembered in memory for the running app. The job result and billing are unchanged; the log still records `cleanup-unconfirmed` with the HTTP status.
   - `POST https://rest.fal.ai/storage/files/delete` with a `file_url` is now on fal.ai's CDN page (it deletes an input file, `assets:write`), but its response is not documented, so a delete can't be confirmed and VoxClip doesn't call it. Input uploads expire with the one-hour lifecycle requested at initiation (`X-Fal-Object-Lifecycle`, as fal.ai's own client sends), and results with the one-hour `X-Fal-Object-Lifecycle-Preference` sent at submit. `X-Fal-Store-IO: 0` is not sent: fal.ai keeps a finished request's result for the payload-storage period only while storage is on, and the free re-fetch below needs it; the payload delete removes it after import.
   - **Re-fetch** `GET https://queue.fal.run/{owner}/{app}/requests/{request_id}` (owner/app only) with `Authorization: Key …` answers the finished request's result again, for free, while its output file lives (one hour).

Reference: [official SDK storage implementation](https://github.com/fal-ai/fal-js/blob/main/libs/client/src/storage.ts), [queue submit headers](https://fal.ai/docs/api-reference/inference-api/queue/submit), and [request payload deletion](https://fal.ai/docs/platform-apis/v1/models/requests/payloads).

### 9.5 sync.so flow

1. **Upload** each file:
   1. `POST https://api.sync.so/v2/assets/upload` with `{fileName, contentType, size}`. The response is `{uploadUrl, url, expiresIn}`.
   2. `PUT <uploadUrl>` with the bytes and the same `Content-Type`.
   3. `POST https://api.sync.so/v2/assets` with `{url, type: "VIDEO" | "AUDIO", name}`. The response gives the asset `id`.
2. **Submit:**
   ```
   POST https://api.sync.so/v2/generate
   x-api-key: <key>
   Idempotency-Key: <UUID per window job; reused on retry>
   { "model": "lipsync-2" | "lipsync-2-pro" | "sync-3",
     "input": [ { "type": "video", "assetId": "<id>" }, { "type": "audio", "assetId": "<id>" } ],
     "options": { "sync_mode": "cut_off" | "remap" },
     "outputFileName": "voxclip-<segmentId>" }
   → 201 { "id": "…", "status": "PENDING", … }      (200 + Idempotency-Replayed: true on a keyed replay)
   ```
3. **Poll** with `GET https://api.sync.so/v2/generate/{id}?include=progress` every 5 s; after 2 minutes, every 15 s. The API accepts either `wait=true&timeout≤10` or `include=progress`, not both together. Progress needs `include=progress`, so VoxClip does not use `wait`.
   - Statuses: `PENDING`, `PROCESSING`, `COMPLETED` (with `outputUrl` and `outputDuration`), `FAILED`, `REJECTED` (with `error` and `errorCode`).
   - The deadline is 30 minutes.
4. **Errors.** A 429 with `errorCode: concurrency_limit_reached` waits `retryAfterSeconds` and retries with the same Idempotency-Key. Other error bodies show `message` and `suggestion`.
5. **Cleanup** after the download: `DELETE https://api.sync.so/v2/assets/{id}` for both assets, then `DELETE https://api.sync.so/v2/generations/{id}`. The generation can be deleted only in a terminal state; while processing it returns 409 `generation_not_deletable_while_processing`.
6. **No cancel.** sync.so has no cancel endpoint. [Cancel] stops polling only, and the job still finishes and bills. While a sync.so job runs, the progress row says "sync.so will finish and bill this job." VoxClip deletes the generation and assets once the job reaches a terminal state, on the next launch if needed.
7. **Watermarks.** sync.so's pricing page lists "No watermark" from the Creator plan up, and a sync.so blog page says output is watermark-free on all paid plans. Spike S8 checks the lowest plan. Until then, before the first sync.so job, show "sync.so may add a watermark on its lowest plan."

### 9.6 Concurrency

One lip-sync job per provider account at a time, across every run in the app (`LipsyncProviderQueue`). The slot is reserved before any upload, so a held slot refuses at once with `busy` and nothing uploaded or paid. The run gives it back whenever it stops tracking its job: the job finished, failed or was cancelled, a poll gave up, the submit's answer was lost, or the payload delete failed. A lease nobody gives back expires by itself: 30 minutes after it is reserved, and 30 minutes plus 5 after fal.ai accepts the job (the job's deadline and its download; `renew` to `LipsyncLimits.deadlineSeconds + 300`), so one failure never blocks lip sync for the rest of the app's run (2026-11-21; before, a leaked lease held every later lip sync). Rewrite serializes the selected jobs; unrelated phrase take selection remains available. Use Takes waits for running work, and paid starts are blocked through publication. Changing a dependency's take, wording or duration requires the existing inline paid-mutation confirmation and invalidates its result; late completion cannot reapply it. Undo restores the base video without deleting the billing receipt.

Local result import uses a private `.partial.mp4` stage so AVFoundation recognizes the container before publication. Bounded copy, self-contained container checks, H.264 metadata validation, hash binding, cancellation and no-clobber publication remain mandatory. Preview and export share the same per-frame compositor, replacing only each phrase's seam ±0.2 s with three-frame crossfades, not the whole uploaded window. The label and metadata say "Lip movement generated with AI"; existing C2PA policy remains unchanged. The container check allows these top-level boxes: `ftyp`, `moov`, `mdat`, `free`, `skip`, `wide`, and `uuid` up to 1 MiB, which is never read. sync.so stamps its lipsync-2 results with a C2PA manifest in a `uuid` box (`d8fec3d6-1b0e-483c-9297-5828877ec481`, 12,299 bytes, measured 2026-11-09 on the first real result). Any other top-level box fails `check=container` with its name in the log line.

**Paid results are kept (2026-11-09, MVP46: two billed sync-3 results were thrown away).** An accepted submit immediately writes its attempt at `VoiceLab/<projectId>/lipsync-attempts/<videoSha256>-<audioSha256>.json` (0600, folder 0700; it replaces the write-only `lipsync-receipts/<requestId>.json`): the request ID, model, mode, estimate, quote ID, input hashes, the needed and uploaded lengths, the frame rate and a 2 KB picture fingerprint, never URLs, media or keys. A failed import moves the downloaded file beside it (`<videoSha256>-<audioSha256>.mp4`, 0600) before fal.ai's copy is deleted. Before paying, a lip sync looks for an attempt over its inputs: the exact hashes, else the same audio hash (the WAV is byte-identical when the window is prepared again; the H.264 upload is not) with the same model and lengths and a matching picture fingerprint (8 frames at 16 × 16 luma, each within 4 steps on average). **Try Again · free** never pays; when nothing can be recovered it stops ("VoxClip couldn't get fal.ai's earlier result back…") and the next Try Again is priced.

- **The imported index** (2026-11-21, replacing "a later import of the attempt removes them"). A good import keeps the attempt's record, marked `importedAsset` (the paid video asset, with its output SHA-256), `importedAt` and `colorWarning`; the kept file goes. A run checks the index before anything else: matching inputs get the stored MP4 back for free after a SHA-256 check, with nothing fetched and no claim spent. Entries go 30 days after their import, or once their asset is gone; only the record goes. Mac retention never deletes an asset the index names (§3.4 item 6). No project-format change.
- **Recovery.** With no index entry, the run imports the kept file, else asks fal.ai for `/status` first and waits out `IN_QUEUE` or `IN_PROGRESS` within the attempt's deadline (`stillRunning` after it, row "Check Again · free"), then fetches the result by request ID, for free. That claim, once per attempt in a run of the app, is spent only by a definite outcome: the result failed its checks again, or fal.ai failed or forgot the job. A cancel, a passing error or a job still running gives it back. A priced click never submits while the earlier job over the same inputs may still be fetched.
- **A finished job is kept.** Once fal.ai says a job is done, its download and store run to the end; a cancel, a stale offer or a closed panel only stops the caller waiting. A cancel that lands just as fal.ai finishes is never sent to fal.ai: it throws `LipsyncAttemptFailure(freeRetry:)`, true only when the attempt's record is on disk, which is written once more if it wasn't when fal.ai accepted the job. The Rewrite rows set such a result aside (`lipsync result set-aside reason=stale|cancelled|discarded`) with a free Try Again (design.md T3 "Lip sync").
- **Free on the offer.** A refreshed offer checks the local imported index even in a new session. It marks the windows a click gets back for free (`Offer.freeWindows`), and leaves their share out of the charge, split by upload seconds. The session also remembers paid results it already got back by window, model and upload request (`LipsyncWindowPreparation.uploadRequest`). Lip Sync All pays only for the windows it sends. A counted-free window can never submit a new job; if its result is gone, the next offer shows a fresh price. A failure before submit (preparing, uploading, quoting) says nothing was charged. No project-format change. DEBUG runs with an explicit isolated `VOXCLIP_DATA_DIR` write safe typed events to `Diagnostics/lipsync.jsonl` there; normal user Library storage and global logs are refused. No live/paid run is an automated test or release gate.
- **Overlapping offer refreshes.** On Mac, Rewrite waits for an in-flight offer refresh and any refresh queued during it. Both callers get the current offer, which reuses the prepared video for the chosen takes and durations.

---

## 10. Data model: AI segments in the edit plan

### 10.1 Version 2 project representation (ADR-R24)

`schemaVersion: 1` continues to require exactly `voiceLab: {"segments": []}`. A project that stores generated media may use `schemaVersion: 2` and a `voiceLab` object with required `assets` and `segments` arrays. An ordinary project is not rewritten to v2 merely because the app understands this format. Both native Core serializers retain unknown reverse-DNS `extensions` when they load and save all supported versions. Current readers accept versions 1–4 and reject version 5 or later. Version 4 adds the explicit context-demo and motion fields described in `context-demo.md`; it retains the v3 Voice Lab policy.

A v2 asset is `{id, kind: "audio", file, sha256, durationSeconds, sampleRate, createdAt}`. `file` is a relative `<projectId>/<assetId>.wav` or `.flac` name under the paid VoiceLab store. Asset IDs used as file components contain only lowercase ASCII letters, digits, `_` and `-`; Windows device names (`con`, `prn`, `aux`, `nul`, `com1`–`com9`, `lpt1`–`lpt9`) are rejected. There is no colon, trailing dot/space, absolute path, URI, parent traversal or backslash path. A project carries no audio bytes, credentials, or consent-statement recording. Assets are immutable paid outputs and delete/disable operations do not erase them. A media adapter must resolve the store path, verify SHA-256 and duration before rendering; this Core round only validates the reference and plans pieces.

**Explicit upgrade and asset naming (2026-10-26).** `VoiceLabProject.upgradeToV3` (Swift `upgradeToV3(_:)`, C# `UpgradeToV3(project)`) is the only promotion from the legacy Voice Lab shape. Loading does not promote. Saving at the current project baseline uses this upgrade for v1 and segment-free v2 files and leaves Voice Lab off. A v2 file with segments stays at v2 unless a change requires a newer schema, in which case the segments must be reviewed before it can be saved.

It validates the input first, then:
- A version 1 project, or a version 2 project without segments, becomes version 3 with `voiceLab` = `{assets, segments: [], cleanAudio: {mode: "off", assetId: null, mix: null}, voices: [], videoAssets: []}`. A version 2 project keeps its assets.
- Every other field is unchanged, including the transcript, word times, edits, captions, share text, export settings and reverse-DNS extensions.
- A version 2 project with any segment, enabled or disabled, throws `legacySegmentsNeedReview`.
- A version 3 project is returned unchanged.

Accept upgrades a version 1 or segment-free version 2 project before it appends, so it never writes version 2. A recipe-less segment therefore fails version 3 validation with `missingRenderPolicy`, because it lacks the scope and recipes of §10.5, instead of creating a version 2 project.

`VoiceLabAssetNaming.file(projectId:assetId:extension:)` (C# `VoiceLabAssetNaming.File(projectId, assetId, fileExtension)`) states the asset file rule above once. Given a lowercase canonical project UUID, a safe asset ID and the exact extension `wav` or `flac`, it returns `<projectId>/<assetId>.<extension>`. Otherwise it throws `invalidAsset`. Media writers name new paid assets with it.

Core validation applies the same rule in two places:
- It checks every stored asset file and reports `unsafePath` when the stored name differs.
- It names each §10.5 video asset `<projectId>/<videoAssetId>.mp4` and reports `invalidAsset` when that name differs.

A v2 segment has `{id, kind, enabled, replace, outDuration, audio, text, words, provenance, qa, candidates, selectedCandidateIndex}`. `kind` is `tts` or `voiceChanger`. `replace` has source seconds `start` and `end` plus `firstWordId` and `lastWordId`; this round supports positive-length passage and full-take replacement. Insertion (`afterWordId` and a zero-length source range) is reserved for a later version with an explicit inverse mapping rule. `audio` identifies the selected asset, trim bounds, stretch and gain. `outDuration` must equal the trimmed asset duration times stretch within one asset sample. `candidates` retain their asset IDs, score and rejection reason; the selected index must name an unrejected candidate and match `audio.assetId`. `provenance` records provider endpoint name, model, voice ID, optional consent **record ID**, optional request ID, optional seed and creation time. `qa` has optional transcript match, loudness jump, peak and speaker score. All persisted numbers must be finite.

For `tts`, `text` contains original and new spoken text and `words` contains positive, ordered times relative to the output start, each with a `synthetic` flag. In version 2 only, `synthetic: false` marks a bridge word whose text was kept although its audio was re-voiced. In version 3 recipes every TTS word, bridge words included, is `synthetic: true` (§8.8, §10.5). `voiceChanger` stores `text: null` and `words: null`; captions retain the source words. This v2 object is the first audio-only project format, not the final Voice Lab schema.

In v3/v4, an unranked `voiceChanger` candidate may store `score: null`; its exact recipe, measured loudness and peak remain required. Conversion does not invent a TTS ranking, transcript match or speaker score. TTS candidates and legacy v2 candidates still require a finite ranking score when unrejected.

**Historical v2 omissions.** Version 3 now specifies these fields in §10.4. Version 2 does not imply defaults for any omitted field:

| Area | Required later representation or behavior |
|---|---|
| Voice and clean audio | `voiceLab.cleanAudio` and owned `voices` with consent record ID, provider, voice ID and display name (§4.7, §6.8). A project stores no consent statement recording. |
| Audio assembly | `audio.roomTone` with source start/end and gain (and an optional `endGainDb`, the bed's gain at the window's end, §8.7 item 3), null when Clean audio is on; `audio.seamFadeMs` with in/out values. Generated seams use equal-power fades, not the ordinary 5 ms join fade (§8.7, §8.10). |
| Voice changer | `audio.chunks: [{sourceStart, sourceEnd, requestId}]`, the `eleven_multilingual_sts_v2` model and the seed used for every chunk (§7.2–7.3). The v2 audio record cannot describe or schedule these chunks. |
| Video and lip sync | Video assets need duration, frame rate, width and height. Segment `video.mode` needs `source`, `zoomCover`, `retimed` and `lipsync`; zoomCover stores zoom and source-frame retime. Lip sync stores asset ID, provider, model, request ID, source window start/end, replacement start/end and sync mode. Source mode uses original frames; zoomCover uses the stored face centre; lip sync uses its generated frames and three-frame crossfades (§8.9, §9). |
| Generation record | Each candidate needs its seed alongside asset ID, score and rejection; provenance needs selected candidate index and cost in USD as well as provider/model/request metadata (§3, §8.6). The v2 index selects an asset but cannot reconstruct those missing details. |
| QA and disclosure | Apply the transcript, loudness, peak and speaker QA gates (§8.11). Derive per-export AI kinds and duration, visible disclosure and provenance output (§11); do not infer finished disclosure from v2 captions alone. |

Core validation rejects missing/dangling assets, duplicate IDs, unsafe files, malformed or out-of-bounds ranges, source words crossing a replacement seam, conflicting enabled replacements, invalid candidates, nonfinite values and invalid relative word timing with typed Voice Lab errors.

**Words meet a replace range on the source sample grid (2026-11-10).** The fit stores a range's edges on that grid (§8.9.2), so every check of a word against a replace range uses it:
- A word is inside or outside a replace range by its boundaries rounded to the source sample grid, with the same JavaScript half-up rounding the fit uses: inside when `jsRound(start × rate) ≥ jsRound(replace.start × rate)` and `jsRound(end × rate) ≤ jsRound(replace.end × rate)`, and crossing an edge when that edge's sample lies strictly between its rounded start and end.
- A window edge stored on the grid counts as meeting a word boundary that rounds to the same sample.
- The same rule bounds a range by the take's end (`jsRound(durationSeconds × rate)`) and by a clip's range (`clipTimes`), whose edges are word boundaries too.

`VoiceLabProject.validate`, the output planner (§10.2: the items it drops and the words it captions), window placement (§8.4) and the reference model all use it, in both Cores. A word that touches a replacement off the grid by under a sample is therefore neither lost nor crossed. One whose rounded boundaries lie on both sides of an edge's sample really crosses it and is still refused. Disabled segments remain saved, but do not replace source. Asset existence and hash checking belong to the Media preparation boundary in §10.4; missing assets must stop a synthetic render rather than silently play original audio.

Replacing the source transcript clears segments whose word IDs and ranges belonged to the old transcript, while retaining the paid asset list. A later workflow can offer explicit reattachment; this round does not guess a match from new timings.

### 10.2 Deterministic output pieces

`VoiceLabOutputPlanner.build(project, scope)` in each Core has explicit `full` or `clip(id)` scope. Full scope ignores `edits.activeClipId`. It returns ordered `source` and `synth` output pieces with half-open source and output sample bounds, derived duration, source/edited mapping and caption words. Replacement bounds and `outDuration` are rounded with the existing JavaScript half-up sample rule at the source audio rate. Source word times and stored cuts never change.

Mapping probes round to that sample grid before lookup. As in the existing `EditPlan`, `sourceTime(output duration)` returns the full source duration even for a selected clip whose last output piece ends earlier; probes within the output use the selected pieces. This endpoint convention preserves existing clip callers while the explicit piece bounds identify the actual last included source sample.

Enabled replacements may touch at a seam but cannot overlap. An enabled range covers source words fully inside it; their individual cuts and corrections are dormant while enabled. A cut from a neighboring word or pause stops at the synthetic seam. A clip may fully include or exclude a replacement, but a clip boundary through one is rejected as an invalid scope. Source intervals outside replacements retain the existing subtractive edit plan, including cuts, pause breath and clip range behavior. Disabling or deleting the segment restores that plan and its original source captions. A synthetic output piece contributes its rounded `outDuration`; source-to-edited and edited-to-source positions inside it interpolate linearly between its rounded bounds. Source captions within `voiceChanger` pieces follow that mapping, with the original source text. `tts` captions use the relative output word times. Core's `requireLegacyRendering` capability check throws for any active synthetic piece; old `EditPlan`-only Media, app and CLI consumers must call it before preview/export until they render these output pieces. There is no source-only fallback for active synthetic audio. Legacy callers enforce this check for their explicit scope; the reviewed v3 App/export paths in §10.5 use the prepared contract instead. Both legacy CLI plan commands still enforce it. An included replacement returns “This build cannot preview or export generated voice segments yet. Your video and edits are still here.” CLI reports `exportFailed` with exit 5 before encoding or creating output files. A source-only clip that excludes all enabled replacements and a project with only disabled replacements continue through the ordinary renderer.

The shared `passage-project.voxclip`, `full-take-project.voxclip` and `plan-cases.json` fixtures under `shared/fixtures/voice-lab/` are generated by `tools/fixtures/voice-lab/generate.py` and consumed by both native Core tests. The separate `project-plan-README.md` describes them; `README.md` describes `contract.json`. `contract.json` is written by `tools/fixtures/voice-lab/generate_contract.py`, which reproduces its hand-written tables byte for byte and adds the `rewriteMutations` rows for `targetSeconds`, `minChars` and `maxChars` (§8.9.1). `generate.py` also writes `fit-cases.json` through `generate_fit.py` (§8.9.2), and `fit-README.md` describes it. They contain no provider output or binary media.

### 10.3 Undo

Accept, turn off, turn on, delete, choosing another candidate, and changing the lip-sync tier are each one undo step. Undo and redo restore the exact project snapshots, including `modifiedAt`, and preserve the document's prior clean or dirty count. Undo never deletes assets. Unreferenced assets are removed when the project is closed, after 7 days.

The passage workflow keeps strict output-scope acceptance after applying the review's local cuts and corrections. On Mac, Use validates the new project value before replacing the document. A rejected Use, including Use on a whole-clip Redo, leaves the previous project and its undo and save state untouched. Before decoding source for a takes quote, `RewriteSession.prepareTakes` checks that known window against the same final review. `RewriteGenerationSession.prepare` repeats that check before preparing the provider quote. `VoiceLabRenderContract.validatePlacement` projects the window through the same output-piece builder, stored-recipe policy checks and selected-seam validator used by acceptance; it creates no recipe, asset or consent record. A predictable scope, overlap or surrounding-source fade failure is shown inline and no quote or paid send proceeds. The seam message is "This change can't blend beside the proposed cuts. Keep more of the surrounding speech or re-record this sentence. Your edits are saved."

Fit can borrow silence and move a boundary; generated duration, QA, alignment, returned media, receipt and consent validity cannot be known from the text/window alone. Returned fit geometry is checked again before publication, and final recipes still pass strict acceptance. These result-dependent failures can therefore still refuse a paid take; the preflight never promises QA or a successful generated asset. V15/V19 must apply this preflight to their included windows and complete local review before offering the inline takes price; multi-window staging remains their integration work.

Mac W5 stages these actions behind DEBUG until W6. `VoiceLabRecipeBuilder` builds the candidate from the fitted publication, fit analysis, QA, consent reference, receipt and quote without I/O. It uses the published unity asset, keeps original paid chunks, records relative synthetic words and source-grid video/seam policy, and refuses failed QA or changed-duration acceptance without supported explicit video treatment. Retimed output is bounded by the v3 0.80–1.25 speed range; a lip-sync choice alone is not a rendered video asset and cannot be accepted. `RewriteGenerationSession.accept` reserves acceptance before publication, revalidates its input revision and project snapshot after each suspension, and applies `VoiceLabEditCommand` through the document's single native undo transaction. Failed or stale publication never changes the project. Other fitting candidates with the same widened source window are retained; candidates requiring an unapproved length treatment or a different window are not silently substituted.

`Domain/Editing/EditingContracts.swift` defines the `VoiceLabEditCommand` acceptAll, single accept, setEnabled, delete and chooseCandidate project-value transitions and their scope-free action names. The app registers exactly one whole-project inverse for each successful command or scoped set; a set uses its caller-supplied Rewrite scope name, never a Full take default. Windows W2b mirrors the command variants, validation, asset conflict/deduplication rule and one-step project/asset-reference/dirty-state undo semantics; this does not alter the shared project schema or source timings.

The specification does not define an undo-history expiry or authorize collecting catalogued assets after a segment is disabled, deleted or undone. Mac therefore conservatively retains every asset listed in any project snapshot observed by the document, persists that protection in the project's private `.asset-retention.json`, and never ages it out. Complete unlisted WAV/FLAC/MP4 assets discovered at launch are paid data, permanently protected rather than automatically collected in 0.1.0. Other unreferenced candidates observed at close get a persisted discovery timestamp and `lastObservedAt`, not their creation or modification date. Only project close can delete them, at seven days or later. A wall time earlier than any recorded timestamp, a forward jump exceeding 24 hours beyond monotonic elapsed time within one session, or loss of monotonic continuity at a process restart restarts grace. An open sibling document defers deletion. Cleanup holds the publication lock, pins directories, skips symlinks and unrelated names, and rechecks references and file identity immediately before every deletion. Corrupt retention metadata refuses cleanup. A narrower catalog/history retention horizon remains a lead decision, not an inferred destructive policy.

Accepted transcript text is presentation-only: its stored synthetic words replace the covered source words in the text view, with the AI chip and a one-pixel dashed accent underline. The underlying transcript and timings remain unchanged. Turning the segment off reveals the original source text. Sidebar scope metadata, viewer/stage, the visible Export sheet disclosure and export accessible names disclose enabled AI speech even if local media is unavailable; Full Take does not inherit the active clip's scope. Asset preflight failures are separate errors, never a reason to hide the disclosure. The DEBUG Use Take footer closes Rewrite and returns focus only after successful acceptance. The privacy panel lists all six §12 data rows and QA audio. Native accept/transcript captures remain lead-owned gates.

The v2 Core functions return new project values for accept, enable/disable, delete and candidate selection. They do not register app `UndoManager`/`EditHistory` steps. Mac W5 adds the app undo wiring and conservative cleanup above; Windows app wiring and lip-sync tier changes remain integration work. No Core transition deletes a paid asset.

Since 2026-10-26, accept upgrades a version 1 or segment-free version 2 project to version 3 before appending (§10.1), so the result is always a version 3 project. Accept still returns a new value, and the earlier value restores the project byte for byte. `upgradeToV3`, `addVoiceReference` and `markVoiceDeleted` are likewise pure values without I/O or undo registration.

### 10.4 Paid-audio Media boundary (2026-10-26)

Mac `VoiceLabAssets.prepare(project:plan:paidRoot:)` and Windows `VoiceLabAssets.PrepareAsync(project, plan, paidRoot, cancellationToken)` validate the project through Core and prepare only `synth` pieces in the explicit full or clip plan. Before preparation, Media rebuilds the plan from the current project and selected scope and requires its sample grid, ordered pieces and captions to match; a changed caption correction invalidates an earlier plan even when audio pieces are unchanged. Results are keyed by segment ID, so two segments may select the same paid asset with different trims. A prepared handle gives the selected asset ID, a private audio snapshot URL/path, decoded sample rate, channels and frame count, half-open trim frames, stretch and gain. Trim seconds use JavaScript half-up rounding on the **asset's** sample grid. Core already owns the piece's source/output bounds and verifies its `audio.assetId` against the selected candidate; Media checks the selected file bytes before composition. The caller retains the handle through preview/export and releases it afterwards; release removes only the private snapshot, never the paid file.

The caller supplies the paid Voice Lab root. A v2 `asset.file` remains exactly `<projectId>/<assetId>.wav` or `.flac`; it is resolved below that root, with symlink/reparse escapes rejected. Mac uses `O_NONBLOCK` when opening the final file and rejects nonregular files before reading, so a named pipe cannot stall preparation. Media streams the paid file into a private snapshot while computing SHA-256. It decodes and checks that snapshot, and future composition must consume **that same snapshot**, closing the path swap between validation and rendering. It rejects missing, altered, unreadable, unsupported, malformed, wrong-rate or wrong-duration audio with typed errors before a synthetic render. Lengths are bounded to 8 GiB, 24 hours of 192 kHz samples, 1–8 channels and 8–192 kHz; decoded duration may differ from the stored duration by at most one native sample. Cancellation removes only incomplete snapshots. No failed check substitutes source audio.

macOS uses AVAudioFile for WAV and for FLAC when the installed Core Audio decoder can open it; unsupported codec data fails with `unsupportedFormat`. The current pinned Windows runtime has no FLAC decode/container path (`tools/ffmpeg-build/components.md`), so Windows returns `UnsupportedFormat` for `.flac`. Its portable Media boundary validates RIFF/WAVE PCM16/24/32 or IEEE float32/64 samples and rejects other WAV codecs as unsupported. Windows-native reparse and decoder acceptance still need a Windows run before a release claim. The paired tests generate the same 24 kHz mono PCM16 tone in code; no generated voice or provider output is a fixture.

Mac `EditorModel`, `CLIWorkflow` and `CompositionBuilder`, and Windows `EditorViewModel`, `CliOperations` and Media preview/export now use the request-bound v3 path in §10.5. They retain prepared handles and use `VoiceLabOutputPlan.pieces` for mixed source/synth composition. Older recipes and unsupported capabilities remain refused. This boundary does not add v2 fields for room tone, seams, video retiming, consent, disclosure or lip sync. Version 3 defines those explicit recipes in §10.5; native composition and workflow gates remain required before an enabled replacement can render.

At launch, before writing paid or fitted audio, Mac recovery deletes only store-owned, regular `.partial` files older than the operating system's process-start timestamp. The exact temporary naming convention, no-follow descriptors and a shared inter-process writer/recovery lock protect active writers and unrelated files. Complete unlisted assets are paid data, never startup garbage or automatically deleted after discovery.

### 10.5 Version 3 render recipe and preparation (ADR-R26)

**Accepted join advisory (3 November 2026).** Version 3 and 4 render-recipe QA may carry optional `joinAdvisory: {seams: [{side, excessLu}], acceptedAt}`. Omit the field when absent, never write null. `seams` contains one or two entries with distinct `side` values `left` or `right`; each `excessLu` is finite and greater than 2. The maximum equals the recipe's `qa.lufsJumpLu`. `acceptedAt` is a UTC timestamp no later than provenance `createdAt`, set when the take is chosen, automatically or by the user's click (ADR-R39). Both Cores read, preserve and validate it; render preparation and export accept the loudness excess only with this evidence. Missing acceptance retains the <=2 LU render rule. Invalid evidence is refused even on an unselected stored candidate. No evidence relaxes words, clipping, speaker, consent or disclosure validation. Old projects without this field decode unchanged. Shared vectors live in `join-advisory-cases.json`; Windows generation and inline advisory selection are twin obligations, not implied by reader support.

**Short-speech reader evidence (2026-11-02, ADR-R37 Mac contract).** Both version 3
and version 4 recipe QA may carry `shortSpeech`, omitted rather than written as
null when absent. Its exact keys are `mode`, `recordId`, `consentMethod`,
`voicedFrames` and `takeCount`. Modes are `pooled` and `unmeasured`; consent
methods are `recordedStatement` and `projectAttestation`. The record ID is
nonempty and matches the recipe's provenance consent record and the own-voice
reference when rendering. Evidence is never valid for a stock voice, including
on rejected stored candidates. Counts are nonnegative integers, with at least
one take. Pooled evidence needs at least 48,000 voiced 16 kHz frames and two
takes; unmeasured evidence has fewer than 48,000 frames.

Own-TTS pooled evidence retains the measured speaker score, passing flag,
threshold and model requirements. An unmeasured own-TTS recipe instead requires
a null speaker score, `speakerPassed: false`, a finite threshold in [0, 1] and
a nonempty speaker model. Word, acoustic, consent, asset and video guards remain
unchanged; absence of evidence never permits an unmeasured recipe. Stored assets
remain renderable after voice deletion. Windows reader/validator/render-preparation
parity does not change `VoiceLabTakeRun`: short-take generation still refuses
insufficient speech and pooled/unmeasured generation support remains owed.
The isolated `short-speech-recipe-cases.json` corpus pins this wire contract.

Version 3 adds explicit `voiceLab.cleanAudio`, `voices`, and `videoAssets` and requires every unrejected candidate to carry a complete `recipe`. `cleanAudio` records `off` with null asset and mix, or `on` with an asset and mix; Core reports `cleanAudioUnsupported` for active non-null use until Media implements it. A segment records `scope: passage | fullTake`; a full-take group covers the take without the patch 15%/60-word budget. Candidate recipes record asset trim, fit factor, gain, relative words (every TTS word `synthetic: true`, bridge words included), bounded source and assembled chunk spans with request IDs and seeds, room tone or explicit null, in/out seam policy, tagged video mode, applicable QA, provenance, cost quote and own/stock voice source. `usd: null` means the price was unknown. The source transcript, word times, cuts and reverse-DNS extensions remain unchanged. No v2 segment is promoted automatically; recovery needs explicit future per-segment review.

`VoiceLabRenderContract.prepare(project, scope, labelPosition)` uses `VoiceLabOutputPlanner` as the sole source of ordered pieces, mapping and captions. It returns an immutable selected-recipe snapshot and `VoiceLabDisclosurePlan` for that exact project, scope and position; downstream consumers must call `verify` before using it. Full ignores `activeClipId`; a clip cannot bisect an enabled replacement. Disabled and excluded replacements remain source-renderable. Candidate selection transfers the complete validated candidate recipe into segment fields, and accept/enable/disable/delete remain reversible project transitions that never delete paid assets. New own-voice acceptance requires an active consent reference; a previously accepted asset remains playable after voice deletion because rendering uses its stored consent evidence, not a provider lookup or a new speaker match. A record is evidence of generation/accept review, not speaker verification by itself.

**Voice references (2026-10-26).** `addVoiceReference` adds an own-voice reference to a version 3 project, and `markVoiceDeleted` sets an existing one to `deleted`. Both refuse version 1 and 2 projects with `requiresVersion3`, and both return a new project without changing segments or assets.

A new reference must meet every condition below; any violation throws `invalidVoice`:

- an ID and consent record ID that follow the Voice Lab ID rule, with the ID unique in the project;
- provider `elevenlabs`;
- a voice ID of 1–128 ASCII letters, digits, `_` or `-`, matching the provider client's path-safe rule;
- status `active`;
- a display name of 1–60 Unicode scalars after trimming Unicode whitespace; the trimmed name is stored (§6.1);
- no other active reference with the same provider and voice ID. A deleted reference does not block it.

Marking a missing ID throws `missingVoice`. Marking an already deleted reference returns an equal project. Deletion never removes the reference, a segment or an asset.

Earlier own-voice segments still validate and prepare with their stored consent evidence. Accept, however, requires every unrejected own-voice candidate in the segment to name an active reference, selected or not, and throws `consentUnverified` otherwise. A rejected candidate cannot be selected, so it needs no active reference. Candidate selection does not check voice status: a take accepted while consent was active stays selectable and renderable after deletion.

A loaded project whose references share an ID fails with `consentUnverified`, the code for every other defect in a single reference. These transitions are pure values without I/O or undo registration (§10.3).

**Stored recipe shape (2026-10-26).** Version 3 validation checks the project schema shape of every stored recipe, rejected or not, of any kind or voice source. The check includes:

- ID and SHA-256 patterns;
- non-empty chunks, region, endpoint, model and voice ID;
- the provenance provider pattern `[a-z0-9-]+`;
- the cost quote ID, and a `usd` that is null or at least 0;
- finite numbers;
- non-negative counts and sample positions;
- `transcriptMatch`, `speakerScore`, `speakerThreshold`, `faceX` and `faceY` within [0, 1];
- a non-empty `speakerModel`, video provider and video model when present;
- `syncMode` null or `remap`.

For each candidate in order, an unrejected candidate first passes render policy, then every stored recipe passes the shape check; the first failure is reported, and a shape failure is `invalidSegment`. Accept therefore never returns a project that fails `project.schema.json` or cannot be written as JSON.

Render policy also refuses an unrejected candidate whose provenance endpoint contains `://`, with `invalidSegment`. Selecting that candidate would copy the endpoint into the segment, whose provenance rule refuses it with the same code.

Every saved `video` object carries all 15 keys, with `null` for the fields its mode does not use. The schema and both platforms' project readers require every key, explicit `null` included (architecture §2.1 rule 8). Files written by development builds before 2026-10-26 that omit these keys are refused.

The shared cases are `shared/fixtures/voice-lab/upgrade-cases.json`, generated by `tools/fixtures/voice-lab/generate_upgrade.py` and described in `upgrade-README.md`.

Every unrejected recipe, unity or nonunity, selected or not, must also satisfy the selected segment's content-duration rule: `abs((trimEnd − trimStart) × audio.stretch − outDuration) ≤ 1 / assetSampleRate`. Each Core uses one shared helper for the project and render-validator checks; failure is `invalidSegment`. Passing either baseline below does not waive this rule. `unity-inconsistent-alternate` in `render-cases.json` pins a valid selected candidate and an unrejected alternate whose 96,292 content frames at 96 kHz exceed its declared 1.003 s by four frames, with an 8 kHz source and replacement [1.5000416666666667, 2.503]. Both validators refuse the alternate before it can be saved or selected; rejected candidates retain their shape-only check.

For a unity recipe (`audio.stretch == 1`), validation compares content on the asset frame grid, not a binary64 duration ratio: `jsRound(trimEnd × a) − jsRound(trimStart × a) == outputFrames`. Let `windowFrames = jsRound((samples(replace.end) − samples(replace.start)) × a / sourceRate)` and `windowDuration = replace.end − replace.start`. The recipe ties `outDuration` to the content with `residualFrames = jsRound((outDuration − windowDuration) × a)`, `outputFrames = windowFrames + residualFrames` and `outDuration = windowDuration + residualFrames / a`, allowing at most four ULPs of the larger duration for arithmetic roundoff. Exact fits have zero residual frames; partial fits use the planner's residual frames. Validation first tries these equations with the binary64 baseline `replace.end − replace.start`. Only if that fails, and `outDuration` is exactly `samples(outDuration) / sourceRate` (an existing source-grid recipe), it tries them with `(samples(replace.end) − samples(replace.start)) / sourceRate`. Every recipe may satisfy the binary64 baseline; a bitwise source-grid duration does not choose the baseline. Vectors: `unity-binary64-residual-eight`, `unity-binary64-residual-nine` and `unity-legacy-source-grid-only` in `render-cases.json`. New fitted recipes always use the binary64 seam-time subtraction in §8.9.3. Nonunity stored recipes must satisfy the same one-asset-frame content-duration check as unity recipes, in addition to their duration-ratio and `STRETCH_OK` checks; Media still refuses them (ADR-R30).

All source intervals use JavaScript half-up rounding on the source sample grid; trim and handle frames use the asset sample grid. A centered N-frame seam has left half `floor(N/2)` and right half `N − floor(N/2)`. Equal-power gains use `u = i/(N−1)` for `N ≥ 2`, with exact endpoints. Stored gap seams use 20 ms and hard seams 12 ms; real take edges use explicit `none`. In a clip scope the first piece may carry an incoming gap or hard seam, and the last an outgoing one, away from the take's edges: nothing renders beside it, so the generated piece plays from its trim as at a take edge, and its fade is neither rendered nor checked there (`VoiceLabRenderContract.clipOutputEdge`, a clip's own edge, §8.4 step 1). The full take still renders and checks that seam. A full take's first or last piece keeps requiring `none`. Every gap or hard seam's centred fade lies inside the take, its outer half lies in the kept source beside the seam (or, for a seam at a cut, in the output piece across the cut), and the window holds both inner halves (§8.4 step 5). Window placement refuses a hunk that cannot meet these with `seamFadeOutsideTake`, `seamFadeCrossesCut` or `windowTooShort`, and one beside another enabled replacement that cannot keep both pieces' fades with `overlapsReplacement` or `adjacentReplacement` (§8.4 step 6). A scope where one replacement's seams already fail prepare's rule (§8.4 step 6) is refused with `invalidInput` and that replacement's ID. So in a scope that validates and prepares without the new window, every window it returns also validates and prepares, including with other enabled replacements, and a replacement whose fade a later cut has crossed, which prepare still renders, does not block a window elsewhere. Touching synth pieces share one agreeing seam. Missing handles, a fade shorter than two frames, a clip ending on an internal seam, or overlapping windows fail preparation without shortening a fade or swallowing even a one-sample source gap. Ordinary source cut joins retain their separate 5 ms linear fade. Passage TTS with Clean audio off requires the stored 0.5 s room-tone run; when no source gap holds a whole run, the passage is refused with `roomToneUnavailable` before any paid take, and the UI offers Clean audio (§8.7). Full take and voice changing have an explicit null policy when room tone is not needed.

An incoming synth seam needs `floor(N/2)` output samples of asset handle before its trim; an outgoing seam needs `ceil(N/2)` after its trim, including when two synth pieces share the seam. For a needed half of `k` source-grid output samples, the minimum raw handle is `ceil(k × assetSampleRate / (sourceSampleRate × audio.stretch))` asset frames. A touching synth seam has zero source handle on both sides and keeps the one N-frame fade.

`video.mode` is one of `source`, `retimed`, `zoomCover`, or `lipsync`, with mode-specific data validated and retained. Pure Core preparation accepts `source` when rounded replacement input/output sample lengths are equal, and the §8.9 step 3 policies `zoomCover` and `lipsync` with their validated mode-specific data. `retimed` and changed-duration source mode still report `videoModeUnsupported`; unknown mode strings and integer enum values are invalid. Native Mac request capture accepts prepared source-video recipes and the explicitly chosen, composition-verified `zoomCover` route with factor 0.80–1.25 and crop 1.12. Windows retains its explicit unsupported visual-route refusal. Both platforms still refuse legacy retimed and lip-sync rendering before native work. Provider job support alone does not enable a render route. Core validation keeps a stored fit factor within `STRETCH_OK` (`[0.92, 1.08]`). That range is only a validation bound: under ADR-R30 every renderable recipe has a fit factor of 1, and Media refuses any other value (below). Retime policies validate `[0.80, 1.25]`. TTS requires timestamped alignment, applicable transcript and calibrated speaker QA evidence; stock voice changing does not inherit TTS-specific transcript/speaker gates. Core does not claim a QA record proves actual speaker verification.

The prepared disclosure derives kinds, synthetic output seconds, persistence (`voiceChanger ≥ 50%` or all AI `> 30%`), first exposure `[0,min(3,duration)]`, and clamped segment intervals expanded by 0.5 s and merged when their gap is less than 1 s. It stores 150 ms fades, chosen position and language-specific post text. It does not draw a label, write XMP/sidecar output or accept a render. Callers use it only with native composition and visible/provenance output bound to the same prepared contract.

**Mac renderer.** Media renders reviewed, equal-rounded-length v3 source-video recipes with unity audio fit through `CompositionBuilder` for preview, MP4 and edited WAV. The App and CLI now prepare requests for this saved-recipe subset; legacy CLI plan output remains guarded. It validates the prepared request and source identity, snapshots paid audio, stages bounded source/mixed/fitted CAF on the source grid, and retains those files through player or reader completion. Synthetic tests compare decoded MP4 AAC waveform levels, correlation and marker positions with production edited WAV across passage, full-take and touching-piece routes while allowing one AAC priming packet at the boundary. The player test verifies graph and scratch lifetime after load and close; it does not establish audible playback.

**Nonunity refusal.** Both renderers refuse every recipe whose `audio.stretch` is not 1, before paid snapshot, scratch or output creation: Mac reports the typed `nonunityFitUnsupported` capability error, and Windows throws `VoiceLabTempoException`. Both messages say that VoxClip does not support a take stretched to fit its window. Under ADR-R30 this refusal is permanent; it stays until a later ADR adopts a micro-stretch (§8.9.5). Only duration-arithmetic roundoff takes the unity path: within four binary64 ULPs of 1 on Mac, and 1 or its immediately adjacent binary64 values on Windows, so `1 + 1e-9` is refused. The TimePitch and `atempo` diagnostics behind the refusal are recorded in [`doc/archive/voice-lab-stretch-history.md`](../archive/voice-lab-stretch-history.md).

Mac export estimates planned peak scratch, muxing, XMP stage, metadata and prior-output rollback bytes across the actual volumes before creating snapshots or output, then rechecks as work advances. After destination and prepared-request safety checks, an empty output timeline fails with `everythingCut` before the WAV size estimate, capacity check, source reader, paid snapshot or output staging. For combined CLI output, the same transaction preflight also includes the edited WAV partial before WAV staging; an already staged WAV is reflected in free space and is not counted again. A known WAV frame count beyond the RIFF limit fails before reader, snapshot or output creation. There is no fixed 15 GiB product reserve. A sidecar partial is removed only after this invocation exclusively creates it. The app bundle supplies the version for provenance; CLI supplies its declared version explicitly, and a missing version fails before export. Generation, live providers, consent capture, changed-duration video, other video modes and lip sync remain outside this guarded renderer.


**Mac persisted-recipe request wiring.** The App and CLI use the canonical `<data>/VoiceLab` root and prepare the frozen project, selected full or clip scope and the default top-right disclosure position (§11.2) before rendering. Transport, scrubbing, dormant source cuts, captions and output sizing follow the prepared timeline. Full App export ignores its preview clip; CLI preserves the saved active scope unless explicitly overridden. Caption layout retains the project's original settings, including per-aspect position and overrides, while displaying the prepared source and replacement words. Captions Off removes captions but retains disclosure. Missing or altered paid assets, invalid recipes, active v2 synth, unsupported video modes and nonunity fit refuse rendering; a failed current preview request clears its player, and cancellation or stale requests cannot clear a later preview. Combined CLI MP4/WAV/SRT/provenance still uses Media's capacity preflight and publication transaction. No consent capture, generation, candidate acceptance, video retiming or lip-sync workflow is enabled by this caller integration.

**Windows renderer.** `VoiceLabRenderInput` captures an isolated project and verifies its prepared request, media and captions before asynchronous preparation. `ComposeSnapshot.Timeline` drives bounded source/synth audio, video lookup and output duration through the existing preview, MP4 and edited-WAV paths. Prepared private asset leases remain alive until the readers and WASAPI producer stop. The single `FrameComposer` draws disclosure after captions; the exporter stages recognized XMP and the final MP4 hash/provenance through the existing output transaction. Combined CLI destination/capacity helpers include requested WAV/SRT/sidecar and previous outputs.

**Windows persisted-recipe request wiring.** The App and CLI now prepare the exact current v3 project and selected full or clip scope, then capture it with the canonical `<data>/VoiceLab` paid root. Full export ignores the editor's active clip; clip export uses that clip's edits. Synthetic captions, transport and output sizing follow the prepared output timeline, including when captions are off. Windows preview/export admit the already reviewed source-video, equal-rounded-length, unity-audio subset and publish mandatory disclosure outputs through the existing Media route. Missing or changed paid audio and unsupported recipe, video, clean-audio or fit policies stop with actionable errors; a failed preview update disposes its old player and frame. Disabled or excluded replacements still use source rendering. Version 2 active synth and the legacy CLI `plan --json` shape remain refused. This wiring does not capture consent, generate or accept a candidate, verify a speaker, apply nonunity fit, retime source video, lip-sync or complete publishing.

**Windows caller acceptance for that subset.** An isolated normal ARM64 Debug App accepted the real first-launch terms UI, reopened a persisted synthetic v3 project, advanced its WASAPI-driven preview clock through a selected replacement, and published full and selected-clip MP4/SRT/provenance sets. Independently decoded 1280×720 outputs showed the AI MODIFIED chip, source and synthetic caption glyphs, and the synthetic tone at the scope's mapped time; the full output lasted 7.0 s and the selected clip 3.4 s. A second saved project with a moving synthetic source verified three source-frame positions in each App output against Core's full or clip map. The matching crop had 4.70–6.05 mean channel error after encoding; a 0.6 s wrong source position had 21.71–62.63. The App showed missing and altered paid-asset notices in preview and export, cleared the preview, kept published output hashes, and left the synthetic paid file unchanged after restoration. Standalone ARM64 and self-contained x64-under-ARM64-emulation CLI combined MP4/WAV/SRT/sidecar routes passed with 336,000 edited-WAV samples and the audited six-DLL runtime for the matching architecture. An independent ISO BMFF parser found one top-level Adobe XMP UUID and the exact IPTC DigitalSourceType property in all six native App/CLI MP4 routes, with every sidecar bound to the final MP4 hash. A schema-v1 CLI export and normal App playback still worked. Earlier guest screenshot methods returned a white or stale entire App window and did not establish visible preview. The parent R4 repeat built exact committed source `793116f` and observed all six audited ARM64 DLLs in the normal App. After the host VM surface became responsive, actual live preview captures showed replacement WORDS at 3.0 s and the AI MODIFIED label; native play/pause/seek and stable paused transport were observed. Process-specific WASAPI loopback included only that App process tree. After alignment, all 336,000 stereo float frames exactly matched the production edited WAV, including the 660 Hz replacement interval. This establishes synthetic App audio output, not physical speaker audibility or human speech quality. The repeat restored the previously observed acceptance receipt for unchanged runtime terms; it did not accept new terms. Its first bounded capture ended before full playback and remains retained as incomplete. Installed App, physical x64, real voice and full consent/generation workflow acceptance remain open.

On Windows, native ARM64 and x64 under ARM64 emulation verified unity passage, full-take and touching output, source-only scopes, WASAPI play/pause/seek/disposal, marked MP4/WAV and rollback. These synthetic routes do not establish speech intelligibility, installed behavior or physical x64 performance. The R5 native check uses a saved caption position and unmodified `CaptionEngine` page geometry; preview and decoded export preserve the visible caption while the disclosure moves to the opposite corner.

Windows capacity accounting uses actual volume identities, including drive/mount aliases. Empty edited-WAV timelines report `EverythingCut` before querying capacity or creating readers/partials; known synthetic RIFF overflow also fails before preparation. Paid originals and existing published outputs remain protected on cancellation or failure.

---

## 11. Disclosure (EU AI Act Article 50)

### 11.1 When disclosure is required

Disclosure is derived per export, from the segments that are enabled inside the exported range:

```
segs        = enabled voiceLab.segments overlapping the exported range
required    = !segs.isEmpty
kinds       = unique(segs.kind) ∪ (any seg with video.mode == "lipsync" ? {"lipsync"} : {})
aiSeconds   = Σ edited duration of segs within the range
persistent  = kinds contains "voiceChanger" covering ≥ 50% of the range
              || aiSeconds / rangeDuration > 0.3
```

Clean audio never makes disclosure required.

The rules follow the Article 50 timeline and guidance:

- Article 50 has applied since 2 August 2026.
- The Commission Guidelines (20 July 2026) put "synthesis of realistic speech in a specific person's voice" in scope. They put noise reduction out of scope.
- Intent and consent do not exempt content from labelling.
- For video, the label must be visible at the start, and end credits alone are not enough.
- The open-source exemption in Article 2(12) does not cover Article 50.

### 11.2 Burned-in label

The label is drawn by the same compositor that draws captions: `FrameCompositor` on macOS and the Skia renderer on Windows. It sits above the captions.

| Property | Value |
|---|---|
| Text | `AI MODIFIED` (Latin capitals, the EU Code of Practice wording) |
| Font | DM Sans Bold (`shared/fonts/dm-sans/DMSans-Bold.ttf`), size `0.024 × output height` px, letter spacing 0.06 em |
| Chip | background `#000000` at 70% opacity, blended in gamma-encoded sRGB (not linear light); text `#FFFFFF`; padding 0.35 em vertical and 0.6 em horizontal; corner radius 0.3 em |
| Position | default top-right. Options: top-left, top-right, bottom-left, bottom-right. The margins are 5% of output width and 5% of output height |
| Collision | if the chip rectangle intersects the caption block in any frame of an interval, move it to the opposite top corner for that interval |
| Fades | 150 ms in and out |
| Intervals (edited timeline of the exported clip) | `[0, 3.0]`, plus `[segStart − 0.5, segEnd + 0.5]` for each segment, clamped to the clip. Merge intervals that overlap or lie less than 1.0 s apart. When `persistent`, the whole clip |

- **Per export.** Each exported clip is its own first exposure, so the intervals are computed per clip.
- **Contrast.** White on 70% black blended in sRGB has a contrast ratio of at least 8:1 over any background (worst case, a white background, gives about 8.5:1), which meets WCAG 2.1 AA. A linear-light blend would drop to about 3:1, which is why the blend space is fixed.
- **Default build.** The label cannot be turned off while `required` is true. Only its position can change, in Settings → Voice Lab → Label position.
- **Preview.** The preview draws the label too, so what you see is what you export.

### 11.3 Post text line

The post disclosure line is optional (user decision, 1 November 2026). In the Mac Export job, sharing starts in the collapsed “Share to X or LinkedIn…” section (`ui.export.shareExpanded`). **Add 'AI MODIFIED' line to the post** is **OFF by default always**, including exports containing AI-voiced phrases. Opting in appends the exact line below on its own paragraph after a blank line. Copy caption, Open X and Open LinkedIn use the current text without an interstitial. This does not change the required burned-in video label, render disclosure plan or provenance. Windows follows this contract when its inline Export lane lands; its existing dialog is pending migration.

| Condition | en | et (draft, needs native review) |
|---|---|---|
| `tts` | Some words in this video were re-voiced with an AI copy of my own voice. | Mõned sõnad selles videos on loetud minu enda hääle tehisintellekti-koopiaga. |
| `voiceChanger`, own clone | The voice in this video was converted with AI into a copy of my own voice. | Selle video hääl on tehisintellektiga muudetud minu enda hääle koopiaks. |
| `voiceChanger`, stock voice | The voice in this video was changed with AI. | Selle video häält on muudetud tehisintellektiga. |
| also `lipsync` (appended sentence) | Lip movements in parts of it were generated with AI. | Osa huulte liikumisest on loodud tehisintellektiga. |

- Core builds the line (`VoiceLabDisclosurePlan.postText`) from the sentences in this order: `tts`, then `voiceChanger` (own clone or stock voice), then `lipsync`, joined by single spaces. It is the only source of the line.
- The line is Estonian when the primary language subtag of the transcript language (the part before the first `-`) is `et`, compared ASCII case-insensitively: `et`, `et-EE` and `ET` match, `eto` does not. Otherwise it is English.
- The caption field opens with the saved or default caption and the post-line toggle off; a previously appended exact generated line is omitted until the user opts in. When the user turns the toggle on, White_Space at the end of the caption is dropped and the line is appended after a blank line (`SharePostText.fieldText`). The field text stays within the 3,000 Unicode scalars of `share.captions`: when the caption, the blank line and the line would pass 3,000, the caption is cut with the composer rules of `doc/publishing.md` §2.1 (rules 4 to 6, with `…`), measured in Unicode scalars against 3,000. The line is never cut.
- The line is present when the caption contains it after both are NFC-normalized, every run of White_Space is collapsed to one space and the ends are trimmed (`ShareDisclosure.isPresent`). Any other edit to the line counts as removing it.
- The user may edit the caption or turn the toggle off at any time. Turning it off removes the exact generated post line immediately, with no Share anyway / Restore line interstitial. Only when the rendered export actually contains AI-voiced phrases, show the inline hint “Your video still shows the AI MODIFIED label.” Nothing nags on Done.
- When the user opted in, truncation for X and for VoxConvo's 2,048-unit `text` (the composer text in `doc/publishing.md` §2.1) removes the line's last occurrence, cuts the rest of the caption and appends the line after a blank line. The disclosure line is never cut, and in truncated text it is always last. A caption that fits is sent unchanged, wherever the line is. Copy caption and Open LinkedIn never truncate.

### 11.4 X

- **M1-style intent links** (`https://x.com/intent/post?text=…`) cannot set a disclosure flag. When `required`, Open X also shows a checklist tip: "Turn on 'Made with AI' in the post's content disclosure before posting."
- **Posting through the X API** (`doc/publishing.md` §5): `POST https://api.x.com/2/tweets` must include `"made_with_ai": true`, which is described as "Disclose that the tweet contains AI-generated media". The flag reportedly cannot be changed after posting.

### 11.5 LinkedIn

LinkedIn's posting API has no disclosure field. When the user opts in, the post text line supplies the text disclosure. C2PA (§11.7) is embedded in the MP4 when enabled. LinkedIn shows a "Cr" icon for C2PA credentials it reads; whether that happens for a self-signed manifest, and whether the manifest survives its transcode, is unverified.

### 11.6 VoxConvo

- The publish call (`doc/publishing.md` §3.5.3) adds `aiDisclosure: { "modified": true, "kinds": ["tts","lipsync"], "aiSeconds": 4.1 }` to `NewPostInput`, and the text carries the line from §11.3.
- This needs a vox-api schema change and a vox-web badge. Both go in the publishing change lists before M3.
- `doc/publishing.md` §5.2 uses the same `aiDisclosure` object for cross-posting, plus the optional post line when the user opts in.

### 11.7 Machine-readable marking: XMP and C2PA Content Credentials

- **Mandatory mark.** When `required` is true (§11.1), the export **must** carry a machine-readable mark, and the default build offers no way to turn it off. Both platforms embed XMP metadata in the MP4 with `Iptc4xmpExt:DigitalSourceType = http://cv.iptc.org/newscodes/digitalsourcetype/compositeWithTrainedAlgorithmicMedia`. This needs no optional component.
- **MP4 staging (ADR-R27).** Finalize the native muxer output first. Validate its top-level boxes, then copy it with bounded buffers to a distinct, exclusively created stage and append one standard Adobe XMP UUID box (`BE7ACFCB-97A9-42E8-9C71-999491E3AFAC`). Existing XMP, malformed box bounds and size-zero boxes are rejected before staging; do not strip or silently replace provider marks. The completed copy retains the original media bytes and chunk offsets. This supersedes only the earlier AVAssetWriter metadata / FFmpeg `udta` implementation route: the tested metadata calls did not retain XMP in their finished MP4s.
- **Hash and publish.** Bind a detached provenance snapshot to the verified project and prepared render before asynchronous I/O. Reserve disk for the additional MP4 copy before starting output. Hash the final marked MP4 after all metadata changes, including C2PA if present, and generate §11.8's sidecar with the intended published basename and actual app version. Stage the sidecar separately and publish the MP4, sidecar and requested SRT/WAV together through the existing export transaction. Cancellation or any marking, sidecar or publication failure preserves existing destination files and cleans only owned stages; an unmarked intermediate must never become the published export.
- **Acceptance.** Independently extract the finished MP4's XMP and verify the exact IPTC RDF property, one top-level Adobe XMP UUID and the sidecar's hash of the final bytes. Run these checks through each production export path, including cancellation and publication rollback. Helper-only probes do not establish compositor, preview, transaction or app/CLI acceptance; each newly wired caller route needs its own native verification before it is accepted.
- **C2PA on top.** When the C2PA component is present, a signed C2PA manifest is added as well for every export where `required` is true. The Settings → Voice Lab toggle "Add Content Credentials (C2PA) to exports" applies only to Clean-audio-only exports (no synthetic segment), where it defaults to on.
- **Libraries:**
  - macOS: `c2pa-swift` (contentauth, Apache-2.0).
  - Windows: a bundled, signed `c2patool.exe` (contentauth, v0.28.3 or later), invoked with a manifest file.
  - Without the component, the provenance sidecar (§11.8) is still written.
- **Manifest.** Validate the field names against the C2PA 2.4 manifest reference in spike S9.
  ```json
  {
    "claim_generator_info": [ { "name": "VoxClip", "version": "<app version>" } ],
    "title": "<export file name>",
    "assertions": [ { "label": "c2pa.actions.v2", "data": { "actions": [
      { "action": "c2pa.opened" },
      { "action": "c2pa.edited", "description": "Cut words and pauses" },
      { "action": "c2pa.filtered", "description": "Noise reduction (ElevenLabs Voice Isolator)" },
      { "action": "c2pa.edited",
        "description": "Re-voiced 2 phrases (4.1 s) with an AI clone of the speaker's own voice",
        "digitalSourceType": "http://cv.iptc.org/newscodes/digitalsourcetype/compositeWithTrainedAlgorithmicMedia",
        "softwareAgent": { "name": "ElevenLabs eleven_v4" } },
      { "action": "c2pa.edited", "description": "Lip movement regenerated (fal-ai/latentsync)",
        "digitalSourceType": "http://cv.iptc.org/newscodes/digitalsourcetype/compositeWithTrainedAlgorithmicMedia",
        "softwareAgent": { "name": "fal-ai/latentsync" } }
    ] } } ]
  }
  ```
  Include only the actions that apply. Use the IPTC spelling `compositeWithTrainedAlgorithmicMedia`; one C2PA guidance page misspells it.
- **Signing.** Use a per-install, self-signed ES256 certificate, created on first use.
  - The private key is stored in the Keychain or DPAPI (account `c2pa-signing-key`) and the certificate in `<data>/VoiceLab/c2pa/cert.pem`.
  - When c2patool needs a key file, write it to a temp file readable only by the user and delete it right after.
  - Validators show such manifests as "unknown signer", and the settings footnote says so.
- XMP and C2PA metadata are the machine-readable marking under Article 50(2), but platforms often strip them. The visible label is what viewers see.

### 11.8 Provenance sidecar

Every export that has Clean audio or any synthetic segment gets `<export name>.provenance.json` written next to it. Writing it for every export is a user option.

```json
{
  "schema": "voxclip-provenance/1",
  "app": { "name": "VoxClip", "version": "0.3.0", "platform": "macos" },
  "export": { "file": "intro-9x16.mp4", "sha256": "…", "durationSeconds": 42.317, "createdAt": "2026-10-25T12:30:00.000Z" },
  "source": { "contentKey": "…", "durationSeconds": 612.4 },
  "edits": { "cutWords": 17, "cutPauses": 4, "corrections": 2 },
  "cleanAudio": { "provider": "elevenlabs", "endpoint": "audio-isolation", "mix": 1.0 },
  "aiSegments": [
    { "kind": "tts", "outputStart": 12.10, "outputEnd": 13.78, "text": "I said 2025",
      "provider": "elevenlabs", "model": "eleven_v4", "voice": "own-clone", "seed": 3141592653,
      "lipsync": { "provider": "fal", "model": "fal-ai/latentsync" },
      "generatedAt": "2026-10-25T12:10:00.000Z", "consentRecordId": "6f0c2c1e-…" }
  ],
  "disclosure": { "required": true, "persistent": false, "labelIntervals": [[0, 3.0], [11.6, 14.28]],
                  "postText": "Some words in this video were re-voiced with an AI copy of my own voice.", "c2pa": true },
  "consent": [ { "recordId": "6f0c2c1e-…", "verifiedAt": "2026-10-25T12:00:00.000Z" } ]
}
```

The sidecar never contains keys, voice samples, consent audio, embeddings or file paths outside the export folder.

### 11.9 Watermarks and metadata

VoxClip never removes, alters or hides ElevenLabs SynthID watermarks or provider metadata, as ElevenLabs' Prohibited Use Policy requires. Ordinary gain, crossfade, silence-only fit (§8.9) and encode steps are allowed. No step may be added whose purpose is to defeat detection.

### 11.10 Legal review gate

The Guidelines do not settle whether a free, open-source, bring-your-own-key desktop app is a "provider" under Article 50(2), or whether a one-word own-voice patch meets the deepfake threshold. This spec takes the conservative reading: every synthetic segment in a realistic talking-head video is labelled.

**M3 must not be released before a legal review of §11**, including whether the mandatory XMP `DigitalSourceType` mark plus the optional self-signed C2PA manifest (§11.7) satisfy the machine-readable marking duty. Article 50 penalties fall in the €15M / 3% tier. This research is not legal advice.

---

## 12. Privacy, logging, storage

| Data | Leaves the device? | Where it is kept |
|---|---|---|
| Source audio for Clean audio | to ElevenLabs, only on the user's click | cache input WAV (evictable); result in `<data>/VoiceLab/<contentKey>/` |
| Consent statement audio | to ElevenLabs STT (check) and IVC (one sample) | `<data>/VoiceLab/consent/<recordId>/` until the voice is deleted |
| Training samples (project spans or a read-aloud) | to ElevenLabs IVC | temporary; deleted locally after upload or explicit enrollment discard; hashes kept |
| Patch text and context text | to ElevenLabs TTS (`previous_text` / `future_text`, ≤ 100 or 300 characters) | in the project segment |
| Lip-sync window video and audio | to fal.ai or sync.so | deleted remotely where the API allows; result in `<data>/VoiceLab/<projectId>/` |
| Speaker embeddings | never | in the consent record |

- Logs record the provider, endpoint path, model id, HTTP status, durations, byte counts and request ids. They never record audio, text, statements, voice ids paired with names, or keys.
- About → "What leaves this device" adds a Voice Lab section listing the rows above.

---

## 13. Later work and integration limits

- **Full-take rewrite and re-voice** remains in scope alongside passage rewrites. The current Core service accepts a full-take rewrite request and keeps source word timings, but a long take needs bounded generation chunks, reversible timeline composition, preview/accept/undo, disclosure and optional lip sync before it is available in the app. Estimate provider charges from current provider data; old illustrative per-minute figures are not prices to display to users. For full-take output:
  - offer a voiceover format with no lip-sync claim and a persistent "AI voice" label;
  - sentence-mapped lip sync, retiming each clip within ±25%;
  - a teleprompter re-record prompt, which the app should suggest first.

  A full take is generated per sentence chunk. Only chunks that fail QA or fall outside the chosen video treatment's tolerance, such as the ±25% sentence retime, are regenerated, never the whole take, and the timeline follows the chunks' natural length (ADR-R30).
- **Own-voice dubbing** (for example Estonian ↔ English) is considered later.
  - ElevenLabs Dubbing v2 has been in the API since 6 Aug 2026 (alpha). It costs $2.20 per minute, accepts files up to 3 GB, and its output is "a high-quality preview, not a production master". It has no lip sync.
  - The alternative is to translate with the user's LLM, then run TTS in the own clone, then optionally lip sync.
  - Translation is not exempt under Article 50, so the label adds "translated".
- **Professional Voice Clone** as a "verified voice", using ElevenLabs' captcha, is later.
- **sync.so dialogue editing** (`/v2/transcriptions` → `/v2/dialogue-edits` → `/v2/generate`) is a spike, not a plan. It would replace most of §8 for single-speaker videos up to 10 minutes. But it clones voices through sync's own ElevenLabs pool, which VoxClip's consent record does not cover, it needs organisation feature flags, and it bills for the whole video.

---

## 14. Spikes and open questions (resolve before the M3 beta)

| # | Question | Blocks |
|---|---|---|
| S1 | Does `/v1/text-to-dialogue/with-timestamps` with `eleven_v4` return non-null `alignment` for a single input, with absolute (not chunk-relative) times? Does `/v1/text-to-speech/{id}/with-timestamps` accept `eleven_v4`? | §8.5, §8.8 |
| S2 | Estonian IVC quality on `eleven_v4` compared with `eleven_v3`, for 1–3-word patches with `previous_text`/`future_text`. Does `similarity` 0.8 hold? | §8 defaults |
| S3 | Do Voice Isolator and Voice Changer preserve duration, and which formats come back? Is the Voice Changer acceptable on Estonian? | §4.4, §7 |
| S4 | When is `requires_verification` true for API-created IVC voices? | §6.7 |
| S5 | Which IVC upload formats are accepted (M4A AAC, WAV, FLAC)? How does multipart encode `labels`? | §6.5, §6.7 |
| S6 | WeSpeaker ResNet34-LM (CC BY 4.0), Mac ONNX Runtime SwiftPM 1.19.2 CPU. On 2026-10-29, clean P99.9 + max(0.002, drift), rounded up to 0.01, publishes English τ = 0.45. Production scoring covers 80 clean calibration + 66 disjoint harder speakers, 438 source clips, 876 renders at 48/44.1 kHz and correlated, not independent, pairs. Every corpus/rate meets FAR ≤ 0.5% and same-speaker pass ≥ 95% (worst 0.113960% / 98.989899%; full table in §6.6). Requires installed, hash-verified assets. Estonian stays unavailable; its calibration, the user's Mac microphone check before release and Windows runtime parity remain owed. | §6.6, the M3 release |
| S7 | Real processing times for fal LatentSync, lipsync-2 and sync-3 on 3 s and 10 s windows at 1080×1920 | §9 UX |
| S8 | The fal REST upload-initiate path and the storage lifecycle header for short retention. Whether sync.so watermarks output on its lowest plan | §9.4, §9.5 |
| S9 | Validate the C2PA manifest against spec 2.4. Does a self-signed manifest survive and display on LinkedIn and X? | §11.7 |
| S10 | Does `text_to_speech` permission also cover Text to Dialogue? Exact error-body fields for missing permissions | §2.2 |
| S11 | Map ElevenLabs `tier` strings to "Pro or higher" for 44.1 kHz output | §2.3 |
| S12 | Legal review of §11 | M3 release |
| S13 | Paid calibration, only with the user's explicit approval: 5 passages × 3 seeds per language on the user's own voice, plus `voice_settings.speed` 0.9 and 1.1 probes on Eleven v3 (about $0.25–1). How much does take length vary between seeds, how accurate is the length budget, and does speed change the duration? | §8.6 speed, §8.9.1 |
| S14 | Resolved: one affirmative approval for the immutable quote set of up to three sequential takes plus bounded Scribe QA, with one summed displayed cap. Consume per dispatch; discard unsent remainder on early stop, cancellation or changed inputs. Approved remainder stays valid until the run ends (§2.6). | Closed by lead decision; §8.6, design §6.3 |
| S15 | Superseded for Mac Rewrite by the 2026-11-04 automatic-fit decisions above: at most three selective wording requests, with per-reply inline approval on API-key connectors. Other proposal routes retain their existing quoted Shorter/Longer sends. Audio synthesis always requires its own paid approval. | Mac automatic wording fit; §8.9.1 for other routes |
| S16 | The listening check that gates the fit policy, and the tuning of the six fit constants from its answers | §8.9.4, ADR-R30 |

---

## 15. Acceptance tests

Unit tests run in both suites (`VoxClipCoreTests`, `VoxClip.Core.Tests`), with shared fixtures in `shared/fixtures/voice-lab/`:

1. **Word diff (§8.2).**
   - `"I said 2024"` → `"I said 2025"` gives one voice hunk of one replaced word.
   - Deletion only gives a cut hunk. A case-only change gives a textOnly hunk.
   - Two voice hunks separated by 2 equal words merge, with the bridge words re-voiced.
   - Tie-breaking is deterministic.
2. **Patch budget.** 61 changed words, or 16% of the words, disables voice hunks.
3. **Seam placement (§8.4).**
   - A gap of 0.2 s two words to the left puts the seam at its quietest frame.
   - No gap within 3 words gives a hard seam at `a.start − min(0.03, max(0, gap)/2)`.
   - A window with no kept or replaced item before its first word extends to sample 0 with seam kind `none`. It absorbs earlier cut items, so a cut "um" at 0.0 s before a rewrite of the first sentence renders. A window with no kept or replaced item after its last word extends to exactly `durationSeconds`, also off the sample grid. In a clip scope this happens only at a take edge that the clip's range touches.
   - A gap frame whose centred fade would leave kept source is never chosen: the take, a cut's reach, a cut pause or a clip's head or tail. A hard seam whose fade would leave the take refuses the hunk with `seamFadeOutsideTake`. A seam without the outer half of its fade in kept source beside it, or for a seam at a cut in the output piece across the cut, refuses with `seamFadeCrossesCut`. A seam at a cut or at a touching kept word off the source grid places, and its window validates once stored on the grid (`window-grid-cases.json`). A window too short for both inner halves refuses with `windowTooShort`. At 22.05 and 44.1 kHz, where `floor(N/2)` and `ceil(N/2)` differ, named vectors pin each half.
   - An event that starts with the passage or lies inside its last word is absorbed, and a kept word inside the window outside the passage and its bridges refuses with `windowCrossesWord`. A transcript that breaks the project rule refuses with `invalidInput`.
   - Re-voicing the sentence after an accepted one places its seam clear of that replacement's fade: in a gap, or as a hard seam when only 18 ms of silence separates them. A window over a replacement refuses with `overlapsReplacement`. One that would touch a replacement, leave too little kept source between them on either side, or move a cut until another replacement's fade crosses it refuses with `adjacentReplacement`. A disabled replacement, or one outside the clip, changes nothing.
   - After a replacement is accepted, cutting the pause its seam lies in does not block re-voicing the first sentence: that window is accepted and renders. A scope that a replacement already leaves unrenderable, such as one whose fade now meets a 5 ms sliver of kept source, refuses with `invalidInput` and that replacement's ID, and so does a pair of replacements too close for both fades.
   - Property: every window placed for a random take, at 44.1 and 48 kHz and in full or clip scope, passes `VoiceLabProject.validate` and `VoiceLabRenderContract.prepare`, and so does every window placed beside one or two replacements that `place` itself put there, including after later cuts and replacements enabled again. `window-cases.json` carries a fixed-seed sample of each 20,000-case fuzz, and both suites validate and prepare every accepted case, named vectors included, with every replacement in the project.
4. **Duration fit (§8.9).** `fit-cases.json` retains the following profile-less legacy math checks; they do not authorize arbitrary padding for new profiled takes. `natural-pacing-cases.json` additionally pins both hard-window reserves, and platform regressions pin source quantiles, bit-exact voiced PCM, exact-fit-only natural pace and safe cut rendering/refusal.
   - A take 5% longer than its window (`D = 1.05 × w`) whose punctuation pauses can give up the residual above their floors fits exactly: `outDuration == end − start`, the fit factor is 1, and every word keeps its aligned duration.
   - A take 5% shorter (`D = 0.95 × w`) lengthens its pauses within `PAUSE_GROWTH_MAX`, pads what remains equally at its two gap seams, and fits exactly.
   - A one-word take shorter than its window between two hard seams pads at most `HARD_SEAM_PAD_MAX` at each seam, and the rest becomes `changedDuration`.
   - A take 15% longer next to a 0.6 s source pause borrows from that pause once its own pauses reach their floors, keeping `PAUSE_SLACK_KEEP` next to the kept word.
   - No edit lies in an aligned word span or a 10 ms frame at or above `VOICED_FRAME`. The floors, `PAUSE_GROWTH_MAX` and `SEAM_PAD_MAX` hold, and the output has exactly `jsRound(n × assetRate / sourceRate)` frames.
   - A take 40% longer with no pause and no seam silence to borrow returns `changedDuration` with an empty `partialEditList` and `residualSeconds = 0.4 × w`. Retimed source video is unavailable because `1/1.4` is outside `RETIME_VIDEO_OK`; when Lip sync is unavailable too, the hunk is rejected.
   - A take whose pauses and seams can hold only part of its residual returns `changedDuration` with every edit at its limit. `residualSeconds` is the rest, and `outDuration = duration(W) + residualSeconds`.
   - At a take edge, the pad keeps the first aligned word at its source distance from the edge.
   - Both Cores run placement → lendable silence → fit → recipe → both validators → output planner → render preparation on a 44.1 kHz millisecond-word window, hard/hard at [2.556, 3.143] s, and a take-end variant. Exact fits keep identical source/output sample lengths and prepare as source video. Changed-duration recipes prepare in §8.9 step 3's `zoomCover` or `lipsync` mode; native request capture still refuses both (§10.5), preserving the source-only renderer gate.
5. **Alignment to words (§8.8).** The character alignment for `"I said 2025"` gives 3 words, all `synthetic: true`. Malformed timing or both timing fields absent/null ends the paid take and retains its asset. Mac v4 missing/null original timing uses valid normalized timing mapped to typed words, including expanded numbers. Scribe/interpolation recovery remains deferred.
6. **Candidate ranking (§8.6).** Rejected candidates are never shown. An exactly fitted take has `fitCost = 0`, and a `changedDuration` take's fit cost rises with `|residualSeconds|`. The score formula orders a fixed set.
7. **Plan mapping (§10.2).**
   - With `outDuration == in`, the plan's `mapTime` is unchanged outside the segment.
   - With `outDuration = 1.2 × in`, the edited duration grows by `0.2 × in`, and captions inside the segment come from `words`.
   - A cut segment removes the whole interval.
8. **Disclosure (§11.1, §11.2).**
   - The intervals for a 42 s clip with segments at 12.1–13.8 s and 13.9–14.2 s are `[[0,3],[11.6,14.7]]`, merged.
   - A voiceChanger segment covering 60% of the clip makes the label persistent.
   - A clip without segments gets no label.
   - Clean audio alone gets no label.
9. **Post text (§11.3).** The text for each kind combination, in en and et. X truncation keeps the disclosure line whole.
10. **Cost (§3).**
    - Isolator for 3 min = $0.36. LatentSync for 5 s = $0.20 and for 60 s = $0.30.
    - TTS for 60 characters × 3 candidates = $0.0144, shown "≈ $0.01".
    - Estimates of $0.50 or more require a confirmation.
    - An LLM send on a CLI signed in on a plan, a local server (loopback or remote) or Apple on-device is inline with no amount and does not confirm. On an API key, or a CLI signed in with an API key, it confirms on every send with the unknown-price copy. A CLI with an unknown sign-in method sends nothing. Both Cores check the same table over every connector kind and sign-in method. Its Claude Code rows include `claude.ai`, `oauth_token`, `api_key`, `third_party`, `none` and a missing method, and its Codex rows the ChatGPT status, the API-key status and an unrecognised status. `third_party`, `none`, a missing method and the unrecognised Codex status send nothing.
11. **Consent check (§6.4).**
    - A WER of 0.14 with all nonce words passes.
    - A WER of 0.10 with a nonce word missing fails.
    - A recognised language that differs from the statement fails.
    - Date strings use the month tables in en and et.
    - An Estonian transcript gives an English statement while only English has a calibrated speaker check (§6.2).
    - A speaker mismatch makes no provider request. A failed plan check makes no Scribe request. A failed statement check creates nothing. The single approval refuses a changed name, language, creation time or noise-removal choice, and a changed file set, including any file's position, role or SHA-256.
12. **Request goldens** for every endpoint in §4.3, §6.7, §7.3, §8.5, §8.8, §9.4 and §9.5: method, path, headers (with key values redacted), body or multipart parts.
    - The Isolator, forced-alignment, text-to-dialogue and lip-sync client goldens are waiting on their §4/§9 clients. Clean audio and Lip sync stay visibly unavailable with a reason in 0.1.0; no successful provider state machine is implied by the TTS/IVC goldens.
13. **Provider state machines** with mocked HTTP:
    - The following §9 state machines remain waiting on those clients; the unavailable UI cannot submit them.
    - fal `IN_QUEUE` → `IN_PROGRESS` → `COMPLETED`, and the cancel responses 200, 202 and 400;
    - sync.so `PENDING` → `COMPLETED`, `FAILED` with `errorCode`, and a 429 retry reusing the same Idempotency-Key;
    - a submit is never retried after a timeout.
14. **Redaction.** `Authorization: Key <fal key>` and `x-api-key: <sync key>` are redacted by the Core redactor (architecture §11.2), registered or not. Voice Lab log lines contain no text.
15. **Machine-readable mark (§11.7).** An export with `required == true` contains the XMP `Iptc4xmpExt:DigitalSourceType` value `…/compositeWithTrainedAlgorithmicMedia` on both platforms, with the C2PA component absent and with the Clean-audio C2PA toggle off. A Clean-audio-only export has no `DigitalSourceType`.
16. **Trim and room tone (§8.7).**
    - With null alignment, the trim runs from the first to the last voiced 10 ms frame, widened by `TTS_TRIM_LEAD` and `TTS_TRIM_TAIL` and clamped to the asset.
    - When no source gap holds a whole `ROOM_TONE_MIN_RUN`, passage TTS with Clean audio off is refused with `roomToneUnavailable` before any paid take.
17. **Length budget (§8.9.1).**
    - Both platforms count the same length for NFC and NFD Estonian text with õ, ä, ö and ü, digits and punctuation.
    - The rate and the character range follow the formulas for a fixed transcript and fixed stored candidates, and Fix with AI gives each line the same range (§8.1).
    - The voice-rewrite request with `targetSeconds`, `minChars` and `maxChars` renders identically on both platforms (shared prompt fixture), and a changed budget needs a new quote.
    - For fixed inputs the meter reads "about 4.3 s for a 4.1 s gap: fits" or "about 4.3 s for a 4.1 s gap: will change length".
18. **Takes (§8.6).** With mocked generation, a run stops after the first take that passes QA and fits exactly, and never sends more than `CANDIDATES` takes. `voice_settings.speed` is omitted unless the model and language are calibrated; when it is sent, the next take's speed follows the clamped formula.
19. **Fitted asset (§8.9.3), in both Media suites.**
    - The fitted WAV is SHA-256-bound, and every voiced span is bit-identical to the paid snapshot's frames.
    - Handles are present, and the rendered edited WAV and decoded MP4 put markers at the planned body and seam positions.
    - The recipe has a fit factor of 1, `outDuration` equal to the window (or the window plus `residualSeconds` after a partial fit), and chunks that name the paid asset's ID and SHA-256; v3 validation accepts it.
    - The existing unity passage, full-take and touching suites still pass, and both preflights still refuse a fit factor other than 1.
20. **Training spans (§6.5.1).** Both Core suites replay every case in `training-spans.json` and match its status, totals (including `preferredMs`) and span lists exactly. With a fake speaker check, spans below τ are dropped before any request, fewer than 30 s left blocks with the mismatch copy of `doc/design.md` §6.3.7 V3 and no provider call, and the request sends the statement first and the kept spans in source order.

21. **Scope rewrite plan (§8.1 item 1).** The Swift suite replays every case in `scope-rewrite-plan-cases.json`, written by `tools/fixtures/voice-lab/generate_scope_rewrite.py`: entries, lines and each line's range and its source (`window`, `lineSpan` or `noSpeech`), event labels on both bounds, enabled replacements left out of the entries and the items their runs precede, a scope that does not render, stored-candidate rates, both limits on both sides with the entry or byte count, and every plan accepted by `PatchRewriteService`. The C# suite replays it once the C# twin lands.

22. **Scope rewrite diff (§8.1 item 1).** The Swift suite replays every case in `scope-rewrite-diff-cases.json`, written by `tools/fixtures/voice-lab/generate_scope_rewrite_diff.py`, with each plan from `ScopeRewritePlan.make` and each reply through `PatchRewriteService`: echoed labels dropped and splitting a line, dropped labels absorbed, merges across lines by words and by time, cut and event barriers across lines, insertions merging across lines and their barrier positions, re-voiced runs splitting a line and stopping a merge, insertions in a line without words and the item each insertion follows, whole-line deletions, surface-only fixes, `checkThis` on the hunk whose tokens it flags, the patch budget over each case's hunks, the refusal of a proposal that does not fit the plan, and every `patch-rewrite-cases.json` reply mapped to hunks. The C# suite replays it once the C# twin lands.

Manual QA with real keys runs locally, never in CI:

- one Clean audio run on a 3 min take;
- one own-voice clone with the full consent flow in English; the Estonian consent flow is not applicable until Estonian has a calibrated speaker check. The et-v1 Riigikogu calibration failed: 89% same-speaker pass against the required 95%;
- one own-voice clone from an Estonian project's audio with an English statement;
- three patches (a replace, an insert, a bridged replace);
- one voice-changer preview;
- one LatentSync and one lipsync-2 window;
- an export checked for the label intervals, the post text, the sidecar and the C2PA validation output;
- the listening check in §8.9.4, before the fit policy ships;
- once the changed-duration video modes exist, one lip-sync and one retimed result viewed in the native preview and export.

---

## 16. Provenance

Law, guidance and standards behind §11 (checked 2026-10-27):

- [Regulation (EU) 2024/1689](https://eur-lex.europa.eu/eli/reg/2024/1689/oj) (the AI Act): Article 50 and its application date, and Article 2(12), whose open-source exemption does not reach Article 50.
- The Commission Guidelines on the transparency obligations under Article 50, approved on 20 July 2026 (C(2026) 5054 final), and the Commission's [Article 50 questions and answers](https://digital-strategy.ec.europa.eu/en/faqs/transparency-obligations-under-article-50-ai-act): speech synthesis in a specific person's voice is in scope; noise reduction is standard editing.
- The [C2PA specifications](https://spec.c2pa.org/specifications/) (manifest and actions, §11.7).
- LinkedIn's Help Center article on Content Credentials, which says images and videos signed with C2PA show a "Cr" label. Whether that happens for a self-signed manifest after LinkedIn's transcode is unverified (§11.5).

Vendor documentation checked on 2026-10-25:

- ElevenLabs API reference:
  - `audio-isolation/convert`; `voices/ivc/create` (`POST /v1/voices/add`, response `{voice_id, requires_verification}`);
  - `speech-to-speech/convert` (`POST /v1/voice-changer/{voice_id}`, fields, output formats, tier rules);
  - `text-to-speech/convert-with-timestamps`; `text-to-dialogue/convert-with-timestamps` (fields, 100-character `previous_text` / `future_text`, `voice_segments`);
  - `forced-alignment/create`; `voices/delete`; `voices/search` (`GET /v2/voices` categories);
  - `user/subscription/get`; `models/list` (`model_rates`, `languages`); `service-accounts/api-keys/create` (permission strings).
- ElevenLabs overview pages:
  - the models page: v4 "available via the Text to Dialogue API", the Estonian support matrix;
  - the voice isolator capability page: 500 MB and 1 h, 1,000 characters per minute;
  - the voice changer capability page: 5 min segments, 29 languages.
- fal.ai:
  - the `fal-ai/latentsync`, `fal-ai/sync-lipsync/v2` and `fal-ai/sync-lipsync/v3` API pages;
  - the queue REST docs (returned URLs, cancel codes);
  - the platform pricing and estimate endpoints; the storage upload initiate flow.
- sync.so: `generate-api/create` and `generate-api/get` (statuses, long-poll), `generate-api/estimate-cost`, `assets-api/create-upload` and `assets-api/create`, the pricing page, and the free trial page.
- X API `POST /2/tweets` (`made_with_ai`, `paid_partnership`).

Sources cited by the duration-fit research behind ADR-R30 (2026-10-26):

- ElevenLabs: [TTS with timestamps](https://elevenlabs.io/docs/api-reference/text-to-speech/convert-with-timestamps) (no target-duration parameter), the [TTS guide](https://elevenlabs.io/docs/eleven-creative/playground/text-to-speech) (speed "not available for the Eleven v3 model"), [TTS best practices](https://elevenlabs.io/docs/overview/capabilities/text-to-speech/best-practices), the [models page](https://elevenlabs.io/docs/overview/models) (Estonian only on v3 and v4), the [skills repository's voice settings](https://github.com/elevenlabs/skills/blob/main/text-to-speech/references/voice-settings.md) (the contradicting speed claim) and [API pricing](https://elevenlabs.io/pricing/api).
- sync.so: [sync mode](https://sync.so/docs/developer-guides/sync-mode) and [generate API](https://sync.so/docs/api-reference/api/generate-api/create.md), for changed-duration lip sync.
- The stretchers that were compared or excluded, with their sources: `doc/archive/voice-lab-stretch-history.md`.

Sources for the lip-sync corrections (lip-sync research, 2026-10-26):

- fal.ai: the [sync-3 model page](https://fal.ai/models/fal-ai/sync-lipsync/v3) ($8.00 per minute), the [lipsync-2 model page](https://fal.ai/models/fal-ai/sync-lipsync/v2), [fal CDN](https://fal.ai/docs/documentation/model-apis/fal-cdn) and [media expiration](https://fal.ai/docs/documentation/model-apis/media-expiration) (uploads, lifecycle header), and [request payloads](https://fal.ai/docs/platform-apis/v1/models/requests/payloads.md) (payload deletion).
- sync.so: [generate-api/get](https://sync.so/docs/api-reference/api/generate-api/get.md) (`wait` and `include=progress` are alternatives), [generate-api/delete](https://sync.so/docs/api-reference/api/generate-api/delete.md) (terminal states only), [assets-api/delete](https://sync.so/docs/api-reference/api/assets-api/delete.md), and the [pricing page](https://sync.so/pricing) (watermark by plan).

Repository documents: `doc/spec/editing.md` (§2, §4.5, §4.7, §7, §10, §12), `doc/spec/ai.md` (§4.8, §11.3, §12.8), `doc/architecture.md` (§2.5, §8, §10, §11), `doc/design.md` (§6.3, Settings), `doc/publishing.md` (§2, §3.5.3, §5), and `shared/schemas/project.schema.json` (`voiceLab`).

### Natural-pacing video-cut recipe (3 November 2026)

`video.mode = "cut"` records one or two ordered, disjoint `cuts` containing absolute
`startSample` / `endSample` source samples. Removed samples must exactly equal
source-window samples minus output samples. The renderer rejects edge-guard,
length, ordering, crop or foreign-policy mismatches. `zoom = 1.06`, centered
`faceX = faceY = 0.5`; retime/lipsync/external-asset fields are null. Mac composition
splits only the video track around cuts; generated audio remains continuous.
Timeline seek/source mappings collapse cut spans and skip them in reverse.
Windows decodes, validates and preserves this recipe, but explicitly refuses its
render until the native changed-duration/cut twin lands. No migration guesses cuts.

#### ADR-R38 amendment: quiet endpoints and deliberate expressions (3 November 2026)

This refines ADR-R38's former whole-quiet-span restriction without changing the recipe
or schema. A vlog jump cut may remove source speech because replacement audio covers
the window; the two surviving visual boundaries must still be quiet. Search single
spans first, then ordered disjoint two-span pairs. Two-span ties minimize all four
boundary powers, then first start, first end and second start. The existing `validCuts`
contract, 1.06× punch-in and speech/voice/clipping/consent gates are unchanged.
`natural-pacing-cases.json` is now `voxclip-natural-pacing/2`: the two original hard-window
vectors are unchanged, with 13 boundary-cut and three tagged-pause vectors added.
The formerly two-span synthetic 0.50–1.50 / 2.50–3.50 s example now selects a single
0.50–2.50 s cut; the removed speech is deliberate, not an unsafe boundary.

#### ADR-R38 amendment: review fixes (4 November 2026)

These correct the planner without changing the recipe or schema.

- **Cut length.** The cut search sizes its output as
  `jsRound((windowEnd − windowStart + residual) × sourceRate)`, the same output the
  video-duration options and the recipe store, not `outputFrames × sourceRate / assetRate`.
  A 24 kHz take over an odd 48 kHz window otherwise removed one sample too few, failed
  `validCuts` and lost Cut after payment.
- **Borrowed hard reserve.** A hard side reserves min(140 ms, 20%) of the widened
  window the recipe covers. A short hard window that borrows gap silence no longer
  fails `invalidFadeHandles` at save. Windows without a borrow, and windows of at
  least 0.7 s, plan exactly as before.
- **Empty pause classes.** A class with no measured source pauses shrinks only to the
  legacy 150 ms / 60 ms floors, as its growth already stays at zero.
- **Try another.** Windows recalibrates with the input's supported tagged pauses, as Mac
  does, so a retry's pace matches the paid fit.

`natural-pacing-review-cases.json` (`voxclip-natural-pacing-review/1`) pins one
paid-rate cut, one borrowed reserve and two empty-class vectors. Both Cores replay it.

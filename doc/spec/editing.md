# Editing engine

Status: normative for VoxClip 0.1.0 (milestone M1). It applies to `VoxClipCore` (Swift) and `VoxClip.Core` (C#).

Golden fixtures: `shared/fixtures/editing/` (format and loading rules in its `README.md`). Generator: `tools/fixtures/editing/`. Schemas: `shared/schemas/project.schema.json` and `shared/schemas/timed-word.schema.json`.

Provenance: the engine is a port of VoxConvo's word editor as it sits in the VoxConvo working tree (`vox-web/src/utils/mediaTimeline.ts`, which is byte-identical to the `vox-api` copy, plus `wordBoundaries.ts`, `transcriptionTiming.ts`, `clips.ts`, `audioEditor.ts` and the session logic in `VoiceRecorder.tsx`). Those files are vendored unmodified in `tools/fixtures/editing/reference/`. Where this document and the VoxConvo code disagree, this document wins, and section 8 lists every deliberate difference. The VoxConvo docs (`doc/web/creator-editor.md`) and the 2025 design notes describe superseded constants (a 1 s pause threshold, a 50 ms breath and no word reach). Do not use them.

The key words MUST, MUST NOT, SHOULD and MAY are used as in RFC 2119.

## Contents

1. Overview
2. Data model
3. Constants
4. Numeric and text primitives
5. Import post-processing
6. Edit operations
7. Planning, time mapping and rendering rules
8. Deliberate divergences from VoxConvo
9. Cross-language traps
10. Project file semantics
11. Conformance
12. Deferred and out of scope
13. Take matching across recordings

---

## 1. Overview

The source media is never edited. Word timings are fixed once at import and never change after that. An edit is a set of cut item ids, a set of cut pause ids, a map of text corrections, and an optional active clip that acts as a range layer. Every preview, export, caption pass and scrubber reading derives from one `EditPlan`, which is rebuilt from that state:

```text
engine words ─► cleanWords ─► [tightenIntoSound] ─► [refineWordBoundaries] ─► [findUnlabeledSpeech] ─► ids ─► detectPauses
                                   (only with decoded audio; tightening only for gapless engines; gap search only for non-verbatim engines)
                                                   │
                     Transcript (immutable items) + Pauses (derived)
                                                   │
user ops ─► EditState { cutWordIds, cutPauseIds, corrections, clips, activeClipId, pauseKeepSeconds, pauseThresholdSeconds }
                                                   │
                                 buildSegments(state) ─► buildEditPlan(segments, duration, sampleRate)
                                                   │
          ├─ preview: composition of plan.kept (one clock: edited time)
          ├─ export: the same plan.kept, 5 ms join fades, video frames pulled through sourceTime
          ├─ captions: captionCopy(segments, plan) on the edited timeline (styling: captions spec)
          └─ scrubber and transcript taps: mapTime / sourceTime
```

A cut is computed in seconds, rounded to whole audio samples, and merged. The kept intervals are the complement of the cuts. `mapTime` (source to edited) and `sourceTime` (edited to source) are exact inverses on the sample grid.

Voice Lab schemaVersion 2 and 3 use a separate ordered output-piece plan for generated audio (Voice Lab §10, ADR-R24/R26). Version 3 pairs that plan with selected candidate recipes and pure disclosure through `VoiceLabRenderContract.prepare`. The version-1 subtractive `EditPlan` and its wire format remain unchanged. An `EditPlan`-only consumer must check render capability before preview/export; its source `kept` ranges cannot represent enabled synthetic audio.

## 2. Data model

### 2.1 Time

- Times are seconds stored as IEEE-754 binary64 (`Double`, `double`) on the **source presentation timeline**: the container timeline after edit lists, with encoder priming removed and any start delay applied. Engines report times relative to the audio they were given, so adapters add the offset of the first audio sample and any VAD segment start before the words reach `cleanWords`.
- Sample indices are signed 64-bit integers (`Int64`, `long`).
- The plan sample rate is the native sample rate of the source audio track. A source without audio uses 48000. The plan duration is the audio track's presentation duration, or the video track's when there is no audio. Preview, export and captions MUST all use the same rate and duration. Both are stored in the project file (`media.source.audio.sampleRate`, `media.source.durationSeconds`).

### 2.2 TimedWord (transcript item)

Schema: `shared/schemas/timed-word.schema.json`. This is the same type as `TimedWord` in the transcription spec (section 3.1), which produces it. Every field is written, with `null` for absent optional values.

```text
TimedWord {
  id: String          // unique in the transcript, never reused; import assigns "w1", "w2", ... in final start order
  text: String        // NFC, JS-trimmed, non-empty; punctuation attached ("words,")
  kind: word | event | unlabeledSpeech
  start: Double       // refined source time, >= 0
  end: Double         // > start
  rawStart: Double?   // after cleanWords, before tightening and refinement; null for detected items
  rawEnd: Double?
  conf: Double?       // [0, 1]; null if the engine gives none
  speaker: String?    // diarization label
  timing: native | dtw | tokenGrouped | runGrouped | detected   // detected = found by 5.8
}
```

Kinds:

| kind | Meaning | Cuttable | Caption | Filler | Correctable |
|---|---|---|---|---|---|
| `word` | Transcribed speech, hesitations included | yes | yes | if its current text matches the filler rule (6.2) | yes |
| `event` | A non-speech sound labelled by the engine, for example Scribe `audio_event` "(laughs)" | yes | no | no | no |
| `unlabeledSpeech` | Audible speech in a gap that a non-verbatim engine did not transcribe (5.8). Stored text `…` (U+2026) | yes | no | at most 0.6 s | no |

"Filler" is never a stored kind. It is derived from the current text so that a correction can create or remove a filler, which is the reference behaviour. Pauses are not items (2.4).

Transcript invariants: items are sorted by `start`, with ties kept in engine order; ids are unique; every item has `end > start` and `start >= 0`. A reader that finds a violation MUST reject the transcript as corrupt and MUST NOT repair it silently.

### 2.3 Transcript

The transcription spec (section 3.1) defines this type, and the project file stores it as is. The fields the editing engine reads:

```text
Transcript {
  schemaVersion: 1
  words: [TimedWord]
  language: String?            // hyphenated BCP 47: primary subtag for whispercpp and ElevenLabs ("et"), full tag for Apple ("en-GB")
  languageProbability: Double?
  durationSeconds: Double      // source audio duration on the presentation timeline
  engine: { id: "elevenlabs" | "whispercpp" | "apple-speech", modelId?, modelSha256?, engineVersion, locale? }
  verbatim: Bool               // keeps fillers as words; false runs the gap search (5.8)
  refined: Bool                // decoded audio was available, so 5.5 to 5.8 ran
  pipelineVersion: Int         // bumped when the transcription grouping or this import post-process changes output
  rawKey: String               // cache key of the raw engine result (transcription spec 14.2)
  createdAt: timestamp
}
```

The engine timing (`native`, `dtw`, `tokenGrouped`, `runGrouped`) comes from the transcription spec's `RawTranscript.timing` and is copied to every item.

### 2.4 Pause

Pauses are derived from the transcript and the pause threshold (5.10). They are not stored in the project file, but their ids are.

```text
Pause {
  id: "pause-after-" + items[i].id    // the item BEFORE the gap
  afterIndex: i                        // gap between items[i] and items[i+1]
  start: items[i].end
  end: items[i+1].start
  duration: end - start                // computed exactly as items[i+1].start - items[i].end
  label: "pause " + toFixed1(duration) + "s"
}
```

### 2.5 EditState

```text
EditState {
  transcript: Transcript               // immutable
  pauses: [Pause]                      // derived from transcript + pauseThresholdSeconds
  pauseThresholdSeconds: Double        // 0.8 when transcript.refined, else 1.0, set at import
  pauseKeepSeconds: Double             // breath next to each kept word in a cut pause; default 0.15
  cutWordIds: Set<String>              // any item kind
  cutPauseIds: Set<String>
  corrections: Map<wordId, String>     // only kind == word; value != the transcribed text
  clips: [ClipRange]                   // the clip range layer
  activeClipId: String?                // the selected clip, or null for the full take
  cutEdges: Map<wordId, Double>        // §5.10: later word's clock id -> that recording's local seconds; v8 and later
}
ClipRange { id, startWordId, endWordId, title?, origin: manual | ai, aiResultId?, aiClipIndex?, selected: Bool, parts?, kind? }
```

`selected` means kept (design.md §2). A manual clip is always a kept clip; an AI clip is kept when `selected` is true and a suggestion when it is false. "All {n} clips" in the Export sheet exports the kept clips in transcript order. It never affects planning. `addClip` and `addAIClips` create clips with `selected = true`; the apps' Find Clips then clears `selected` on the clips it added, in the same undo step.

`textOf(item) = corrections[item.id] ?? item.text`.

The clip is a **range layer**. Selecting a clip never writes cut flags. Words outside the clip are excluded only when the plan is built (7.1), so cuts and corrections made while a clip is active stay in `cutWordIds` and `corrections` when the clip changes or is left.

On Mac, clip and suggestion views hide surrounding transcript and timeline context by default. One in-memory **Show surrounding context** toggle reveals both, independently of Show cuts. It resets off when entering a different scope, while Full Take always stays full. Transcript rendering intersects the original source ranges without changing word IDs or timing; timeline display and overview bounds are separate from the playback plan. This view preference changes no project data, dirty state, Undo history, clip boundaries, source-to-edited mapping or export scope.

Indices: a clip is resolved to item indices `[startIndex, endIndex]` with `0 <= startIndex <= endIndex < items.count`. Index-based APIs (session ops, `clipTimes`, the clip finder) use these indices. The project file stores ids.

A story clip stores 2–12 `parts` in play order. Each part has a stable `id`, inclusive `startWordId` and `endWordId`, and an optional face `reframe`. Parts cannot share transcript items. The clip's outer IDs are the source hull, not what plays; `playParts` / `PlayParts` returns the ordered parts or synthesizes one part for an ordinary clip. `leadInSeconds` applies to the first part in play order. An optional `kind` (`story` or `showreel`) labels a multi-part clip and never affects playback.

A join belongs to the part that follows it. A plain cut has no `transition` field; other values are `dissolve`, `dipBlack`, `dipWhite`, `push` and `whip`. `transitionSeconds` is 0.2–1.0 seconds (default 0.4). `audioOffsetSeconds` is −1.0 to +1.0 seconds (default zero): negative starts the incoming audio early (J cut), positive lets the outgoing audio run on (L cut). These optional fields extend the story-clip format without changing its schema version.

If cuts remove a whole part, joins between parts that were already neighbors keep their settings. A new seam across the removed part is a plain cut.

When two picture transitions would overlap on a short middle part, split the available space between them. A transition that already fits its share keeps its length, leaving the rest for the other. `check` reports each shortened transition.

A transition uses each part's own framing for its entire handle, even when it shows frames beyond that part's kept range.

Fit each transition to the available picture before sharing space between neighbouring transitions. A transition that falls back to a plain cut leaves the next transition its full window if it fits.

Preview and export use the same picture composition for joins on both platforms. The transition is centred on the edit point and takes the same amount of handle footage from each recording. Shorten it to fit and use a plain cut below 0.1 seconds. Push shifts the picture by the cubic smoothstep of the transition's progress; Whip uses quintic smoothstep. Both round the horizontal shift to a whole pixel and do not blur it. The shared `story-join-pictures.json` vectors give the offset fractions and reference pixels. Mac FCPXML hands off a supported dissolve as Cross Dissolve and describes other transitions at the incoming part's marker. Audio lead or lag is a note, not a split edit, in this interchange format.

In the recorded voice path, J/L offsets use the quiet handle on one side of the edit, with an equal-power crossfade up to 10 ms in place of the usual seam fade. The recording bounds, kept spans, neighboring words and seated cut edges constrain the handle so a join neither restores a removed word nor replaces kept speech. Picture timing and total duration stay the same. `check` notes when a picture transition or audio offset is shorter than requested. The intended fields remain saved so the author can change the join or its parts without losing those settings.

Choose a join in the **Joins** row below Voice (for example "J · 0.4 s", which reads "J-cut, voice leads by 0.4 s into Part 2"; design.md §5.2) to open the inline row below the timeline. Set the kind, duration, or audio offset there; each committed change is one **Edit join** undo step. Duration is only available when a picture transition is selected. Zero audio offset leaves the ordinary audio seam in place.

The Windows audio render test uses different tones for the quiet handle and the cut word. It checks that both a J cut and an L cut play the handle without bringing back the word.

Preview and `voxclip-cli export --clip` on both platforms use the same part order and per-part framing. The opening and cover candidates come from the first part. Each part starts a new caption page, and audio joins do not interrupt the music bed. A source interval ending at a boundary belongs to the part on its left in source time, even when that part plays later. Saved lip-sync video plays only when its whole window fits in the part. Export checks treat part joins as expected cuts and check the words next to them. The Mac FCPXML spine preserves the same play order and source jumps.

`setClipParts` replaces the ordered parts and recomputes the hull in one edit. Passing one part collapses the clip to an ordinary range; passing none is rejected. `updateClip` cannot trim a multi-part clip. `makeClipOfPart` adds an ordinary clip without changing the project-wide cuts. Use the project-level reducer for part edits: it checks effects and lip-sync windows, and selects a new story copy instead of overwriting a clip when the part edit would invalidate paid work. The new clip ID lets callers announce the copy in the same undo step.

Schema v5 carries story clips and their AI suggestion metadata (`parts` as word ranges, and `notInTake` of at most 200 characters). Without a story clip, writers keep the legacy suggestion fields and do not write v5. Removing the last story clip returns the document to v4. Legacy documents do not upgrade merely by loading and saving.

With [spoken recordings](../adr/R54-spoken-recordings-on-one-project-clock.md), each part (or an ordinary clip) must use words from one recording. A story's hull can span several recordings; it is still not a playback range. Part IDs and framing stay with their slot when **Use version** replaces its words, and an optional `takeReason` (up to 160 characters, v7 only) records why a version was chosen. A part edit that would stop paid voice work selects and announces a copy, for example **Clip 1 copy**, without altering the original.

Add, move, remove and trim a part are named Undo steps. Adding inserts after the requested part, or appends; moving with no preceding part places it first. **Add recording** promotes a known companion. **Remove recording** refuses while a part, cut, correction, suggestion or anchored item still uses the region. It leaves the companion and its file alone. Removing the last spoken companion returns the project to v6 and clears comparison reasons, not parts.

### 2.6 EditSegment (planner input)

```text
EditSegment {
  id: String
  kind: word | pause | range           // explicit; implementations MUST NOT infer it from the id
  wordKind: word | event | unlabeledSpeech   // kind == word only; default word
  text: String                         // kind == word only
  start: Double
  end: Double
  cut: Bool                            // kind == range is always cut
  cutStart: Double?                    // kind == word, cut: a stored cut edge (§5.10) that replaces the padded start
  cutEnd: Double?                      // kind == word, cut: a stored cut edge that replaces the padded end
}
```

`range` segments are clip heads and tails, plus any other exact cut range a future feature needs. They are always cut, and a range with `cut == false` is invalid input that MUST be rejected.

### 2.7 EditPlan

```text
MediaInterval { startSample: Int64, endSample: Int64 }   // half-open [startSample, endSample); start = startSample / rate
EditPlan {
  sampleRate: Double
  totalSamples: Int64        // max(0, jsRound(duration * rate))
  cuts: [MediaInterval]      // sorted, disjoint, merged; consecutive cuts are separated by at least one kept sample
  kept: [MediaInterval]      // complement of cuts in [0, totalSamples), in play order
  partSeams: [Int64]         // output sample offsets between nonempty story parts
  outputSamples: Int64       // sum of kept lengths
  duration: Double           // outputSamples / rate
  mapTime(source) -> edited
  sourceTime(edited) -> source
}
```

The macOS canonical initializer takes `sampleRate`, `totalSamples`, `cuts` and `kept`; output samples and joins are derived from the kept intervals. The legacy initializer with explicit derived values is deprecated and asserts their agreement in DEBUG builds. Decoding still normalizes stale derived fields from kept intervals without changing the wire format.

On Windows, construction, record copies and decoding silently normalize supplied output samples and joins from the kept intervals, sample rate and source bounds in both Debug and Release. Supplied derived fields never override those values, regardless of initializer order.

`ProjectClock` is the source side of this mapping for a project with spoken companions. It joins the immutable local transcripts in clock order on the primary sample grid and exposes the regions, guard gaps and clock end for planning. Companion IDs are qualified (`r2.w1`); the primary transcript and all its IDs stay exact. `resolve`/`sourceTime` map a clock sample to a recording key and a local sample on the primary grid, and `mapTime` is the inverse inside that region. Region ends are exclusive and a guard gap resolves to no recording. The edit state uses the joined words and does not make pauses between recordings. The planner and renderer consume the clock separately from the file format.

On Windows, timeline seeks, transport jumps and Preview This Cut use the project-clock end, not the primary file's end. Ctrl+Shift+Y from the timeline uses the playhead, even when the transcript is showing one recording, and opens the line's other versions in Play Order.

A paid Voice Lab patch in the primary recording can play alongside source speech from a companion. On Windows, snapshot validation checks the primary file's own duration separately from the project-clock length of the edit plan.

For a multi-recording project, `totalSamples` is the clock end. The edit and Voice Lab planners plan each recording in its own time on the primary grid, then add its offset to each kept span. A full take keeps regions in clock order; a story keeps its parts in play order. The complement of those spans includes every guard gap. Kept spans stay in project-clock samples so other edit layers still use one axis; a media caller resolves each span's start through `ProjectClock` to get the recording key and local sample.

`TimelinePieces.isRecordingSeam(at:)` (`IsRecordingSeam` on Windows) identifies a change of recording between consecutive pieces in playback order. It also works on a full take with no part seams. The first caption after either kind of seam starts a new page. Fades are unchanged except that a recording's own start and end count as source edges, so a span touching one has no fade on that side.

`shared/fixtures/recordings/plan-cases.json` uses `five-part-a1-b1-b2-a2-b3` as the reference for the recording shortcut vectors; it records the ordered word ranges and the local kept samples for each part. `tools/fixtures/recordings/generate.py` derives these from the existing single-recording oracle.

### 2.8 CaptionWord

```text
CaptionWord { id, text, start, end }    // EDITED timeline, derived, never stored
```

## 3. Constants

All values are exact decimal literals parsed to binary64.

| Name | Value | Use | Reference |
|---|---|---|---|
| `WORD_REACH` | 0.1 s | Silence a cut word takes on each side, at most half the gap, unless a stored cut edge replaces it (§5.10) | mediaTimeline.ts:20 |
| `pauseKeepSeconds` default | 0.15 s | Breath kept next to each kept word in a cut pause (both sides) | mediaTimeline.ts:21-22 |
| `NEIGHBOUR_EPSILON` | 1e-6 s | Pause neighbour search tolerance | mediaTimeline.ts:30-31 |
| `DEFAULT_SAMPLE_RATE` | 48000 | Sources without audio | mediaTimeline.ts:51 |
| `PAUSE_THRESHOLD_REFINED` | 0.8 s (inclusive) | Pause detection after refinement | VoiceRecorder.tsx:786 |
| `PAUSE_THRESHOLD_UNREFINED` | 1.0 s (inclusive) | Pause detection without decoded audio | VoiceRecorder.tsx:786 |
| `CLIP_LEAD` | 0.12 s | Padding before a clip's first word, at most half the gap | clips.ts:37 |
| `CLIP_TAIL` | 0.25 s | Padding after a clip's last word, at most half the gap | clips.ts:38 |
| `CLIP_TAIL_OVERSHOOT` | 3600 s | Clip tail range end beyond the last word (clamped by the planner) | VoiceRecorder.tsx:495 |
| `JOIN_FADE` | 0.005 s | Linear fade on each side of a join, at most half a part | audioEditor.ts:23 |
| `FRAME_SECONDS` | 0.01 s | Level frame length | wordBoundaries.ts:19 |
| `MAX_LEAD` / `MAX_TAIL` | 0.35 s / 0.3 s | Refinement widening limits | wordBoundaries.ts:20-21 |
| `BRIDGE_FRAMES` | 2 | Quiet frames a sound run may span | wordBoundaries.ts:22 |
| `TOUCHING` | 0.03 s | Words this close share an edge | wordBoundaries.ts:23 |
| `VALLEY_REACH` | 0.07 s | Shared edge search radius | wordBoundaries.ts:24 |
| `MIN_WORD` | 0.04 s | Minimum word length kept by refinement and tightening | wordBoundaries.ts:25 |
| Room percentile, room factor, speech factor, valley ratio | 10 %, ×2, ×0.08, 0.5 | Level threshold and valley test | wordBoundaries.ts:44-48, 88 |
| `TIGHTEN_MIN_SILENT_FRAMES` | 7 | Silent frames (more than 60 ms) needed at a gapless range edge before it is trimmed | VoxClip |
| `TIGHTEN_SPLIT_FRAMES` | 15 | A quiet stretch of at least this many frames inside a gapless range separates sound islands | VoxClip |
| `UNLABELED_MIN_GAP` | 0.25 s | Shortest gap searched for untranscribed speech | VoxClip (local-models research 7.4) |
| `UNLABELED_MIN_FRAMES` | 10 | Shortest reported run, bridged frames included | VoxClip |
| `UNLABELED_PEAK_FACTOR` | 0.25 | A run's loudest frame must reach this fraction of the median speech level | VoxClip |
| `CUT_EDGE_REACH` | 0.15 s | How far a cut edge may move from the word edge (§5.10) | VoxClip |
| `CUT_EDGE_MAX_GAP` | 0.2 s (exclusive) | Gaps this wide or wider keep the padded edge, which already lands in the gap | VoxClip |
| `CUT_EDGE_MIN_RUN` | 2 | Quiet frames (20 ms) a cut edge's run needs | VoxClip |
| Cut edge quiet levels | 0.35, ×0.5 | `Q0 = max(T, 0.35·S)`; run threshold `Q = max(T, min(0.5·Lb, 0.35·S))` | VoxClip |
| Filler rule | `^(um+\|uh+\|erm+\|hmm+)[,.!?]?$`, ASCII case-insensitive | Cut fillers | VoiceRecorder.tsx:1054 |

The VoxClip-only values (`TIGHTEN_*`, `UNLABELED_*`) were chosen on synthetic audio. Tune them on the bilingual test set before 0.1.0 ships. Any change goes through the generator and the fixture diff (11.3).

## 4. Numeric and text primitives

These primitives decide parity between Swift, C# and the reference. Each one has fixtures.

### 4.1 jsRound

JavaScript `Math.round`: round to nearest, with ties toward +∞.

```text
jsRound(x: Double) -> Double:   // x finite
  f = floor(x)
  return (x - f >= 0.5) ? f + 1 : f
```

- MUST NOT use `floor(x + 0.5)`. It rounds `0.49999999999999994` to 1 (fixture `plan/rounding-unit-rate`).
- C# `Math.Round(x)` is banker's rounding and fails `plan/rounding-half-up`. Use the function above.
- Every input reaching `jsRound` is finite, because of the guards in 7.4 and 7.5. Convert to `Int64` only after clamping.

`clampSample(t) = min(totalSamples, max(0, jsRound(t * rate)))`. Round first, then clamp, then convert to Int64.

### 4.2 Stable sort

Every "sort by start" in this document is stable: equal keys keep their input order. Implement it as a sort on `(key, originalIndex)`. C# `List<T>.Sort` and `Array.Sort` are unstable. Swift's `sort` is not documented as stable, so do not rely on it. Fixtures: `plan/stable-sort-tie-a` and `plan/stable-sort-tie-b` give different cuts for the same words in a different input order.

### 4.3 Expression order and floating-point mode

Evaluate every expression in the order written here, in binary64, with no fused multiply-add, no reassociation and no fast-math. For example, `pause.start + 0.15` with `start = 1.4` is `1.5499999999999998`, and fixtures assert pre-rounding values (`segmentCuts.rawStart/rawEnd`) exactly. Do not use `Decimal`/`decimal` or `Float` for times. There is no exception to the no-FMA rule: `toFixed1` (4.4) is integer-only, and it is the one Core function both this spec and the AI spec (ai.md 11.3) use.

### 4.4 toFixed1

Pause labels use JavaScript `Number.prototype.toFixed(1)`, which rounds the exact binary value of the double, with exact ties going up. Swift `String(format: "%.1f")` rounds exact ties to even (`1.25` gives `"1.2"`). Implement it exactly with integers:

```text
toFixed1(x: Double) -> String:      // x finite, x >= 0
  decompose x = m · 2^e exactly (m integer, 0 <= m < 2^53)
  if e >= 0:     n = m · 10 · 2^e                               // big integer (x >= 2^52 never occurs for durations)
  else if -e > 60: n = 0                                        // x < 2^-8, so 10x rounds to 0
  else:          k = -e; n = (10·m + 2^(k-1)) >> k               // fits in UInt64
  return decimalString(n / 10) + "." + decimalString(n mod 10)   // integer division
```

Examples: `1.25` → `"1.3"`, `2.25` → `"2.3"`, `0.85` (binary value just below) → `"0.8"`, `3.35 - 2.5` (= 0.8500000000000001) → `"0.9"`, `59.95` → `"60.0"`. Fixtures: `pauses/label-rounding` and `pauses/label-to-fixed` (80 durations). The generator self-checks this algorithm against `toFixed` on 200,000 values.

### 4.5 Whitespace, trim and split

`jsTrim` and `splitWords` use exactly JavaScript's whitespace set (`String.prototype.trim`, regex `\s`):

```text
JS_WHITESPACE = { U+0009, U+000A, U+000B, U+000C, U+000D, U+0020, U+00A0, U+1680, U+2000–U+200A,
                  U+2028, U+2029, U+202F, U+205F, U+3000, U+FEFF }
jsTrim(s)     = s without leading and trailing scalars in JS_WHITESPACE
splitWords(s) = jsTrim(s) split on maximal runs of JS_WHITESPACE, empty tokens removed
```

U+0085, U+180E and U+200B are **not** whitespace. U+FEFF is. Platform `Trim()` and `.whitespacesAndNewlines` differ from this set, so implement it explicitly. Fixture: `text/js-whitespace`.

### 4.6 String length

`estimateTranscriptWords` measures length in UTF-16 code units: Swift `s.utf16.count`, C# `s.Length`. Fixture `estimate/utf16-length` (an emoji counts 2).

### 4.7 normalizeForMatch

Used only by `alignTranscriptWords`.

```text
normalizeForMatch(s):
  out = ""
  for each Unicode scalar c of s:
    lower = (c == U+0130) ? "i" : unconditionalLowercase(c)   // Swift: c.properties.lowercaseMapping; C#: Rune.ToLowerInvariant(c)
    for each scalar d of lower: if generalCategory(d) is L* or N*: out += d
  return out
```

The reference uses the host locale's `toLocaleLowerCase()`. VoxClip uses an invariant mapping, so a Turkish, Azeri or Lithuanian system locale never changes the result. U+0130 is special-cased because .NET's invariant mapping leaves it unchanged. JS final-sigma context (`Σ` → `ς` at the end of a word) is not applied. That case only changes whether the final text's punctuation is used, and both outcomes keep timings correct. Combining marks (Mn) are not L/N, so they are removed. Because all text is NFC (5.2), NFD input cannot reach this function from the pipeline. Fixtures: `align/*`.

### 4.8 NFC

`cleanWords` converts every engine text to NFC. Corrections are stored NFC as well. Each Core has one NFC helper, and every Core rule that normalises text uses it (editing, captions, share text, project validation and Voice Lab): Swift `EditingPrimitives.nfc`, C# `EditingAlgorithms.Nfc`. Both give exact Unicode NFC for every string:

- **Swift.** Foundation's canonical-mapping methods are not exact: they miss LV+T composition, have off-by-one Hangul bounds, and decompose some Unicode 16 composites without recomposing them. The helper uses Foundation's ICU-backed `NFC` transform, splitting runs at U+1113, U+1176, U+11A7 and U+11C3. These four scalars are starters that take part in no composition, so splitting there preserves exact NFC and prevents the range-boundary miscompositions. Unicode 16 composites such as Kirat Rai U+16D68 remain composed.
- **C#.** `string.Normalize(NormalizationForm.FormC)` is exact, but it throws on an unpaired surrogate and on U+FFFE. The helper first maps each unpaired surrogate to U+FFFD, as a Swift string holds it, then normalises the runs between U+FFFE characters on their own and joins them with U+FFFE. U+FFFE is a starter in no composition, so the result is NFC of the whole text. Other noncharacters, such as U+FFFF, need no special step.

.NET normalisation needs ICU. With `InvariantGlobalization` on, `string.Normalize(FormC)` silently returns its input unchanged (measured on .NET 10.0.102), so it MUST stay off in every .NET project (architecture 2.3). `VoxClip.Core.Tests` asserts `"õ".Normalize(NormalizationForm.FormC) == "õ"` so that a later property change fails CI. Fixtures `ingest/clean-words`, `fillers/anchors-and-case` and `text/js-whitespace` contain non-NFC input. `ingest/clean-words-unicode` holds U+FFFE, a precomposed LV syllable before a trailing jamo, decomposed L, V and T jamo, and all four inert jamo, which both Cores must keep as NFC does.

### 4.9 Float32 levels

Refinement levels are stored as 32-bit floats (the reference uses a `Float32Array`). Sums of squares accumulate in binary64. The square root is taken in binary64 and then rounded to binary32 for storage. Every comparison and product involving a level (`level >= threshold`, `quietest * 2`, `speechLevel * 0.08`, `level * 0.5`) converts the level to binary64 first. Sorting levels sorts their binary32 values.

### 4.10 Non-finite numbers in JSON

Fixtures encode non-finite inputs as the strings `"NaN"`, `"Infinity"` and `"-Infinity"`. C#: `JsonNumberHandling.AllowNamedFloatingPointLiterals`. Swift: `nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN")`. Project files never contain non-finite numbers.

### 4.11 Filler matching

```text
isFillerText(t) = t matches ^(um+|uh+|erm+|hmm+)[,.!?]?$ with ASCII-only case folding, anchored at the absolute start and end
```

Implement it by hand or with explicit classes such as `[Uu][Mm]+`, anchored with `\A…\z`. Do not use `$`. In .NET and ICU, `$` also matches before a final newline, so `"um\n"` would match there. Fixtures: `fillers/regex` and `fillers/anchors-and-case`.

## 5. Import post-processing

This runs once per transcription, before the first edit, and its results are written to the project file. Opening a project never reruns it. Stored times are therefore identical on both platforms even though their decoders differ, and an app update that changes the pipeline never moves the words of an existing project.

### 5.0 Pipeline

```text
importPipeline(rawWords, audio?, timing, verbatim):
  items = cleanWords(rawWords); for each item: rawStart = start; rawEnd = end; timing = RawTranscript.timing
  if audio decoded:
    if timing in {runGrouped, tokenGrouped, dtw}: items = tightenIntoSound(items, audio, timing)
    items = refineWordBoundaries(items, audio)
    if !verbatim:
      extra = findUnlabeledSpeech(items, audio) as { text "…", kind unlabeledSpeech, conf null, rawStart null, rawEnd null, timing detected }
      items = stableSortByStart(items ++ extra)
  assign ids: items[k].id = "w" + (k + 1)
  pauseThresholdSeconds = audio decoded ? 0.8 : 1.0
  pauses = detectPauses(items, pauseThresholdSeconds)
```

Fixtures: `pipeline/gapless-non-verbatim` (Apple-style: tighten, refine, find the dropped filler) and `pipeline/native-verbatim-no-audio` (Scribe-style without audio).

Engine adapters, defined in the transcription spec, end at `RawWord { text, start?, end?, conf?, speaker?, kind?: word | event }` in engine order and on the source timeline. Scribe `spacing` tokens are dropped by the adapter, and `audio_event` tokens become `kind: event`.

### 5.1 Audio analysis

The analysis input is the source audio track decoded to binary32 PCM at its **native** rate, with all channels and no resampling, after priming removal (AVAssetReader linear PCM Float32 on macOS; FFmpeg decode to `fltp` on Windows). Implementations compute `level[]` in one streaming pass. Nothing below needs the PCM itself.

```text
analyze(items, audio):                       // items: anything with start, end
  frameSize   = max(1, jsRound(rate * 0.01))           // integer samples per frame
  frameLength = frameSize / rate
  frames      = floor(audioLengthInSamples / frameSize)
  if items empty or frames < 10 or channels == 0: return none
  for f in 0..frames-1:
    sum = 0                                                  // binary64
    for c in 0..channels-1 (in order): for i in f·frameSize ..< (f+1)·frameSize (in order): sum += Double(x[c][i]) · Double(x[c][i])
    level[f] = Float32( sqrt(sum / (frameSize · channels)) )
  frameAt(t)  = min(frames - 1, max(0, floor(t / frameLength)))
  quietest    = sortAscending(level)[floor(frames · 0.1)]
  speech      = sortAscending(concatenation over items, in order, of level[frameAt(w.start) ... frameAt(w.end)] inclusive)
  speechLevel = speech.count > 0 ? speech[floor(speech.count / 2)] : 0
  threshold   = max(quietest · 2, speechLevel · 0.08)
  if !(threshold > 0): return none
  audible(f)  = level[f] >= threshold
  total       = audioLengthInSamples / rate
```

Each step calls `analyze` with its own input items, so `threshold` is recomputed per step while `level[]` stays the same. When `analyze` returns none, the step returns its input unchanged (`findUnlabeledSpeech` returns nothing).

Decoders differ slightly between AVFoundation and FFmpeg, so a fresh import of the same file can refine differently by one frame (10 ms) on the two platforms. Stored projects are unaffected.

### 5.1a Spoken edit commands

The local pass recognizes whole-word commands without regard to case: `cut this`, `cut that`, `cut this again`, `scratch that`, `let me redo that`, `start again`, `lõika see välja`, and `uuesti`. It ignores already cut words. A command needs a boundary on both sides. On the left, a sentence end, a pause of at least one second, a marked break such as `—` or `…` on the preceding word, or the start of the transcript qualifies. On the right, a sentence end, a pause of at least one second, the end of the transcript, or an immediate matching restart qualifies. A restart is a next sentence or fragment before another command that repeats at least two distinct content words from the preceding sentence or fragment, bounded by the previous sentence or command. Function words do not count. The pass proposes cutting the command and any matching abandoned attempt, returning source word IDs without modifying their timing or text.

On Mac and Windows, the first confirmed transcript of a newly imported video adds the proposed IDs to `edits.cutWordIds` in one undoable edit, before the automatic Find Clips step. Standard Undo of that step leaves the new transcript in place. The inline row is "Cut 1 spoken “cut this” retake" or "Cut {n} spoken “cut this” retakes". **Keep** dismisses the review; **Undo** restores only cuts still tracked by the review and stays visible with a reason if it is unavailable. Once a word is restored, the review no longer tracks it, even if it is cut again. Claude does it all keeps the cuts without a row. There's no edit or row if no commands matched. Opening an existing project or replacing its transcript doesn't run the pass again.

Choosing Claude does it all after transcription, including from Settings, keeps any pending retake cuts and dismisses the review before any Find Clips run. Opening a saved project with a pending review while Claude does it all is already selected does the same, without detecting retakes again.

Folder imports saved without a transcript carry `extensions["voxclip.first-transcription"]`. The first successfully committed transcript clears that marker and runs the same retake pass, including after opening a Copy Only project. A cancelled or failed attempt does not consume it.

Folder imports save the cuts and the pending review with each confirmed transcript, even if the recording is never opened. Reopening restores Keep/Undo from `extensions["voxclip.spoken-retakes"]` (`commandCount` and `cutWordIds`) without scanning again. The first editor to open that exact saved revision in the import session also offers the grouped standard Undo; that history does not survive reopening. Keep or review Undo clears the saved receipt. On Mac, a combined project uses each recording's final word IDs even when the primary recording changes.

On Mac, Finder cannot open a recording or combined project while the folder importer is writing it. If Finder read an earlier revision before the combined project was finalized, VoxClip keeps the current editor open and asks to open the saved version again. The stale open does not consume the grouped Undo.

The moments and planner prompts omit active cut words on both platforms, including the text used to rank moments across a folder on Mac. Harness `read_transcript` keeps the source words and their positions and reports them as `cut: true`. If the Mac sends an Apple Speech draft to Find Clips before confirmation, it uses the cuts detected on that draft without writing an edit. It maps the picked moments to the confirmed transcript and validates them with the confirmed cut IDs; a retry uses those IDs too. Windows waits for the confirmed transcript before sending to Find Clips.

### 5.2 cleanWords

```text
cleanWords(raw):
  out = []; prefix = ""
  for r in raw (engine order):
    kind = (r.kind == event) ? event : word
    text = jsTrim(NFC(r.text ?? ""))
    if text == "": continue
    if kind == word and isPunctuationOnly(text):
      if isOpeningOnly(text): prefix = prefix + text                 // joins the next word
      else if out nonEmpty and out.last.kind == word: out.last.text = out.last.text + text   // never extends its end
      continue                                                        // otherwise dropped; punctuation times are ignored
    if !(finite(r.start) and finite(r.end) and r.start >= 0 and r.end > r.start): continue   // prefix stays pending
    conf = (finite(r.conf) and 0 <= r.conf <= 1) ? r.conf : null
    out.append({ text: kind == word ? prefix + text : text, start: r.start, end: r.end, conf, kind, speaker: r.speaker ?? null })
    if kind == word: prefix = ""
  return stableSortByStart(out)                                       // a prefix still pending at the end is dropped

isPunctuationOnly(t) = every scalar of t has General_Category P* (Pc, Pd, Ps, Pe, Pi, Pf, Po)
isOpeningOnly(t)     = every scalar of t is Ps, Pi, U+00BF (¿) or U+00A1 (¡)
```

Fixture: `ingest/clean-words`.

### 5.3 alignTranscriptWords (reference `transcriptionTiming.ts:11-17`)

This is for adapters that get timed words without punctuation plus a separate final text. A timestamp is never moved onto a different word.

```text
alignTranscriptWords(words[{word, start, end}], finalText):
  tokens = splitWords(finalText)
  same   = tokens.count == words.count and for all i: normalizeForMatch(words[i].word) == normalizeForMatch(tokens[i])
  out    = words with word = same ? tokens[i] : words[i].word
  return out.filter(jsTrim(word) != "" and finite(start) and finite(end) and start >= 0 and end > start)
```

Fixtures: `align/*` (7).

### 5.4 estimateTranscriptWords (reference `transcriptionTiming.ts:20-30`)

This is the fallback for an engine segment without word times, ported for parity with the reference. No v1 engine needs it, and schemaVersion 1 has no `estimated` timing value. An adapter that starts using it must first add that value to the transcription spec's `TimingSource` and to `timed-word.schema.json`, and it must mark the words in the UI as approximately timed.

```text
estimateTranscriptWords(text, start, end):
  tokens = splitWords(text)
  if tokens empty or !finite(start) or !finite(end) or end <= start: return []
  L = Σ utf16Length(token); consumed = 0
  for token: s = start + consumed / L * (end - start); consumed += utf16Length(token); e = start + consumed / L * (end - start)
             emit { word: token, start: s, end: e, conf: 0 }
```

`consumed / L * (end - start)` means `(consumed / L) * (end - start)`. Fixtures: `estimate/*` (5).

### 5.5 tightenIntoSound (VoxClip)

Gapless engines stretch word ranges over silence. Apple run-grouped ranges absorb the silence **before** a word, and whisper ranges (end = next word's start) absorb the silence **after** it. Tightening shrinks each range to its sound, so refinement and the gap search can work. It never widens a range.

```text
tightenIntoSound(items, audio, timing):
  a = analyze(items, audio); if none: return items
  keepLast = (timing == runGrouped)
  for each item w:
    first = a.frameAt(w.start)
    last  = min(a.frames - 1, max(0, ceil(w.end / a.frameLength) - 1))
    if first > last: unchanged
    runs    = audibleRuns(a, first, last)
    islands = merge consecutive runs while (next.first - current.last - 1) < TIGHTEN_SPLIT_FRAMES
    if islands empty: unchanged
    (fa, fb) = keepLast ? islands.last : islands.first
    start = w.start; end = w.end
    if fa - first >= TIGHTEN_MIN_SILENT_FRAMES: start = max(w.start, fa · a.frameLength)
    if last - fb  >= TIGHTEN_MIN_SILENT_FRAMES: end   = min(w.end, (fb + 1) · a.frameLength)
    if end - start < MIN_WORD:
      start = max(w.start, end - MIN_WORD)
      end   = min(w.end, start + MIN_WORD)
    w.start = start; w.end = end

audibleRuns(a, from, to):              // a run spans at most BRIDGE_FRAMES consecutive quiet frames
  runs = []; f = from
  while f <= to:
    if !a.audible(f): f += 1; continue
    last = f; quiet = 0
    for g in f+1 ... to: if a.audible(g): last = g; quiet = 0 else: quiet += 1; if quiet > BRIDGE_FRAMES: break
    runs.append((f, last)); f = last + 1
  return runs
```

Fixtures: `tighten/*` (4).

### 5.6 refineWordBoundaries (reference `wordBoundaries.ts:27-94`, unchanged)

Each word moves outward to where its sound starts and stops, so cuts land in silence. Neighbour limits use the **input** (unrefined) times.

```text
refineWordBoundaries(words, audio):
  a = analyze(words, audio); if none: return words
  n = words.count
  refined[i] for each i:
    w = words[i]; prevEnd = i > 0 ? words[i-1].end : none; nextStart = i < n-1 ? words[i+1].start : none
    earliest = max(0, w.start - 0.35, prevEnd == none ? 0 : (prevEnd + w.start) / 2)
    latest   = min(a.total, w.end + 0.3, nextStart == none ? a.total : (w.end + nextStart) / 2)
    first = edge(a.frameAt(w.start), -1, f => f · a.frameLength >= earliest)
    last  = edge(a.frameAt(w.end),   +1, f => (f + 1) · a.frameLength <= latest)
    start = first < 0 ? w.start : min(w.start, first · a.frameLength)
    end   = last  < 0 ? w.end   : max(w.end, (last + 1) · a.frameLength)
  edge(from, step, inside):
    found = -1; quiet = 0; f = from
    while 0 <= f < a.frames and inside(f):
      if a.audible(f): found = f; quiet = 0
      else: quiet += 1; if quiet > BRIDGE_FRAMES: break
      f += step
    return found
  // valley pass: sequential, reads refined[i-1] as already updated
  for i in 1 ... n-1:
    prev = refined[i-1]; next = refined[i]
    if next.start - prev.end > TOUCHING: continue
    middle = (prev.end + next.start) / 2
    from = ceil(max(middle - 0.07, prev.start + 0.04) / a.frameLength)
    to   = floor(min(middle + 0.07, next.end - 0.04) / a.frameLength) - 1
    if from > to or to >= a.frames: continue
    valley = the first f in from...to with the smallest level[f]
    if level[valley] > level[a.frameAt(middle)] · 0.5: continue          // one continuous sound
    edgeT = (valley + 0.5) · a.frameLength
    refined[i-1].end = edgeT; refined[i].start = edgeT
  return refined
```

Fixtures: `boundaries/*` (8), using the synthetic audio of 11.4.

### 5.7 Pauses from refined items

```text
detectPauses(items, threshold):
  for i in 0 ... items.count-2 (transcript order, no re-sort):
    gap = items[i+1].start - items[i].end
    if gap >= threshold: emit Pause(id "pause-after-" + items[i].id, start items[i].end, end items[i+1].start, duration gap, label "pause " + toFixed1(gap) + "s")
```

Only gaps **between** consecutive items count. Silence before the first item or after the last never becomes a pause, and an `event` or `unlabeledSpeech` item splits a gap. Changing `pauseThresholdSeconds` later re-derives the list and removes ids from `cutPauseIds` that no longer exist. Fixtures: `pauses/*`.

### 5.8 findUnlabeledSpeech (VoxClip)

Non-verbatim engines (multilingual Whisper, Apple) drop "um" and "ee". This search finds voiced sound that no item covers, so "Cut fillers" can offer it. It runs only when `transcript.verbatim == false`, after refinement.

```text
findUnlabeledSpeech(items, audio):        // items sorted by start
  a = analyze(items, audio); if none: return []
  found = []; reached = 0
  for k in 0 ... items.count:             // k == count is the trailing gap
    gapStart = reached
    gapEnd   = k < items.count ? items[k].start : a.total
    if k < items.count: reached = max(reached, items[k].end)
    if !(gapEnd - gapStart >= UNLABELED_MIN_GAP): continue
    f0 = max(0, ceil(gapStart / a.frameLength))
    f1 = min(a.frames - 1, floor(gapEnd / a.frameLength) - 1)        // frames fully inside the gap
    for (first, last) in audibleRuns(a, f0, f1):
      peak = max level[first ... last]
      if last - first + 1 >= UNLABELED_MIN_FRAMES and peak >= a.speechLevel · UNLABELED_PEAK_FACTOR:
        found.append({ start: first · a.frameLength, end: (last + 1) · a.frameLength })
  return found
```

A breath is usually audible but well below speech, so it fails the peak test. Fixtures: `gaps/*` (2).

### 5.10 Cut edges in the quiet (VoxClip)

Inside a phrase, words touch, so a cut word's padding is `min(0.1, gap/2) = 0` (§7.3) and the cut lands exactly on the stored word edge. Any timing error is then heard: the cut word's head or tail stays audible, or the next word loses its onset. When a cut is made, VoxClip moves each such edge to the nearest quiet point near the word edge and stores it in `edits.cutEdges`. Word times, captions and every other word keep their stored times. The design is `planning/specs/2026-11-28-cut-edges.md` (issue #42).

**Stored form.** `edits.cutEdges` maps the **later** word at a kept/cut boundary, by clock id (so later recordings carry their `wordIdPrefix`), to the edge in that recording's **local** seconds, rounded to the clock sample rate R: `v = jsRound(t · R) / R`. Local seconds survive changes to clock offsets. The map is omitted when empty, and its first key makes the file schema v8 (§10.1). Cutting `w2` between `w1` and `w3` can give `{"w2": 0.705, "w3": 1.205}`.

**Qualifying boundary.** Between `A = words[i−1]` and `B = words[i]` of one recording:

- both are `word` or `unlabeledSpeech`;
- exactly one of them is in `cutWordIds`;
- the gap `g = B.start − A.end` satisfies `0 ≤ g < CUT_EDGE_MAX_GAP`. At 0.2 s or more the 0.1 s pad already lands in the gap.

**Seat** (`CutEdges.seat`, pure). Its inputs are one recording's words in local seconds, the cut set after the change, that recording's cached envelope (10 ms frames at 16 kHz; the frame length always comes from the envelope rate, never the media rate), R, and the frozen ranges. `analyze` (§5.1) runs over all of that recording's words and gives the speech level `S` and the threshold `T`. For each qualifying boundary without a key:

```text
b  = (A.end + B.start) / 2                                  // today's edge for g < 0.2
fb = frameAt(b); Lb = Double(level[fb])
if Lb <= Q0 = max(T, 0.35·S): stop                           // b already sits in quiet; no key
Q    = max(T, min(0.5·Lb, 0.35·S))                           // quiet(f) = Double(level[f]) <= Q
lo_t = max(b − 0.15, A.start + max(0.04, 0.5·(A.end − A.start)))
hi_t = min(b + 0.15, B.end − max(0.04, 0.5·(B.end − B.start)))   // never more than half of either word
lo = max(0, ceil(lo_t / frameLength)); hi = min(frames − 1, floor(hi_t / frameLength) − 1)
if lo > hi: stop
runs = maximal runs [a, e] of quiet frames inside [lo, hi], at least CUT_EDGE_MIN_RUN frames long
pick the run nearest fb by integer distance (a − fb after fb, fb − e before it);
  ties: the lower minimum level, then the earlier run
t = ((a + e + 1) / 2) · frameLength;  cutEdges[B.id] = jsRound(t · R) / R
```

No run means no key, so nothing is stored when nothing moves. Nearest beats deepest because a stop closure inside a word is deeper than the real junction. Numbers follow §2.6: binary64 in the written order, Float32 levels converted to Double before comparing, frame choices in integers.

**Frozen boundaries** get no key and keep today's padding:

- **Voice Lab overlap:** `[lo_t, hi_t]` overlaps the `replace` range of any `voiceLab` segment, enabled or not.
- **Paid scope:** word i−1 or word i lies inside a paid scope's word range, so a key there would count in its identity (below), and the step does not itself cut or restore a word of this boundary inside that scope. Paid scopes are a clip with a whole-clip revoice or lip sync (a lip sync outside every clip, like a full-take scope, holds every word of the first recording), an open Rewrite holding paid takes (or a paid whole-clip voice), and a saved Rewrite proposal with paid takes. So a commit that cuts a word *inside* a paid scope seats it, because the cut already changes `cutWordIds` there and its undo or restore drops the key with it; a boundary whose kept word is inside and cut word outside is always frozen; and Fix cut edges, the offer and the per-cut actions, which cut nothing, freeze every boundary touching a paid scope.

**When it runs.** Only for the boundaries whose kept/cut state changed in the commit, in the same undo step (`CutEdges.finalize` / `Finalize` from the before and after projects). The Mac editor calls it where every edit is committed (`EditorModel.replace`, never on Undo or Redo, which restore snapshots), so cut, fillers, tighten, Ask Claude, autopilot jump cuts and agent changes all seat; the Windows view model calls it where it takes the next project (`EditorViewModel` `ApplyBatch`, `ReplaceProject` and the Voice Lab accept with its local cuts; never Undo or Redo), with the same freeze, read from the levels the page's waveform load hands it, the open Rewrites and the paid proposals saved beside the project (`SavedRewriteProposalStore.PaidScopes`). The Mac editor reads each recording's loaded waveform as a 16 kHz envelope, so the frame length is exactly 0.01 s. Its freeze (`EditorModel.cutEdgeFreeze`) is built from every Voice Lab segment's replace range in its recording's local seconds; from the word ranges, in the first recording as Rewrite reads them, of a clip with a whole-clip revoice or a lip sync, of the open Rewrite while it holds paid work (`RewriteSession.hasPaidWork`: its takes, a running or paid whole-clip voice, a lip sync; a proposal with nothing paid freezes nothing), and of Rewrite proposals with paid takes saved beside the project; and, while any of those exists, from every later recording whole, because a later recording's words have no position in Rewrite's scoped inputs and its keys count in every scope. A recording without a loaded envelope gets no key, so today's padding applies; there is no asynchronous fill. A stored key is never recomputed, so a pin stays and a saved file plans the same wherever it is opened.

**Normalize** (`CutEdges.normalize`, every commit) drops any key that is no longer at a qualifying boundary, so a cut followed by a restore leaves `edits` byte-identical, and writes the version the fields now need (§10.1). One key is kept: one bordering a paid scope (word i−1 or word i inside it) whose keeping changes nothing the scope hears. That needs the commit to cut or restore no word of that boundary inside the scope, and at the scope's own edge, where one of the two words lies outside it, one of:

- **the edge word is cut in a clip scope.** The scope plans its clip alone (a clip's whole-clip revoice or lip sync, a Rewrite of a clip or of a selection inside one) and its own edge word, the one inside, is in `cutWordIds` after the commit. The clip's plan cuts the outside word whatever `cutWordIds` says, so with the edge word cut the key never applied to the clip (§7.1 sets a key only on a cut word beside a kept one, and in the clip's plan both are cut), and cutting the outside word changes nothing: the key is kept whichever side of the word edge it lies on, and the clip's cuts stay the same. A w3 key at 1.15 with w3 cut, at a clip from w3, stays when w2 is cut too;
- **the key is on the outside word's side** of the word edge `b = (A.end + B.start) / 2`, compared in clock samples: `jsRound(v · R) ≤ jsRound(b · R)` when A is outside (the scope starts at B), `≥` when B is outside (the scope ends at A). A word-edge pin, `jsRound(b · R) / R`, is on both sides. This is the test when the outside word is restored, and the only test for a scope that plans the full take (the full take, a lip sync outside every clip, a Rewrite of a selection outside every clip), where a key applies whenever exactly one of its words is cut.

On the outside side the scope's own plan already cuts its outside word up to `b` (a clip's always, the full take's while the word is cut), so the key never changed the scope's sound, and holding it keeps the scope's inputs, and the paid work, current when the cut word outside is restored. A held key stays inactive, the planner ignores it, and a later cut of the same word uses it again. A key on the kept word's side moved the scope's own edge into its first or last word while the word outside was cut (a w3 key at 1.15 inside w3 opens a clip from w3 at 1.15, not at its edge 1.05), so restoring that word really changes what the scope hears: the key goes and the paid work is stale. In a full-take scope the same holds when the outside word is cut beside a cut edge word: the key kept part of the edge word audible, the cut closes it, and the key goes. A restore inside the scope drops its key too, so the scope's inputs return to what they were before the cut. Paid scopes carry the plan their work is heard through (`CutEdges.PaidScope`), and the editors pass the same freeze on every commit, with or without loaded levels; Fix cut edges passes it too.

**Proof.** `tools/fixtures/editing/lib/holdcheck.mjs`, run by the fixture generator, starts small one-recording projects from every cut set and every placement of the keys at their kept/cut boundaries (0.05 s into either word, on `b`'s sample, a sample either side, at 48 kHz and on 44.1 kHz half-sample edges) and makes every sequence of 1–3 cut and restore commits, seating a key where the freeze allows. Over clip start and end edges, an interior boundary, overlapping clips and selections, a clip and a selection a word apart, selections, the full take, clips from the same word, selections from the same word, a clip inside the full take, the layouts where two scopes meet (two clips, at a word edge and at a gap, a clip then a selection, a selection then a clip, two selections), and the layouts where a clip and a full-take selection share their first or last word, a scope's identity changes at a step exactly when its planned cuts change: its clip's plan, or for a selection outside every clip the full-take plan over its span from word edge to word edge. The same commits also run with each scope held alone. The generator fails on any mismatch in either run.

**Planner.** `buildSegments` (§7.1) sets `cutStart` on a cut word after a kept one and `cutEnd` on a cut word before a kept one from the later word's key, converted to clock time as words are. The key applies only where `cutWordIds` itself changes between the two words: a word outside the active clip is cut in the clip's plan, but that never turns a key between two kept words into a clip edge. `cutRange` (§7.3) uses them in place of the padding; pauses, ranges and clip edges are unchanged. The scoped planner localizes them with the words. Preview, export, captions, the Voice Lab kept source and the CLI all read the same stored seconds.

**Existing projects.** Opening a project changes nothing. For old cuts, `CutEdges.offer` counts N, the qualifying boundaries without a key that the seat would move after the freeze rules, and K, those kept beside voice patches; `CutEdges.fix` applies them as one step (design.md §6.8 "Cut edges on Mac": "N cuts can land in the quiet · Fix cut edges", and Edit ▸ Fix Cut Edges). With a cut word selected, **Use word edge** pins each of its edges at a kept neighbour to the word edge, `jsRound(b · R) / R`, and **Use quiet point** seats them again; both skip a frozen edge (`CutEdges.isFrozen`, the same rules read without levels), and a pin stays because a seat never recomputes a key. The CLI and out-of-app writers have no envelope and write no keys.

**Validation** (strict, before every commit). Cut edges need schema v8. Each key names a word at index 1 or later in the same recording as the word before it, with `0 ≤ g < 0.2`. Each value is finite, within `b ± (0.15 + 1/R)`, and strictly inside `(A.start, B.end)`. A key at a boundary that is no longer kept/cut is accepted and ignored by the planner, as unknown cut ids are, and the next normalize drops it unless paid work counts it and keeping it changes nothing that work hears ("Normalize"): the edge word is cut in a clip scope, or the key lies on the outside word's side of that work's edge.

**Identity.** A text Rewrite’s `rewriteInputs` includes keys with word i−1 or word i in its scoped word range. A cut-edge key counts for paid voice only if removing it, with every other edit and key unchanged, changes the cut intervals on the source sample grid. When a key counts, the identity records the planned cut intervals, not the stored times. Two times that produce the same boundary, for example when both overlap a cut pause, do not make paid work stale. Use the clip’s own plan for a clip or a selection in one, the full-take plan for Full take, and that plan restricted to the selection’s word-edge span for a selection outside clips. A held key that does nothing in this plan does not count; if another edit makes it change the plan, the paid work goes stale even if the stored key stays the same (voice-lab.md §8.15).

**Parity.** Envelopes differ by decoder, so the same cut made on each platform can store values one frame apart; the stored file then plans identically on both. Fixtures: `cut-edges/*` (the seat, normalize and the planner on `levels-v1` envelopes), `session/cut-edge-*` (finalize and normalize across commits, with the paid scopes held at each commit, a key held on the outside word's side and one dropped on the kept word's side), `plan/cut-edge-override`, `projects/cut-edges-*` (the v8 frame, validation, a clip's plan around a stored key at its edge, and the both-cut commit at a clip's start and end, key held and cuts unchanged, and at a selection, key dropped), and the `cut-edge-*` cases in `voice-lab/voice-take-identity-cases.json`.

## 6. Edit operations

### 6.1 Scope

While a clip is active, every bulk operation and every count acts on the clip's **scope**:

```text
inScope(i)          = activeClip == none or (activeClip.startIndex <= i <= activeClip.endIndex)
pauseInScope(p)     = inScope(p.afterIndex) and inScope(p.afterIndex + 1)
```

With no active clip, the scope is the whole take. Edits themselves are global to the take: one cut set, one correction map.

### 6.2 Fillers

```text
isFiller(item) = (item.kind == unlabeledSpeech and round((item.end - item.start) * 100) <= 60)
                 or (item.kind == word and isFillerText(textOf(item)))
fillers        = items i where inScope(i) and item not cut and isFiller(item)
```

Unlabeled speech duration is compared at 10 ms frame precision, so exactly 0.6 s is still a filler. Longer unlabeled speech is kept by automatic filler cuts, displayed as `[unclear n.n s]`, and sent to the clip finder and planner as `[unclear]`.

Before a clip-finding or Claude mode run, flag a transcript with fewer than 45 timed words per speech minute or more than 35% unclear speech. The denominator is the union of timed speech spans, not the take length; pauses and non-speech events do not count. Count unclear stretches as speech for this check only when they have transcribed words on both sides, so a loud intro or outro does not trigger a warning on its own. A take with detected speech but no words still warns. All unclear stretches are kept and marked as before. The inline warning offers **Transcribe again…** or **Continue anyway**. Continuing starts the requested job for that take without skipping any send approval.

The default rule is the reference rule (4.11), which tests the **current** (corrected) text. Matches: `um`, `umm…`, `uh`, `erm`, `hmm`, `hmmm…` with one optional trailing `, . ! ?`. Non-matches: `hm`, `uhm`, `er`, `ah`, `mm`, `eh`, `um...`, `um;`, `"um"`, `Ümm`.

### 6.3 Operations

Each operation is a pure function `(EditState, Op) -> EditState`. The app makes each one a single undo step, and every operation pauses playback.

For AI-linked clip additions, the macOS history entry point is `EditHistory.apply(_:aiResults:)`, supplied with the project's current AI results. It performs the same reference and batch-size checks as `Project.applyEditing`; a rejected command changes neither the edit state nor the undo/redo stacks. The state-only overload remains available when AI context is unavailable.

| Op | Semantics |
|---|---|
| `toggle(id)` | If `id` is a pause id (by lookup in `pauses`, never by prefix), flip its membership in `cutPauseIds`. Otherwise, if it is an item id, flip its membership in `cutWordIds`. No scope check. |
| `cutSelection(ids)` | If every id in `ids` is already cut, uncut them all. Otherwise cut them all. Words and pauses may be mixed. This is ⌫ on a selection. |
| `restoreSelection(ids)` | Uncut every id in `ids`. |
| `cutFillers` | Add every id in `fillers` (6.2) to `cutWordIds`. Never uncuts anything. |
| `tightenPauses` | Add every pause with `pauseInScope` to `cutPauseIds`. |
| `restoreCuts` | Remove every in-scope item from `cutWordIds` and every in-scope pause from `cutPauseIds`. Corrections are kept. Out-of-scope cuts are kept. |
| `correct(id, text)` | `t = jsTrim(NFC(text))`. Ignored if `t == ""`, if the item is not `kind == word`, or if `t == textOf(item)`. If `t` equals the transcribed `item.text`, remove the correction. Otherwise set `corrections[id] = t`. Times never change. A multi-word value such as "going to" stays on that one item's time slot. |
| `setActiveClip(clipId?)` | Set `activeClipId`. Nothing else changes. Fixtures call it `previewClip` with an index pair or null. |
| `addClip(startIndex, endIndex, origin, …)` | Append a `ClipRange` with a new id and `selected = true`. Manual clips come from a word selection and need no AI key. |
| `addAIClips(resultId, clips)` | One undo step named "Find clips": for each result clip in order, append a `ClipRange { origin: ai, aiResultId: resultId, aiClipIndex: k, title, selected: true }`, skipping a clip whose `(startWordId, endWordId)` equals an existing clip's. Never removes or changes existing clips (ai.md 11.8). |
| `updateClip(id, startIndex, endIndex)` | Nudge or reselect the edges, keeping `0 <= start <= end < count`. The timeline's trim handles and I / O call it (design.md §5.2, §6.2). Mac v2 requires 3 pt of pointer movement before a handle becomes a trim; a click or smaller jitter changes no clip and records no undo step. If it is the active clip, the range layer follows. Edits are untouched. |
| `renameClip(id, title?)` | Set the title (JS-trimmed; empty means null). |
| `setClipSelected(id, selected)` | Set `selected` (design.md §2): kept (`true`) or, for an AI clip, a suggestion (`false`). Nothing else changes. |
| `removeClip(id)` | Remove the clip and its `share.captions` entry. If it was active, `activeClipId = null`. The AI result it came from stays. |
| `setPauseKeep(seconds)` | `pauseKeepSeconds`, 0 to 1. The UI offers named levels (design spec). The default is 0.15. |
| `setPauseThreshold(seconds)` | Re-derive `pauses` (5.7) and drop missing ids from `cutPauseIds`. |

Fixtures: `session/fillers-pauses-restore` (no clip; VoxConvo and VoxClip agree), `session/clip-preview` and `session/clip-range-layer`. The fixture op names are `toggle`, `cutSelection`, `cutFillers`, `tightenPauses`, `restoreCuts`, `correct` and `previewClip`.

### 6.4 EditSummary and reference labels

```text
EditSummary (all scoped):
  fillerCount     = fillers.count
  cutWordCount    = in-scope items in cutWordIds
  pauseCount      = in-scope pauses
  cutPauseCount   = in-scope pauses in cutPauseIds
  canCutFillers   = fillerCount > 0
  canTighten      = pauseCount > 0 and cutPauseCount != pauseCount
  hasEdits        = cutWordCount > 0 or cutPauseCount > 0         // shows "Restore cuts"
  canExport       = not (in-scope items nonEmpty and every in-scope item is cut)
```

Product wording belongs to the design spec. The session fixtures keep VoxConvo's English strings, so test suites format them with this helper. It is test code, not UI copy:

```text
cutFillersLabel = fillerCount > 0 ? "Cut fillers · " + fillerCount : "Cut fillers"          // U+00B7 with spaces
status          = hasEdits ? w + (w == 1 ? " word" : " words") + " and " + p + (p == 1 ? " pause" : " pauses") + " cut. Preview before publishing." : null
fixture ui      = { cutFillersLabel, cutFillersEnabled: canCutFillers, tightenPausesEnabled: canTighten,
                    restoreCutsVisible: hasEdits, status, publishEnabled: canExport }
```

### 6.5 Derived transcript text

The transcript string used for copying, share captions and the clip finder is derived from the items. It is never a patched string. Default joining: the `textOf` of `kind == word` items in order, separated by U+0020. The clip-finding spec defines its own numbered-line format.

## 7. Planning, time mapping and rendering rules

For story clips, `EditPlan.build` / `EditingEngine.BuildPlan` run the ordinary planner for each `playParts` range and concatenate the kept spans in that order. `cuts` is the source-sorted complement of their union. The spans must be disjoint in source, but need not ascend in play order. Joins use the same 5 ms fades as ordinary clips. `RenderCallerInputs.timeline` / `Timeline` chooses this plan or its Voice Lab equivalent, which concatenates per-part plans with existing source-anchored patches intact.

On either plan, source-to-edited lookup uses a source-sorted index carrying each span's output offset. A source gap maps to the preceding span's output end in source order, or zero if there is no preceding span. Caption words are mapped per part and shifted by its output offset; layout starts a new page at the next part. `TimelinePieces` exposes play-order seams via `isPartSeam` / `IsPartSeam`; use the Source-axis array for Source-axis indices.

The Windows story render test compares framing at the opening and each part seam on the fixture's 30 fps output grid. It checks the center of each frame at its own resolution, both before encoding and in decoded MP4 output.

On Mac, preview and export use the same plan and resolve each kept span to its recording and local sample. Each recording keeps its own picture orientation and framing. The filmstrip, waveform and frame analysis read each recording's cache; cover choices and reframe observations stay on the project clock. An unresolved or changed recording stops the render: “0010 is missing. Locate it to use its words.”

On both platforms the editor checks additional spoken recordings with the render resolver. It checks file size and content key, not just whether the path exists. It tries the saved absolute path, the path relative to the project, then the same filename beside the resolved primary recording. A mismatch does not stop the search. The editor checks off the UI thread on open and activation, holds the result for the Outline and recording actions, and checks again when preparing a render. A check reuses the candidate's verified result while its file size and modification date stay the same. Untranscribed companions are checked only for existence. Locate accepts only the original's identity and updates the reference, not the transcript or edits. An older check cannot replace a successful Locate result.

On Windows, Keep All and Export checks companion footage with the renderer's resolver before keeping turns. A file with the same name but the wrong identity does not satisfy this check.

For Keep All and Export in both 16:9 and 9:16, each job renders in its selected shape. The clip's saved shape does not change.

On Mac, the live check also verifies the primary when the project has spoken companions. If the primary changes on disk while the editor is open, only scopes whose kept spans use it are held. If any companions are listed, even if none are in the spoken timeline, Locate on the primary requires the original content key and updates its reference without changing any companion references or transcripts. Projects without companions keep the existing primary check and Locate flow (§10.3).

On both platforms, a recording check that changes the identity result or resolved path for a recording used by the current preview invalidates that binding. Stop playback, rebuild the preview, and hold Play and its shortcuts until the scope can bind. The project stays editable. Export and Make it postable use their own target's kept spans, not the active preview scope. A batch Make it postable start skips unavailable clips before it sends any work; if none can render, it stays disabled. The Outline's Locate reason appears on the held actions, and on Rewrite and revoice in place of the prompt to open the recording separately.
On Mac, if a preview build fails after verifying its recordings, check the paths that build tried to bind again off the UI thread. Only the current build can apply that result. Switching clips does not release a hold on the previously bound preview. A recording needed by the current scope that becomes available again triggers a new preview build, even at the same path. Play stays held until the new binding installs. Locating the original at its saved path rebuilds the preview without changing the project. An earlier preview build cannot close it afterward.
Chat effect playback uses the same hold as Play. Explorer shows one Rewrite action set and does not keep or open a held suggestion. Make it postable leaves the current run intact when changing tone is held; **As I said it** can still undo the rewording. Export history holds **Export again** and **Retry** for the affected target, but **Open** and **Show in Finder** still work for existing outputs.

The Mac measures integrated loudness over spoken words when adding a recording. It stores the difference from the primary, rounded to 0.1 dB and limited to ±12 dB. The composition decodes each kept audio span to a common 48 kHz stereo grid before applying the gain, music and ducking; the final social loudness pass does not change. Final Cut Pro XML references a separate asset per used recording and starts each span at that recording's local time. The export check compares each recording seam's picture with every recording's frame under the same crop and pan and zoom, and warns when the adjacent speech differs by more than 3 LU.

### 7.1 buildSegments

```text
buildSegments(state, activeClip?):        // activeClip = resolved indices or none
  segs = []
  for i, item in transcript.words:
    segs += { id: item.id, kind: word, wordKind: item.kind, text: textOf(item), start: item.start, end: item.end,
              cut: item.id in cutWordIds or !inScope(i) }
  for i in 1 ..< count where cutEdges[words[i].id] exists:                // §5.10, in clock time
    if segs[i].cut and !segs[i-1].cut: segs[i].cutStart = clock(cutEdges[words[i].id])
    if !segs[i].cut and segs[i-1].cut: segs[i-1].cutEnd = clock(cutEdges[words[i].id])
  for p in pauses (derived order) where p.id in cutPauseIds:            // out-of-scope pause cuts are included
    segs += { id: p.id, kind: pause, start: p.start, end: p.end, cut: true }
  if activeClip:
    (cs, ce) = clipTimes(items, activeClip.startIndex, activeClip.endIndex)
    head = { id: "clip-head", kind: range, start: 0,  end: cs, cut: true }
    tail = { id: "clip-tail", kind: range, start: ce, end: max(ce, items.last.end) + 3600, cut: true }
    append head if head.end > head.start; append tail if tail.end > tail.start
  return stableSortByStart(segs)
```

Words outside the clip are cut only inside this function. Pauses cut for the full take stay in force inside a clip, so a clip never contains audio that the full take cuts. For example, a cut pause right after the clip's last word shortens the clip's 0.25 s tail to the pause breath. VoxConvo behaves the same way.

With spoken companions, each part or ordinary clip must stay in one region (otherwise: “A part comes from one recording.”). Only words and pauses from that region take part in its edge calculations. Lead-in, tail padding, cut reach and `pauseKeepSeconds` cannot enter a guard gap; the gap after the region's last word is a source tail, not a pause. Single-recording projects keep the original planning path and sample counts.

### 7.2 clipTimes (reference `clips.ts:32-40`)

```text
clipTimes(items, s, e):
  first = items[s]; last = items[e]; prev = s > 0 ? items[s-1] : none; next = e+1 < count ? items[e+1] : none
  start = max(0, first.start - min(0.12, prev != none ? max(0, first.start - prev.end) / 2 : 0.12))
  end   = last.end + min(0.25, next != none ? max(0, next.start - last.end) / 2 : 0.25)      // not clamped to the duration
```

The clip length shown in the UI is `end - start`. Fixtures: `clip-range/*`.

### 7.3 cutRange (reference `mediaTimeline.ts:28-45`)

```text
isValid(s)    = finite(s.start) and finite(s.end) and s.end > s.start
speech        = stableSortByStart(segments where isValid and kind == word)            // all words, cut or kept, every wordKind
cutRange(s):
  if s.kind == pause:
    before = among speech with end <= s.start + 1e-6, the one with the greatest end (the first in sorted order wins ties)
    after  = the first in speech (sorted order) with start >= s.end - 1e-6
    return [ s.start + (before exists and !before.cut ? pauseKeep : 0),
             s.end   - (after  exists and !after.cut  ? pauseKeep : 0) ]
  if s.kind == range: return [s.start, s.end]
  k = position of s in speech (by identity or index, never by value)
  earlierEnd = max(0, max over speech[0 ... k-1] of end)
  if earlierEnd >= s.end: return [s.start, s.end]                 // nested in an earlier word: exact
  nextStart = k + 1 < speech.count ? speech[k+1].start : duration
  reach(gap) = min(0.1, max(0, gap) / 2)
  return [ s.cutStart ?? (s.start - reach(s.start - earlierEnd)), s.cutEnd ?? (s.end + reach(nextStart - s.end)) ]
```

`before.cut`/`after.cut` are the segment flags, so out-of-scope words count as cut. Consequences:

- A cut word takes at most half of each neighbouring gap. Two adjacent cut words therefore meet and merge, and a kept neighbour always keeps at least half the gap.
- The silence before a word is measured to the latest end of **all** earlier words, and the silence after it to the start of the **next** word only. Overlaps give a negative gap, which means zero reach.
- A pause keeps a breath only next to words that stay. A pause of `2 · pauseKeep` or less between two kept words gives an empty range, which is dropped.

### 7.4 buildEditPlan (reference `mediaTimeline.ts:48-92`)

```text
buildEditPlan(segments, duration, rate):
  require finite(duration) and duration >= 0 and finite(rate) and rate > 0, else error "Invalid media duration or sample rate"
  require every range segment has cut == true
  totalSamples = max(0, jsRound(duration · rate))
  selected = for s in segments (input order) where s.cut and isValid(s):
               (a, b) = cutRange(s); (sa, sb) = (clampSample(a), clampSample(b)); keep if sb > sa
  selected = stableSort(selected by sa)
  cuts = []
  for c in selected:
    if cuts nonEmpty and c.sa <= cuts.last.sb: cuts.last.sb = max(cuts.last.sb, c.sb)    // overlapping OR touching merge
    else cuts.append(c)
  kept = []; cursor = 0
  for c in cuts: if c.sa > cursor: kept.append([cursor, c.sa]); cursor = c.sb
  if cursor < totalSamples: kept.append([cursor, totalSamples])
  outputSamples = Σ (k.sb - k.sa); duration' = outputSamples / rate
```

Invalid segments (NaN, ±∞, `end <= start`) are ignored, both as cuts and as speech neighbours. Out-of-range cuts clamp to `[0, totalSamples]`, and the clip tail's +3600 relies on that. Fixtures: `plan/*` (34) assert `segmentCuts` (pre-rounding values per cut segment in input order), `cuts`, `kept`, `outputSamples`, `durationSeconds`, `captions` and the mapping probes.

### 7.5 Time mapping (reference `mediaTimeline.ts:94-112`)

```text
mapTime(t):                                   // source -> edited; a time inside a cut collapses to the join
  s = clampSample(finite(t) ? t : 0)
  removed = 0
  for c in cuts: if c.sa >= s: break; removed += min(s, c.sb) - c.sa
  return min(outputSamples, max(0, s - removed)) / rate

sourceTime(e):                                // edited -> source
  r = max(0, jsRound((finite(e) ? e : 0) · rate))
  for k in kept: len = k.sb - k.sa; if r < len: return (k.sa + r) / rate; r -= len
  return totalSamples / rate                  // at or past the end: END OF SOURCE, not the end of the last kept part

cutContaining(t) = the first cut c with c.sa / rate <= t < c.sb / rate, or none     // fixtures: previewSkip
```

These invariants hold for ordinary ascending plans (the generator's property checks: 300 random plans, 200 probes each, at 1k/16k/44.1k/48k). Story plans retain the sample-grid round trips but can map source time non-monotonically:

1. `mapTime(sourceTime(e)) == e` exactly for every sample-aligned `e` in `[0, outputSamples)`.
2. `sourceTime(mapTime(s)) == jsRound(s·rate)/rate` for every `s` outside the cuts.
3. `mapTime` is non-decreasing.
4. Consecutive cuts are separated by at least one kept sample.
5. At an exact join, `sourceTime(edge)` is the start of the next kept part.

### 7.6 Caption copy (reference `mediaTimeline.ts:118-126`)

```text
captionCopy(segments, plan):
  for s in segments (input order) where s.kind == word and s.wordKind == word and !s.cut and isValid(s):
    (a, b) = (plan.mapTime(s.start), plan.mapTime(s.end))       // boundaries mapped independently
    if b > a: emit CaptionWord { id: s.id, text: s.text, start: a, end: b }
```

- A kept word that overlaps a cut is shortened. A word entirely inside a cut disappears. Out-of-scope words are cut, so they never appear in a clip's captions.
- The text is the corrected text with no transform. Case, punctuation stripping, paging and timing styles belong to the captions spec and are applied to this copy only, **after** planning. A transform can never change the plan.
- The transcript stays on source time. Only this copy is on the edited timeline. It is also the `{word, start, end, conf}` list that VoxConvo publishing (M2) sends.

### 7.7 Join fades (reference `audioEditor.ts:19-29`)

```text
fadeLength = jsRound(0.005 · rate)
offset = 0
for k in plan.kept:
  len  = k.sb - k.sa
  fade = min(fadeLength, floor(len / 2))
  part = { outputStart: offset, length: len, fadeIn: k.sa > 0 ? fade : 0, fadeOut: k.sb < totalSamples ? fade : 0 }
  offset += len
gain(output sample o in part P): i = o - P.outputStart; j = P.length - 1 - i
  g = 1; if i < P.fadeIn: g = g · i / P.fadeIn; if j < P.fadeOut: g = g · j / P.fadeOut
```

- Fades are linear and change amplitude only, never length. The first sample of a fade-in and the last of a fade-out are exactly 0. The two ranges never overlap, because `fade <= floor(len/2)`.
- A clip's first part fades in and its last part fades out, because they start after 0 and end before the source end. The very start and end of the source are never faded.
- macOS applies the gains in an `MTAudioProcessingTap` on the composition's audio mix (the media spec has the measured reasons `setVolumeRamp` is not used). If the tap runs at a different rate than the plan, scale the part boundaries once in `prepare`. Windows applies the same gains to decoded `fltp` samples. Both use the same tap or filter for preview and export.
- Fixtures: `fades/*` (5). Gains are binary32 (`Float32(i / N)`); compare with tolerance 1e-7.

### 7.8 Consumers

- **Preview** plays a composition of `plan.kept`: an AVMutableComposition with CMTime timescale = `sampleRate` on macOS, and the equivalent sample-accurate timeline on Windows. The player clock is edited time. Captions are drawn from `captionCopy` on that clock. There is no seek-skipping, so the reference's two-clock preview is not carried over.
- **Export target scope** resolves `fullEdit` to no clip and `clip(id)` to that exact clip before building segments. The edit plan and `captionCopy` for one output consume the same resolved segments; the editor's currently open clip affects only the ordinary preview. An unknown clip id is an export error, not a full-edit fallback.
- **Transcript highlight** at edited time `e`: `s = sourceTime(e)`. The highlighted word is the first `kind == word` item in transcript order that is not cut (effective cut, 7.1) and has `start <= s < end`.
- **Transcript tap** seeks to `mapTime(item.start)`. A cut item seeks to the join where it was.
- **Scrubber** range is `[0, plan.duration]` in edited time.
- **Video frames.** The output frame at edited time `e` shows the source frame that is displayed at `sourceTime(e)`, that is the latest frame with `pts <= sourceTime(e)`. AVComposition does this by construction. The Windows engine MUST pull frames the same way. Video is accurate to one frame and audio to one sample.
- **Rebuild** the plan after every operation. It costs O(items). Debounce composition rebuilds by about 150 ms while the user is clicking.
- **Export MUST refuse** when `outputSamples == 0` or `!canExport`, with the error `everythingCut` (architecture 10.2; wording in the design spec). Exporters MUST NOT write a 1-sample file as the reference did.

### 7.9 Worked example (fixture `plan/pause-breath-and-filler`, rate 1000, duration 6)

Segments: `so` [1, 1.4] kept; `pause-after-so` [1.4, 3.4] cut; `right` [3.4, 3.9] kept; `um` [4.2, 4.5] cut; `then` [4.8, 5.2] kept.

- Pause: `before = so` is kept, so the start is `1.4 + 0.15 = 1.5499999999999998`. `after = right` is kept, so the end is `3.4 - 0.15 = 3.25`. Samples [1550, 3250].
- `um`: earlierEnd 3.9 gives a gap of 0.3 and a reach of 0.1, so the start is `4.1000000000000005`. nextStart 4.8 gives a reach of 0.1, so the end is 4.6. Samples [4100, 4600].
- kept = [0,1550], [3250,4100], [4600,6000]. outputSamples = 3800, duration = 3.8.
- Captions: so [1, 1.4], right [1.7, 2.2], then [2.6, 3.0].
- `mapTime(2.4)` = 1.55 (inside the pause cut). `sourceTime(1.55)` = 3.25 (after the cut). `cutContaining(4.35)` ends at 4.6.

## 8. Deliberate divergences from VoxConvo

| # | VoxConvo | VoxClip | Evidence |
|---|---|---|---|
| 1 | Previewing a clip rewrites cut flags (words outside it are cut) and snapshots the words. Leaving the clip, or nudging an edge, restores the snapshot, so cuts and corrections made during the preview are lost. Counts cover the whole take. | The clip is a range layer (2.5, 7.1). The stored state is never rewritten, and edits made in a clip persist. Bulk operations and counts are scoped to the clip (6.1). The plans are identical to VoxConvo's while a clip is active. | `session/clip-preview` was **deliberately changed** to these semantics. The VoxConvo steps are kept in its `informative.voxconvoSteps`. Its final step now keeps the correction "Today" (VoxConvo: "today"); during the preview `cutWords` is `[w0]` (VoxConvo: `[w0, w1, w8]`) and `status` counts only in-clip cuts. New: `session/clip-range-layer`. |
| 2 | Segment type is inferred from id prefixes (`pause-`, `clip-`). The video upload drops ids, so the server planned `clip-head`/`clip-tail` as words: up to 100 ms more of the clip tail, and 60 ms of the lead-in, were trimmed in the rendered file compared with the preview and caption metadata. | Explicit `kind` on every segment, in memory and on disk. Ids are opaque. Head and tail are exact ranges everywhere, which fixes the clip head/tail mismatch. | `plan/kinds-not-id-prefixes`, `plan/clip-head-tail` |
| 3 | Pause operations are global even during a clip preview. | Tighten and restore act on in-scope pauses only. Pause cuts made for the full take still apply inside a clip (7.1). | `session/clip-range-layer` |
| 4 | Scribe `audio_event` tokens are dropped. | They are kept as `event` items: cuttable, they bound silence and split pauses, but they are never captioned. | `plan/non-caption-items`, `pipeline/native-verbatim-no-audio` |
| 5 | No recovery of fillers that engines drop. | `tightenIntoSound` and `findUnlabeledSpeech` produce `unlabeledSpeech` items that "Cut fillers" counts. | `tighten/*`, `gaps/*`, `pipeline/gapless-non-verbatim` |
| 6 | The server applies punctuation removal and uppercasing **before** planning, and emptied words drop out of the neighbour set, so the server's reach and breath can differ from the client's. | Caption transforms apply to the caption copy after planning (7.6). | `caption-text/punctuation-uppercase` is kept as an informative record of the VoxConvo transform and its `ß` → `SS` trap. |
| 7 | Two clocks: the video preview seek-skips on the source clock, and audio plays a rendered buffer on the edited clock. | One edited clock over a composition (7.8). | (media specs) |
| 8 | A fully cut take renders a 1-sample buffer. | Export refuses (7.8). | `plan/complete-removal` |
| 9 | The transcript string is patched by splitting on spaces, which breaks once a correction contains a space. | Text is derived from items (6.5). | |
| 10 | The breath (0.15 s) and the pause threshold are constants. | Both are per-project parameters with the reference defaults (`pauseKeepSeconds`, `pauseThresholdSeconds`). | `plan/pause-breath-tight` |
| 11 | Match normalisation uses the host locale. | Invariant lowercase with the U+0130 rule; NFC at ingest (4.7, 4.8). | `align/dotted-capital-i` |
| 12 | Engine words are trusted as given. | `cleanWords`: NFC, trim, punctuation attachment, invalid-time removal, stable sort by start (5.2). | `ingest/clean-words` |
| 13 | A word corrected back to its original text keeps a correction entry, and pause chips toggle in "correct" mode. | Correcting back removes the entry. Only `kind == word` items are correctable. There is no separate correct mode (design spec). | `session/clip-range-layer` |

`caption-text/punctuation-uppercase` also gained a `notes` field marking it informative. Its expectations are unchanged.

## 9. Cross-language traps

| Trap | Rule | Fixtures |
|---|---|---|
| Sample rounding | `jsRound` (4.1). C# `Math.Round` defaults to banker's rounding; `floor(x+0.5)` is wrong at 0.49999999999999994. | `plan/rounding-half-up`, `plan/rounding-unit-rate` |
| Stable sort | Sort on (key, index) (4.2). | `plan/stable-sort-tie-a/b`, `ingest/clean-words` |
| Expression order, FMA | Binary64, the written order, no contraction (4.3). | every `segmentCuts.rawStart/rawEnd` |
| `toFixed(1)` | Exact integer algorithm (4.4). `%.1f` ties to even. | `pauses/label-rounding`, `pauses/label-to-fixed` |
| Whitespace | The JS set exactly (4.5). | `text/js-whitespace`, `align/whitespace-tokens` |
| UTF-16 lengths | `utf16.count` / `Length` (4.6). | `estimate/utf16-length` |
| Lowercasing | Invariant, U+0130 → `i`, no final sigma (4.7). | `align/dotted-capital-i`, `align/unicode-normalise` |
| Uppercasing `ß` | JS `toUpperCase` gives `SS`, Swift `uppercased()` gives `SS`, .NET `ToUpperInvariant` keeps `ß`. The editing engine never changes case. The captions spec defines a deterministic rule. | `caption-text/punctuation-uppercase` (informative) |
| Regex anchors and case | Absolute anchors, ASCII folding (4.11). | `fillers/anchors-and-case` |
| Float32 levels | Store levels as binary32 and do arithmetic in binary64 (4.9). | `boundaries/*`, `tighten/*`, `gaps/*` |
| `sin` ulp differences | The synthetic generator uses libm `sin`. Tolerance is 1e-6, and refined times are frame multiples. If a platform ever fails, commit the PCM as `.f32` next to the fixture and load that instead. | `boundaries/*` |
| Non-finite JSON | Named literals (4.10). | `plan/invalid-and-out-of-bounds` |
| NaN in min/max | Swift `max(a, b)` with NaN depends on argument order, while JS and C# propagate NaN. Every algorithm guards non-finite values first (`isValid`, `finite(t) ? t : 0`); keep those guards before any min/max. | `plan/invalid-and-out-of-bounds` |
| Negative zero | `max(0, -0.0)` can return `-0.0` in Swift. Compare numerically, never by bit pattern or string. | |
| Identity | `speech.indexOf(segment)` is by reference in JS. Use positions. | `plan/stable-sort-tie-*` |
| Integer vs double | Sample math in Int64; divide by `rate` only to report seconds. | all plan fixtures |
| JSON keys | Keys are exactly as in the schemas (camelCase). Swift's synthesized `Codable` writes a property named `modelID` as `"modelID"`, but the key is `"modelId"`, so give such properties explicit `CodingKeys`. Optional fields are written as `null`, never omitted. | `projects/*` round trip |

## 10. Project file semantics

Schema: `shared/schemas/project.schema.json` (JSON Schema 2020-12; `transcript.words[]` items use `timed-word.schema.json`). Examples: `shared/fixtures/projects/*.voxclip`, with expected plans in `shared/fixtures/editing/projects/*.json`.

### 10.1 Encoding

On project load, both Cores normalize every transcript word text and correction with their exact NFC helper before validating text, in memory. Older Mac projects may contain a precomposed Hangul LV syllable followed by a trailing jamo; they open normally, without a migration prompt or warning. The next save writes NFC. Normalization never changes word ids or source timings, trims no text and repairs no other invalid input: text still invalid after normalization is refused. The shared `projects/normalization/legacy-nfc.voxclip` fixture and `legacy-nfc.expected.json` pin the load and re-save result.

- One UTF-8 JSON document without a BOM, extension `.voxclip`, identical on both platforms. Writers SHOULD indent with two spaces and end the file with LF. Key order is not significant.
- Numbers are finite. Doubles MUST round-trip exactly (write the shortest representation that parses back to the same binary64). Reading and writing a file therefore never changes a time. Verify this for the encoder in use on each platform with a test that saves and reloads both example projects.
- Every `timestamp` (`createdAt`, `modifiedAt`, `consentVerifiedAt` and the other dates in the schema) is written as UTC `YYYY-MM-DDTHH:MM:SS.sssZ`: exactly three fractional digits, uppercase `T` and `Z`, ASCII digits, the proleptic Gregorian calendar and years 0001–9999. The writer rounds the instant to the nearest millisecond, and an exact half goes to the later instant, so `2026-12-31T23:59:59.9995Z` is written `2027-01-01T00:00:00.000Z`. An instant that rounds past `9999-12-31T23:59:59.999Z` cannot be saved. The rounding works on integers (milliseconds or 100 ns ticks); it never formats a binary64 value, and no locale or calendar setting applies.
- A reader accepts exactly `YYYY-MM-DDTHH:MM:SS`, then optionally `.` and 1–9 digits, then `Z`. It refuses offsets, a lowercase `t` or `z`, a space for `T`, missing seconds, 10 or more fractional digits, impossible dates and times (hour 24, second 60, February 29 in a common year) and years outside 0001–9999. It reads the digits exactly and rounds them as the writer does, so on both platforms the loaded value is the one the next save writes. Three-digit text therefore saves byte for byte, and loading then saving never moves a stored date. Values read from disk always agree on both platforms. Only an instant made in memory that lies exactly on a half millisecond can round differently, because a macOS `Date` is binary64 and may hold it just below or above the half. Older text with no fraction, or with the 0–7 fractional digits that Windows builds before 2026-10-27 wrote, loads and is written once in canonical form. Cases: `shared/fixtures/projects/timestamps.json`.
- VoxClip's other persisted timestamps are written the same way: cache metadata (`createdAt`, `lastAccessAt`), raw transcription results (`createdAt`), model markers (`installed.json` `installedAt`), the LLM model cache (`llm-models.json` `fetchedAt`), provenance sidecars (`export.createdAt`, `aiSegments[].generatedAt`, `consent[].verifiedAt`), the macOS Apple speech locale ledger (`apple-speech-locales.json` `lastUsed`) and the setting `update.lastCheckAt`. Some of their readers are more lenient: cache metadata also accepts an offset (architecture §8.2), a raw result whose `createdAt` cannot be read still loads, and `update.lastCheckAt` still reads the forms earlier builds wrote. An instant in cache metadata that rounds past `9999-12-31T23:59:59.999Z` makes the entry a cache miss. Log lines, provider request bodies and HTTP dates such as `Retry-After` are not covered and keep their own formats.
- `cutWordIds` and `cutPauseIds` are written in transcript order, and `corrections` keys in transcript order, so saves are stable and diffable.
- Secrets never appear: no API keys, tokens, account names or provider credentials. Absolute paths can reveal a user name, so the share UI SHOULD say so before a project file is shared.

### 10.2 Saving

On every save, `modifiedAt` and `savedBy` are updated, and `relativePath` is recomputed against the directory of the file being written (null when the media is on a different volume or drive).

`savedBy.version` uses the runtime release version on both platforms. Missing,
blank or invalid metadata falls back to `0.0.0` so saves remain schema-valid;
the CLI display fallback remains `unknown`. Valid writer versions use the
release checker's `X.Y.Z(-beta.N)?` grammar: non-negative ASCII integers with no
leading zeroes except zero itself. The shared edge cases in
`shared/fixtures/projects/writer-versions.json`, written by
`tools/fixtures/projects/generate_writer_versions.py`, are saved and reloaded by
both Core suites. macOS App document saves use `AppVersion.projectWriterVersion`;
the platform project stores normalize injected runtime versions by the same rule.

- **macOS app.** `VoxClipDocument` uses the public macOS 26 `NSDocument` safe-writing lifecycle (architecture 2.6 and 7.1). Save and Save As snapshot the accepted project against the final destination URL before the temporary safe-write URL is chosen. A cross-folder Move uses that same safe writer for the destination and removes the original through file coordination; a same-folder Rename uses AppKit's coordinated native move because the relative media path does not change. Save Copy writes the target representation without adopting its location. Successful location-changing operations leave a portable `relativePath` immediately and a clean document and window if no later edit was accepted. An edit accepted after the write snapshot remains in memory, dirty and undoable while the file contains the earlier snapshot; both document and window stay marked edited after Move token completion. Failure or cancellation retains the prior file bytes, location and edited project. NSDocument's change-count token checkpoints a successful write; Undo and Redo return to and depart from the saved state without clearing later edits.
- **Windows app and the CLI.** Every operation autosaves, debounced by about 1 s, and the file is also saved on close. Writes are atomic: write a temporary file in the same directory, flush it, then replace (Windows `File.Replace`, or `File.Move(temp, path, overwrite: true)` when there is no existing file; the macOS CLI uses `Data.write(options: .atomic)`).

In debug test hosts, untitled Mac documents without an explicit autosave URL do not autosave into the system Autosave Information folder. This avoids macOS 27's smart-name suggestions in the test host. Tests still exercise native in-place autosave at isolated project URLs; app saves are unchanged.

### 10.3 Resolving the source media

The source media hash is `contentKey`. It is the same value as the architecture's cache key and the transcription cache's `mediaHash`:

```text
contentKey = lowercase hex SHA-256( UTF-8 "voxclip-source-v1\n" + decimal(sizeBytes) + "\n" + head + tail )
head = the first 1,048,576 bytes; tail = the last 1,048,576 bytes
a file smaller than 2 MiB is hashed once, whole, with no tail
```

Fixture: `media/content-key`.

1. If `absolutePath` exists and its size equals `sizeBytes`, compute `contentKey`. If it matches, use the file.
2. Otherwise resolve `relativePath` against the directory that contains the `.voxclip` file, converting `/` to the native separator, and apply the same check. On success, the next save rewrites `absolutePath`.
3. Otherwise ask the user to locate the file. A file whose size and hash match is accepted silently (the content keys compare as bytes). A different file is accepted only after an explicit confirmation, and only if its probed planning duration is within 50 milliseconds of `durationSeconds` on the millisecond grid: `abs(jsRound(probedSeconds × 1000) − jsRound(storedSeconds × 1000)) ≤ 50`. This is exact and inclusive, not a binary floating-point subtraction compared with 0.05. In that case `sizeBytes`, `contentKey`, `video` and `audio` are updated, and the transcript and edits are kept.
4. Until the media is resolved, the project opens read-only with the transcript visible; transcript edits and export stay blocked. The one exception is the caption position (design §5.4.4): the user may move the captions over the black stage, undo that move and save it.

On Windows, steps 1 and 2 probe a candidate only if it has one of two forms, checked after converting `/` to `\`: a drive-letter path (`X:\…`, with an ASCII letter), or a UNC path (`\\server\share\…`) on the same server and share as the `.voxclip` file itself, comparing the server and share case-insensitively. The project file's full path, resolved against the current directory, must also have one of these forms; a project on a device path never probes any candidate. Every other form is never probed, including the device and NT prefixes `\\?\`, `\\.\` and `\??\` (`\??\UNC\…` reaches the network like a UNC path), and UNC paths on any other share. Probing such a path can open an SMB session with the user's credentials as soon as a crafted project is opened. Those candidates go straight to step 3, and the locate dialog shows the stored path.

### 10.4 Loading and validation

- Schema-pattern checks have no wall-clock deadline: a valid project must not fail to open because the machine is busy. Windows uses non-backtracking regexes with an explicit infinite match timeout on both raw and model validation paths, preserving the schema's accepted patterns. Untyped load failures become `projectUnreadable`; cancellation and existing typed project and Voice Lab errors keep their meaning.
- `format` must be `voxclip-project`. A file with a higher `schemaVersion` MUST NOT be edited ("made with a newer VoxClip"). Writers preserve the version unless the features in the project require another one. V7 is used only with `media.spokenSources`. V8 is the frame shared by `edits.cutEdges` (§5.10), `agentThread` (§14) and a clip's `clipControls[].colorGrade` (design.md §6.9): one `requiredVersion` decides it from the fields present, 8 with any of them, 7 with spoken recordings, otherwise none. A project whose v8 or v7 fields are gone is written at 7 with spoken recordings and otherwise at 6. Migration 8 is a no-op, and a v7 reader refuses v8 as too new. V9 adds `notes` (ADR-R59). V10 ([ADR-R60](../adr/R60-change-rows-name-their-clip.md), [ADR-R61](../adr/R61-agent-fields-need-v10.md)) is one unreleased step that holds the agent chat's fields older builds refuse: a change row's `clipId`, `previousLabel`, `alternates` and `chosenAlternate` (#114) and `decidedAt` (the time the creator last kept or undid it, #113), a turn aimed at a picture mark (`kind: "mark"` with its `shape` and `sourceSeconds`) and a marked `region` on `media.footage[]` or `motionCues[]`. The writer picks 10 while any is present; once they are gone a v10 project is written at v9 with recording notes (§10.8) and otherwise at the v8 frame. Readers accept them only at v10, migration 10 is a no-op, and a v9 or v8 reader refuses v10 as too new. The shared vectors are `shared/fixtures/agent-chat/v10-cases.json` with the golden `v10-project.voxclip`, which also holds a recording note so the cases cover v9, and `change-clip-v10.voxclip`. V11 ([ADR-R64](../adr/R64-scenes-need-v11.md)) adds `scenes` (§10.9) and a sound effect's `source: "generated"`; the writer picks 11 while either is present and lowers an 11 whose fields are gone by the v10 rule (10 with a v10 field, 9 with notes, otherwise the v8 frame). Readers accept them only at v11, and a v10 reader refuses v11 as too new. The shared vectors are `shared/fixtures/scenes/v11-cases.json` with the golden `v11-project.voxclip`.
- The file must decode strictly into the typed project model, and the transcript invariants (2.2) must hold. Otherwise it is rejected as damaged (`projectUnreadable`). Strict decoding is the runtime form of schema validation (architecture 2.1): unknown keys are rejected except under `extensions`, required keys must be present (explicit `null` included), and the schema's enum, pattern, range and uniqueness rules are checked in code. No JSON Schema engine runs in the apps; the test suites validate every file the apps write with a real JSON Schema 2020-12 validator.
- References are then checked against the transcript and the derived pauses. Unknown ids in `cutWordIds`, `cutPauseIds` or `corrections` are dropped. So are clips with an unknown word id or with start after end, corrections on non-`word` items, corrections equal to the transcribed text, an `activeClipId` that names no clip (set to null), `aiResultId` values that resolve to nothing (set to null together with `aiClipIndex`), and `share.captions` entries whose key is neither `full` nor an existing clip id. Each drop is reported in the open log, and the cleaned state is what the next save writes.
- `media.source.durationSeconds` and `audio.sampleRate` feed `buildEditPlan`. A null `audio` means rate 48000.

### 10.5 Transcript replacement

Re-transcribing ("Transcribe Again…", design 11.3) replaces `transcript` and assigns new ids. It MUST clear `edits.cutWordIds`, `cutPauseIds`, `corrections`, `cutEdges`, `clips` and `activeClipId`, `ai.results` and `share.captions`, after a confirmation that names what will be lost (copy in design 13). `pauseThresholdSeconds` is reset from the new `refined` flag.

### 10.6 AI results

`ai.results` caches clip-finding runs: provider (connector id from `shared/catalog/llm-providers.json`), model, preset (`best`, `hooks`, `topics`, `quotes`, `custom`), instructions, language, `inputSha256` (SHA-256 of the exact transcript block sent) and the validated clips with indices resolved to word ids.

- A successful run appends its `aiResult` and then applies `addAIClips` (6.3): one `ClipRange` per result clip, `origin: ai`, with `aiResultId`, `aiClipIndex` and `selected: true`, skipping clips that duplicate an existing range. The app then applies `setClipSelected(id, false)` to each added clip in the same undo step, so they arrive as suggestions (design.md §2). A new run never removes existing clips.
- The sidebar lists every `ClipRange`: kept clips first, then suggestions, each sorted by start word index, then by position in `clips`. Score and reason come from the linked result clip. Removing or dismissing a clip deletes only the `ClipRange`.
- Nudging or renaming an AI clip changes only the `ClipRange`. Results remain valid after cuts. If the current transcript block hashes differently (because of corrections), the UI marks the result as made from an older transcript.
- On save, results beyond the newest 10 that no `ClipRange` references are dropped.

### 10.7 Caches and other sections

- Levels, waveforms, thumbnails, decoded or proxy audio, and transcription uploads live in the app support directory, keyed by `contentKey`. They never live in the project file. Deleting them never loses work.
- `captions` stores `styleId`, a merge-patch `overrides` object (validated by the captions engine), and an optional dragged `position` with per-aspect overrides. The Export sheet's Captions picker and the Captions section in the right column (design.md §6.1) read and write the same `styleId`; `"off"` burns no captions.
- `export` stores the Export sheet's choices: `aspect` (`source`, `16:9`, `9:16`, `1:1`), `quality` (`standard`, `high`), `srt` and the last `folder` (null for the settings default). Output size, bitrate and frame rate are never stored; they are derived at export time (architecture 4.1). New projects copy the settings defaults (`export.defaultAspect`, `export.quality`, `export.srt`). Framing is the M1 centre crop; face-tracked reframe (M2) adds fields in a new schemaVersion.
- `share.captions` maps an export target (`full` or a clip id) to the caption text the user edited in the share row (publishing 2.1). Entries for removed clips are dropped by `removeClip` and on load (10.4).
- `voiceLab.segments` is reserved for M3 and MUST be empty in schemaVersion 1. `extensions` holds reverse-DNS-keyed data from forks, which VoxClip preserves when saving.

### 10.8 Recording notes

Recording notes are stored in the project's `notes` array (see [ADR-R59](../adr/R59-notes-are-part-of-the-project.md)). Times are nonnegative seconds on each raw recording, not on the project or edited playback clock. A range end may not precede its start. Identifiers are unique within the project. A project with notes saves as v9; without notes it saves as v8. A v10 field (a change row's `clipId`, `previousLabel`, `alternates`, `chosenAlternate` or `decidedAt`, ADR-R60, or a picture mark or marked region, ADR-R61; §10.4) raises either to v10. One exception: a v2 project with Voice Lab segments pending review stays at v2 on saves that don't otherwise need a newer schema, and adding notes does not bypass that guard. Upgrading keeps Voice Lab speaking-rate samples. Saving a project writes v10 with a v10 field, v9 when notes exist and v8 otherwise, regardless of the version originally opened. Notes follow a confirmed relink to the new recording key and are deleted when their recording is removed.

**Edit now instead** starts a separate timestamped chat request, even if chat was asking a question. If a turn is running, the new request waits in the queue. The original note stays in the project until chat accepts the request.

Adding, editing, and deleting notes each have their own Undo step, separate from any running edit even when the changes share a Mac undo event. Undoing a saved note dismisses its notice and **Edit now instead** action.

A transcript gutter mark belongs to the paragraph on the same recording. A hidden recording's notes do not mark a visible paragraph.

**Take notes on this recording** uses the selected transcript recording when there is one, otherwise the recording under the playhead.

### 10.9 Scenes and generated sounds (v11)

A clip can own one **scene**: graphics written as a page (doc/spec/scenes.md) and drawn under, behind and in front of the person. `scenes` is an array, omitted when empty; each entry has exactly these fields:

| Field | Value |
|---|---|
| `id` | identifier (`[A-Za-z0-9][A-Za-z0-9._:-]{0,63}`), unique among scenes |
| `clipId` | the clip that owns it; at most one scene per clip, and the clip must exist |
| `title` | 1 to 200 Unicode scalars |
| `enabled` | boolean; a switched-off scene is kept but not drawn |
| `asset` | lowercase SHA-256 over the page folder's names and bytes; the folder lives in the app's own data under it, never in the project |
| `layers` | some of `under`, `behind`, `front`, in that order |
| `captions` | `shown`, or `hidden` when the page draws the words itself |
| `beats` | at most 64, in the page's order: `id` (unique within the scene, the beat's id in the page's data), `name`, `firstWordId`, `lastWordId`, `startOffset` and `endOffset` (seconds, −10 to 10, added to the first word's start and the last word's end) |
| `variants` | the page's data per shape (`9:16`, `16:9`, `4:5`, `1:1`): `scene.json` without the times, an object of weight at most 262,144, nested at most 32 levels (the variant is the first), its numbers finite and its whole numbers within ±9,007,199,254,740,991 (both readers keep exactly these; 2^53 is refused, since a reader of doubles reads 2^53 + 1 as 2^53) |

A variant's **weight** is measured the same way on both platforms: a string counts its UTF-8 bytes plus 2, a number 8, `true` and `null` 4, `false` 5; an array or object counts 2 plus its items, one comma between items, and for an object each key as a string and one colon. It stays close to the length of the compact JSON without depending on how a writer prints numbers or escapes characters, and keeps Undo light.

VoxClip writes each beat's `start` and `end` into the page's data from its words' places on the clip's rendered time when it draws; the file never holds them. A shape without a variant renders without the scene. Each change to a scene is one Undo step (doc/spec/scenes.md section 18, "Edits"). Removing a clip removes its scene in the same step, and so does a new transcript (its clips go). A scene whose clip is gone by any other path is dropped when the project is saved or opened ("Dropped 1 invalid scene reference(s)"), because a reader refuses such a file. Words that no longer exist leave their beat out of the drawing, never out of the file. Only the Mac app draws scenes: Windows reads and writes them unchanged, plays and exports the clip without them, and before an export says "This clip has graphics that only the Mac app can draw yet" (the export window, and the command line on stderr). On Windows too a removed clip takes its scene in the same step and Undo brings it back (`ProjectScenes.Pruned`).

A sound effect's `sound` may be `{"source": "generated", "kind", "settings", "durationSeconds", "title", "license"}`: one of the six sounds the Mac makes (`hit`, `riser`, `whoosh`, `tick`, `pop`, `chime`) from `settings` = `lengthSeconds` (within the kind's range: hit 0.3–4, riser 0.25–30, whoosh 0.15–3, tick 0.01–0.15, pop 0.05–0.5, chime 0.5–6, and at most 10 like every effect sound), `brightness` 0–1, `pitchSemitones` −12–12, `pan` −1–1, `peakDb` −60 to −1 and a whole `variation` from 0 (written `1` or `1.0` alike). Its `title`, like every sound's, is 1 to 200 Unicode scalars, however many letters or UTF-16 units they make; a generated sound's longer title is refused. A bundled or library sound's title that an older file holds longer is shortened while reading, on both platforms, after its last whole character within 200 scalars (at a scalar only when its first character alone is longer), and saved so: such a project always opens. `durationSeconds` equals `lengthSeconds` and the licence is `cc0`. The Mac makes such a sound in memory from its settings in every preview, export and check (no file, no download, no cache) and mixes it exactly as a bundled file's samples: start, gain, fades, clip speed and cuts; its default peak sits under a voice at −20 dBFS and follows the speech level the music bed measured, when there is a bed. A sound that starts after the output is left out before any is made. Windows renders it silent, lists it (`SilentSounds`) and says "This clip has sounds that only the Mac app can make yet" beside that list, in the export window and on the command line's stderr before an export, next to the graphics' line. A sound shorter than 0.05 s (a tick) lies in a timeline item of 0.05 s and plays its own length from the item's start.

On the Mac, `voxclip-cli sound add --project P --clip C --kind K --word W --align start|end [--length S] [--gain dB]` gives a clip one (`fx-sound-<n>`, the kind's default length and peak, gain 0 dB by default). `--align start` starts it where the word starts; `--align end` ends it there as an export of the clip plays it, cuts, trims and the clip's speed included, so a riser leads into its word. A word that doesn't play in the clip, a length outside the kind's range (at most 10 s) or a sound that would start before the clip is refused, and the file stays as it was. `sound remove --project P --clip C --id ID` takes one of the clip's sounds away. Both, like `scene add` and `scene remove`, save only while the file still holds the bytes they read, compared directly before the file is replaced: a project saved or removed meanwhile is refused with "The project file changed meanwhile. Nothing was saved; run the command again." Two commands within those same few milliseconds are not told apart (no lock between processes).

## 11. Conformance

### 11.1 What must pass

Both core libraries MUST load every file under `shared/fixtures/editing/` and pass it. Dispatch is on `kind`:

| kind | Function under test |
|---|---|
| `edit-plan` | `buildEditPlan` (`segmentCuts` through `cutRange`), `mapTime`, `sourceTime`, `cutContaining`, `captionCopy` |
| `join-fades` | 7.7 part table and gains |
| `edit-session` | the reducer (6.3), `buildSegments`, `EditSummary` with the reference labels (6.4) |
| `pause-detection`, `pause-label` | 5.7, 4.4 |
| `filler-detection` | 4.11 |
| `transcript-alignment` | 5.3 |
| `estimated-words` | 5.4 |
| `clip-range` | 7.2 |
| `word-boundaries` | 5.6 |
| `word-tightening` | 5.5 |
| `unlabeled-speech` | 5.8 |
| `word-cleanup` | 5.2 |
| `import-pipeline` | 5.0 end to end |
| `text-whitespace` | 4.5 |
| `content-key` | 10.3 |
| `project-plan` | project load (10.4), `buildSegments`, `buildEditPlan` and `captionCopy` for the take and each clip |
| `caption-text` | informative; skipped by editing suites |

An unknown `kind` MUST fail the run, so new fixture kinds are never skipped silently.

### 11.2 Comparison rules

- Sample counts and indices: exact.
- Seconds: `|a - b| <= 1e-9` unless the fixture gives `tolerance`. Plan values are `Int64 / rate` and come out bit-identical, so exact comparison also passes.
- Gains: `tolerance` 1e-7. Audio-derived times: `tolerance` 1e-6.
- Strings: exact, by Unicode scalars.
- `informative`, `notes`, `description` and `source` are never asserted.

### 11.3 Changing behaviour

The fixtures are generated (`tools/fixtures/editing`, `npm run generate`) and committed. `npm run check` fails when a committed file differs from what the generator produces, and CI SHOULD run it. A change to any algorithm or constant here goes through the generator: VoxConvo behaviour comes from the vendored reference, and VoxClip rules from `tools/fixtures/editing/lib/voxclip.mjs`. The resulting fixture diff is reviewed as a behaviour change. Hand-editing fixtures is not allowed.

### 11.4 Synthetic audio ("vox-take-v1")

Audio-based fixtures describe their input as `{generator: "vox-take-v1", sampleRate: 16000, seconds, sections: [[from, to, kind]]}`. Both suites rebuild it exactly:

```text
data = Float32[seconds · 16000], zero-filled
seed = 7 (binary64); noise() = { seed = (seed · 16807) mod 2147483647; return (seed / 2147483647) · 2 - 1 }   // exact in binary64 or Int64
for i in 0 ..< data.count: data[i] = Float32(0.002 · noise())
for [from, to, kind] in sections (in order):
  for i in jsRound(from · 16000) ..< jsRound(to · 16000):
    v = kind == "vowel" ? 0.5 · sin(2π · 180 · i / 16000) : 0.1 · noise()          // "hiss"; noise keeps advancing
    if i < data.count: data[i] = Float32(v)                                          // writes past the end are discarded
```

`2π · 180 · i / 16000` is evaluated as `((2 · π) · 180 · i) / 16000` from left to right, with π the binary64 nearest to pi. The analysis is mono at 16 kHz, so `frameSize = 160`.

### 11.5 v2 display math shared vectors

`tools/fixtures/v2/generate_v2.py` independently generates `shared/fixtures/v2/paragraphs.json` (`voxclip.v2.paragraphs.v1`, 27 cases) and `timeline-cases.json` (`voxclip.v2.timeline.v1`, 44 cases). Both Core replays require exactly `schema`, `caseCount` and `cases`, assert the schema and fixed case count, and compare every expected number, range and string exactly. Regeneration uses only ordinary binary64 arithmetic and integer operations; both files are byte-exact in `tools/fixtures/voice-lab/check_drift.py`. That check invokes the v2 generator so the existing hosted fixture job covers it without a workflow change. Future fixture categories require a new file and schema identifier rather than expanding these frozen contracts.

Paragraphs are display-only and derived from source words. Break on a speaker change, a gap of at least 1.5 seconds after `.?!…`, or the first sentence end once the paragraph holds 80 words. If another word follows a 150-word paragraph, break after the word preceding the largest gap after words 120–150 (one-based, inclusive); later gaps win ties. Source corrections, cuts and clip scope do not alter the Core split. Windows uses this rule instead of the former 100-word limit, retaining its existing row timecodes, speaker labels and suppression of boundaries before hidden words. Vectors include a 10,000-word single speaker, exact 80/150 limits, null speakers and both forced-window edges.

Timeline vectors pin legacy and synthetic render pieces, zero-length filtering, half-open visibility, seams and Source gaps, the ruler's 90 pt label and 6 pt minor spacing ladders, integer ticks, non-drop-frame SMPTE formatting and frame saturation. Caption cues hold to the next page when its Edited gap is at most `0.6 + 1e-9` seconds, on either axis; Source cues retain clipped removed ranges. Named non-finite inputs use strings, and malformed/unknown case kinds fail replay. These rules are the Swift math at the WC1 baseline; no native UI or media decoder participates.

## 12. Deferred and out of scope

- **Leading and trailing silence trim.** The reference never creates pauses before the first item or after the last. `cutRange` already handles a pause with one neighbour (it keeps the breath on the word side), so this needs only new pause ids (`pause-lead`, `pause-tail`) and fixtures. It is not in 0.1.0.
- **Per-language filler lists and multi-word suggestions.** The M1 rule is English hesitations only (4.11), and it is not editable in 0.1.0. Estonian candidates (`ee`, `eee`, `äää`, `mm`, `hmm`) need a reviewed list per language. `öö` (night) and multi-word discourse fillers (`nagu`, `noh`, `tead`, "you know", "I mean") are real words and can only ever be suggestions. A later change needs a settings key, a matching algorithm in 4.11 and fixtures before any UI ships; transcription.md 7.7 records candidate lists as input. Until then, `unlabeledSpeech` covers dropped fillers for non-verbatim engines, and the verbatim engine (ElevenLabs Scribe) transcribes "ee" as a word the user can cut. TalTech is `verbatim: false` until transcription.md 16.4 measures its filler recall, so the gap search runs on TalTech takes.
- **AI tighten (M2).** An LLM may only propose additions to `cutWordIds` and `cutPauseIds`, shown as suggestions and applied as one undoable operation. It never edits text or timings.
- **Recording (M2).** Live pause chips use 1.0 s on raw times. After recording, the import pipeline runs on the recorded file.
- **Voice Lab (M3).** Version 2 stores reversible source-preserving replacements; version 3 adds explicit render recipes and request-bound Core preparation (Voice Lab §10.5). Core plans `source`/`synth` output pieces without changing the subtractive plan or source word times. Actual Media composition, insertion mapping, lip-sync rendering and disclosure outputs remain later work.
- **Caption gap filling and paging** are owned by the captions spec, which consumes `captionCopy`.

## 13. Take matching across recordings

`TakeMatch` takes an ordered list of `(key, words)` pairs. The first recording is primary. Word lists are in their recording's transcript order and use local timings. Recording keys and word IDs are opaque; a word range always belongs to its named recording. This is a pure comparison: it calls no service, changes no transcript and ranks no take.

### 13.1 Sentences and beats

- Use the clip transcript line breaks: `.!?。！？` at the end of an item (ignoring trailing `"'”’)`), at least **1.2 s** before the next item, **41 items**, or the end of the list.
- For comparison, use §4.7 normalization after NFC, and omit events, unlabeled speech, §4.11 fillers and empty normalized tokens. Keep the original item positions for word IDs.
- Two nonempty token lists match when their length ratio is in **0.5…2**, inclusive, and the longest common subsequence (LCS) covers at least **0.6** of the shorter list. Visit recording pairs in input order. For each sentence of the earlier recording, take the first eligible sentence at or after the pair's cursor; a match advances the cursor past that sentence. A beat may have only one take per recording, and all its pairs must match. Do not group takes if that would reverse any recording's order.
- Every sentence appears once, including unmatched sentences as solo beats. Preserve the primary's order and place intervening beats before their next matched neighbour, or after their preceding neighbour when there is no next one. Break otherwise unconstrained ordering by input recording order, then sentence order. Number the resulting beats `beat1`, `beat2`, …; within a beat, takes are in recording order.

### 13.2 Aligned spans

Each ordered pair of takes in a beat has a span into the destination take. Trace the same LCS used for matching; when advancing either side would preserve the same LCS length, advance the destination. Start at the beginning of the destination take, or immediately after the last clause break before its first aligned word. End with the first clause break at or after the last aligned word, or at the end of the take if there is none. Clause breaks are `,，、-–—.。` at the end of an item, ignoring the same closing punctuation as for lines.

`changedWordIds` lists unaligned items inside that inclusive range, in destination order. An isolated final match still anchors the span but is marked as changed when it ends one take's lexical tokens and the other take continues in the same clause, with at least **2** unaligned lexical tokens on both sides between it and the previous match. Thus “kind of for time” versus “that supports time tracking,” keeps the new clause through “tracking,” and underlines all four replacement words, without pulling in the following clause.

### 13.3 Flags, solo runs and delivery signals

- `restart`: a sentence with **1–8** speech items (words and unlabeled speech) where fillers plus repeated normalized lexical words beyond their first occurrence make up **more than half**, or which contains a listed phrase as contiguous lexical tokens. Check all phrase lists because the input contains no language metadata.
- `falseStart`: at least one lexical token, followed within **10 s** (end to start) by a sentence in the same recording whose first *N* lexical tokens cover at least **0.6** of the first sentence by LCS, where *N* is the first sentence's lexical token count.
- `cutOff`: the take contains the first or last item in its recording. Without media duration, this is an edge signal, not proof that audio was cut. Emit flags in the order above.

Restart phrases (shown normalized):

| Language | Phrases |
|---|---|
| English | `sorry where was i`; `let me start again`; `one more time` |
| Estonian | `vabandust kus ma olin`; `alustan uuesti`; `üks kord veel` |
| German | `sorry wo war ich`; `ich fange noch mal an`; `noch einmal` |

Return solo runs in recording and transcript order. A run contains consecutive unmatched sentences without `restart` or `falseStart`; either flag breaks the run. Its `afterBeatId` and `beforeBeatId`, when present, name the nearest multi-take beats in that same recording on either side. `cutOff` by itself does not exclude a run.

For every take, report the §4.11 filler count (including unlabeled speech), longest nonnegative gap in seconds between speech items, and restart count. Count one restart for each run of **2 or more** equal consecutive lexical tokens where each adjacent pair spans at most **3 s** from the first token's start to the second's end. Words per minute counts transcribed word items, including verbal fillers, over the take's full span (zero for a zero-duration take). Mean ASR confidence averages only known confidences of transcribed word items and is absent if none are known. Report the same `cutOff` boolean as in the flags.

Both Cores replay `shared/fixtures/recordings/take-match-cases.json`. Regenerate it with `python3 tools/fixtures/recordings/generate_takes.py`.

### 13.5 Recording shortcuts

Build `TakeMatch` from the project clock in region order. Each region contributes its own words, with the clock's word IDs and local timings. **Start from recording** keeps the whole recording except takes flagged `restart` or `falseStart`, which split the kept runs into parts. It selects the new clip in the same edit and reports the new part IDs and omitted takes. The title uses the first seven kept words, as in Make Clip. Show omitted lines in recording order beside their nearest kept parts, including before the first kept part. **Put Back** restores each line in place in one undo step.

**Use version** replaces only the current take's range with the aligned span for the chosen recording. When there is a split, the first slice keeps the original ID; the later slices get new IDs. All slices inherit the part's reframe. **Add part** inserts a range after a word in the clip (splitting that part when needed), or appends if no word is supplied. Put Back uses Add part. `placement` returns the end of the preceding beat's version in the clip, or no word when the beat is absent.

The Windows Outline shows left-out lines next to their nearest kept parts, including consecutive lines before the first part. **Put Back** restores one line at a time in recording order; each restore is one **Add part** undo step. **Add a recording** and Harness **Keep** save the measured level with the recording in the same edit. Cancelling Add during the measurement leaves the project unchanged. **Don't match level** in the recording chip menu restores the original level for preview and export and can be undone.

After an edit, a touched part joins a neighbour when both have the same reframe mode and their word ranges are consecutive in one recording. The earlier part keeps its ID. The edit reports any split and the IDs in each join. Word and time anchors stay unchanged, so an item can disappear with its words and reappear when the words return.

A shortcut returns one named Undo step containing the exact before and after project snapshots; a no-op creates no step.

On Mac, **Play in Place** and **Play There** audition a temporary edit without changing the saved clip. The timeline's **Show Other Versions of This Line** command uses the playhead even when a recording chip is selected, then reveals the fold in play order.

A shortcut that would stop paid lip-sync or a whole-clip revoice from playing selects a copy instead. The original clip and voice data stay intact. A copy plays source speech where a part no longer includes the whole paid lip-sync window.

Regenerate `shared/fixtures/recordings/command-cases.json` with `python3 tools/fixtures/recordings/generate_commands.py`. Its expected five-part ranges and sample plan come from `plan-cases.json`.

## 14. Agent turns

If the creator stops a turn during its final media check, save the turn as stopped and discard the late check result. Keep any edits already made.

### Style kits

A style kit names the existing clip style and adds a look, title and motion template IDs, a music taste note, sound effect IDs, and optional intro and outro media IDs. Kit files live at `<data dir>/kits/<id>.json`; `.default` stores the default kit ID. The first use copies the previous default clip style into **My style**, without its project-specific caption picks. A `.voxclipkit` is one JSON file matching `shared/schemas/style-kit.schema.json`. Import and library reload reject files over 256 KiB before reading and cap the read in case the file grows. Imports never replace an existing kit with the same ID or retrieve assets.

A project saves the complete applied kit, including its ID and version, in `styleKit`. Accepting the default kit on the first clip style card and applying a tagged kit through a proposal each save the snapshot alongside the style as one undo step, even if the timeline already matches. Library edits and **Save this to my style** only create a new library version; they don't change a project. **Update to latest kit** applies the clip style and look and replaces the project's snapshot in one undo step. The card confirms which values changed. The title and motion templates and the music note guide the next title, motion or music choice; they never replace rendered work. Saved effects reuse appearance and settings, not source time ranges or local media paths.

Omit unset kit notes and clip tones from a kit file rather than writing JSON `null`.

Updating a kit pins its fixed caption choice on the selected clip. Switching the kit to Auto removes the matching old pin so the clip follows the project default again. Undo restores the previous caption choice and kit snapshot together.

If the migrated default kit cannot be read, the clip style card shows the error and uses the fallback style. Done still saves that clip style without retrying the bad kit or recording it as the project's kit.

In the `@` list, Up and Down move the style kit highlight, Enter picks the highlighted kit, and Escape closes the list without changing the draft. Opening the list, moving the highlight, or filtering to a different highlighted kit announces the kit name, whether it is current, and its summary.

The aim, selected skill and selected kit tags share a row inside the composer, above the message text.

Settings saves against the version it opened. If another edit saved a newer version, Settings reloads it and keeps the typed name for the next save.

Settings lists saved effects with their kind, any captured text, and the main saved values, such as position, animation, or look amount.

Deleting the applied kit disables **Save this to my style** immediately on open effect cards and shows the reason. The button stays visible until the creator picks an available kit.

A successful effect save refreshes **Update to latest kit** immediately without changing the project's applied snapshot.

A bad default kit file shows a read error inline on the clip style card. The card still opens with the saved clip style as a fallback.

Import errors on both platforms start with “Couldn't import this kit:” and explain the invalid field or why the file could not be read.

An update that includes a look needs a selected clip. Until then, the button stays visible but disabled and the saved kit version does not advance.

Type `@` in chat to pick a kit. The request keeps the resolved kit as JSON data with the current message, not a reference that can change while a request waits. Kit names and music notes retain their validation limits, and individual effect templates over 2 KiB are omitted from the prompt. Kit preferences never extend the request or the tool rules. An editing proposal uses the existing `propose_timeline` tool in either loop. A range or words aim needs to widen before a proposal can apply a kit to the whole clip. A fixed caption choice, including Off, is pinned to the target clip without changing the project's caption default or the other clips. A catalogue look gets its own effect card and **Save this to my style** saves the preset and its amount. A kit never authorizes a paid action or an asset download.

A clip card in a pending turn can be kept independently. Its reference records `wasKept` only when kept separately; the other cards remain pending, and one editor Undo restores the card's previous state.

[ADR-R55](../adr/R55-the-agent-thread-is-part-of-the-project.md) stores one `agentThread` in the same file as the edits. The writer promotes to v8 only when a thread or cut edges exist (§10.4); the thread is optional at v8, and v8 can have zero or more spoken companions. A v7 reader refuses a v8 file. Pending turns are persisted applied, so reopening does not replay them. The project loader marks interrupted running turns stopped and leaves any applied changes available to Keep or Undo.

`AgentTurns.change` / `Change` captures one user-visible change from the before/after pair of an existing Core reducer. Call it for each independently undoable result, not for each field. `record` / `Record` stores the resulting change rows on the project that already contains the edits; it does not apply them a second time. A revision replaces a pending card using the original checkpoint as its basis. Writer metadata, source media and transcripts, caches, and paid Voice Lab asset catalogs are outside the patch surface. Removing a track or another placement does not delete its saved file.

Each patch has `path`, `before` and `after`. A field path like `/edits/clips[id=clip-1]/parts[id=part-3]/endWordId` selects by ID, never array index. Clip controls use their `clipId` as the selector ID. Escape `~`, `/`, `[` and `]` with `~0` through `~3`. A missing value uses JSON `null` with the matching `beforeMissing` or `afterMissing` flag; an actual null has no flag. Membership changes record the old or new index and optional neighbour IDs for reinsertion; `@order` records reordering separately. An array without stable IDs (for example the cut-word set) is one field. A map is diffed by key, and a missing `edits.cutEdges` counts as an empty map, so a turn's first or last cut edge is the patch `/edits/cutEdges/<id>` and undoing it never touches another turn's edge; the file still omits an empty map.

Keep and Keep All leave the edited content untouched. Undo planning lists overlapping later change rows and logged hand edits, including overlaps between a whole item and a field inside it. Disjoint edits stay as they are. Confirming an overlap unwinds just the dependent rows and touched hand fields, most recent first. A change's ✕ restores its own before values; if an after value has since changed the plan requires confirmation. Redo checks that the original before values still hold. A failed or declined action leaves the project unchanged. The host puts each explicit Keep, ✕, Redo or Undo action on the manual undo stack as one step; the arrival of a proposal is not a manual undo step.

On Windows, a chat message or progress update leaves manual Undo and Redo intact. Undoing or redoing a prior review keeps later replies. When Chat applies a new project edit, Ctrl+Z cannot cross that edit or roll it back with an older snapshot; use the proposal’s Undo instead. The cut-word and cut-pause checkpoints still store arrays, but replay and overlap checks use only the IDs whose membership changed. A removal shows its pre-edit placement; Play seeks the former source in the proposed timeline, using Full Take for a removed story part. Hiding either Chat or the Viewer while comparing Before stops that preview and returns the transport to Proposed.

The thread holds at most 200 turns and about 2 MiB of compact JSON. Keep checkpoints for pending turns and the newest 30 kept turns. Older cards keep their text and lose their checkpoints (and can no longer be undone from the thread). At the size limit, older step logs and eligible checkpoints are dropped first. On Windows, if undoing Keep would evict another turn or exceed the size limit, show the cap notice and leave the project and both history stacks unchanged. Both Cores replay `shared/fixtures/agent-chat/patch-cases.json` and `undo-cases.json`; the project schema is generated by `tools/schemas/generate_agent_thread_schema.py`.

On Windows, the final turn keeps a fresh explicit check that covers the platforms named in the request. When the check must run again, it keeps the explicit shapes and adds any required platform checks. If the revision replaced the checked clip, the final check uses the replacement.

On Windows, a revision replaces clips created by the pending turn unless it explicitly targets their IDs. If any timeline is refused or the revision would remove a clip with paid revoice or lip-sync work, the whole revision is refused and the original edits are kept.

On Windows, after a multi-shape export, the export row compares edits using the last successfully rendered shape, ignoring the saved clip shape override just as the batch does.

On Mac, export checks for conflicts with later edits before keeping any pending turn, even for Full Take and projects with no clips.
For Original output, Centre captions updates the saved shape position if the output frame uses one; otherwise it updates the default position.

### 14.1 Suggestion chips

`AgentSuggestions` computes the ordered chips without I/O. The host supplies the effective clip style's length and optional platform name, transcription progress if any, and whether the scoped export is current. For clip rules, Core uses the active clip or the first saved clip, its rendered duration, its music and caption settings, and the fillers still uncut in its scope. For recording rules, a non-speech event alone does not make a recording spoken. The best-parts chip needs at least 30% of the primary recording's TakeMatch sentences to have another version. Best flow is the lowest combined TakeMatch restart and filler count per minute of recording, with ties in project-clock order.

The empty thread gets up to four chips; after a turn it gets up to two. Agent `next` strings can only select an enabled rule by its current label or prompt (ignoring case and collapsing whitespace). Unknown, disabled, or duplicate suggestions do not take a slot, and rendered chips always send the rule's own prompt. A pending turn allows only accepted `next` chips, with no fallback. Active transcription suppresses every chip and supplies the composer's disabled reason. A chip sends a normal message; it never invokes an edit, export, or purchase itself.

Both Cores replay `shared/fixtures/agent-chat/suggestion-cases.json` against synthetic projects. Regenerate it with `python3 tools/fixtures/agent-chat/generate.py`.

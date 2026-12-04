// Generates the editing-engine golden fixtures in shared/fixtures/editing/<group>/<name>.json.
//
//   npm run generate   write every fixture and delete stale ones
//   npm run check      regenerate in memory and fail if any committed file differs
//
// Expectations come from three origins, recorded in each fixture's "origin":
//   voxconvo                 the vendored VoxConvo TypeScript in ./reference, run as is
//   voxconvo-reimplemented   VoxConvo UI semantics re-implemented here (VoiceRecorder.tsx is not vendored)
//   voxclip                  rules VoxClip defines (doc/spec/editing.md), implemented in ./lib/voxclip.mjs
import { createHash } from 'node:crypto'
import { readFileSync, writeFileSync, mkdirSync, readdirSync, rmSync, existsSync } from 'node:fs'
import { isDeepStrictEqual } from 'node:util'
import { timeline, timelineWith, timing, clips, boundaries, audioEditor, StubAudioBuffer } from './lib/reference.mjs'
import { formatJson } from './lib/format.mjs'
import { makeTake, takeInput, makeLevels, levelsInput } from './lib/audio.mjs'
import * as vc from './lib/voxclip.mjs'
import * as ce from './lib/cutedges.mjs'
import { holdSelfCheck } from './lib/holdcheck.mjs'
import { voiceTakeIdentityVectors } from './lib/voice-take-identity.mjs'

const CHECK = process.argv.includes('--check')
const ROOT = new URL('../../../', import.meta.url)
const OUT = new URL('shared/fixtures/editing/', ROOT)
const SCHEMA = 'voxclip-editing-fixture/1'

// The reference lower-cases with the host locale (transcriptionTiming.ts:8). Turkish, Azeri and
// Lithuanian locales change the result, so refuse to generate under them.
const hostLocale = Intl.DateTimeFormat().resolvedOptions().locale
if (/^(tr|az|lt)\b/i.test(hostLocale)) throw new Error(`run the generator under a non tr/az/lt locale (host is ${hostLocale}), e.g. LC_ALL=en_US.UTF-8`)

const { buildMediaEditPlan } = timeline
const { alignTranscriptWords, estimateTranscriptWords } = timing
const { clipTimes } = clips
const { refineWordBoundaries } = boundaries

const enc = x => Number.isNaN(x) ? 'NaN' : x === Infinity ? 'Infinity' : x === -Infinity ? '-Infinity' : x
const fromJson = v => v === 'NaN' ? NaN : v === 'Infinity' ? Infinity : v === '-Infinity' ? -Infinity : v
const uniq = xs => [...new Set(xs.map(x => typeof x === 'number' ? x : String(x)))].map(x => x === 'NaN' ? NaN : x)
const assert = (ok, message) => { if (!ok) throw new Error('self-check failed: ' + message) }

const fixtures = []
function add({ id, kind, origin, source, description, notes, input, expected, informative }) {
  assert(/^[a-z0-9-]+\/[a-z0-9.-]+$/.test(id), 'fixture id ' + id)
  assert(!fixtures.some(f => f.id === id), 'duplicate id ' + id)
  fixtures.push({ schema: SCHEMA, id, kind, origin, source, description, notes, input, expected, informative })
}

// ---------- edit-plan ----------
const w = (id, start, end, cut = false, text) => ({ id, kind: 'word', text: text ?? id, start, end, cut })
const p = (id, start, end, cut = true) => ({ id, kind: 'pause', start, end, cut })
const r = (id, start, end) => ({ id, kind: 'range', start, end, cut: true })

async function plan({ id, origin = 'voxconvo', source, description, notes, duration, sampleRate = 48000, segments, pauseKeepSeconds, mapProbes = [], sourceProbes = [] }) {
  const edged = segments.some(s => s.cutStart !== undefined || s.cutEnd !== undefined)
  const mod = pauseKeepSeconds === undefined && !edged ? timeline
    : await timelineWith({ ...(pauseKeepSeconds === undefined ? {} : { pauseKeep: pauseKeepSeconds }), ...(edged ? { cutEdges: true } : {}) })
  const refSegs = vc.toReferenceSegments(segments.map(s => ({ ...s, start: fromJson(s.start), end: fromJson(s.end) })))
  const built = mod.buildMediaEditPlan(refSegs, duration, sampleRate)
  const isValid = s => Number.isFinite(s.start) && Number.isFinite(s.end) && s.end > s.start
  const isRangeCut = s => !!s.isPause || !!s.id?.startsWith('pause-') || !!s.id?.startsWith('clip-')
  const speech = refSegs.filter(x => isValid(x) && !isRangeCut(x)).sort((a, b) => a.start - b.start)
  const total = built.totalSamples
  const clampSample = t => Math.max(0, Math.min(total, Math.round(t * sampleRate)))
  const segmentCuts = refSegs.filter(s => s.isStrikethrough && isValid(s)).map(s => {
    const [rawStart, rawEnd] = mod.cutRange(s, speech, duration)
    const startSample = clampSample(rawStart), endSample = clampSample(rawEnd)
    return { id: s.voxclip.id, rawStart, rawEnd, startSample, endSample, empty: !(endSample > startSample) }
  })
  const mapIn = uniq([0, -1, NaN, duration, duration + 1, ...built.cuts.flatMap(c => [c.start, c.end, (c.start + c.end) / 2]), ...built.kept.map(k => (k.start + k.end) / 2), ...mapProbes.map(fromJson)])
  const editedEdges = []; let acc = 0
  for (const k of built.kept) { editedEdges.push(acc / sampleRate); acc += k.endSample - k.startSample; editedEdges.push(acc / sampleRate) }
  const srcIn = uniq([0, -1, NaN, built.duration, built.duration + 1, ...editedEdges, ...sourceProbes.map(fromJson)])
  const skipIn = uniq([0, ...built.cuts.flatMap(c => [c.start, (c.start + c.end) / 2, c.end])])
  add({
    id, kind: 'edit-plan', origin, source, description, notes,
    input: { durationSeconds: duration, sampleRate, ...(pauseKeepSeconds === undefined ? {} : { pauseKeepSeconds }), segments },
    expected: {
      totalSamples: built.totalSamples,
      outputSamples: built.outputSamples,
      durationSeconds: built.duration,
      segmentCuts,
      cuts: built.cuts.map(c => [c.startSample, c.endSample]),
      kept: built.kept.map(k => [k.startSample, k.endSample]),
      captions: vc.captionsFor(refSegs, built).map(x => ({ id: x.voxclip.id, start: x.start, end: x.end })),
      mapTime: mapIn.map(t => [enc(t), built.mapTime(t)]),
      sourceTime: srcIn.map(t => [enc(t), built.sourceTime(t)]),
      previewSkip: skipIn.map(t => { const c = built.cuts.find(q => t >= q.start && t < q.end); return [t, c ? c.end : null] })
    }
  })
}

const T = 'vox-web/test/caption-timing.test.mjs'
const A = 'vox-api/test/video-timeline.test.cjs'

await plan({ id: 'plan/no-cuts-identity', source: 'synthetic', description: 'No cuts: intro, outro and gaps are kept; every caption keeps its source time.', duration: 5, sampleRate: 1000,
  segments: [w('hello', 0.5, 1.0), w('world', 2.0, 2.6)] })
await plan({ id: 'plan/word-reach-capped', source: 'synthetic', description: 'A removed word takes WORD_REACH (0.1 s) of silence on each side when gaps are wide.', duration: 6, sampleRate: 1000,
  segments: [w('so', 1.0, 1.4), w('um', 2.0, 2.3, true), w('then', 3.0, 3.5)] })
await plan({ id: 'plan/word-reach-half-gap', source: 'synthetic', description: 'Narrow gaps: reach is half the gap (0.05 before, 0.03 after).', duration: 4, sampleRate: 1000,
  segments: [w('a', 1.0, 1.5), w('b', 1.6, 2.0, true), w('c', 2.06, 2.5)] })
await plan({ id: 'plan/touching-words-no-reach', source: 'synthetic', description: 'Words that touch have no silence to take; the cut is exactly the word.', duration: 3, sampleRate: 1000,
  segments: [w('a', 0.5, 1.0), w('b', 1.0, 1.4, true), w('c', 1.4, 2.0)] })
await plan({ id: 'plan/adjacent-cuts-merge', source: 'synthetic', description: 'Two neighbouring removed words merge into one cut that includes the gap between them.', duration: 5, sampleRate: 1000,
  segments: [w('keep', 0.5, 1.0), w('you', 1.5, 1.7, true), w('know', 1.75, 2.0, true), w('right', 2.6, 3.0)] })
await plan({ id: 'plan/first-word-at-start', source: 'synthetic', description: 'First word: the silence before it is measured from 0 (reach = min(0.1, start/2)).', duration: 3, sampleRate: 1000,
  segments: [w('um', 0.05, 0.4, true), w('hello', 1.0, 1.5)] })
await plan({ id: 'plan/last-word-to-end', source: 'synthetic', description: 'Last word: the silence after it runs to the media duration.', duration: 3, sampleRate: 1000,
  segments: [w('hello', 0.5, 1.0), w('bye', 2.8, 2.95, true)] })
await plan({ id: 'plan/pause-both-neighbours-kept', source: 'synthetic', description: 'A tightened pause keeps 0.15 s after the word before and 0.15 s before the word after.', duration: 5, sampleRate: 1000,
  segments: [w('so', 0.5, 1.0), p('pause-after-so', 1.0, 2.5), w('right', 2.5, 3.0)] })
await plan({ id: 'plan/pause-word-before-cut', source: 'synthetic', description: 'If the word before the pause is cut, the pause cut starts at the pause start and merges with the word cut.', duration: 5, sampleRate: 1000,
  segments: [w('so', 0.5, 1.0), w('um', 1.2, 1.5, true), p('pause-after-um', 1.5, 3.0), w('right', 3.0, 3.5)] })
await plan({ id: 'plan/pause-word-after-cut', source: 'synthetic', description: 'If the word after the pause is cut, no breath is kept on that side.', duration: 5, sampleRate: 1000,
  segments: [w('so', 0.5, 1.0), p('pause-after-so', 1.0, 2.2), w('uh', 2.2, 2.5, true), w('right', 2.9, 3.4)] })
await plan({ id: 'plan/pause-too-short-to-cut', source: 'synthetic', description: 'A pause shorter than the two breaths (0.3 s) produces an empty cut, which is dropped.', duration: 3, sampleRate: 1000,
  segments: [w('a', 0.5, 1.0), p('pause-after-a', 1.0, 1.25), w('b', 1.25, 1.6)] })
await plan({ id: 'plan/pause-not-cut-ignored', source: 'synthetic', description: 'A pause that is not cut never affects the plan.', duration: 4, sampleRate: 1000,
  segments: [w('a', 0.5, 1.0), p('pause-after-a', 1.0, 2.5, false), w('b', 2.5, 3.0)] })
await plan({ id: 'plan/overlapping-fillers-and-pause', source: `${T}:43`, description: 'Overlapping fillers and an adjacent pause cut remove each source sample once.', duration: 10, sampleRate: 1000,
  segments: [w('um', 1, 2, true), w('uh', 1.5, 2.5, true), p('pause-after-uh', 2.5, 4), w('hello', 4, 4.5)] })
await plan({ id: 'plan/invalid-and-out-of-bounds', source: `${T}:52`, description: 'Invalid (NaN, backwards) segments are ignored; out-of-range cuts clamp to [0, duration].', duration: 10, sampleRate: 1000,
  segments: [w('early', -3, 0.1, true), w('late', 9.9, 20, true), w('bad', 'NaN', 5, true), w('backwards', 7, 6, true), w('kept', 0, 0.2), w('invalid-active', 'NaN', 1)] })
await plan({ id: 'plan/kept-word-overlapping-cut', source: `${T}:61`, description: 'Both caption boundaries map independently when a kept word overlaps a cut.', duration: 5, sampleRate: 1000,
  segments: [w('kept', 1, 3), w('cut', 2, 2.5, true)] })
await plan({ id: 'plan/pause-breath-and-filler', source: `${T}:137`, description: 'A shortened pause keeps a natural breath; a removed word leaves none of itself behind.', duration: 6, sampleRate: 1000,
  segments: [w('so', 1, 1.4), p('pause-after-so', 1.4, 3.4), w('right', 3.4, 3.9), w('um', 4.2, 4.5, true), w('then', 4.8, 5.2)] })
await plan({ id: 'plan/inverse-scrub', source: `${T}:108`, description: 'Scrub positions use the inverse of the same merged cut plan.', duration: 5, sampleRate: 1000,
  segments: [w('first', 1, 2, true), w('second', 3, 4, true)], sourceProbes: [0.5, 1, 1.75, 2, 2.5] })
await plan({ id: 'plan/repeated-edit-from-source', source: `${T}:93`, description: 'Every edit derives from the original timeline: cutting hello+um leaves world at 0.6-1.6.', duration: 5, sampleRate: 1000,
  segments: [w('hello', 0.2, 1, true), w('um', 1, 1.4, true), w('world', 2, 3)] })
await plan({ id: 'plan/complete-removal', source: `${T}:115`, description: 'Removing everything yields no kept media and no captions (exporters must refuse).', duration: 1, sampleRate: 1000,
  segments: [w('all', -1, 9, true)] })
await plan({ id: 'plan/clip-head-tail', source: `${A}:147`, description: 'A clip keeps only its own range, including the gaps between its words.', duration: 4, sampleRate: 48000,
  segments: [w('before', 0.2, 0.6, true), w('clip', 1.0, 1.4), w('words', 1.7, 2.1), w('after', 2.6, 3.0, true), r('clip-head', 0, 0.88), r('clip-tail', 2.35, 3603)] })
await plan({ id: 'plan/clip-long-take-with-filler', source: `${A}:184`, description: 'A clip from a long take with a filler cut inside it.', duration: 20, sampleRate: 48000,
  segments: [r('clip-head', 0, 8), w('one', 8.2, 9), w('um', 9.4, 9.9, true), w('two', 10.2, 11.6), r('clip-tail', 12, 3612)] })
await plan({ id: 'plan/nested-word', source: 'synthetic', description: 'A word inside an earlier word is cut exactly (no reach); the outer caption is shortened.', duration: 3, sampleRate: 1000,
  segments: [w('outer', 1.0, 2.0), w('inner', 1.2, 1.4, true), w('next', 2.5, 2.8)] })
await plan({ id: 'plan/overlapping-next-word', source: 'synthetic', description: 'When the next word starts before this one ends, reach after is 0.', duration: 3, sampleRate: 1000,
  segments: [w('a', 0.5, 0.9), w('b', 1.0, 1.5, true), w('c', 1.4, 1.9)] })
await plan({ id: 'plan/stable-sort-tie-a', source: 'synthetic', description: 'Equal start times keep input order (stable sort). Here the kept word comes first, so b has no reach before.', duration: 3, sampleRate: 1000,
  segments: [w('a', 1.0, 1.2), w('b', 1.0, 1.5, true), w('c', 2.0, 2.4)] })
await plan({ id: 'plan/stable-sort-tie-b', source: 'synthetic', description: 'Same words, reversed input order: b now sorts first and takes 0.1 s before itself.', duration: 3, sampleRate: 1000,
  segments: [w('b', 1.0, 1.5, true), w('a', 1.0, 1.2), w('c', 2.0, 2.4)] })
await plan({ id: 'plan/rounding-half-up', source: 'synthetic', description: 'Sample rounding is JS Math.round (ties toward +infinity), not banker\'s rounding: 62.5 -> 63, 1062.5 -> 1063.', duration: 2, sampleRate: 1000,
  segments: [w('x', 0.5, 0.6), r('clip-a', 0.0625, 0.25), r('clip-b', 1.0, 1.0625)], sourceProbes: [0.0005, 0.0015] })
await plan({ id: 'plan/rounding-unit-rate', source: 'synthetic', description: 'Rounding edge cases at sampleRate 1: 0.49999999999999994 rounds to 0 (floor(x+0.5) is wrong), 2.5 -> 3.', duration: 10, sampleRate: 1,
  segments: [w('x', 1, 2)], mapProbes: [0.49999999999999994, 2.5, 3.5], sourceProbes: [0.49999999999999994, 2.5, 3.5] })
await plan({ id: 'plan/zero-duration', source: 'synthetic', description: 'Zero-length media: no samples, everything maps to 0.', duration: 0, sampleRate: 48000,
  segments: [w('a', 0, 0.5), w('b', 0.6, 0.9, true)] })
{
  const segs = []
  for (let i = 0; i < 6; i++) { segs.push(w(`filler-${i}`, i * 0.2 + 0.02001, i * 0.2 + 0.09003, true)); segs.push(w(`speech-${i}`, i * 0.2 + 0.1, i * 0.2 + 0.18)) }
  await plan({ id: 'plan/many-fractional-cuts-44100', source: `${T}:66 (first 6 of 35 pairs)`, description: 'Fractional cuts at 44.1 kHz: captions and samples use the same rounding.', duration: 2, sampleRate: 44100, segments: segs })
}
await plan({ id: 'plan/many-fillers-48k', source: `${A}:29`, description: '17 filler cuts on an 8 s take at 48 kHz (server test shape).', duration: 8, sampleRate: 48000,
  segments: [...Array.from({ length: 17 }, (_, i) => w(`um-${i}`, 0.41 + i * 0.39, 0.523 + i * 0.39, true, 'um')), w('last', 7.3, 7.7)] })
await plan({ id: 'plan/captions-off-pause-and-filler', source: `${A}:76`, description: 'Pause and filler cuts apply regardless of caption style.', duration: 8, sampleRate: 48000,
  segments: [w('hello', 0.2, 0.7), p('pause-after-hello', 1, 2), w('um', 3, 3.3, true), w('world', 4, 4.7)] })
// VoxClip additions
await plan({ id: 'plan/kinds-not-id-prefixes', origin: 'voxclip', source: 'doc/spec/editing.md (explicit segment kinds)', duration: 6, sampleRate: 48000,
  description: 'Segment type comes from kind only. A word whose id starts with "pause-" or "clip-" is still a word (it gets word reach and a caption); a range and a pause with neutral ids behave as range and pause.',
  notes: 'VoxConvo infers type from id prefixes and its upload payload drops ids, so the server planned clip head/tail as words (research section 9.1). VoxClip never looks at ids.',
  segments: [w('pause-like-word', 0.5, 0.9, true, 'um'), w('so', 1.5, 1.9), p('gap-1', 1.9, 3.4), w('clip-like-word', 3.4, 3.8, false, 'right'), r('head', 0, 0.2), r('tail', 5.5, 3605.5)] })
await plan({ id: 'plan/non-caption-items', origin: 'voxclip', source: 'doc/spec/editing.md (word kinds)', duration: 5, sampleRate: 1000,
  description: 'Kept event and unlabeledSpeech items bound the silence like words (a cut neighbour only reaches half the gap) but never become captions.',
  segments: [w('hello', 0.5, 1.0), { ...w('laugh', 1.2, 1.6, false, '(laughs)'), wordKind: 'event' }, w('um', 1.7, 1.9, true), { ...w('mumble', 2.0, 2.3, false, '…'), wordKind: 'unlabeledSpeech' }, w('world', 3.0, 3.5)] })
await plan({ id: 'plan/pause-breath-tight', origin: 'voxclip', source: 'doc/spec/editing.md (pauseKeepSeconds)', duration: 5, sampleRate: 1000, pauseKeepSeconds: 0.05,
  description: 'The pause breath is a project parameter. With pauseKeepSeconds 0.05 the same pause as plan/pause-both-neighbours-kept keeps 0.05 s on each side.',
  segments: [w('so', 0.5, 1.0), p('pause-after-so', 1.0, 2.5), w('right', 2.5, 3.0)] })

// ---------- pause detection ----------
for (const [id, hasAudio, words, description] of [
  ['pauses/refined-0.8', true, [{ id: 'a', start: 0, end: 0.5 }, { id: 'b', start: 1.3, end: 1.6 }, { id: 'c', start: 2.39, end: 2.7 }, { id: 'd', start: 4.0, end: 4.2 }], 'With decoded audio (refined boundaries) the threshold is 0.8 s, inclusive.'],
  ['pauses/raw-1.0', false, [{ id: 'a', start: 0, end: 0.5 }, { id: 'b', start: 1.3, end: 1.6 }, { id: 'c', start: 2.6, end: 2.7 }, { id: 'd', start: 4.0, end: 4.2 }], 'Without decoded audio the threshold is 1.0 s.'],
  ['pauses/label-rounding', true, [{ id: 'a', start: 0, end: 1.0 }, { id: 'b', start: 2.25, end: 2.5 }, { id: 'c', start: 3.35, end: 3.5 }, { id: 'd', start: 4.35, end: 5 }, { id: 'e', start: 7.25, end: 7.5 }], 'Labels use JS toFixed(1): exact ties round up (1.25 -> "1.3", 2.25 -> "2.3"); printf-style %.1f gives "1.2".'],
  ['pauses/overlap-and-order', true, [{ id: 'a', start: 0, end: 1.0 }, { id: 'b', start: 0.9, end: 1.2 }, { id: 'c', start: 3.0, end: 3.4 }], 'Only consecutive words in transcript order are compared; overlaps (negative gaps) are not pauses; no leading/trailing silence pause.'],
]) add({ id, kind: 'pause-detection', origin: 'voxconvo-reimplemented', source: 'vox-web/src/components/VoiceRecorder/VoiceRecorder.tsx:784-802', description, input: { hasDecodedAudio: hasAudio, words }, expected: { pauses: vc.detectPauses(words, hasAudio ? vc.PAUSE_THRESHOLD_REFINED : vc.PAUSE_THRESHOLD_UNREFINED) } })
{
  let seed = 4242
  const rnd = () => (seed = (seed * 16807) % 2147483647) / 2147483647
  const gaps = [0.8, 0.85, 0.95, 1, 1.05, 1.15, 1.25, 1.35, 1.45, 2.25, 9.95, 10.05, 59.95, 3.35 - 2.5, 4.35 - 3.5, 123.45]
  for (let i = 0; i < 64; i++) { const a = Math.round(rnd() * 60000) / 100; const b = a + Math.round(80 + rnd() * 900) / 100; gaps.push(b - a) }
  add({ id: 'pauses/label-to-fixed', kind: 'pause-label', origin: 'voxconvo-reimplemented', source: 'vox-web/src/components/VoiceRecorder/WordChip.tsx:37 (JS Number.prototype.toFixed(1))',
    description: 'Pause chip labels for many durations, including gaps computed as differences of two decimal times. Implement toFixed1 exactly (spec section 4.4); platform formatting APIs disagree on ties.',
    input: { durations: gaps }, expected: { labels: gaps.map(vc.pauseLabel) } })
}

// ---------- filler detection ----------
const fillerInputs = ['um', 'Um', 'UMM', 'ummmm', 'uh', 'Uh,', 'uhh.', 'erm', 'Erm?', 'ermm!', 'hmm', 'Hmmm,', 'hm', 'uhm', 'er', 'ah', 'mm', 'eh', 'like', 'um...', 'um,,', '"um"', 'um-', ' um', 'um ', 'umbrella', 'hum', 'Ümm', 'um;', 'uh?']
add({ id: 'fillers/regex', kind: 'filler-detection', origin: 'voxconvo-reimplemented', source: 'vox-web/src/components/VoiceRecorder/VoiceRecorder.tsx:1054', description: 'Exact reference filler rule: /^(um+|uh+|erm+|hmm+)[,.!?]?$/i on the current (corrected) word text; already-cut words are not counted.', input: { pattern: vc.FILLER.source, flags: 'i', words: fillerInputs }, expected: { matches: fillerInputs.map(x => vc.isFillerText(x)) } })
{
  const more = ['um\n', 'um\r\n', 'UM\n', 'uM', 'hMM!', 'HmMmM.', 'ermmm?', 'Uhhh.', 'um ', 'umm…', 'u m', 'hmm?!', 'ＵＭ', 'úm', 'um​', 'erm.', 'ERRM', 'uhh,', 'mmm', 'UH!']
  add({ id: 'fillers/anchors-and-case', kind: 'filler-detection', origin: 'voxconvo-reimplemented', source: 'vox-web/src/components/VoiceRecorder/VoiceRecorder.tsx:1054',
    description: 'The same rule on inputs where regex engines differ: JS "$" (no m flag) matches only at the very end, so "um\\n" is not a filler (.NET and ICU "$" also match before a final newline); /i folds ASCII only here, so full-width or accented letters never match.',
    input: { pattern: vc.FILLER.source, flags: 'i', words: more }, expected: { matches: more.map(x => vc.isFillerText(x)) } })
}

// ---------- transcript alignment ----------
const spoken = [{ word: 'hello', start: 0, end: 0.3 }, { word: 'um', start: 0.3, end: 0.5 }, { word: 'world', start: 0.5, end: 1 }]
for (const [id, words, finalText, description] of [
  ['align/deletion-keeps-originals', spoken, 'Hello world!', 'Token count differs: keep provider word texts, never shift timings.'],
  ['align/punctuation-applied', spoken, 'Hello, um, world!', 'Same words after normalisation: take punctuation/capitalisation from the final text.'],
  ['align/replacement-keeps-originals', spoken, 'Hello brave world!', 'Different word at same count: keep originals.'],
  ['align/unicode-normalise', [{ word: 'Ära', start: 0, end: 0.4 }, { word: '100', start: 0.5, end: 0.9 }], '“ära” 100%.', 'Normalisation: locale lower-case, drop everything that is not a Unicode letter or number.'],
  ['align/drops-invalid', [{ word: 'ok', start: 0, end: 0.2 }, { word: ' ', start: 0.2, end: 0.3 }, { word: 'neg', start: -0.1, end: 0.1 }, { word: 'zero', start: 0.5, end: 0.5 }, { word: 'fine', start: 0.6, end: 0.9 }], 'ok fine', 'Blank text, negative start, or end <= start are dropped after alignment (count differs here, so originals are kept).'],
  ['align/dotted-capital-i', [{ word: 'İstanbul', start: 0, end: 0.6 }, { word: 'ŠOKOLAAD', start: 0.7, end: 1.2 }, { word: 'Õun', start: 1.3, end: 1.6 }], 'istanbul, šokolaad õun.', 'Lower-casing for matching: U+0130 must compare equal to "i" (JS gives i + U+0307, and U+0307 is stripped as a non-letter); Estonian letters keep their diacritics.'],
  ['align/whitespace-tokens', [{ word: 'one', start: 0, end: 0.3 }, { word: 'two', start: 0.4, end: 0.7 }, { word: 'three', start: 0.8, end: 1.1 }], ' One, two　three!\n', 'Final text is trimmed and split on the JS whitespace set (no-break space, em space and ideographic space included).'],
]) add({ id, kind: 'transcript-alignment', origin: 'voxconvo', source: 'vox-web/src/utils/transcriptionTiming.ts:11', description, input: { words, finalText }, expected: { words: alignTranscriptWords(words, finalText) } })

// ---------- estimated words ----------
for (const [id, text, start, end] of [['estimate/fast-speech', 'one two three four five', 0.5, 0.7], ['estimate/char-weighted', 'a bb cccc', 10, 17], ['estimate/empty', '   ', 0, 1], ['estimate/backwards', 'x y', 2, 1]]) {
  add({ id, kind: 'estimated-words', origin: 'voxconvo', source: 'vox-web/src/utils/transcriptionTiming.ts:20', description: 'Fallback when a provider returns no word times: split the segment by character count (UTF-16 length), conf 0.', input: { text, start, end }, expected: { words: estimateTranscriptWords(text, start, end) } })
}
add({ id: 'estimate/utf16-length', kind: 'estimated-words', origin: 'voxconvo', source: 'vox-web/src/utils/transcriptionTiming.ts:20',
  description: 'Lengths are UTF-16 code units: the emoji counts 2, "õun" (NFC) counts 3. Counting grapheme clusters or scalars gives different times.',
  input: { text: 'ok \u{1F600} õun', start: 0, end: 7 }, expected: { words: estimateTranscriptWords('ok \u{1F600} õun', 0, 7) } })

// ---------- clip range ----------
{
  const cw = [{ word: 'zero', start: 0.05, end: 0.4 }, { word: 'one', start: 1.0, end: 1.4 }, { word: 'two', start: 1.5, end: 1.9 }, { word: 'three', start: 3.0, end: 3.5 }, { word: 'four', start: 3.52, end: 3.9 }]
  const ranges = [[0, 0], [1, 2], [1, 3], [3, 4], [2, 2]]
  add({ id: 'clip-range/lead-and-tail', kind: 'clip-range', origin: 'voxconvo', source: 'vox-web/src/utils/clips.ts:32', description: 'Clip source range: up to 0.12 s before the first word and 0.25 s after the last, never more than half the gap to a neighbour; start clamped at 0, end not clamped.',
    input: { words: cw, ranges }, expected: { ranges: ranges.map(([a, b]) => ({ startWord: a, endWord: b, ...clipTimes(cw, a, b) })) } })
  const ow = [{ word: 'a', start: 0, end: 0.5 }, { word: 'b', start: 0.4, end: 1.0 }, { word: 'c', start: 1.0, end: 1.5 }, { word: 'd', start: 2.0, end: 2.6 }]
  const oranges = [[0, 0], [1, 1], [2, 2], [3, 3], [1, 2], [0, 3]]
  add({ id: 'clip-range/overlaps-and-edges', kind: 'clip-range', origin: 'voxconvo', source: 'vox-web/src/utils/clips.ts:32', description: 'Overlapping or touching neighbours give zero padding on that side; a clip at time 0 starts at 0; the last word always gets the full 0.25 s.',
    input: { words: ow, ranges: oranges }, expected: { ranges: oranges.map(([a, b]) => ({ startWord: a, endWord: b, ...clipTimes(ow, a, b) })) } })
}

// ---------- edit sessions ----------
const take = [
  { id: 'w0', text: 'So', start: 0.3, end: 0.6 },
  { id: 'w1', text: 'um,', start: 0.7, end: 1.0 },
  { id: 'w2', text: 'today', start: 1.1, end: 1.5 },
  { id: 'w3', text: 'we', start: 2.6, end: 2.75 },
  { id: 'w4', text: 'ship', start: 2.8, end: 3.1 },
  { id: 'w5', text: 'uh', start: 3.2, end: 3.4 },
  { id: 'w6', text: 'the', start: 3.5, end: 3.6 },
  { id: 'w7', text: 'clipper.', start: 3.65, end: 4.2 },
  { id: 'w8', text: 'Thanks', start: 5.5, end: 5.9 }
]
const sessionInput = ops => ({ durationSeconds: 7, sampleRate: 1000, hasDecodedAudio: true, words: take.map(x => ({ ...x })), ops })
{
  const ops = [{ op: 'cutFillers' }, { op: 'tightenPauses' }, { op: 'toggle', id: 'pause-after-w7' }, { op: 'correct', id: 'w4', text: ' shipped ' }, { op: 'toggle', id: 'w6' }, { op: 'restoreCuts' }]
  const steps = vc.voxclipSession(sessionInput(ops))
  assert(isDeepStrictEqual(steps, vc.voxconvoSession(sessionInput(ops))), 'without a clip, VoxClip and VoxConvo sessions must agree')
  add({ id: 'session/fillers-pauses-restore', kind: 'edit-session', origin: 'voxconvo-reimplemented', source: 'vox-web/src/components/VoiceRecorder/VoiceRecorder.tsx:1027-1088 (re-implemented)', description: 'Cut fillers, tighten pauses, restore one pause, correct a word, then Restore cuts: corrections survive, cuts do not.',
    input: sessionInput(ops), expected: { steps } })
}
{
  const ops = [{ op: 'toggle', id: 'w0' }, { op: 'previewClip', clip: [2, 7] }, { op: 'toggle', id: 'w5' }, { op: 'restoreCuts' }, { op: 'correct', id: 'w2', text: 'Today' }, { op: 'previewClip', clip: null }]
  const steps = vc.voxclipSession(sessionInput(ops))
  const voxconvoSteps = vc.voxconvoSession(sessionInput(ops))
  steps.slice(0, -1).forEach((s, i) => assert(isDeepStrictEqual([s.durationSeconds, s.captions], [voxconvoSteps[i].durationSeconds, voxconvoSteps[i].captions]), 'clip plans must match VoxConvo until the clip is left'))
  add({ id: 'session/clip-preview', kind: 'edit-session', origin: 'voxclip', source: 'doc/spec/editing.md (clip range layer); VoxConvo behaviour: VoiceRecorder.tsx:610-627,1077-1084',
    description: 'Previewing a clip adds head/tail ranges and treats words outside it as cut when planning, without touching the stored cut set. Counts and Restore cuts are scoped to the clip. Leaving the clip keeps every edit made during the preview (here the correction "Today").',
    notes: 'Deliberately changed from the VoxConvo expectation, which is kept under informative.voxconvoSteps. VoxConvo rewrites cut flags while a clip is previewed and restores a snapshot when it ends, so its cutWords include the outside words, its counts cover the whole take, and its final step loses the correction. Plans (durationSeconds, captions) are identical to VoxConvo until the clip is left.',
    input: sessionInput(ops), expected: { steps }, informative: { voxconvoSteps } })
}
{
  const ops = [
    { op: 'tightenPauses' },
    { op: 'previewClip', clip: [2, 7] },
    { op: 'cutFillers' },
    { op: 'correct', id: 'w4', text: 'shipped' },
    { op: 'cutSelection', ids: ['w6', 'w7'] },
    { op: 'cutSelection', ids: ['w6', 'w7'] },
    { op: 'cutSelection', ids: ['w5', 'w6'] },
    { op: 'previewClip', clip: [3, 7] },
    { op: 'restoreCuts' },
    { op: 'previewClip', clip: null },
    { op: 'correct', id: 'w4', text: 'ship' },
    { op: 'restoreCuts' }
  ]
  add({ id: 'session/clip-range-layer', kind: 'edit-session', origin: 'voxclip', source: 'doc/spec/editing.md (session operations, clip scope)',
    description: 'Range-layer semantics end to end: bulk operations act on the clip scope only, a selection toggles as a group, nudging the clip keeps edits, a pause cut outside the clip still shortens its edge, and correcting a word back to its original text removes the correction.',
    input: sessionInput(ops), expected: { steps: vc.voxclipSession(sessionInput(ops)) } })
}

// ---------- word boundaries (synthetic audio) ----------
for (const [id, seconds, sections, words, description] of [
  ['boundaries/soft-start-fading-end', 4, [[1.0, 1.2, 'hiss'], [1.2, 1.6, 'vowel'], [1.6, 1.75, 'hiss'], [2.5, 2.9, 'vowel']], [['so', 1.2, 1.6], ['then', 2.5, 2.9]], 'A soft start and fading end move out to where the sound is.'],
  ['boundaries/half-gap-limit', 4, [[1.0, 1.4, 'vowel'], [1.5, 1.8, 'hiss'], [1.8, 2.2, 'vowel']], [['a', 1.0, 1.4], ['b', 1.8, 2.2]], 'A word may only claim its half of the gap.'],
  ['boundaries/max-lead', 4, [[0.5, 1.5, 'hiss'], [1.5, 1.9, 'vowel']], [['c', 1.5, 1.9]], 'A start moves at most 0.35 s.'],
  ['boundaries/silence-unchanged', 3, [[0.5, 0.9, 'vowel'], [1.5, 1.9, 'vowel']], [['one', 0.5, 0.9], ['two', 1.5, 1.9]], 'Words already at their sound edges keep their timestamps.'],
  ['boundaries/all-silent', 3, [], [['one', 0.5, 0.9], ['two', 1.5, 1.9]], 'No speech above the room level: unchanged.'],
  ['boundaries/too-short', 0, [], [['one', 0.5, 0.9], ['two', 1.5, 1.9]], 'Fewer than 10 frames of audio: unchanged.'],
  ['boundaries/valley-join', 3, [[1.0, 1.43, 'vowel'], [1.46, 1.9, 'vowel']], [['in', 1.0, 1.4], ['there', 1.4, 1.9]], 'Touching words share an edge at the quietest frame between them.'],
  ['boundaries/no-valley', 3, [[1.0, 1.9, 'vowel']], [['in', 1.0, 1.4], ['there', 1.4, 1.9]], 'Inside one continuous sound the shared edge stays.'],
]) {
  const audio = makeTake(seconds, sections)
  const input = words.map(([word, start, end]) => ({ id: word, word, start, end }))
  add({ id, kind: 'word-boundaries', origin: 'voxconvo', source: 'vox-web/test/word-boundaries.test.mjs', description,
    input: { audio: takeInput(seconds, sections), words: input },
    expected: { words: refineWordBoundaries(input, audio).map(x => ({ id: x.id, start: x.start, end: x.end })), tolerance: 1e-6 } })
}

// ---------- VoxClip import post-processing ----------
for (const [id, timingSource, seconds, sections, words, description] of [
  ['tighten/leading-absorbed', 'runGrouped', 5, [[0.4, 0.8, 'vowel'], [1.3, 1.6, 'vowel'], [2.0, 2.4, 'vowel'], [3.6, 4.2, 'vowel']], [['so', 0.3, 0.8], ['today', 0.8, 2.4], ['ship', 2.4, 4.2]],
    'Apple-style gapless ranges absorb the silence before a word. The word keeps its last sound island (an untranscribed sound at 1.3-1.6 is left in the gap) and leading silence is trimmed.'],
  ['tighten/trailing-absorbed', 'dtw', 5, [[0.4, 0.8, 'vowel'], [1.3, 1.6, 'vowel'], [2.0, 2.4, 'vowel']], [['so', 0.4, 2.0], ['today', 2.0, 2.9]],
    'Whisper-style ranges end at the next word\'s start, absorbing the silence after a word. The word keeps its first sound island and trailing silence is trimmed.'],
  ['tighten/short-sound-floor', 'runGrouped', 3, [[1.5, 1.52, 'vowel']], [['blip', 1.0, 2.0]],
    'A range that contains only a very short sound keeps at least MIN_WORD (0.04 s).'],
  ['tighten/small-edges-kept', 'runGrouped', 3, [[1.04, 1.5, 'vowel'], [1.56, 1.95, 'vowel']], [['word', 1.0, 2.0]],
    'Fewer than 7 silent frames at an edge, and an inner dip shorter than 15 frames, change nothing.'],
]) {
  const audio = makeTake(seconds, sections)
  const input = words.map(([wid, start, end]) => ({ id: wid, start, end }))
  add({ id, kind: 'word-tightening', origin: 'voxclip', source: 'doc/spec/editing.md (tightenIntoSound)', description,
    input: { audio: takeInput(seconds, sections), timing: timingSource, words: input },
    expected: { words: vc.tightenIntoSound(input, audio, timingSource).map(x => ({ id: x.id, start: x.start, end: x.end })), tolerance: 1e-6 } })
}
for (const [id, seconds, sections, words, description] of [
  ['gaps/dropped-filler', 4, [[0.5, 0.9, 'vowel'], [1.3, 1.6, 'vowel'], [2.2, 2.8, 'vowel']], [['so', 0.5, 0.9], ['today', 2.2, 2.8]],
    'A voiced sound in a gap between words (a filler the engine dropped) becomes an unlabeledSpeech item covering the sound\'s frames.'],
  ['gaps/breath-and-blip-ignored', 4, [[0.1, 0.3, 'vowel'], [0.5, 0.9, 'vowel'], [1.3, 1.6, 'hiss'], [1.9, 1.95, 'vowel'], [2.2, 2.8, 'vowel'], [3.5, 3.8, 'vowel']], [['so', 0.5, 0.9], ['today', 2.2, 2.8]],
    'Leading and trailing gaps are searched too. A hiss (breath) is audible but below the peak factor, and a 5-frame blip is shorter than 10 frames, so neither is reported.'],
]) {
  const audio = makeTake(seconds, sections)
  const input = words.map(([wid, start, end]) => ({ id: wid, start, end }))
  add({ id, kind: 'unlabeled-speech', origin: 'voxclip', source: 'doc/spec/editing.md (findUnlabeledSpeech)', description,
    input: { audio: takeInput(seconds, sections), words: input },
    expected: { items: vc.findUnlabeledSpeech(input, audio), tolerance: 1e-6 } })
}
{
  const raw = [
    { text: ' ¿', start: 0.1, end: 0.1 },
    { text: 'Qué', start: 0.2, end: 0.5, conf: 0.93 },
    { text: '?', start: 0.5, end: 0.5 },
    { text: '(laughs)', start: 0.6, end: 1.1, kind: 'event' },
    { text: ',', start: 1.1, end: 1.1 },
    { text: 'café', start: 1.2, end: 1.6, conf: 1.2 },
    { text: '   ', start: 1.6, end: 1.7 },
    { text: 'bad', start: 2.0, end: 1.9 },
    { text: 'neg', start: -0.2, end: 0.1 },
    { text: 'late', start: 3.0, end: 3.4, speaker: 'speaker_1' },
    { text: 'early', start: 2.5, end: 2.9, conf: 0.5 },
    { text: 'tie', start: 2.5, end: 2.6 },
    { text: '“', start: 3.5, end: 3.5 },
    { text: 'quoted”.', start: 3.6, end: 4.0 },
    { text: 'nan', start: 'NaN', end: 4.5 },
    { text: '»', start: 4.6, end: 4.6 }
  ]
  add({ id: 'ingest/clean-words', kind: 'word-cleanup', origin: 'voxclip', source: 'doc/spec/editing.md (cleanWords)',
    description: 'Engine words to clean items: NFC, JS-whitespace trim, opening punctuation joins the next word, other punctuation-only tokens join the previous item only if it is a word, invalid times are dropped, conf outside [0,1] becomes null, and the result is stably sorted by start.',
    input: { rawWords: raw }, expected: { words: vc.cleanWords(raw.map(x => ({ ...x, start: fromJson(x.start), end: fromJson(x.end) }))) } })
}
{
  // NFC is exact on both Cores (editing §4.8): U+FFFE stays and the runs around it compose on their own, a precomposed
  // LV syllable takes a trailing jamo, and U+11A7 and U+11C3, which are no trailing consonants, compose with nothing.
  const cp = (...points) => String.fromCodePoint(...points)
  const raw = [
    { text: cp(0x65, 0x301, 0xFFFE, 0x65, 0x301), start: 0.1, end: 0.4 },
    { text: cp(0xFFFE), start: 0.5, end: 0.6 },
    { text: cp(0xAC00, 0x11A8), start: 0.7, end: 1.0 },
    { text: cp(0x1100, 0x1161, 0x11A8), start: 1.1, end: 1.4 },
    { text: cp(0x1100, 0x1161, 0x11A7), start: 1.5, end: 1.8 },
    { text: cp(0xAC00, 0x11C3), start: 1.9, end: 2.2 },
    { text: cp(0x2C), start: 2.2, end: 2.2 },
    { text: cp(0x1100, 0x1176), start: 2.3, end: 2.4 },
    { text: cp(0x1113, 0x1161), start: 2.5, end: 2.6 },
    { text: cp(0x1113, 0x1176, 0x11A8), start: 2.7, end: 2.8 }
  ]
  const words = vc.cleanWords(raw)
  const stated = [[0xE9, 0xFFFE, 0xE9], [0xFFFE], [0xAC01], [0xAC01], [0xAC00, 0x11A7], [0xAC00, 0x11C3, 0x2C], [0x1100, 0x1176], [0x1113, 0x1161], [0x1113, 0x1176, 0x11A8]]
  assert(isDeepStrictEqual(words.map(word => [...word.text].map(scalar => scalar.codePointAt(0))), stated), 'clean-words-unicode NFC')
  add({ id: 'ingest/clean-words-unicode', kind: 'word-cleanup', origin: 'voxclip', source: 'doc/spec/editing.md §4.8 (cleanWords)',
    description: 'NFC keeps U+FFFE and composes the runs around it on their own; a precomposed LV syllable and a trailing jamo compose to one syllable, as the decomposed L, V and T do; U+11A7 and U+11C3 are no trailing consonants, so they stay after the syllable; a comma joins the word before it.',
    input: { rawWords: raw }, expected: { words } })
}
{
  const sections = [[0.4, 0.8, 'vowel'], [1.3, 1.6, 'vowel'], [2.0, 2.4, 'vowel'], [2.45, 2.7, 'vowel'], [3.6, 4.2, 'vowel']]
  const rawWords = [
    { text: 'So', start: 0.3, end: 0.8, conf: 0.9 }, { text: ',', start: 0.8, end: 0.8 },
    { text: 'today', start: 0.8, end: 2.4, conf: 0.8 }, { text: 'we', start: 2.4, end: 2.7, conf: 0.95 },
    { text: 'ship', start: 2.7, end: 4.2, conf: 0.7 }, { text: '.', start: 4.2, end: 4.2 }
  ]
  add({ id: 'pipeline/gapless-non-verbatim', kind: 'import-pipeline', origin: 'voxclip', source: 'doc/spec/editing.md (import pipeline)',
    description: 'Apple-style run-grouped words with decoded audio: clean, tighten into sound, refine, find the dropped filler, assign ids, detect pauses at 0.8 s.',
    input: { audio: takeInput(5, sections), timing: 'runGrouped', verbatim: false, rawWords },
    expected: { ...vc.importPipeline({ rawWords, audio: makeTake(5, sections), timing: 'runGrouped', verbatim: false }), tolerance: 1e-6 } })
  const scribe = [
    { text: 'Tere', start: 0.12, end: 0.48, conf: 0.99 }, { text: 'tulemast!', start: 0.52, end: 1.1, conf: 0.97 },
    { text: '(naerab)', start: 1.2, end: 2.0, kind: 'event' }, { text: 'Ee,', start: 3.4, end: 3.6, conf: 0.6 },
    { text: 'alustame.', start: 3.7, end: 4.3, conf: 0.98 }
  ]
  add({ id: 'pipeline/native-verbatim-no-audio', kind: 'import-pipeline', origin: 'voxclip', source: 'doc/spec/editing.md (import pipeline)',
    description: 'ElevenLabs-style native word times without decoded audio: no tightening, refinement or gap search; the event stays an item; pauses use the 1.0 s threshold.',
    input: { audio: null, timing: 'native', verbatim: true, rawWords: scribe },
    expected: { ...vc.importPipeline({ rawWords: scribe, audio: null, timing: 'native', verbatim: true }), tolerance: 1e-6 } })
}

// ---------- join fades (audioEditor.ts) ----------
async function fades({ id, description, duration, sampleRate, segments, sampleProbes = [], includeJoins = false,
  origin = 'voxconvo', source = 'vox-web/src/utils/audioEditor.ts:19-29 (run on a constant 1.0 buffer)' }) {
  const refSegs = vc.toReferenceSegments(segments)
  const built = buildMediaEditPlan(refSegs, duration, sampleRate)
  const total = built.totalSamples
  assert(total === duration * sampleRate && built.outputSamples > 0, id + ' needs integer samples and kept media')
  const buffer = new StubAudioBuffer(1, total, sampleRate)
  buffer.channels[0].fill(1)
  const out = (await audioEditor.removeWordSegments(buffer, refSegs)).buffer.getChannelData(0)
  const fadeLength = Math.round(0.005 * sampleRate)
  let offset = 0
  const parts = built.kept.map(k => {
    const length = k.endSample - k.startSample
    const fade = Math.min(fadeLength, Math.floor(length / 2))
    const part = { outputStart: offset, length, fadeIn: k.startSample > 0 ? fade : 0, fadeOut: k.endSample < total ? fade : 0 }
    offset += length
    return part
  })
  const specGain = s => {
    const part = parts.find(q => s >= q.outputStart && s < q.outputStart + q.length)
    const i = s - part.outputStart, j = part.length - 1 - i
    let g = 1
    if (i < part.fadeIn) g *= i / part.fadeIn
    if (j < part.fadeOut) g *= j / part.fadeOut
    return Math.fround(g)
  }
  for (let s = 0; s < out.length; s++) assert(specGain(s) === out[s], `${id}: fade gain at ${s}`)
  const nonUnity = []
  for (let s = 0; s < out.length; s++) if (out[s] !== 1) nonUnity.push(s)
  let probe = nonUnity
  if (nonUnity.length > 64) {
    const picks = new Set()
    for (const q of parts) {
      if (q.fadeIn) for (const i of [0, 1, q.fadeIn >> 1, q.fadeIn - 1, q.fadeIn]) picks.add(q.outputStart + i)
      if (q.fadeOut) for (const j of [0, 1, q.fadeOut >> 1, q.fadeOut - 1, q.fadeOut]) picks.add(q.outputStart + q.length - 1 - j)
    }
    probe = [...picks].sort((a, b) => a - b)
  }
  probe = uniq([...probe, ...sampleProbes]).sort((a, b) => a - b)
  const joins = []
  for (let index = 0; index < parts.length; index++) {
    const part = parts[index]
    if (part.outputStart > 0 || part.fadeIn > 0) joins.push([part.outputStart, parts[index - 1]?.fadeOut ?? 0, part.fadeIn])
  }
  const last = parts.at(-1)
  if (last?.fadeOut > 0) joins.push([built.outputSamples, last.fadeOut, 0])
  add({ id, kind: 'join-fades', origin, source, description,
    input: { durationSeconds: duration, sampleRate, segments },
    expected: { kept: built.kept.map(k => [k.startSample, k.endSample]), outputSamples: built.outputSamples, parts, ...(includeJoins ? { joins } : {}), gains: probe.map(s => [s, out[s]]), tolerance: 1e-7 } })
}
await fades({ id: 'fades/one-cut-1k', duration: 3, sampleRate: 1000, description: 'One cut: the part before it fades out, the part after it fades in, and the file start and end are never faded. 5 samples at 1 kHz.',
  segments: [w('a', 0.5, 1.0), w('b', 1.2, 1.5, true), w('c', 2.0, 2.5)] })
await fades({ id: 'fades/short-parts-1k', duration: 2, sampleRate: 1000, description: 'Parts shorter than two fades get floor(length/2) samples per side; a 1-sample part gets none.',
  segments: [w('x', 1.2, 1.5), r('r1', 0.1, 0.5), r('r2', 0.503, 0.8), r('r3', 0.801, 1.0)] })
await fades({ id: 'fades/clip-edges-48k', duration: 4, sampleRate: 48000, description: 'A clip export fades in at its first sample and out at its last, because its kept parts start after 0 and end before the source end. 240 samples at 48 kHz.',
  segments: [w('before', 0.2, 0.6, true), w('clip', 1.0, 1.4), w('um', 1.5, 1.6, true), w('words', 1.7, 2.1), w('after', 2.6, 3.0, true), r('clip-head', 0, 0.88), r('clip-tail', 2.35, 3603)] })
await fades({ id: 'fades/no-cuts', duration: 1, sampleRate: 1000, description: 'No cuts: one part covering the whole file, no fades.', segments: [w('a', 0.2, 0.8)] })
await fades({ id: 'fades/one-sample-zero-fade', duration: 0.003, sampleRate: 1000, description: 'Exactly one kept sample between cut clip edges: both fade lengths are zero, no edge joins are emitted, and gain remains one (editing 2.7).',
  segments: [r('clip-head', 0, 0.001), r('clip-tail', 0.002, 0.003)], sampleProbes: [0], includeJoins: true,
  origin: 'voxclip', source: 'doc/spec/editing.md section 2.7 (derived joins and zero-length fades)' })

// ---------- text primitives ----------
{
  const strings = [' a ', ' a ', ' a　', '﻿a', 'a\u0085', 'a᠎', 'a​', '\t\n\u000b\f\ra\r\n', ' a ', 'one  two three four five', ' x y z', '', '   ', 'no-change']
  add({ id: 'text/js-whitespace', kind: 'text-whitespace', origin: 'voxconvo', source: 'JS String.prototype.trim and split(/\\s+/) as used by transcriptionTiming.ts and WordChip.tsx',
    description: 'The whitespace set for trim and token splitting is JavaScript\'s: U+0085 (NEL), U+180E and U+200B are not whitespace; U+FEFF is. Platform trim functions disagree, so implement the set explicitly.',
    input: { strings }, expected: { trim: strings.map(vc.jsTrim), split: strings.map(vc.splitWords) } })
}

// ---------- caption text transform (server burner) ----------
{
  const capIn = ['Hello,', "don't", '100%', '03:15', '"Quote"', 'Wait...', '—', 'naïve', 'straße', '¿Qué?']
  add({ id: 'caption-text/punctuation-uppercase', kind: 'caption-text', origin: 'voxconvo-reimplemented', source: 'vox-api/src/services/videoSubtitleService.ts:193-207', description: 'Server caption transform: removePunctuation strips [.,!?;:\'"] then trims; uppercase uses JS toUpperCase (full Unicode, ß -> SS). Words that become empty are dropped from captions.',
    notes: 'Informative. Documents the VoxConvo burner and the ß trap. VoxClip\'s caption text transform is owned by the captions spec; editing test suites skip this kind.',
    input: { words: capIn },
    expected: {
      removePunctuation: capIn.map(x => x.replace(/[.,!?;:'"]/g, '').trim()),
      uppercase: capIn.map(x => x.toUpperCase()),
      both: capIn.map(x => x.replace(/[.,!?;:'"]/g, '').trim().toUpperCase())
    } })
}

// ---------- source media hash (spec 10.3) ----------
{
  const MiB = 1048576
  const contentKey = size => {
    const bytes = Buffer.alloc(size)
    for (let i = 0; i < size; i++) bytes[i] = (i * 31 + 7) % 251
    const h = createHash('sha256').update(Buffer.from(`voxclip-source-v1\n${size}\n`, 'utf8'))
    if (size < 2 * MiB) h.update(bytes)
    else h.update(bytes.subarray(0, MiB)).update(bytes.subarray(size - MiB))
    return h.digest('hex')
  }
  const sizes = [0, 1, 1000000, 2 * MiB - 1, 2 * MiB, 3000000]
  add({ id: 'media/content-key', kind: 'content-key', origin: 'voxclip', source: 'doc/spec/editing.md (contentKey); doc/architecture.md section 8.1',
    description: 'contentKey of synthetic files whose byte i is (i * 31 + 7) mod 251. Files smaller than 2 MiB are hashed whole; from 2 MiB on, only the first and last MiB are hashed.',
    input: { bytes: 'byte[i] = (i * 31 + 7) mod 251', sizes }, expected: { contentKeys: sizes.map(contentKey) } })
}

// ---------- example projects (shared/fixtures/projects) ----------
for (const name of ['interview-take', 'clip-from-long-take', 'five-questions']) {
  const rel = `shared/fixtures/projects/${name}.voxclip`
  const project = JSON.parse(readFileSync(new URL(rel, ROOT), 'utf8'))
  add({ id: `projects/${name}`, kind: 'project-plan', origin: 'voxclip', source: rel,
    description: `Load ${rel}, rebuild the edit state, and plan the full take and every stored clip.`,
    input: { projectPath: rel }, expected: await vc.projectPlans(project, timelineWith) })
}

// ---------- cut edges (spec §5.10) ----------
// Touching words w1 0.30-0.80, w2 0.80-1.30 and w3 1.30-1.90; speech at 0.5 from frame 30 to 189 over a 2^-9 floor, so
// S = 0.5, T = 0.04 and Q0 = 0.175. The clock runs at 48 kHz, the envelope at 16 kHz (10 ms frames), and w2 is cut.
const QUIET = 0.0625, FLOOR = 2 ** -9
const edgeWords = (w3Start = 1.30) => [{ id: 'w1', start: 0.30, end: 0.80 }, { id: 'w2', start: 0.80, end: 1.30 }, { id: 'w3', start: w3Start, end: 1.90 }]
const speechRun = [30, 189, 0.5]
const dips = (...frames) => frames.map(([from, to, level = QUIET]) => [from, to, level])
const SEAT_SOURCE = 'doc/spec/editing.md §5.10 (CutEdges.seat, normalize, the planner override)'
const edgePlan = (words, cut, edges, duration, sampleRate, mod) => {
  const built = mod.buildMediaEditPlan(vc.toReferenceSegments(ce.segments(words, cut, edges)), duration, sampleRate)
  return built.cuts.map(c => [c.startSample, c.endSample])
}
const edgeTimeline = await timelineWith({ cutEdges: true })
const cutPlanTools = { buildMediaEditPlan: edgeTimeline.buildMediaEditPlan, clipTimes, toReferenceSegments: vc.toReferenceSegments, stableByStart: vc.stableByStart }
// `mode: 'fix'` seats as Fix cut edges and the offer do, with nothing being cut; otherwise as the commit that changed
// `changedWordIds` (by default the cut words, just cut).
function cutEdges({ id, description, words = edgeWords(), cut = ['w2'], runs, sampleRate = 48000, freeze, existing, mode, changedWordIds }) {
  const envelope = levelsInput(300, FLOOR, [speechRun, ...runs])
  const cutSet = new Set(cut)
  const changed = new Set(mode === 'fix' ? [] : changedWordIds ?? cut)
  const seated = ce.seat({ words, cut: cutSet, envelope: makeLevels(envelope), sampleRate, freeze, existing: existing ?? {}, changed })
  const edges = ce.normalize(words, cutSet, { ...(existing ?? {}), ...seated.edges }, { freeze, changed, sampleRate })
  add({ id, kind: 'cut-edges', origin: 'voxclip', source: SEAT_SOURCE, description,
    input: { durationSeconds: 3, sampleRate, envelope, words, cutWordIds: cut, existing, freeze, mode, changedWordIds },
    expected: { cutEdges: edges, offerCount: Object.keys(seated.edges).length, frozen: seated.frozen, cuts: edgePlan(words, cutSet, edges, 3, sampleRate, edgeTimeline) } })
  return edges
}
const v1 = dips([79, 81], [119, 121])
{
  const seats = [
    cutEdges({ id: 'cut-edges/late-boundary-next-onset', runs: v1, description: "V1. Today the cut runs to w3's start and takes its onset; the w2|w3 edge moves back into the dip at frames 119-121. The w1|w2 edge is already quiet at fb = 80, so it keeps no key." }),
    cutEdges({ id: 'cut-edges/late-boundary-head-heard', runs: dips([69, 71], [129, 131]), description: "V2. Today w2's head is heard after w1; the w1|w2 edge moves forward into the dip at frames 69-71." }),
    cutEdges({ id: 'cut-edges/both-seams', runs: dips([69, 71], [119, 121]), description: 'V3. Both edges move into their dips.' }),
    cutEdges({ id: 'cut-edges/closure-decoy', runs: dips([79, 81], [124, 125], [137, 142, FLOOR]), description: 'V4. Nearest beats deepest: the shallow dip 5 frames away wins over a deeper stop closure 7 frames away (a deepest-in-window rule would pick 1.40).' }),
    cutEdges({ id: 'cut-edges/coarticulated', runs: dips([79, 81, 0.3], [129, 131, 0.3]), description: 'V5. Coarticulated speech: the edges sit at 0.3 > Q0, so Q = 0.15 and no frame is quiet; nothing moves.' }),
    cutEdges({ id: 'cut-edges/voice-lab-freeze', runs: v1, freeze: { voiceRanges: [[1.30, 1.90]] }, description: 'V6. A Voice Lab replace range over kept w3 overlaps the w2|w3 window, so that edge keeps today\'s padding and counts as kept beside a voice patch.' }),
  ]
  assert(isDeepStrictEqual(seats, [{ w3: 1.205 }, { w2: 0.705 }, { w2: 0.705, w3: 1.205 }, { w3: 1.25 }, {}, {}]), 'the spec table V1-V6')
  cutEdges({ id: 'cut-edges/gap-too-wide', words: edgeWords(1.55), runs: v1, description: 'A gap of 0.25 s: the 0.1 s pad already lands in the gap, so the boundary does not qualify.' })
  cutEdges({ id: 'cut-edges/one-frame-run', runs: dips([79, 81], [120, 120]), description: 'A quiet run of one frame is ignored; runs need at least 2 frames (20 ms).' })
  cutEdges({ id: 'cut-edges/contiguous-cut', cut: ['w2', 'w3'], runs: dips([69, 71], [129, 131], [184, 186]), words: [...edgeWords().slice(0, 2), { id: 'w3', start: 1.30, end: 1.80 }, { id: 'w4', start: 1.80, end: 2.30 }],
    description: 'Cutting w2 and w3 together: keys only at the outer boundaries (w2 and w4); the w2|w3 boundary is cut on both sides.' })
  cutEdges({ id: 'cut-edges/existing-pin', runs: v1, existing: { w3: 1.30 }, description: 'A stored key is never recomputed: the word-edge pin at b = 1.30 stays against an envelope that has a dip, and the offer counts nothing.' })
  cutEdges({ id: 'cut-edges/paid-scope-edge', runs: v1, freeze: { paidScopes: [['w3', 'w3']] }, description: 'Rule (b): kept w3 is inside a paid scope and cut w2 outside it, so the w2|w3 edge keeps today\'s padding.' })
  // A key counts in a scope's inputs when word i-1 or word i lies in it: only a commit that cuts or restores a word of the
  // boundary inside the scope may seat there, because that commit changes the scope's cuts anyway.
  const inside = { paidScopes: [['w2', 'w3']] }
  const seatedInside = cutEdges({ id: 'cut-edges/paid-scope-new-cut-inside', runs: v1, freeze: inside, description: 'Cutting w2 inside a paid scope over w2-w3 changes its cuts anyway, so the commit seats the w2|w3 edge.' })
  const fixInside = cutEdges({ id: 'cut-edges/paid-scope-old-cut-fix', runs: v1, freeze: inside, mode: 'fix', description: 'Fix cut edges on an old cut w2 inside a paid scope over w2-w3: nothing is being cut, so a key at w3 would change the scope\'s inputs and make its paid work stale; the edge keeps today\'s padding.' })
  const fixCutWord = cutEdges({ id: 'cut-edges/paid-scope-cut-word-fix', runs: v1, freeze: { paidScopes: [['w2', 'w2']] }, mode: 'fix', description: 'Fix cut edges where the old cut w2 is the paid scope and kept w3 lies outside it: the w2|w3 key would count in the scope, so it is frozen.' })
  const restored = cutEdges({ id: 'cut-edges/paid-scope-restore-beside', runs: v1, freeze: { paidScopes: [['w1', 'w2']] }, changedWordIds: ['w3'], description: 'Restoring w3 just outside a paid scope over w1-w2 whose last word w2 stays cut: the commit changes nothing inside the scope, so the w2|w3 edge keeps today\'s padding.' })
  assert(isDeepStrictEqual([seatedInside, fixInside, fixCutWord, restored], [{ w3: 1.205 }, {}, {}, {}]), 'paid scopes freeze what the commit does not change')
  // A restore just outside a paid scope keeps a key the scope counts only on the outside word's side of the word edge b, where
  // the scope's own edge already cuts: here the scope over w1 ends at b = 0.80 and w2, after it, has been restored.
  const after = { paidScopes: [['w1', 'w1']] }
  const heldAfter = cutEdges({ id: 'cut-edges/paid-scope-restore-after-held', runs: v1, cut: [], existing: { w2: 0.905 }, freeze: after, changedWordIds: ['w2'],
    description: "Restoring w2 just after a paid scope over w1: the w1|w2 key at 0.905 lies in w2, past the scope's own edge b = 0.80, which the scope's plan cuts w2 from anyway, so the key stays (ignored by the planner) and the work stays current." })
  const droppedAfter = cutEdges({ id: 'cut-edges/paid-scope-restore-after-dropped', runs: v1, cut: [], existing: { w2: 0.705 }, freeze: after, changedWordIds: ['w2'],
    description: "Restoring w2 just after a paid scope over w1: the w1|w2 key at 0.705 lies inside w1, before b = 0.80, so applied it ended the scope 0.095 s early; restored, the scope ends at b, which changes what it hears, so the key goes and the work is stale." })
  const pinWords = [{ id: 'w1', start: 0.30, end: 0.80 }, { id: 'w2', start: 0.80, end: 1.20 }, { id: 'w3', start: 1.21, end: 1.90 }]
  const pin = Math.round((1.20 + 1.21) / 2 * 44100) / 44100
  const heldPin = cutEdges({ id: 'cut-edges/paid-scope-restore-word-edge-pin-44k', words: pinWords, runs: v1, sampleRate: 44100, cut: [], existing: { w3: pin },
    freeze: { paidScopes: [['w3', 'w3']] }, changedWordIds: ['w2'],
    description: 'A Use word edge pin at a paid scope over w3, then w2 restored, on a 44.1 kHz clock: b = 1.205 s is the half-sample 53140.5, so the pin stores 53141/44100, a little past b. Keys are compared with b in samples, so the pin, on the same sample as the scope\'s own edge, stays.' })
  assert(isDeepStrictEqual([heldAfter, droppedAfter, heldPin], [{ w2: 0.905 }, {}, { w3: pin }]) && pin > (1.20 + 1.21) / 2, 'a scope edge holds only an outside-side key')
  const tie = cutEdges({ id: 'cut-edges/late-boundary-44k', runs: v1, sampleRate: 44100, description: 'V1 on a 44.1 kHz clock: t = 1.205 s is the half-sample 53140.5 in exact arithmetic, and jsRound in binary64 pins the stored value.' })
  assert(tie.w3 === Math.round(1.205 * 44100) / 44100, '44.1 kHz tie')
}
// Sessions: each op toggles one word's cut, then the commit seats the boundaries it changed and normalizes (§3.3, §3.4),
// with the op's `freeze` (the paid scopes held at that commit) when it has one.
function edgeSession({ id, description, runs, ops, words = edgeWords(), startVersion = 6 }) {
  const envelope = levelsInput(300, FLOOR, [speechRun, ...runs])
  const levels = makeLevels(envelope)
  let cut = new Set(), edges = {}, version = startVersion
  const step = after => ({ after, cutWords: words.filter(w => cut.has(w.id)).map(w => w.id), cutEdges: edges, schemaVersion: version, editsEqualInitial: cut.size === 0 && !Object.keys(edges).length })
  const steps = [step({ op: 'initial' })]
  for (const op of ops) {
    const next = new Set(cut)
    if (next.has(op.id)) next.delete(op.id); else next.add(op.id)
    const changed = new Set([op.id])
    const seated = ce.seat({ words, cut: next, envelope: levels, sampleRate: 48000, freeze: op.freeze, existing: edges, only: ce.changed(words, cut, next), changed })
    cut = next
    edges = ce.normalize(words, cut, { ...edges, ...seated.edges }, { freeze: op.freeze, changed, sampleRate: 48000 })
    version = ce.writtenVersion({ schemaVersion: version, edits: { cutEdges: edges }, media: {} })
    steps.push(step(op))
  }
  add({ id, kind: 'cut-edge-session', origin: 'voxclip', source: SEAT_SOURCE, description,
    input: { durationSeconds: 3, sampleRate: 48000, startVersion, envelope, words, ops }, expected: { steps } })
  return steps
}
{
  const v3 = dips([69, 71], [119, 121])
  const restore = edgeSession({ id: 'session/cut-edge-cut-restore', runs: v3, ops: [{ op: 'toggle', id: 'w2' }, { op: 'toggle', id: 'w2' }],
    description: 'V3: cutting w2 seats both edges and opens the v8 frame; restoring it drops both keys, so the edits equal the original and the file leaves v8.' })
  assert(restore[2].editsEqualInitial && restore[2].schemaVersion === 6 && restore[1].schemaVersion === 8, 'cut then restore')
  const again = edgeSession({ id: 'session/cut-edge-neighbour-restore', runs: v3, ops: [{ op: 'toggle', id: 'w2' }, { op: 'toggle', id: 'w3' }, { op: 'toggle', id: 'w3' }],
    description: 'Cut w2, then w3, then restore w3: the w2|w3 key goes while both are cut and comes back with the same value.' })
  assert(again[3].cutEdges.w3 === again[1].cutEdges.w3 && again[2].cutEdges.w3 === undefined, 'the key comes back')
  // Paid work bought after the cut, over a clip that starts at w3, counts the w3 key; restoring w2 outside it keeps the key.
  const beside = { paidScopes: [['w3', 'w3']] }
  const held = edgeSession({ id: 'session/cut-edge-restore-beside-paid-scope', runs: v3,
    ops: [{ op: 'toggle', id: 'w2' }, { op: 'toggle', id: 'w2', freeze: beside }, { op: 'toggle', id: 'w2', freeze: beside }],
    description: "Cut w2 and seat both edges; then, with paid work over w3 alone, restore w2: the w2|w3 key counts in that work's inputs and w2 lies outside it, so the key stays (ignored by the planner) and the work stays current, while the w1|w2 key goes. Cutting w2 again uses the kept key." })
  assert(isDeepStrictEqual(held[2].cutEdges, { w3: held[1].cutEdges.w3 }) && held[2].schemaVersion === 8 && isDeepStrictEqual(held[3].cutEdges, held[1].cutEdges), 'a paid scope holds its key')
  const inside = { paidScopes: [['w2', 'w3']] }
  const dropped = edgeSession({ id: 'session/cut-edge-restore-inside-paid-scope', runs: v3,
    ops: [{ op: 'toggle', id: 'w2', freeze: inside }, { op: 'toggle', id: 'w2', freeze: inside }],
    description: 'With paid work over w2-w3, cutting w2 inside it seats both edges and restoring w2 drops them: the restore changes the work\'s own cuts, so its inputs return to what they were before the cut.' })
  assert(dropped[2].editsEqualInitial && dropped[2].schemaVersion === 6, 'a restore inside a paid scope drops its keys')
  // The same restore with the w2|w3 key 0.105 s into w3, the scope's own first word: applied it opened the scope at 1.405, and
  // with w2 restored the scope opens at its own edge 1.30, so the restore changes what it hears and the key goes.
  const moved = edgeSession({ id: 'session/cut-edge-restore-moves-paid-scope-edge', runs: dips([69, 71], [139, 141]),
    ops: [{ op: 'toggle', id: 'w2' }, { op: 'toggle', id: 'w2', freeze: beside }, { op: 'toggle', id: 'w2', freeze: beside }],
    description: "Cut w2 with its w2|w3 edge seated 0.105 s into w3; then, with paid work over w3 alone, restore w2. Applied, that key opened the work at 1.405; with w2 restored the work opens at its own edge, 1.30, so the restore changes what the work hears: the key goes with the w1|w2 one and the work is stale. Cutting w2 again leaves the w2|w3 edge at today's padding (rule b)." })
  assert(isDeepStrictEqual(moved[1].cutEdges, { w2: 0.705, w3: 1.405 }) && moved[2].editsEqualInitial && moved[2].schemaVersion === 6 &&
    isDeepStrictEqual(moved[3].cutEdges, { w2: 0.705 }), 'a key inside the scope\'s own word is not held')
}
await plan({ id: 'plan/cut-edge-override', origin: 'voxclip', source: SEAT_SOURCE, duration: 3, sampleRate: 48000,
  description: "V3's stored edges replace w2's padded start and end: the cut is [0.705, 1.205) instead of [0.80, 1.30), so w1's tail and w3's onset are kept, and captions, mapTime and the preview skip follow the same cut.",
  segments: [w('w1', 0.30, 0.80), { ...w('w2', 0.80, 1.30, true), cutStart: 0.705, cutEnd: 1.205 }, w('w3', 1.30, 1.90)] })
// One stored clip's plan cuts with the project's stored edges (§4 buildSegments in a clip scope): the words outside the clip
// are cut in its plan, and a key applies only where cutWordIds itself changes, on the side the clip keeps. One recording.
function edgeClipCuts(project, clipId) {
  const words = project.transcript.words, e = project.edits, clip = e.clips.find(c => c.id === clipId)
  const index = new Map(words.map((x, i) => [x.id, i]))
  const [first, last] = [index.get(clip.startWordId), index.get(clip.endWordId)]
  assert(!project.media.spokenSources && !clip.parts && !clip.leadInSeconds, 'one recording, one part, no lead-in')
  const cut = new Set(e.cutWordIds)
  const segs = ce.segments(words, cut, e.cutEdges ?? {}, i => i < first || i > last)
    .map(s => ({ ...s, text: e.corrections[s.id] ?? words[index.get(s.id)].text }))
  for (const pause of vc.detectPauses(words, e.pauseThresholdSeconds)) if (e.cutPauseIds.includes(pause.id)) segs.push({ id: pause.id, kind: 'pause', start: pause.start, end: pause.end, cut: true })
  const { start, end } = clipTimes(words.map(x => ({ word: e.corrections[x.id] ?? x.text, start: x.start, end: x.end })), first, last)
  segs.push({ id: 'clip-head', kind: 'range', start: 0, end: start, cut: true })
  segs.push({ id: 'clip-tail', kind: 'range', start: end, end: Math.max(end, words.at(-1).end) + 3600, cut: true })
  assert(e.pauseKeepSeconds === 0.15, 'default pause keep')
  const ordered = vc.stableByStart(segs.filter(s => s.kind !== 'range' || s.end > s.start))
  const built = edgeTimeline.buildMediaEditPlan(vc.toReferenceSegments(ordered), project.media.source.durationSeconds, project.media.source.audio?.sampleRate ?? 48000)
  return built.cuts.map(c => [c.startSample, c.endSample])
}
// Project files: the v8 frame and the §5 validation rule on stored edges; with `clip`, that clip's plan too. With `commit`, the
// editor's commit that toggles one word while `commit.freeze` holds paid scopes, made without levels (normalize only), and the
// same expectations after it.
function edgeProject({ id, description, base, ops, clip, commit }) {
  const rel = `shared/fixtures/${base}`
  const project = JSON.parse(readFileSync(new URL(rel, ROOT), 'utf8'))
  for (const { path, value } of ops) {
    const keys = path.split('/').slice(1)
    let parent = project
    for (const key of keys.slice(0, -1)) parent = parent[key]
    parent[keys.at(-1)] = structuredClone(value)
  }
  const reason = ce.invalidReason(project)
  const planned = state => ({ writtenVersion: ce.writtenVersion(state), edgeSamples: ce.edgeSamples(state), ...(clip ? { clipCuts: edgeClipCuts(state, clip) } : {}) })
  let committed
  if (commit && !reason) {
    assert(!project.media.spokenSources, 'one recording')
    const after = structuredClone(project), words = project.transcript.words, toggled = new Set(project.edits.cutWordIds)
    if (toggled.has(commit.toggle)) toggled.delete(commit.toggle); else toggled.add(commit.toggle)
    after.edits.cutWordIds = words.map(word => word.id).filter(word => toggled.has(word))
    after.edits.cutEdges = ce.normalize(words, toggled, project.edits.cutEdges ?? {}, { freeze: commit.freeze, changed: new Set([commit.toggle]), sampleRate: project.media.source.audio?.sampleRate ?? 48000 })
    committed = { cutEdges: after.edits.cutEdges, ...planned(after) }
  }
  add({ id, kind: 'cut-edge-project', origin: 'voxclip', source: 'doc/spec/editing.md §5.10 and §10.1 (the v8 frame)', description,
    input: { projectPath: rel, set: ops, clip, commit },
    expected: reason ? { valid: false, reason } : { valid: true, ...planned(project), ...(committed ? { committed } : {}) } })
  return fixtures.at(-1).expected
}
{
  const music = 'music/music-project.voxclip', two = 'recordings/two-recordings.voxclip'
  const v8 = edges => [{ path: '/schemaVersion', value: 8 }, { path: '/edits/cutWordIds', value: ['w2'] }, { path: '/edits/cutEdges', value: edges }]
  edgeProject({ id: 'projects/cut-edges-v8', base: music, ops: v8({ w2: 0.66, w3: 1.04 }), description: 'A v8 file with cut edges and no agent thread is valid and stays v8.' })
  edgeProject({ id: 'projects/cut-edges-stale-key', base: music, ops: [...v8({ w2: 0.66 }), { path: '/edits/cutWordIds', value: [] }],
    description: 'A key at a boundary that is no longer kept/cut is accepted and ignored by the planner (the next normalize drops it).' })
  // A clip that starts at w3: w2 lies outside it, so w2 is cut in its plan whatever cutWordIds says. The w3 key at 1.15 lies
  // past the word edge 1.05, so applied it would take 0.1 s off the clip's first word.
  const fromW3 = [{ path: '/edits/clips/0/startWordId', value: 'w3' }, { path: '/schemaVersion', value: 8 }, { path: '/edits/cutEdges', value: { w3: 1.15 } }]
  const stale = edgeProject({ id: 'projects/cut-edges-stale-key-at-clip-edge', base: music, clip: 'clip-main', ops: [...fromW3, { path: '/edits/cutWordIds', value: [] }],
    description: "A key between two kept words, w2 and w3, where the clip starts at w3: w2 is cut in the clip's plan only because the clip leaves it out, so the key is still not at a kept/cut boundary and the clip opens at its own edge." })
  const live = edgeProject({ id: 'projects/cut-edges-key-at-clip-edge', base: music, clip: 'clip-main', ops: [...fromW3, { path: '/edits/cutWordIds', value: ['w2'] }],
    description: "The same key with w2 cut: it is at a kept/cut boundary, so the clip's plan cuts w2 up to it and the clip opens at 1.15." })
  assert(stale.clipCuts[0][1] === 50400 && live.clipCuts[0][1] === 55200, 'a clip edge uses only a live key')
  // Both cut at a clip's own edge: the clip's edge word is cut, so its plan cuts through the outside word whatever cutWordIds says
  // and the key never applies to the clip. Cutting the outside word changes nothing the clip hears, so paid work over the clip
  // keeps the key (§5.10 "Normalize") and stays current, whichever side of the word edge the key is on.
  const bothStart = edgeProject({ id: 'projects/cut-edges-both-cut-clip-start', base: music, clip: 'clip-main',
    ops: [...fromW3, { path: '/edits/cutWordIds', value: ['w3'] }], commit: { toggle: 'w2', freeze: { paidScopes: [['w3', 'w9']] } },
    description: "The clip starts at w3, which is cut with its w2|w3 key at 1.15, inside w3 past the word edge 1.05. With paid work over the clip, cutting w2 just outside it keeps the key: neither plan of the clip applied it, and the clip's cuts stay the same." })
  const bothEnd = edgeProject({ id: 'projects/cut-edges-both-cut-clip-end', base: music, clip: 'clip-main',
    ops: [{ path: '/edits/clips/0/endWordId', value: 'w2' }, { path: '/schemaVersion', value: 8 }, { path: '/edits/cutEdges', value: { w3: 0.95 } }, { path: '/edits/cutWordIds', value: ['w2'] }],
    commit: { toggle: 'w3', freeze: { paidScopes: [['w1', 'w2']] } },
    description: "The mirror at the clip's end: the clip ends at w2, which is cut with its w2|w3 key at 0.95, inside w2 before the word edge 1.05. With paid work over the clip, cutting w3 just outside it keeps the key and the clip's cuts stay the same." })
  for (const both of [bothStart, bothEnd]) {
    assert(isDeepStrictEqual(both.committed.clipCuts, both.clipCuts) && Object.keys(both.committed.cutEdges).length === 1, 'both cut at a clip edge holds the key')
  }
  // A selection outside every clip plans the full take, where the key applies while one word is cut: there the same commit
  // closes the w3 head the key kept, so the key goes and the selection's paid work is stale.
  const selection = edgeProject({ id: 'projects/cut-edges-both-cut-selection', base: music,
    ops: [{ path: '/edits/clips/0/endWordId', value: 'w1' }, { path: '/schemaVersion', value: 8 }, { path: '/edits/cutEdges', value: { w3: 1.15 } }, { path: '/edits/cutWordIds', value: ['w3'] }],
    commit: { toggle: 'w2', freeze: { paidScopes: [['w3', 'w5', 'fullTake']] } },
    description: "A selection w3-w5 outside every clip (the clip is w1 alone), with w3 cut from its key at 1.15: the full take keeps 1.05-1.15 before the cut. Cutting w2 cuts through it, which changes what the selection hears, so the key goes." })
  assert(isDeepStrictEqual(selection.committed.cutEdges, {}) && selection.committed.writtenVersion === 6, 'a selection keeps the side test alone')
  edgeProject({ id: 'projects/cut-edges-out-of-window', base: music, ops: v8({ w2: 0.85 }), description: 'A value more than 0.15 s + one sample from the word edge is refused.' })
  edgeProject({ id: 'projects/cut-edges-first-word', base: music, ops: v8({ w1: 0.2 }), description: 'A key on word index 0 is refused.' })
  edgeProject({ id: 'projects/cut-edges-wide-gap', base: music, ops: v8({ w4: 1.6 }), description: 'A key where the gap is 0.2 s or more is refused.' })
  const touching = [{ path: '/transcript/words/1/start', value: 0.5 }, { path: '/edits/cutWordIds', value: ['w2', 'r2.w2'] }, { path: '/edits/cutPauseIds', value: [] }]
  edgeProject({ id: 'projects/cut-edges-v7-refused', base: two, ops: [...touching, { path: '/edits/cutEdges', value: { w2: 0.48 } }], description: 'A v7 file with cut edges is refused: they need v8.' })
  edgeProject({ id: 'projects/cut-edges-v7-round-trip', base: two, ops: [], description: 'A v7 multi-recording project without cut edges or a thread round-trips at v7.' })
  const second = [{ path: '/schemaVersion', value: 8 }, { path: '/media/spokenSources/0/transcript/words/1/start', value: 0.2 }, { path: '/edits/cutPauseIds', value: [] }]
  edgeProject({ id: 'projects/cut-edges-second-recording', base: two, ops: [...second, { path: '/edits/cutEdges', value: { 'r2.w2': 0.15 } }],
    description: "A key in the second recording names the clock id r2.w2 and stores r2's local seconds; the cut starts at the clock sample offset + 0.15 s." })
  edgeProject({ id: 'projects/cut-edges-across-recordings', base: two, ops: [...second, { path: '/edits/cutWordIds', value: ['r2.w1'] }, { path: '/edits/cutEdges', value: { 'r2.w1': 0.05 } }],
    description: "A key on a recording's first word, at the boundary with the previous recording, is refused." })
}

// ---------- self-checks ----------
{
  // Normalize's hold (§5.10 "Normalize"), exhaustively over small projects: at every step of every 1-3 toggle sequence, a paid
  // scope's identity changes exactly when what it plans changes (lib/holdcheck.mjs), even when another scope holds a key.
  const { steps, misses } = holdSelfCheck(cutPlanTools)
  assert(!misses.length, `${misses.length} of ${steps} commits change a paid scope's identity and its plan apart, first: ${misses[0]}`)
  console.log(`hold self-check: ${steps} steps, ${misses.length} identity misses`)
}
{
  let seed = 99
  const rnd = () => (seed = (seed * 16807) % 2147483647) / 2147483647
  for (let i = 0; i < 200000; i++) {
    const x = i < 100000 ? Math.round(rnd() * 1e6) / 1e3 - Math.round(rnd() * 1e5) / 1e3 : rnd() * 10 ** Math.floor(rnd() * 8)
    if (x >= 0) assert(vc.toFixed1Exact(x) === x.toFixed(1), `toFixed1Exact(${x})`)
  }
  for (const x of [0, 0.05, 0.15, 0.25, 0.35, 0.45, 1.25, 2.25, 0.95, 1e20, 5e-324]) assert(vc.toFixed1Exact(x) === x.toFixed(1), `toFixed1Exact(${x})`)
}
{
  // EditPlan invariants (spec 7.5) on random plans: inverse mapping, monotonic mapTime, a kept sample between cuts.
  let seed = 12345
  const rnd = () => (seed = (seed * 16807) % 2147483647) / 2147483647
  for (let trial = 0; trial < 300; trial++) {
    const rate = [1000, 16000, 44100, 48000][trial % 4]
    const words = []; let t = rnd() * 0.5
    for (let i = 0; i < 30; i++) { const len = 0.05 + rnd() * 0.5; words.push({ id: 'w' + i, word: 'x', start: t, end: t + len, isStrikethrough: rnd() < 0.3 }); t += len + rnd() * 1.5 }
    for (let i = 0; i < 29; i++) { const gap = words[i + 1].start - words[i].end; if (gap >= 0.8 && rnd() < 0.5) words.push({ id: 'pause-after-w' + i, word: '', start: words[i].end, end: words[i + 1].start, isPause: true, isStrikethrough: true }) }
    const duration = t + rnd()
    const built = buildMediaEditPlan(words.sort((a, b) => a.start - b.start), duration, rate)
    for (let k = 1; k < built.cuts.length; k++) assert(built.cuts[k].startSample > built.cuts[k - 1].endSample, 'cuts separated by a kept sample')
    let prev = -1
    for (let i = 0; i < 200; i++) {
      const e = Math.floor(rnd() * built.outputSamples) / rate
      assert(built.mapTime(built.sourceTime(e)) === e, 'mapTime(sourceTime(e)) == e')
      const s = rnd() * duration, sample = Math.round(s * rate)
      if (!built.cuts.some(c => sample >= c.startSample && sample < c.endSample)) assert(Math.abs(built.sourceTime(built.mapTime(s)) - sample / rate) <= 1e-12, 'sourceTime(mapTime(s)) == round(s)')
    }
    for (let i = 0; i <= 500; i++) { const m = built.mapTime(duration * i / 500); assert(m >= prev, 'mapTime non-decreasing'); prev = m }
  }
}

add({ id: 'speech-quality/untranscribed', kind: 'untranscribed-speech', origin: 'voxclip', source: 'doc/spec/editing.md',
  description: 'Cut fillers keeps longer untranscribed speech and the clip finder sees its marker.',
  input: { words: [
    { id: 'boundary', text: '…', kind: 'unlabeledSpeech', start: 30 * 0.01, end: 90 * 0.01, timing: 'detected' },
    { id: 'short', text: '…', kind: 'unlabeledSpeech', start: 1, end: 1.59, timing: 'detected' },
    { id: 'over-boundary', text: '…', kind: 'unlabeledSpeech', start: 1.7, end: 2.31, timing: 'detected' },
    { id: 'long', text: '…', kind: 'unlabeledSpeech', start: 2.5, end: 3.7 },
    { id: 'spoken', text: 'Orchards bloom.', start: 4, end: 5 },
  ] }, expected: { cut: [true, true, false, false, false], clipText: ['…', '…', '[unclear]', '[unclear]', 'Orchards bloom.'] } })

const qualityWords = (ranges) => ranges.map(([start, end], index) => ({ text: ['Clouds', 'bring', 'rain.'][index], start, end }))
const unclearRange = (start, end) => ({ text: '…', kind: 'unlabeledSpeech', start, end })
const unclearMiddle = (end) => [...qualityWords([[0, 1], [end, 3], [3, 4]]), unclearRange(1, end)].sort((left, right) => left.start - right.start)
const speechAfterIntro = qualityWords([[12, 13], [13, 14], [14, 15]])
for (const [name, words, thin] of [
  ['thin-word-rate', qualityWords([[0, 1], [1, 2], [2, 4.01]]), true],
  ['thin-unclear-share', unclearMiddle(2.41), true],
  ['healthy-at-boundaries', unclearMiddle(2.4), false],
  ['healthy-with-pauses', qualityWords([[0, 1], [30, 31], [60, 61]]), false],
  ['healthy-with-music-intro', [unclearRange(0, 12), ...speechAfterIntro], false],
  ['healthy-with-music-outro', [...speechAfterIntro, unclearRange(15, 27)], false],
]) {
  add({ id: `speech-quality/${name}`, kind: 'thin-transcript', origin: 'voxclip', source: 'doc/spec/editing.md',
    description: 'Gate on fewer than 45 words per speech minute or more than 35% unclear speech.', input: { words }, expected: { thin } })
}

const spotWords = [
  { id: 'before', text: 'Orchards', start: 0.4, end: 0.8 },
  { id: 'spot', text: '…', kind: 'unlabeledSpeech', start: 1, end: 2.4 },
  { id: 'after', text: 'spring.', start: 2.6, end: 3 },
]
const recoveredSpot = [
  { id: 'before', text: 'padding', start: 0.7, end: 0.9 },
  { id: 'spot', text: 'bloom', start: 1.15, end: 1.6 },
  { id: 'spot', text: 'in', start: 1.85, end: 2.1 },
  { id: 'after', text: 'padding', start: 2.5, end: 2.7 },
]
for (const [name, recovered, cut, boundary] of [
  ['recovered', recoveredSpot, false, false],
  ['empty', [], false, false],
  ['inside-cut', recoveredSpot, true, false],
  ['at-clip-boundary', recoveredSpot, false, true],
]) {
  add({ id: `speech-quality/retranscribe-${name}`, kind: 'retranscribe-spots', origin: 'voxclip', source: 'doc/spec/editing.md',
    description: 'Recover unclear speech without moving existing words or edits.',
    input: { words: spotWords, candidate: { words: recovered }, cut, boundary, spotPaddingSeconds: 0.15 },
    expected: { text: recovered.length ? ['Orchards', 'bloom', 'in', 'spring.'] : ['Orchards', '…', 'spring.'],
      unclear: recovered.length === 0, cutText: cut ? ['bloom', 'in', 'spring.'] : ['spring.'],
      unchangedWords: true, unchangedCorrection: true, unchangedClipTimes: true, uniqueIds: true } })
}

const spotEdits = { unclear: false, cutText: ['spring.'], unchangedWords: true, unchangedCorrection: true,
  unchangedClipTimes: true, uniqueIds: true }
const recoveredBloom = { text: 'bloom', start: 2.25, end: 2.35 }
add({ id: 'speech-quality/retranscribe-overlapping-excerpts', kind: 'retranscribe-spots', origin: 'voxclip', source: 'doc/spec/editing.md',
  description: 'Assign a recovered word to one marker even when padded excerpts overlap.',
  input: { words: [spotWords[0], spotWords[1], { id: 'second', text: '…', kind: 'unlabeledSpeech', start: 2.2, end: 3.3 },
    { ...spotWords[2], start: 3.5, end: 4 }], candidate: { words: [{ text: 'padding', start: 0.85, end: 0.95 },
    recoveredBloom, { text: 'in', start: 2.42, end: 2.5 }] }, secondCandidate: { words: [recoveredBloom] }, cut: false, boundary: true },
  expected: { text: ['Orchards', 'bloom', 'in', 'spring.'], ...spotEdits } })

const pauseAfterSplit = (id, index) => ({ pauseId: id, pauseIndex: index, keptPause: id, clipPause: id })
add({ id: 'speech-quality/retranscribe-keeps-pause-cut', kind: 'retranscribe-spots', origin: 'voxclip', source: 'doc/spec/editing.md',
  description: 'Splitting a marker preserves the saved pause decisions after it.',
  input: { words: [spotWords[0], spotWords[1], { ...spotWords[2], start: 3.8, end: 4 }],
    candidate: { words: recoveredSpot.slice(1, 3).map(({ text, start, end }) => ({ text, start, end })) }, cut: false, boundary: true, cutPause: true },
  expected: { text: ['Orchards', 'bloom', 'in', 'spring.'], ...spotEdits, ...pauseAfterSplit('pause-after-spot-spot-2', 2) } })

const recoveredIn = { text: 'in', start: 2.4, end: 2.55 }
add({ id: 'speech-quality/retranscribe-interleaved-overlapping-markers', kind: 'retranscribe-spots', origin: 'voxclip', source: 'doc/spec/editing.md',
  description: 'Overlapping markers recover interleaved words in saveable order without moving clip, story part, cut or pause boundaries.',
  input: { words: [spotWords[0], { ...spotWords[1], end: 3 }, { id: 'second', text: '…', kind: 'unlabeledSpeech', start: 2, end: 4 },
    { ...spotWords[2], start: 5.2, end: 5.5 }], candidate: { words: [{ text: 'bloom', start: 1.4, end: 1.6 }, recoveredIn,
    { text: 'late', start: 3.02, end: 3.13 }] }, secondCandidate: { words: [recoveredIn, { text: 'April', start: 3.4, end: 3.6 }] },
    cut: false, boundary: true, cutPause: true, pauseMarker: 'second', validateSave: true,
    overlapBoundaries: { clip: ['second', 'second'], storyParts: [['before', 'spot'], ['after', 'after']], cutWordId: 'second' } },
  expected: { text: ['Orchards', 'bloom', 'in', 'late', 'April', 'spring.'], ...spotEdits,
    ...pauseAfterSplit('pause-after-second-spot-3', 4), unchangedCutRanges: true } })

// ---------- write or check ----------
const voiceInputs = JSON.parse(readFileSync(new URL('./voice-take-identity-inputs.json', import.meta.url), 'utf8'))
const voiceProject = JSON.parse(readFileSync(new URL(`shared/${voiceInputs.project}`, ROOT), 'utf8'))
const voiceOutput = new URL('shared/fixtures/voice-lab/voice-take-identity-cases.json', ROOT)
const voiceText = JSON.stringify(voiceTakeIdentityVectors(voiceInputs, voiceProject, cutPlanTools), null, 2) + '\n'
if (CHECK) assert(readFileSync(voiceOutput, 'utf8') === voiceText, 'voice-take-identity-cases.json differs; run npm run generate')
else writeFileSync(voiceOutput, voiceText)
fixtures.sort((a, b) => a.id < b.id ? -1 : 1)
const expectedFiles = new Map(fixtures.map(f => [`${f.id}.json`, formatJson(f)]))
const existing = []
if (existsSync(OUT)) for (const group of readdirSync(OUT, { withFileTypes: true })) {
  if (!group.isDirectory()) continue
  for (const file of readdirSync(new URL(group.name + '/', OUT))) if (file.endsWith('.json')) existing.push(`${group.name}/${file}`)
}
if (CHECK) {
  const problems = []
  for (const [file, text] of expectedFiles) {
    const url = new URL(file, OUT)
    if (!existsSync(url)) problems.push(`missing ${file}`)
    else if (readFileSync(url, 'utf8') !== text) problems.push(`differs ${file}`)
  }
  for (const file of existing) if (!expectedFiles.has(file)) problems.push(`stale ${file}`)
  if (problems.length) { console.error(problems.join('\n')); console.error(`${problems.length} fixture file(s) out of date; run npm run generate and review the diff`); process.exit(1) }
  console.log(`ok: ${fixtures.length} fixtures match`)
} else {
  for (const file of existing) if (!expectedFiles.has(file)) rmSync(new URL(file, OUT))
  for (const [file, text] of expectedFiles) {
    const url = new URL(file, OUT)
    mkdirSync(new URL('./', url), { recursive: true })
    writeFileSync(url, text)
  }
  console.log(`wrote ${fixtures.length} fixtures to shared/fixtures/editing`)
}

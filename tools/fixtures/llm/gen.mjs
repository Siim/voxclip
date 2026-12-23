import assert from 'node:assert/strict'
import { readFile, writeFile, mkdir, readdir, mkdtemp, rm } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'
import * as reference from './reference.mjs'
import { appleSchema, autopilotSchemaRequests, canonicalRequest, clipInstruction, effortLevels, renderConnector, sha256, tomlBasicString, windowBudget, tightenWindowBudget } from './requests.mjs'
import { candidate, f1Words, f1Rendered, fixedVectors, timeVectors, finalizeVectors, snapVectors, w1Bounds, tightenVectors, t1Entries, u100Words, syntheticWords, randomValues } from './vectors.mjs'
import { patchRewriteRequest, voiceLabEstimate, voiceRewriteRequest } from './voicelab.mjs'

assert(Number(process.versions.node.split('.')[0]) >= 20, 'Node >=20 is required')
assert(process.argv.slice(2).every(argument => argument === '--check'), 'usage: node gen.mjs [--check]')
const root = fileURLToPath(new URL('../../../', import.meta.url))
const output = join(root, 'shared/fixtures/llm')
const inputPaths = ['shared/prompts/clip-finder.json', 'shared/prompts/ai-tighten.json', 'shared/catalog/llm-providers.json']
const sourceBytes = await Promise.all(inputPaths.map(path => readFile(join(root, path), 'utf8')))
const [clipFinder, aiTighten, catalog] = sourceBytes.map(text => JSON.parse(text))
const prompts = { clipFinder, aiTighten }
const sourceHashes = Object.fromEntries(inputPaths.map((path, index) => [path, sha256(sourceBytes[index].replace(/\r\n/g, '\n'))]))
const skillPaths = (await readdir(join(root, 'shared/skills'), { withFileTypes: true }))
  .filter(entry => entry.isDirectory()).map(entry => `shared/skills/${entry.name}/SKILL.md`).sort()
const discoverySkills = []
for (const path of skillPaths) {
  const markdown = (await readFile(join(root, path), 'utf8')).replace(/\r\n/g, '\n')
  const [, header, body] = markdown.split(/^---\s*$/m, 3)
  const runs = header?.match(/^runs:\s*(.+)$/m)?.[1].split(',').map(run => run.trim()) ?? []
  if (!runs.includes('Find clips')) continue
  const name = header.match(/^name:\s*(.+)$/m)?.[1].trim()
  discoverySkills.push({ name, path, markdown, body: body.trim() })
}
assert.equal(discoverySkills.length, 1, 'Expected one shipped Find clips binding')
const discovery = discoverySkills[0]
clipFinder.taste = `\n\nThe creator's skill for this request: ${discovery.name}\n${discovery.body}`
sourceHashes[discovery.path] = sha256(discovery.markdown)
const autopilotPath = 'shared/prompts/clip-autopilot.json'
const autopilotBytes = (await readFile(join(root, autopilotPath), 'utf8')).replace(/\r\n/g, '\n')
const clipAutopilot = JSON.parse(autopilotBytes)
const autopilotOutlinePath = 'shared/prompts/clip-autopilot-outline.json'
const autopilotOutlineBytes = (await readFile(join(root, autopilotOutlinePath), 'utf8')).replace(/\r\n/g, '\n')
const clipAutopilotOutline = JSON.parse(autopilotOutlineBytes)
// The Voice Lab request datasets and the Codex output-schema cases track their prompt inputs.
const voiceLabPaths = { voiceRewrite: 'shared/prompts/voice-rewrite.json', patchRewrite: 'shared/prompts/patch-rewrite.json', wordingFit: 'shared/prompts/voice-rewrite-fit.json' }
const voiceLabBytes = Object.fromEntries(await Promise.all(Object.entries(voiceLabPaths).map(async ([name, path]) => [name, await readFile(join(root, path), 'utf8')])))
const voiceLabPrompts = Object.fromEntries(Object.entries(voiceLabBytes).map(([name, text]) => [name, JSON.parse(text)]))
const voiceLabSources = name => ({ [voiceLabPaths[name]]: sha256(voiceLabBytes[name].replace(/\r\n/g, '\n')),
  ...(name === 'voiceRewrite' ? { [voiceLabPaths.wordingFit]: sha256(voiceLabBytes.wordingFit.replace(/\r\n/g, '\n')) } : {}) })
for (const source of [clipFinder, aiTighten, catalog, ...Object.values(voiceLabPrompts)]) assert.equal(source.schemaVersion, 1, 'unsupported shared input schemaVersion')
for (const prompt of Object.values(voiceLabPrompts)) assert(Number.isInteger(prompt.promptVersion) && prompt.promptVersion >= 1, 'a Voice Lab prompt needs a promptVersion')
for (const schema of [clipFinder.output.schema, aiTighten.output.schema, catalog.testRequest.schema, ...Object.values(voiceLabPrompts).map(prompt => prompt.schema)]) reference.validateSchema(schema)
const presets = Object.fromEntries(clipFinder.presets.map(preset => [preset.id, preset]))
const connectors = Object.fromEntries(catalog.connectors.map(connector => [connector.id, connector]))
assert.deepEqual(Object.keys(connectors), ['anthropic', 'openai', 'xai', 'gemini', 'ollama', 'lmstudio', 'apple-foundation', 'claude-code', 'codex'], 'connector coverage changed')
const datasets = new Map()
const add = (file, id, kind, input, expected, source = 'doc/spec/ai.md', notes) => {
  if (!datasets.has(file)) datasets.set(file, [])
  const cases = datasets.get(file)
  assert(!cases.some(test => test.id === id), `duplicate case ${file}/${id}`)
  cases.push({ id, kind, origin: 'voxclip', source, ...(notes ? { notes } : {}), input, expected })
}
const equal = (actual, expected, label) => assert.deepEqual(actual, expected, `self-check failed: ${label}`)
const decodeNumber = value => ({ NaN: NaN, Infinity: Infinity, '-Infinity': -Infinity, '-0': -0 })[value] ?? value
const decodeCandidates = candidates => candidates.map(item => ({ ...item, start_word: decodeNumber(item.start_word), end_word: decodeNumber(item.end_word), score: decodeNumber(item.score) }))
const finalize = input => reference.finalizeClips({ ...input, words: Array.isArray(input.words) ? input.words : syntheticWords(input.words), candidates: decodeCandidates(input.candidates), preset: presets[input.preset] }, clipFinder.limits)
const formattedF1 = reference.formatTranscript(f1Words)
equal(formattedF1.rendered, f1Rendered, 'F1 exact transcript')
equal(formattedF1.lines.map(line => [line.firstIndex, line.lastIndex]), [[0, 5], [6, 10], [11, 12], [13, 15], [16, 16], [17, 18], [19, 59], [60, 65], [66, 66]], 'F1 line bounds')
equal(clipInstruction({ words: f1Words, preset: presets.best }, clipFinder), 'The recording is 3:20 long.\nFind the 3 to 5 strongest moments. Each clip should be 20 to 60 seconds long.', 'F1 best instruction')
equal(clipInstruction({ words: f1Words, preset: presets.custom, instructions: '  Funny bits  ' }, clipFinder), 'The recording is 3:20 long.\nFunny bits', 'F1 custom instruction')

const entries = (texts, indices = null) => texts.map((text, position) => ({ id: `w${indices?.[position] ?? position}`, index: indices?.[position] ?? position, text, start: position * 0.3, end: position * 0.3 + 0.25 }))
const transcriptCases = [
  ['F1', f1Words, 'doc/spec/ai.md §13.2'],
  ['empty', [], 'doc/spec/ai.md §11.3'],
  ['sparse-indices-41-entries', entries(Array.from({ length: 42 }, (_, index) => `word${index}`), Array.from({ length: 42 }, (_, index) => 40 + index * 3)), 'doc/spec/ai.md §11.3'],
  ['sentence-closers', entries(['one.”', 'two!)', "three?'", 'four。', 'five！', 'six？', 'not.」', 'joined', 'trailing. ', 'still', 'last']), 'doc/spec/ai.md §11.3'],
  ['gap-thresholds', [{ id: 'w0', index: 0, text: 'a', start: 0, end: 0 }, { id: 'w1', index: 1, text: 'b', start: 1.2, end: 2 }, { id: 'w2', index: 2, text: 'c', start: 3.5, end: 4 }], 'doc/spec/ai.md §11.3'],
  ['binary-gap-subtraction', [{ id: 'w0', index: 0, text: 'a', start: 0, end: 2.5 }, { id: 'w1', index: 1, text: 'b', start: 4.55, end: 5 }], 'doc/spec/ai.md §11.3'],
  ['minutes-do-not-wrap', [{ id: 'w7', index: 7, text: 'late.', start: 4523.7, end: 4524 }], 'doc/spec/ai.md §13.3'],
  ['literal-regex-terminal-newline', entries(['end.\n', 'next']), 'doc/spec/ai.md §11.3']
]
for (const [id, words, source] of transcriptCases) add('format-transcript', id, 'format-transcript', { entries: words }, reference.formatTranscript(words), source)
equal(reference.formatTranscript(transcriptCases[2][1]).lines.map(line => [line.firstIndex, line.lastIndex]), [[40, 160], [163, 163]], '41 entry positions, not source indices')
equal(reference.formatTranscript(transcriptCases[4][1]).rendered, '[0-0] 0:00 a\n[1-1] 0:01 b\n(pause 1.5s)\n[2-2] 0:03 c', 'gap boundary breaks and pauses')
equal(reference.formatTranscript(transcriptCases[7][1]).lines.length, 1, 'ECMAScript sentence end does not match before a terminal newline')

for (const [index, [value, expected]] of fixedVectors.entries()) {
  equal(reference.toFixed1(value), expected, `§13.3 rounding vector ${index + 1}`)
  add('to-fixed', `fixed-${index + 1}`, 'to-fixed-1', { value }, expected, 'doc/spec/ai.md §13.3')
}
for (const [index, [value, expected]] of timeVectors.entries()) {
  equal(reference.formatTime(value), expected, `§13.3 time vector ${index + 1}`)
  add('to-fixed', `time-${index + 1}`, 'format-time', { seconds: value }, expected, 'doc/spec/ai.md §13.3')
}
const boundaries = [0, Number.MIN_VALUE, 2 ** -10, 0.85, 3.35 - 2.5, 59.95, 2 ** 52, 999999999999999900000, 1e21, Number.MAX_VALUE]
for (const [index, value] of boundaries.entries()) {
  equal(reference.toFixed1(value), value.toFixed(1), `rounding boundary ${index}`)
  add('to-fixed', `boundary-${index + 1}`, 'to-fixed-1', { value }, value.toFixed(1), 'doc/spec/editing.md §4.4; ECMAScript Number.toFixed')
}
add('to-fixed', 'negative-zero', 'to-fixed-1', { value: '-0' }, '0.0', 'doc/spec/editing.md §4.4')
equal(reference.toFixed1(-0), '0.0', 'negative zero')
const editingLabels = JSON.parse(await readFile(join(root, 'shared/fixtures/editing/pauses/label-to-fixed.json'), 'utf8'))
for (const [index, value] of editingLabels.input.durations.entries()) {
  const expected = editingLabels.expected.labels[index].slice(6, -1)
  equal(reference.toFixed1(value), expected, `editing label ${index}`)
  add('to-fixed', `editing-label-${index + 1}`, 'to-fixed-1', { value }, expected, 'shared/fixtures/editing/pauses/label-to-fixed.json')
}
const randomInput = { generator: 'lcg32-scaled-binary64-v1', seed: 0x564F5843, count: 100000, scale: 128 }
const randomExpected = randomValues(randomInput).map((value, index) => {
  const expected = value.toFixed(1)
  equal(reference.toFixed1(value), expected, `100000-value rounding corpus index ${index}`)
  return expected
})
add('to-fixed', 'randomized-100000', 'to-fixed-random', randomInput, randomExpected, 'doc/spec/ai.md §13.3')
const bitBuffer = new ArrayBuffer(8)
const bitView = new DataView(bitBuffer)
let bitState = 0x564F5843
for (let index = 0; index < 200000; index += 1) {
  bitState = (Math.imul(1664525, bitState) + 1013904223) >>> 0
  const upper = bitState & 0x7FFFFFFF
  bitState = (Math.imul(1664525, bitState) + 1013904223) >>> 0
  bitView.setUint32(0, upper, false)
  bitView.setUint32(4, bitState, false)
  const value = bitView.getFloat64(0, false)
  if (Number.isFinite(value)) equal(reference.toFixed1(value), value.toFixed(1), `wide-exponent binary64 rounding ${index}`)
}

for (const vector of finalizeVectors) {
  const input = { words: { generator: 'U100' }, preset: vector.preset, candidates: vector.candidates, snap: false, cutWordIds: [], windowCount: 1 }
  equal(finalize(input), vector.expected, vector.id)
  add('finalize-clips', vector.id, 'finalize-clips', input, vector.expected, 'doc/spec/ai.md §13.4')
}
const finalizeCases = [
  ['invalid-numbers', 'best', [candidate('negative', -1, 20), candidate('NaN index', 'NaN', 30), candidate('infinite index', 0, 'Infinity'), candidate('NaN score', 0, 20, 'NaN'), candidate('infinite score', 0, 20, 'Infinity'), candidate('negative infinite', 0, 20, '-Infinity'), candidate('valid', 0, 20)]],
  ['trim-utf16-surrogate', 'best', [candidate('\uFEFF' + 'T'.repeat(119) + '😀' + 'tail\uFEFF', 0, 20, 8, '\uFEFF' + 'R'.repeat(299) + '😀' + 'tail\uFEFF')]],
  ['score-rounding-and-clamps', 'custom', [-3.5, 1.5, 2.49, 2.5, 9.5, 12].map((score, index) => candidate(`score${index}`, index * 10, index * 10 + 5, score))],
  ['empty-after-trim-is-not-title-fallback', 'best', [candidate('\uFEFF  ', 0, 20, 8, '\u00A0')]],
  ['inclusive-overlap-one-word', 'topics', [candidate('first', 0, 20), candidate('touches', 20, 40, 7), candidate('after', 21, 41, 6)]]
]
for (const [id, preset, candidates] of finalizeCases) {
  const input = { words: { generator: 'U100' }, preset, candidates, snap: false, cutWordIds: [], windowCount: 1 }
  add('finalize-clips', id, 'finalize-clips', input, finalize(input), 'doc/spec/ai.md §11.7–§11.9')
}
const sameStartInput = { words: { generator: 'U100' }, preset: 'custom', candidates: [candidate('lower score', 20, 25, 7), candidate('higher score', 20, 30, 8)], snap: false, cutWordIds: [], windowCount: 1 }
equal(finalize(sameStartInput).map(clip => clip.title), ['higher score', 'lower score'], 'same-start clips retain selection order')
add('finalize-clips', 'same-start-selection-order', 'finalize-clips', sameStartInput, finalize(sameStartInput), 'doc/spec/ai.md §11.7 step 8')
const issue27Instruction = "clip together where I talk about the chain of moving from x11.social to VoxConvo to SuperScribe. The most important part is that SuperScribe set me free: I automated my job, that gave me free time, which in turn helps me develop SuperScribe, and now I'm a couple of days away from my first business clients."
const issue27Lines = [
  [272, 'My first client is probably my, uh, freelance client.'],
  [488, 'I have automated my job with Superscribe.'],
  [494, "Most of the day, I don't even have to look what's going on."],
  [879, 'The x11.social led to VoxConvo, and VoxConvo led to SuperScribe.']
]
const issue27Words = issue27Lines.flatMap(([start, line]) => line.split(' ').map((text, offset) => ({ text, start: start + offset * 0.35, end: start + offset * 0.35 + 0.3 })))
  .map((word, index) => ({ ...word, index, id: `w${index}` }))
const issue27Missing = 'The exact phrase “set me free” and the timing “a couple of days away” are not spoken.'
const issue27Title = 'From x11.social to SuperScribe'
const issue27Reason = 'The chain leads to “I have automated my job with Superscribe”.'
const issue27Reply = { clips: [{ title: issue27Title, reason: `${issue27Reason} “SuperScribe set me free”`, score: 9,
  parts: [{ start_line: 4, end_line: 4 }, { start_line: 2, end_line: 3 }, { start_line: 1, end_line: 1 }], not_in_take: issue27Missing }] }
const issue27Parts = [[29, 38], [9, 28], [0, 8]]
add('finalize-clips', 'issue-27-ordered-story', 'finalize-clips', { words: issue27Words, preset: 'custom', instructions: issue27Instruction, reply: issue27Reply,
  candidates: [{ title: issue27Title, reason: issue27Reply.clips[0].reason, score: 9, parts: issue27Parts.map(([start_word, end_word]) => ({ start_word, end_word })), not_in_take: issue27Missing }], snap: false },
  [{ title: issue27Title, reason: issue27Reason, score: 9, startWord: 0, endWord: 38, parts: issue27Parts, notInTake: issue27Missing }], 'issue #27; doc/spec/ai.md §11.7',
  'Three beats excerpted verbatim from the lead’s hand-cut take, in source order with approximate word timing; the replayed reply orders the chain, automation and first client as requested.')
const recordingsProject = 'reference-recordings.voxclip'
const pick = (line, take_reason, end = line) => ({ start_line: line, end_line: end, take_reason })
const opening = '0010 says “a dictation tool that supports time tracking”'
const punchline = 'Only 0010 says “It’s a reporting tool”'
const storyPicks = [pick(6, opening), pick(2), pick(4), pick(8, punchline), pick(5)]
const expectedStory = { title: 'Superscribe', reason: 'The origin and payoff.', score: 9,
  startWord: 7, endWord: 47, parts: [[27, 37], [7, 12], [17, 22], [44, 47], [23, 26]], takeReasons: [opening, null, null, punchline, null] }
for (const [id, parts, expected] of [
  ['five-part-picks', storyPicks, [expectedStory]],
  ['keep-first-version', [...storyPicks.slice(0, 1), pick(1), ...storyPicks.slice(1)], [expectedStory]],
  ['drop-invented-quote', [pick(6, '“a made-up line”'), ...storyPicks.slice(1)], [{ ...expectedStory, takeReasons: [null, null, null, punchline, null] }]],
  ['reject-cross-recording-part', [pick(5, undefined, 6)], []]
]) {
  const reply = { clips: [{ title: expectedStory.title, reason: expectedStory.reason, score: 9, parts, not_in_take: '' }] }
  add('finalize-clips', `issue-31-${id}`, 'finalize-clips', { project: recordingsProject, preset: 'bestTakes', reply, snap: true }, expected, 'issue #31; doc/spec/ai.md §11')
}
add('clip-finder-requests', 'issue-31-best-versions', 'recording-request', { project: recordingsProject }, {
  contains: ['Recording "0007": lines 1–5', 'Recording "0010": lines 6–8', '"0007" lines 1–1; flags:', '"0010" lines 6–6; flags:', 'Solo: lines 8–8'],
  instruction: presets.bestTakes.instruction, system: clipFinder.takesSystem, reasonSchema: clipFinder.output.takeReason, maxParts: clipFinder.output.customMaxParts
}, 'issue #31; doc/spec/ai.md §11')
equal(datasets.get('finalize-clips').find(test => test.id === 'invalid-numbers').expected.map(clip => clip.title), ['valid'], 'non-finite values rejected individually')
equal(datasets.get('finalize-clips').find(test => test.id === 'trim-utf16-surrogate').expected[0].title, 'T'.repeat(119), 'surrogate-safe title truncation')
for (const preset of clipFinder.presets.filter(preset => preset.id !== 'bestTakes')) {
  const minimum = Math.max(clipFinder.limits.minLengthFloorSeconds, preset.minSeconds * clipFinder.limits.minLengthFactor)
  const maximum = preset.maxSeconds * clipFinder.limits.maxLengthFactor
  for (const [edge, duration] of [['minimum', minimum], ['maximum', maximum], ['below-minimum', minimum - 0.000001], ['above-maximum', maximum + 0.000001]]) {
    const input = { words: [{ id: 'w0', index: 0, text: 'one', start: 0, end: duration }], preset: preset.id, candidates: [candidate('edge', 0, 0)], snap: false, cutWordIds: [], windowCount: 1 }
    const expected = finalize(input)
    equal(expected.length, edge.startsWith('below') || edge.startsWith('above') ? 0 : 1, `${preset.id} ${edge} inclusive duration`)
    add('finalize-clips', `${preset.id}-${edge}`, 'finalize-clips', input, expected, 'doc/spec/ai.md §11.7 step 4')
  }
}

for (const [index, [pair, expected]] of snapVectors.entries()) {
  equal(reference.snapPair(...pair, formattedF1.lines), expected, `S1-${index + 1}`)
  add('extensions', `S1-${index + 1}`, 'snap-pair', { pair, lines: formattedF1.lines, radius: 3 }, expected, 'doc/spec/ai.md §13.5 S1')
}
const extensionClip = (id, candidates, cutWordIds, windowCount, expectedTitles) => {
  const input = { words: { generator: 'U100' }, preset: 'best', candidates, cutWordIds, snap: false, windowCount }
  const expected = finalize(input)
  equal(expected.map(clip => clip.title), expectedTitles, id)
  add('extensions', id, 'finalize-clips', input, expected, 'doc/spec/ai.md §13.5')
}
extensionClip('M1-majority', [candidate('mostly cut', 0, 20)], Array.from({ length: 11 }, (_, index) => `w${index}`), 1, [])
extensionClip('M1-minority', [candidate('mostly kept', 30, 50)], Array.from({ length: 10 }, (_, index) => `w${30 + index}`), 1, ['mostly kept'])
extensionClip('mostly-cut-exact-half', [candidate('half kept', 0, 19)], Array.from({ length: 10 }, (_, index) => `w${index}`), 1, ['half kept'])
const nearCandidates = [candidate('A', 10, 30, 8), candidate('B', 12, 32, 8), candidate('C', 40, 60, 7)]
extensionClip('N1-multiple-windows', nearCandidates, [], 2, ['A', 'C'])
extensionClip('N1-single-window', nearCandidates, [], 1, ['A', 'B', 'C'])
extensionClip('near-duplicate-exact-threshold', [candidate('first', 0, 19), candidate('threshold', 5, 24, 7)], [], 2, ['first'])
const snappedInput = { words: f1Words, preset: 'quotes', lines: formattedF1.lines, candidates: [candidate('snapped', 7, 14)], cutWordIds: [], snap: true, windowCount: 1 }
equal(finalize(snappedInput).map(clip => [clip.startWord, clip.endWord]), [[6, 15]], 'integrated snapping before length and cut filtering')
add('extensions', 'snap-finalize-integration', 'finalize-clips', snappedInput, finalize(snappedInput), 'doc/spec/ai.md §11.7')
const cutIdsInput = { words: u100Words.map(word => ({ ...word, id: `source-${word.index}` })), preset: 'best', candidates: [candidate('cut by id', 0, 20)], cutWordIds: Array.from({ length: 11 }, (_, index) => `source-${index}`), snap: false, windowCount: 1 }
equal(finalize(cutIdsInput), [], 'mostly-cut resolves source ids, not numeric word positions')
add('extensions', 'cut-set-is-source-ids', 'finalize-clips', cutIdsInput, [], 'doc/spec/ai.md §11.7 step 5')
const w1Words = syntheticWords({ generator: 'W1' })
const w1Lines = reference.formatTranscript(w1Words).lines
const windowCase = (id, context, cap, maxWords = clipFinder.limits.maxWordsPerRequest, overlapSeconds = 60, feature = 'clipFinder', localServer = false) => {
  const budgeting = feature === 'clipFinder'
    ? windowBudget({ words: w1Words, lines: w1Lines, preset: presets.best, context, maxOutputTokensCap: cap, localServer }, clipFinder)
    : tightenWindowBudget({ lines: w1Lines, context, maxOutputTokensCap: cap, localServer }, aiTighten)
  const windows = reference.packWindows(w1Lines, { budget: budgeting.budget, maxWords, overlapSeconds })
  const maxClips = feature === 'clipFinder' ? Math.max(clipFinder.limits.windowMinClips, Math.ceil(presets.best.maxClips * clipFinder.limits.windowClipFactor / windows.length)) : null
  const expected = { ...budgeting, maxClips, windows: windows.map(window => ({ ...window, lineLabels: w1Lines.slice(window.firstLine, window.lastLine + 1).map(line => line.text.split(' ')[0]) })) }
  add('extensions', id, 'windows', { words: { generator: 'W1' }, feature, choice: feature === 'clipFinder' ? 'best' : 'normal', context, maxOutputTokensCap: cap, maxWords, overlapSeconds, ...(localServer ? { localServer } : {}) }, expected, feature === 'clipFinder' ? 'doc/spec/ai.md §13.5 W1' : 'doc/spec/ai.md §12.3')
  return expected
}
const cloudWindows = windowCase('W1-cloud', 128000, null)
equal(cloudWindows.windows.map(window => [window.firstIndex, window.lastIndex, window.entryCount]), w1Bounds, 'W1 exact three window bounds')
equal(cloudWindows.maxClips, 3, 'W1 per-window clip budget')
for (let index = 1; index < cloudWindows.windows.length; index += 1) {
  const previous = cloudWindows.windows[index - 1]
  equal(cloudWindows.windows[index].firstLine, w1Lines.findIndex(line => line.start >= w1Lines[previous.lastLine].end - 60), 'W1 overlap boundary')
}
const appleWindows = windowCase('W1-apple', 8192, 1500)
assert(appleWindows.windows.every(window => window.estimatedCost <= appleWindows.budget), 'W1 Apple budget exceeded')
const localWindows = windowCase('W1-local', 4096, 4096, clipFinder.limits.maxWordsPerRequest, 60, 'clipFinder', true)
equal(localWindows.outputReserve, 1024, 'W1 local-server reserve clamp')
assert(localWindows.budget >= 600 && localWindows.windows.every(window => window.estimatedCost <= localWindows.budget), 'W1 local budget exceeded')
const localTighten = windowCase('tighten-local-4096', 4096, 4096, aiTighten.limits.maxWordsPerRequest, 0, 'aiTighten', true)
assert(localTighten.budget >= 600, 'tighten local budget too small')
const noOverlapWindows = windowCase('tighten-no-overlap-packing', 128000, null, aiTighten.limits.maxWordsPerRequest, 0, 'aiTighten')
for (let index = 1; index < noOverlapWindows.windows.length; index += 1) equal(noOverlapWindows.windows[index].firstLine, noOverlapWindows.windows[index - 1].lastLine + 1, 'tighten windows never overlap')
const oversizedLines = reference.formatTranscript(entries(Array.from({ length: 41 }, () => 'long'.repeat(100)))).lines
const oversized = reference.packWindows(oversizedLines, { budget: 600, maxWords: 10 })
equal(oversized[0].entryCount, 41, 'always pack at least one line')
add('extensions', 'oversized-first-line', 'pack-lines', { lines: oversizedLines, budget: 600, maxWords: 10, overlapSeconds: 0 }, oversized, 'doc/spec/ai.md §11.5')
assert.throws(() => reference.packWindows(formattedF1.lines, { budget: 599, maxWords: 8000 }), /contextTooLong/)
add('extensions', 'context-too-small', 'pack-lines', { lines: formattedF1.lines, budget: 599, maxWords: 8000, overlapSeconds: 0 }, { error: 'contextTooLong' }, 'doc/spec/ai.md §11.5')

const preparationItems = [
  { id: 'word', kind: 'word', text: 'wrong', correction: 'Corrected words', start: 0, end: 1 },
  { id: 'event', kind: 'event', text: '(laughs)', correction: 'ignored', start: 1, end: 2 },
  { id: 'gap', kind: 'unlabeledSpeech', text: 'ignored', start: 2, end: 3 },
  { id: 'cut', kind: 'word', text: 'cut text', start: 3, end: 4 },
  { id: 'long', kind: 'word', text: 'a'.repeat(99) + '😀tail', start: 4, end: 5 }
]
for (const feature of ['clipFinder', 'aiTighten']) {
  const options = { feature, cutWordIds: ['cut'], scope: feature === 'aiTighten' ? [0, 3] : null, maxWordTextLength: clipFinder.limits.maxWordTextLength }
  const expected = reference.prepareEntries(preparationItems, options)
  equal(expected.map(entry => entry.index), feature === 'clipFinder' ? [0, 1, 2, 3, 4] : [0, 1], `${feature} preparation`)
  add('extensions', `prepare-${feature}`, 'prepare-entries', { items: preparationItems, options }, expected, 'doc/spec/ai.md §11.2, §12.2')
}
const whitespace = '\u0009\u000A\u000B\u000C\u000D\u0020\u00A0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF'
equal(reference.jsTrim(whitespace + 'inside' + whitespace), 'inside', 'explicit JS whitespace')
equal(reference.jsTrim('\u0085\u180E\u200Binside\u0085'), '\u0085\u180E\u200Binside\u0085', 'non-JS whitespace retained')
add('extensions', 'js-trim', 'string-helpers', { text: whitespace + 'inside' + whitespace, maxLength: 500 }, 'inside', 'doc/spec/ai.md §11.9')
add('extensions', 'non-js-whitespace', 'string-helpers', { text: '\u0085\u180E\u200Binside\u0085', maxLength: 500 }, '\u0085\u180E\u200Binside\u0085', 'doc/spec/ai.md §11.9')
add('extensions', 'instructions-surrogate-boundary', 'string-helpers', { text: ' '.repeat(3) + 'a'.repeat(499) + '😀tail ', maxLength: 500 }, 'a'.repeat(499), 'doc/spec/ai.md §11.1, §11.9')

for (const vector of tightenVectors) {
  const input = { entries: vector.entries, edits: vector.edits }
  equal(reference.verifyTighten(input, aiTighten), vector.expected, vector.id)
  add('tighten-verifier', vector.id, 'tighten-verifier', input, vector.expected, 'doc/spec/ai.md §13.6')
}
const verifierCases = [
  ['duplicate', t1Entries, [{ line: '[40-49]', keep: 'So we went to the store', kind: 'filler' }, { line: '[40-49]', keep: '', kind: 'repetition' }]],
  ['bad-kind', t1Entries, [{ line: '[40-49]', keep: '', kind: 'rewrite' }]],
  ['no-op', t1Entries, [{ line: '[40-49]', keep: 'So um we we went to the uh the store', kind: 'filler' }]],
  ['unicode-nfc-and-case', entries(['E\u0301LAN', 'um', 'İ.', 'ΣΟΣ.']), [{ line: '[0-2]', keep: 'élan i\u0307', kind: 'filler' }]],
  ['whole-line-review', entries(Array.from({ length: 13 }, (_, index) => `word${index}`)), [{ line: '[0-12]', keep: '', kind: 'false_start' }]],
  ['leading-punctuation', entries(['—', 'um', 'yes.']), [{ line: '[0-2]', keep: 'yes', kind: 'filler' }]],
  ['punctuation-only-whole-line', entries(['—', '…']), [{ line: '[0-1]', keep: '', kind: 'false_start' }]],
  ['unicode-whitespace', entries(['So,', 'um', 'yes.']), [{ line: '[0-2]', keep: '\uFEFFso\u00A0yes\uFEFF', kind: 'filler' }]]
]
for (const [id, lineEntries, edits] of verifierCases) {
  const input = { entries: lineEntries, edits }
  add('tighten-verifier', id, 'tighten-verifier', input, reference.verifyTighten(input, aiTighten), 'doc/spec/ai.md §12.5')
}

const baselineOptions = (connector, clipBudget = null) => {
  if (connector.id === 'ollama') return { model: 'gemma4:12b', modelContext: 32768, capabilities: ['completion', 'thinking'], thinkingValues: [false, true] }
  if (connector.id === 'lmstudio') return { model: 'local-model' }
  if (connector.id === 'apple-foundation') return { macOSMajor: 27, clipBudget }
  if (connector.cli) return {
    supportedFlags: [...connector.cli.detect.help.requiredFlags, ...connector.cli.detect.help.optionalFlags],
    ...(connector.id === 'codex' ? { features: connector.cli.disableFeatures } : {})
  }
  return {}
}
const wireSet = (request, clipBudget = null) => Object.fromEntries(catalog.connectors.map(connector => [connector.id, renderConnector(request, connector, catalog, baselineOptions(connector, clipBudget))]))
const renderCase = (file, id, feature, words, lines, choice, instructions, window = null, extra = {}) => {
  const input = { transcript: 'F1', choice, instructions, window, language: 'en', ...extra }
  const request = canonicalRequest({ feature, words, lines, choice, instructions, window }, prompts)
  if (request.error) {
    add(file, id, 'render-request', input, request, 'doc/spec/ai.md §11.1')
    return
  }
  const clipBudget = feature === 'clipFinder' ? window?.maxClips ?? Math.max(clipFinder.limits.windowMinClips, Math.ceil(presets[choice].maxClips * clipFinder.limits.windowClipFactor)) : null
  input.connectorOptions = Object.fromEntries(catalog.connectors.map(connector => [connector.id, baselineOptions(connector, clipBudget)]))
  add(file, id, 'render-request', input, { request, connectors: wireSet(request, clipBudget) }, `doc/spec/ai.md §${feature === 'clipFinder' ? '11.4' : '12.4'}; §6`)
}
for (const preset of clipFinder.presets.filter(preset => preset.id !== 'bestTakes')) {
  const overlapSeconds = Math.min(preset.maxSeconds, clipFinder.limits.windowOverlapMaxSeconds)
  const windows = reference.packWindows(formattedF1.lines, { budget: 1000000, maxWords: 66, overlapSeconds })
  equal(windows.length, 2, `F1 multi-window rendering ${preset.id}`)
  const maxClips = Math.max(clipFinder.limits.windowMinClips, Math.ceil(preset.maxClips * clipFinder.limits.windowClipFactor / windows.length))
  for (const [variant, instructions] of [['plain', ''], ['instructions', '  Funny bits  ']]) {
    renderCase('clip-finder-requests', `${preset.id}-${variant}-single`, 'clipFinder', f1Words, formattedF1.lines, preset.id, instructions)
    if (preset.requiresInstructions && !instructions) {
      renderCase('clip-finder-requests', `${preset.id}-${variant}-multiple`, 'clipFinder', f1Words, formattedF1.lines, preset.id, instructions, { index: 0, count: 2, start: 0, end: 85.55, maxClips, lastEnd: null })
      continue
    }
    for (const [index, packed] of windows.entries()) {
      const lines = formattedF1.lines.slice(packed.firstLine, packed.lastLine + 1)
      const window = { index, count: windows.length, firstLine: packed.firstLine, lastLine: packed.lastLine, start: lines[0].start, end: lines.at(-1).end, maxClips, lastEnd: preset.id === 'topics' && index > 0 ? 18 : null }
      renderCase('clip-finder-requests', `${preset.id}-${variant}-part-${index + 1}`, 'clipFinder', f1Words, lines, preset.id, instructions, window)
    }
  }
}
renderCase('clip-finder-requests', 'issue-27-custom-story-schema', 'clipFinder', f1Words, formattedF1.lines, 'custom', issue27Instruction)
renderCase('clip-finder-requests', 'pricing-single-part-schema', 'clipFinder', f1Words, formattedF1.lines, 'best', 'clips about pricing')
for (const strength of aiTighten.request.strengths) {
  for (const [variant, instructions] of [['plain', ''], ['instructions', '  Keep names and numbers.  ']]) {
    renderCase('ai-tighten-requests', `${strength.id}-${variant}-single`, 'aiTighten', f1Words, formattedF1.lines, strength.id, instructions)
    for (const [index, [firstLine, lastLine]] of [[0, 7], [8, 8]].entries()) {
      const lines = formattedF1.lines.slice(firstLine, lastLine + 1)
      const window = { index, count: 2, firstLine, lastLine, start: lines[0].start, end: lines.at(-1).end }
      renderCase('ai-tighten-requests', `${strength.id}-${variant}-part-${index + 1}`, 'aiTighten', f1Words, lines, strength.id, instructions, window)
    }
  }
}
const sparseEntries = reference.prepareEntries(preparationItems, { feature: 'aiTighten', cutWordIds: ['cut'] })
const sparseLines = reference.formatTranscript(sparseEntries).lines
renderCase('ai-tighten-requests', 'sparse-absolute-indices', 'aiTighten', sparseEntries, sparseLines, 'normal', '', null, { transcript: null, entries: sparseEntries })
for (const [feature, limit, choice, filename] of [['clipFinder', 500, 'custom', 'clip-finder-requests'], ['aiTighten', 200, 'normal', 'ai-tighten-requests']]) {
  renderCase(filename, 'utf16-user-instruction-limit', feature, f1Words, formattedF1.lines, choice, '\uFEFF' + 'x'.repeat(limit - 1) + '😀ignored\uFEFF')
}

// voice-lab §8.9.1: the rewrite request renders its length budget. Times are exact binary64 so inputs stay readable.
// Both Cores estimate with the catalog's bytes per token, which must be the 2.2 of est() (ai.md §11.5).
equal(catalog.policy.tokenEstimate.utf8BytesPerToken, 2.2, 'the Voice Lab estimate uses est()')
const codePoints = (...values) => String.fromCodePoint(...values)
const timedWords = text => text.split(' ').map((word, index) => ({ id: `w${index}`, text: word, start: index * 0.5, end: index * 0.5 + 0.4 }))
const passageWords = timedWords('So we basically shipped the new editor last week, and it is faster.')
const englishTake = timedWords('Hello and welcome back. Today I will show you the new editor.')
const estonianTake = timedWords('Tere! T' + codePoints(0xE4) + 'na n' + codePoints(0xE4) + 'itan, kuidas uus montaa' + codePoints(0x17E) + ' t' + codePoints(0xF6, 0xF6) + 'tab.')
const decomposedTake = timedWords('Uus montaaz' + codePoints(0x30C) + ' to' + codePoints(0x308) + 'o' + codePoints(0x308) + 'tab kiiresti ' + codePoints(0x1F680))
const rewriteCases = [
  ['passage-instruction', 'passage', 'en', passageWords, 'Say it was two weeks ago.', 2.35, 27, 30],
  ['passage-plain', 'passage', 'en', passageWords, '', 12.25, 150, 158],
  ['passage-whitespace-instruction', 'passage', 'en', passageWords, ' \n\t' + codePoints(0x3000), 4.1, 52, 55],
  ['passage-trimmed-instruction', 'passage', 'en', passageWords, '  Make it friendlier.  ' + codePoints(0xFEFF), 4.1, 52, 55],
  ['full-take-instruction-equal-range', 'fullTake', 'et', estonianTake, 'Tee see l' + codePoints(0xFC) + 'hemaks.', 0.95, 12, 12],
  ['full-take-plain-upper-bounds', 'fullTake', 'en', englishTake, '', 600, 1, 5000],
  ['full-take-decomposed-source', 'fullTake', 'et', decomposedTake, 'Hoia faktid.', 3.05, 30, 34]
]
// ai.md §12.8 preflight for the shared runners' stub connector, OpenAI, which has no output cap of its own: the output cap,
// the tokens the send needs and the smallest context that holds them.
equal(connectors.openai.maxOutputTokensCap, undefined, 'the stub connector has no output cap')
const voiceLabPreflight = (request, source, prompt) => {
  const sourceTokens = reference.estimateTokens(source)
  const maxOutputTokens = Math.min(prompt.maxOutputTokens, Math.max(512, Math.ceil(sourceTokens * 1.5)))
  assert(maxOutputTokens >= sourceTokens, 'the output cap holds the source')
  const required = reference.estimateTokens(request.system + request.cachedBlock + request.instruction + JSON.stringify(request.schema)) + maxOutputTokens + 64
  let smallestContext = 512
  while (required > Math.floor(smallestContext * catalog.policy.tokenEstimate.contextSafetyFactor)) smallestContext += 1
  return { sourceTokens, maxOutputTokens, required, smallestContext }
}
for (const [id, scope, language, sourceWords, instruction, targetSeconds, minChars, maxChars] of rewriteCases) {
  const input = { scope, language, instruction, targetSeconds, minChars, maxChars, sourceWords }
  const request = voiceRewriteRequest(input, voiceLabPrompts.voiceRewrite)
  const preflight = voiceLabPreflight(request, sourceWords.map(word => word.text).join(' '), voiceLabPrompts.voiceRewrite)
  add('voice-rewrite-requests', id, 'voice-rewrite-request', input, { request, estimate: voiceLabEstimate(request), preflight }, 'doc/spec/voice-lab.md §8.9.1')
}
const renderedRewrites = datasets.get('voice-rewrite-requests')
equal(renderedRewrites[0].expected.request.instruction, 'USER EDIT REQUEST:\nSay it was two weeks ago.\n\nReturn rewritten spoken words for the entire selected source.\nLength: the selected words take about 2.4 seconds in the video, and the new words get no more time than that: at most 30 letters and digits (spaces and punctuation are not counted). Fewer is fine; about 27 keeps the same length. Never pad to reach a length.', 'rewrite length instruction')
equal(renderedRewrites[0].expected.request.cachedBlock, 'SOURCE TRANSCRIPT (passage, en):\nSo we basically shipped the new editor last week, and it is faster.', 'rewrite source block')
equal(renderedRewrites.map(test => test.expected.request.instruction.match(/about (\S+) seconds/)[1]), ['2.4', '12.3', '4.1', '4.1', '0.9', '600.0', '3.0'], 'rewrite targetSeconds uses toFixed1')
equal(renderedRewrites[2].expected.request.instruction.startsWith('Return rewritten'), true, 'a whitespace-only request is left out')
for (const scope of ['passage', 'fullTake']) for (const withRequest of [true, false]) {
  assert(renderedRewrites.some(test => test.input.scope === scope && Boolean(reference.jsTrim(test.input.instruction)) === withRequest), `rewrite coverage: ${scope}, request ${withRequest}`)
}
assert(new Set(renderedRewrites.map(test => [test.input.targetSeconds, test.input.minChars, test.input.maxChars].join('/'))).size >= 3, 'at least three budgets')
assert(renderedRewrites.some(test => test.input.minChars === test.input.maxChars), 'a budget with minChars == maxChars')

// voice-lab §8.2.1: both Rewrite replies may carry at most four AI-suggested next steps; ordinals stay optional.
const nextActionsSchema = { type: 'array', items: { type: 'object', additionalProperties: false, required: ['label', 'instruction'],
  properties: { label: { type: 'string' }, instruction: { type: 'string' }, ordinals: { type: 'array', items: { type: 'integer' } } } } }
equal(voiceLabPrompts.voiceRewrite.schema.properties.nextActions, nextActionsSchema, 'voice_rewrite_proposal next steps')
// voice-lab §8.1 "Fix with AI": the clip finder's lines (ai.md §11.3), each with a synthetic character range.
const patchSchema = { type: 'object', additionalProperties: false, required: ['edits'], properties: { edits: { type: 'array', items: {
  type: 'object', additionalProperties: false, required: ['line', 'text', 'reason'],
  properties: { line: { type: 'string' }, text: { type: 'string' }, reason: { type: 'string' }, audioTags: {
    type: 'array', items: { type: 'object', additionalProperties: false, required: ['beforeToken', 'tag'],
      properties: { beforeToken: { type: 'integer' }, tag: { type: 'string' } } }
  } } } }, nextActions: nextActionsSchema } }
equal(voiceLabPrompts.patchRewrite.schema, patchSchema, 'patch_edits is the voice-lab §8.1 schema')
equal(voiceLabPrompts.patchRewrite.schemaName, 'patch_edits', 'Fix with AI schema name')
const indexed = (first, timed) => timed.map(([text, start, end], offset) => ({ index: first + offset, text, start, end }))
const plainEntries = entries => entries.map(({ index, text, start, end }) => ({ index, text, start, end }))
const shortTake = indexed(40, [['So', 0, 0.2], ['last', 0.25, 0.5], ['year,', 0.55, 0.9], ['in', 0.95, 1.05], ['2024,', 1.1, 1.6], ['we', 1.65, 1.8],
  ['moved', 1.85, 2.2], ['to', 2.25, 2.35], ['Tartu.', 2.4, 2.9], ['The', 3, 3.15], ['new', 3.2, 3.4], ['studio', 3.45, 3.9], ['is', 3.95, 4.05],
  ['bigger.', 4.1, 4.6], ['Come', 6.5, 6.8], ['and', 6.85, 7], ['visit', 7.05, 7.4], ['us.', 7.45, 7.8]])
const estonianLines = indexed(0, [['Tere!', 0, 0.4], ['Ta' + codePoints(0x308) + 'na', 0.5, 0.8], ['na' + codePoints(0x308) + 'itan', 0.85, 1.2],
  ['uut', 1.25, 1.5], ['montaaz' + codePoints(0x30C) + 'i.', 1.55, 2.2], ['See', 4, 4.2], ['on', 4.25, 4.4], ['kiire.', 4.45, 5]])
// Synthetic ranges: three characters a word, plus a spread.
const rangesFor = (entries, spread) => reference.formatTranscript(entries).lines.map(line => {
  const words = line.lastPos - line.firstPos + 1
  return { line: `[${line.firstIndex}-${line.lastIndex}]`, minChars: 3 * words, maxChars: 3 * words + spread }
})
const patchCases = [
  ['short-take', shortTake, [['[40-48]', 27, 31], ['[49-53]', 17, 21], ['[54-57]', 12, 15]], "I said 2024; it's 2025.", 'en'],
  ['short-take-equal-ranges-trimmed-instruction', shortTake, [['[40-48]', 30, 30], ['[49-53]', 20, 20], ['[54-57]', 14, 14]],
    "  I said 2024; it's 2025.  " + codePoints(0xFEFF), 'en'],
  ['f1-transcript', plainEntries(f1Words), null, 'Say "fast and tidy" instead of "Fast and clean".', 'en'],
  ['sparse-indices', plainEntries(sparseEntries), null, 'Drop the filler word.', 'en'],
  ['estonian-decomposed', estonianLines, null, codePoints(0xDC) + 'tle, et see oli eile.', 'et']
]
for (const [id, entries, fixed, instruction, language] of patchCases) {
  const ranges = fixed ? fixed.map(([line, minChars, maxChars]) => ({ line, minChars, maxChars })) : rangesFor(entries, 4)
  const input = { language, instruction, ranges, entries }
  const request = patchRewriteRequest(input, voiceLabPrompts.patchRewrite)
  const preflight = voiceLabPreflight(request, reference.formatTranscript(entries).rendered, voiceLabPrompts.patchRewrite)
  add('patch-rewrite-requests', id, 'patch-rewrite-request', input, { request, estimate: voiceLabEstimate(request), preflight }, 'doc/spec/voice-lab.md §8.1')
}
const renderedPatches = datasets.get('patch-rewrite-requests')
equal(renderedPatches[0].expected.request.cachedBlock, '<transcript>\n[40-48] 0:00 So last year, in 2024, we moved to Tartu.\n[49-53] 0:03 The new studio is bigger.\n(pause 1.9s)\n[54-57] 0:06 Come and visit us.\n</transcript>', 'patch transcript block')
equal(renderedPatches[0].expected.request.instruction, "Never make a change take longer to say than the words it replaces; shorter is fine.\nLetters and digits allowed in the new text of each line, not counting spaces and punctuation (the second number is the most; fewer is fine):\n[40-48] 27 to 31\n[49-53] 17 to 21\n[54-57] 12 to 15\n\nInstruction: I said 2024; it's 2025.", 'patch request instruction')
equal(renderedPatches[1].expected.request.instruction.endsWith("[54-57] 14 to 14\n\nInstruction: I said 2024; it's 2025."), true, 'patch instruction is trimmed')
equal(renderedPatches[2].expected.request.cachedBlock, clipFinder.transcriptBlock.prefix + f1Rendered + clipFinder.transcriptBlock.suffix, 'patch block is the clip finder block')

// ai.md §4.5 and §6.8: the Claude CLI's result envelope is one strict JSON value of at most 512 levels, read whole after jsTrim
// with no code fence or balanced-object scan. The reply inside it, as structured_output or as result text, is read as every
// reply is, at most 64 levels deep. The stop reason maps max_tokens to truncated and refusal to refused.
const backslash = String.fromCharCode(92)
const nestedArrays = levels => '['.repeat(levels) + ']'.repeat(levels)
const fineReply = '{"rewrite":"Fine."}'
const deepReply = levels => '{"rewrite":"Fine.","x":' + nestedArrays(levels - 1) + '}'
const claudeResult = ({ result = '', structured = fineReply, stop = 'end_turn', extra = '' } = {}) =>
  '{"type":"result","subtype":"success","is_error":false,"result":' + JSON.stringify(result) +
  (structured === null ? '' : ',"structured_output":' + structured) + (stop === null ? '' : ',"stop_reason":' + JSON.stringify(stop)) +
  ',"modelUsage":{"claude-sonnet-5-5":{"inputTokens":12,"outputTokens":9}},"usage":{"input_tokens":12,"output_tokens":9}' + extra + '}'
const depthOf = value => value !== null && typeof value === 'object'
  ? 1 + Object.values(value).reduce((deepest, item) => Math.max(deepest, depthOf(item)), 0) : 0
const answered = { rewrite: 'Fine.', model: 'claude-sonnet-5-5' }
const cliReplies = [
  ['end-turn-structured-output', 'end_turn: the structured_output object is the reply.', claudeResult(), answered],
  ['end-turn-text-reply', 'With no structured_output, the result text is read as a reply.', claudeResult({ result: fineReply, structured: null }), answered],
  ['end-turn-fenced-text-reply', 'A reply text may sit in a code fence (ai.md §4.5).', claudeResult({ result: '```json\n' + fineReply + '\n```', structured: null }), answered],
  ['no-stop-reason', 'With no stop reason the reply is complete.', claudeResult({ stop: null }), answered],
  ['max-tokens', 'max_tokens is truncated, whatever the reply holds.', claudeResult({ stop: 'max_tokens' }), { error: 'truncated' }],
  ['refusal', 'refusal is refused, with no category.', claudeResult({ stop: 'refusal' }), { error: 'refused' }],
  ['reply-object-of-64-levels', 'A structured_output of 64 levels, in an envelope of 65.', claudeResult({ structured: deepReply(64) }), answered],
  ['reply-object-of-65-levels', 'A structured_output of 65 levels, in an envelope of 66, is invalid output.', claudeResult({ structured: deepReply(65) }), { error: 'invalidOutput' }],
  ['reply-text-of-65-levels', 'The same reply as result text is invalid output too.', claudeResult({ result: deepReply(65), structured: null }), { error: 'invalidOutput' }],
  ['envelope-of-512-levels', 'An envelope of 512 levels is read.', claudeResult({ extra: ',"x":' + nestedArrays(511) }), answered],
  ['envelope-of-513-levels', 'An envelope of 513 levels is no envelope, so the CLI failed.', claudeResult({ extra: ',"x":' + nestedArrays(512) }), { error: 'cliFailed' }],
  ['envelope-after-byte-order-mark', 'jsTrim drops a leading byte order mark and a final line break.', String.fromCodePoint(0xFEFF) + claudeResult() + '\n', answered],
  ['envelope-in-code-fence', 'An envelope gets no code fence scan.', '```json\n' + claudeResult() + '\n```', { error: 'cliFailed' }],
  ['envelope-after-prose', 'Nor a balanced-object scan.', 'Done: ' + claudeResult(), { error: 'cliFailed' }],
  ['envelope-with-unpaired-surrogate', 'An envelope is strict too: an unpaired surrogate escape in a key nobody reads.', claudeResult({ extra: ',"x":"' + backslash + 'ud800"' }), { error: 'cliFailed' }],
  ['envelope-with-zero-exponent', 'An exact zero with an exponent is a valid number.', claudeResult({ extra: ',"x":0e1' }), answered],
  ['envelope-with-repeated-type', 'A repeated key keeps its first value.', claudeResult({ extra: ',"type":"other"' }), answered]
]
for (const [id, notes, stdout, expected] of cliReplies) {
  add('cli-replies', id, 'cli-reply', { connector: 'claude-code', model: 'sonnet', schema: voiceLabPrompts.voiceRewrite.schema, stdout }, expected, 'doc/spec/ai.md §4.5; §6.8', notes)
}
const replyCase = id => datasets.get('cli-replies').find(test => test.id === id).input.stdout
equal(depthOf(JSON.parse(replyCase('reply-object-of-64-levels'))), 65, 'a 64-level reply in a 65-level envelope')
equal(depthOf(JSON.parse(replyCase('reply-object-of-64-levels')).structured_output), 64, 'a 64-level reply')
equal(depthOf(JSON.parse(replyCase('reply-object-of-65-levels')).structured_output), 65, 'a 65-level reply')
equal(depthOf(JSON.parse(JSON.parse(replyCase('reply-text-of-65-levels')).result)), 65, 'a 65-level reply text')
equal(depthOf(JSON.parse(replyCase('envelope-of-512-levels'))), 512, 'a 512-level envelope')
equal(depthOf(JSON.parse(replyCase('envelope-of-513-levels'))), 513, 'a 513-level envelope')
equal(JSON.parse(replyCase('envelope-with-unpaired-surrogate')).x, String.fromCharCode(0xD800), 'the escape is an unpaired surrogate')
const numberToken = length => '0.' + '0'.repeat(length - 2)
for (const length of [1024, 1025]) {
  add('cli-replies', 'number-envelope-' + length, 'cli-reply', {
    connector: 'claude-code', model: 'sonnet', schema: voiceLabPrompts.voiceRewrite.schema,
    stdout: claudeResult({ extra: ',"x":' + numberToken(length) })
  }, length === 1024 ? answered : { error: 'cliFailed' }, 'doc/spec/ai.md §4.5', 'The number token is ' + length + ' ASCII bytes.')
  add('cli-replies', 'number-reply-' + length, 'cli-reply', {
    connector: 'claude-code', model: 'sonnet', schema: voiceLabPrompts.voiceRewrite.schema,
    stdout: claudeResult({ result: '{"rewrite":"Fine.","x":' + numberToken(length) + '}', structured: null })
  }, length === 1024 ? answered : { error: 'invalidOutput' }, 'doc/spec/ai.md §4.5', 'The reply number has the same bound as an envelope.')
}
const withUsage = usage => {
  const result = JSON.parse(claudeResult())
  result.modelUsage = usage
  return JSON.stringify(result)
}
for (const [id, usage, model] of [
  ['model-usage-tie', { 'claude-z': { outputTokens: 9 }, 'claude-a': { outputTokens: 9 } }, 'claude-a'],
  ['model-usage-tie-utf8', { [String.fromCodePoint(0x10000)]: { outputTokens: 9 }, [String.fromCodePoint(0xE000)]: { outputTokens: 9 } }, String.fromCodePoint(0xE000)],
  ['model-usage-snake-case', { 'claude-a': { output_tokens: 10 }, 'claude-z': { outputTokens: 9 } }, 'claude-a']
]) add('cli-replies', id, 'cli-reply', { connector: 'claude-code', model: 'sonnet', schema: voiceLabPrompts.voiceRewrite.schema,
  stdout: withUsage(usage) }, { rewrite: 'Fine.', model }, 'doc/spec/ai.md §6.8; §12.8', 'Most output tokens wins; ties use the smallest UTF-8 key.')
for (const [id, stdout] of [
  ['non-envelope-signed-out-stderr', 'not an envelope'],
  ['wrong-type-field', '{"type":false,"is_error":false}'],
  ['wrong-is-error-field', '{"type":"result","is_error":"false"}']
]) add('cli-replies', id, 'cli-reply', { connector: 'claude-code', model: 'sonnet', schema: voiceLabPrompts.voiceRewrite.schema,
  stdout, stderr: 'Invalid API key' + String.fromCharCode(10) + 'ignored second line' }, { error: 'cliSignedOut' },
  'doc/spec/ai.md §4.5; §6.8', 'A malformed envelope classifies only its selected stderr diagnostic.')
const codexExec = JSON.stringify({ type: 'item.completed', item: { type: 'agent_message', text: fineReply } })
const codexComplete = JSON.stringify({ type: 'turn.completed', usage: { input_tokens: 12, output_tokens: 9 } })
const codexModels = JSON.stringify({ id: 2, result: { data: [{ id: 'listed', supportedReasoningEfforts: [{ reasoningEffort: 'medium' }] }] } })
const codexFailure = message => JSON.stringify({ type: 'turn.failed', error: { message } })
const codexMarkers = connectors.codex.cli
const overloadMarker = codexMarkers.overloadMarkers[0].toUpperCase()
for (const [id, message, error] of [
  ['codex-overload-marker', overloadMarker, 'overloaded'],
  ['codex-limit-before-overload', overloadMarker + ' ' + codexMarkers.limitMarkers[0], 'planLimit'],
  ['codex-overload-before-model', codexMarkers.modelErrorMarkers[0] + ' ' + overloadMarker, 'overloaded'],
  ['codex-auth-before-limit', codexMarkers.limitMarkers[0] + ' ' + codexMarkers.authErrorMarkers[0], 'cliSignedOut'],
  ['codex-model-before-context', 'context window ' + codexMarkers.modelErrorMarkers[0], 'modelNotFound'],
  ['codex-context-window', 'CONTEXT WINDOW exceeded', 'contextTooLong'],
  ['codex-context-length', 'Context length exceeded', 'contextTooLong'],
  ['codex-prompt-too-long-cli-failed', 'prompt is too long', 'cliFailed'],
  ['codex-disk-quota', 'Disk quota exceeded writing session.log', 'cliFailed'],
  ['codex-windows-quota', 'Not enough quota is available to process this command', 'cliFailed'],
  ['codex-billing-quota', 'Quota exceeded. Check your plan and billing details.', 'planLimit']
]) add('cli-replies', id, 'cli-reply', { connector: 'codex', model: 'default', schema: voiceLabPrompts.voiceRewrite.schema,
  stdout: codexFailure(message) }, { error }, 'doc/spec/ai.md §6.9 step 3',
  'First matching category wins; prompt is too long matches no Codex catalog marker and contains no context.')
for (const [id, fallbackStdout, expected] of [
  ['codex-overloaded-fallback', codexExec + '\n' + codexComplete,
    { rewrite: 'Fine.', model: connectors.codex.fallbackOrder[0], usedFallback: true }],
  ['codex-overloaded-fallback-fails', codexFailure(overloadMarker), { error: 'overloaded' }]
]) add('cli-replies', id, 'cli-reply', { connector: 'codex', mode: 'runner', model: 'gpt-6.1-sol',
  schema: voiceLabPrompts.voiceRewrite.schema, stdout: codexFailure(overloadMarker), fallbackStdout },
  { ...expected, generationModels: ['gpt-6.1-sol', connectors.codex.fallbackOrder[0]] }, 'doc/spec/ai.md §4.3; §6.9 step 5',
  'A Test request runs the primary and exactly one fallback, including when the fallback is overloaded too.')
for (const [id, status, expected] of [
  ['claude-api-status-fraction', '529.5', { error: 'cliFailed', message: 'Request failed.' }],
  ['claude-api-status-string', '"529"', { error: 'cliFailed', message: 'Request failed.' }],
  ['claude-api-status-integral-float', '529.0', { error: 'overloaded' }]
]) add('cli-replies', id, 'cli-reply', { connector: 'claude-code', model: 'sonnet', schema: voiceLabPrompts.voiceRewrite.schema,
  stdout: '{"type":"result","is_error":true,"result":"Request failed.","api_error_status":' + status + '}' }, expected,
  'doc/spec/ai.md §4.5; §6.8', 'An optional integer accepts an integral number, not a fraction or a string.')
for (const [id, message, status, error] of [
  ['claude-auth-marker-overload-status', 'Not logged in', '529', 'cliSignedOut'],
  ['claude-auth-marker-overload-float-status', 'Not logged in', '529.0', 'cliSignedOut'],
  ['claude-limit-marker-auth-status', 'Usage limit reached', '401', 'cliSignedOut'],
  ['claude-overload-marker-limit-status', 'Overloaded', '429', 'planLimit'],
  // The real reply of Claude Code 2.1.357 with an expired sign-in: no status, and none of its other sign-in words.
  ['claude-expired-sign-in', 'Failed to authenticate: OAuth session expired and could not be refreshed', 'null', 'cliSignedOut'],
  ['claude-sign-in-check-offline', 'Failed to authenticate: getaddrinfo ENOTFOUND api.anthropic.com', 'null', 'cliNetworkUnreachable'],
  ['claude-disk-quota', 'Disk quota limit reached writing session.log', 'null', 'cliFailed'],
  ['claude-disc-quota', 'Disc quota exceeded', 'null', 'cliFailed']
]) add('cli-replies', id, 'cli-reply', { connector: 'claude-code', model: 'sonnet', schema: voiceLabPrompts.voiceRewrite.schema,
  stdout: '{"type":"result","is_error":true,"result":' + JSON.stringify(message) + ',"api_error_status":' + status + '}' },
{ error }, 'doc/spec/ai.md §6.8', 'The first category in list order matching a marker or status wins.')
add('cli-replies', 'claude-model-usage-integral-float', 'cli-reply', { connector: 'claude-code', model: 'sonnet',
  schema: voiceLabPrompts.voiceRewrite.schema, stdout: claudeResult().replace('"outputTokens":9', '"outputTokens":9.0') }, answered,
  'doc/spec/ai.md §6.8', 'Integral float usage is an integer too.')
for (const [suffix, token, count, model] of [
  ['above-int32', '2147483648.0', 2147483648, 'claude-sonnet-5-5'],
  ['binary64-exact', '9007199254740992.0', 9007199254740992, 'claude-sonnet-5-5'],
  ['out-of-range', '9.3e18', null, 'claude-haiku-5-5'],
  ['negative', '-1.0', -1, 'claude-haiku-5-5'],
  ['minimum', '-9223372036854775808.0', -9223372036854775808, 'claude-haiku-5-5'],
  ['below-minimum', '-9.3e18', null, 'claude-haiku-5-5'],
  ['maximum-binary64', '9223372036854774784.0', 9223372036854774784, 'claude-sonnet-5-5'],
  ['rounded-upper-bound', '9223372036854775807', null, 'claude-haiku-5-5']
]) add('cli-replies', 'claude-integer-' + suffix, 'cli-reply', { connector: 'claude-code', model: 'sonnet',
  schema: voiceLabPrompts.voiceRewrite.schema, stdout: '{"type":"result","is_error":false,"structured_output":' + fineReply +
    ',"modelUsage":{"claude-sonnet-5-5":{"outputTokens":' + token + '},"claude-haiku-5-5":{"outputTokens":5}},' +
    '"usage":{"input_tokens":' + token + ',"output_tokens":' + token + ',"cache_read_input_tokens":' + token + ',"cache_creation_input_tokens":' + token + '}}'
}, { rewrite: 'Fine.', model, usage: { input: count, output: count, cacheRead: count, cacheWrite: count } },
'doc/spec/ai.md §4.5; §6.8', 'Ranking and every recorded usage count use integral binary64 values in the signed 64-bit range.')
for (const [suffix, token, count] of [['wide', '9007199254740992.0', 9007199254740992], ['out-of-range', '9.3e18', null]]) {
  add('cli-replies', 'codex-integer-usage-' + suffix, 'cli-reply', { connector: 'codex', model: 'default',
    schema: voiceLabPrompts.voiceRewrite.schema, stdout: codexExec + '\n{"type":"turn.completed","usage":{"input_tokens":' + token +
      ',"output_tokens":' + token + ',"cached_input_tokens":' + token + '}}'
  }, { rewrite: 'Fine.', model: 'default', usage: { input: count, output: count, cacheRead: count, cacheWrite: null } },
  'doc/spec/ai.md §4.5; §6.9', 'Codex recorded usage uses the same signed 64-bit range as Claude.')
}
for (const [suffix, token] of [['integral', '9007199254740992.0'], ['out-of-range', '9.3e18']]) {
  add('cli-replies', 'codex-cache-write-ignored-' + suffix, 'cli-reply', { connector: 'codex', model: 'default',
    schema: voiceLabPrompts.voiceRewrite.schema, stdout: codexExec + '\n{"type":"turn.completed","usage":{"input_tokens":12,' +
      '"cached_input_tokens":3,"output_tokens":9,"cache_write_input_tokens":' + token + '}}'
  }, { rewrite: 'Fine.', model: 'default', usage: { input: 12, output: 9, cacheRead: 3, cacheWrite: null } },
  'doc/spec/ai.md §6.9 step 4', 'Codex ignores cache_write_input_tokens regardless of its value; Claude usage is unchanged.')
}
for (const [id, stdout, expected] of [
  ['codex-turn-failed-string-error', codexComplete + '\n' + JSON.stringify({ type: 'turn.failed', error: 'not an object' }), { error: 'cliFailed', message: 'No result.' }],
  ['codex-numeric-event-type', JSON.stringify({ type: 42 }) + '\n' + codexExec + '\n' + codexComplete, { rewrite: 'Fine.', model: 'default' }],
  ['codex-wrong-error-message', JSON.stringify({ type: 'turn.failed', error: { message: 42 } }), { error: 'cliFailed', message: 'No result.' }],
  ['codex-wrong-message', JSON.stringify({ type: 'error', message: 'Earlier error.' }) + '\n' + JSON.stringify({ type: 'error', message: 42 }), { error: 'cliFailed', message: 'Earlier error.' }],
  ['codex-wrong-item-fields', [
    { type: 'item.completed', item: 'not an object' },
    { type: 'item.completed', item: { type: 42, text: fineReply } },
    { type: 'item.completed', item: { type: 'agent_message', text: 42 } }
  ].map(event => JSON.stringify(event)).join('\n') + '\n' + codexExec + '\n' + codexComplete, { rewrite: 'Fine.', model: 'default' }]
]) add('cli-replies', id, 'cli-reply', { connector: 'codex', model: 'default', schema: voiceLabPrompts.voiceRewrite.schema,
  stdout, stderr: 'No result.' }, expected, 'doc/spec/ai.md §4.5; §6.9', 'Optional fields of the wrong JSON type are absent; turn.failed still fails.')
add('cli-replies', 'codex-app-server-wrong-optional-fields', 'cli-reply', { connector: 'codex', mode: 'app-server', model: 'default',
  stdout: JSON.stringify({ id: 2, result: { data: [42, { id: 42 },
    { id: 'listed', hidden: 'false', displayName: 42, supportedReasoningEfforts: [42, { reasoningEffort: 42 }, { reasoningEffort: 'medium' }] }] } }) },
  { models: ['default', 'listed'] }, 'doc/spec/ai.md §4.5; §6.9', 'Model metadata obeys the same optional-field rule.')
const codexMalformedModels = JSON.stringify({ id: 2, result: 'not an object' })
for (const [id, stdout, models] of [
  ['codex-app-server-valid-then-malformed', codexModels + '\n' + codexMalformedModels, ['default', 'listed']],
  ['codex-app-server-malformed-then-valid', codexMalformedModels + '\n' + codexModels, connectors.codex.models.map(model => model.id)],
  ['codex-app-server-integral-float-id', '{"id":2.5,"result":"ignored"}\n{"id":9.3e18,"result":"ignored"}\n' +
    codexModels.replace('"id":2', '"id":2.0') + '\n' + codexMalformedModels, ['default', 'listed']]
]) add('cli-replies', id, 'cli-reply', { connector: 'codex', mode: 'app-server', model: 'default', stdout }, { models },
'doc/spec/ai.md §4.5; §6.10', 'The first response with an integral request id decides; duplicates cannot replace or repair it.')
for (const [ending, suffix] of [['crlf', String.fromCharCode(13, 10)], ['trailing-cr', String.fromCharCode(13)]]) {
  add('cli-replies', 'codex-exec-' + ending, 'cli-reply', { connector: 'codex', mode: 'exec', model: 'default',
    schema: voiceLabPrompts.voiceRewrite.schema, stdout: codexExec + String.fromCharCode(13, 10) + codexComplete + suffix },
    { rewrite: 'Fine.', model: 'default' }, 'doc/spec/ai.md §4.5; §6.9', 'Split at LF only; jsTrim handles the remaining CR.')
  add('cli-replies', 'codex-app-server-' + ending, 'cli-reply', { connector: 'codex', mode: 'app-server', model: 'default',
    stdout: JSON.stringify({ id: 1, result: {} }) + String.fromCharCode(13, 10) + codexModels + suffix },
    { models: ['default', 'listed'] }, 'doc/spec/ai.md §4.5; §6.9', 'App-server lines obey the same LF-only rule.')
}
for (const [id, input, expected] of [
  ['codex-exec-unicode-line-separator', { mode: 'exec', schema: voiceLabPrompts.voiceRewrite.schema,
    stdout: JSON.stringify({ type: 'item.completed', item: { type: 'agent_message', text: JSON.stringify({ rewrite: 'Fine.' + String.fromCodePoint(0x2028) + 'More.' }) } }) + String.fromCharCode(10) + codexComplete },
    { rewrite: 'Fine.' + String.fromCodePoint(0x2028) + 'More.', model: 'default' }],
  ['codex-app-server-unicode-line-separator', { mode: 'app-server', stdout: JSON.stringify({ id: 2, result: { data: [{ id: 'listed', displayName: 'Listed' + String.fromCodePoint(0x2028) + 'model' }] } }) },
    { models: ['default', 'listed'] }],
  ['codex-exec-bom', { mode: 'exec', schema: voiceLabPrompts.voiceRewrite.schema, stdout: String.fromCodePoint(0xFEFF) + codexExec + String.fromCharCode(10) + codexComplete },
    { rewrite: 'Fine.', model: 'default' }],
  ['codex-app-server-bom', { mode: 'app-server', stdout: String.fromCodePoint(0xFEFF) + codexModels }, { models: ['default', 'listed'] }]
]) add('cli-replies', id, 'cli-reply', { connector: 'codex', model: 'default', ...input }, expected,
  'doc/spec/ai.md §4.5; §6.9', 'LF alone separates envelopes; jsTrim removes a BOM and a Unicode line separator inside a string stays in it.')
const datasetSources = { 'voice-rewrite-requests': voiceLabSources('voiceRewrite'), 'patch-rewrite-requests': voiceLabSources('patchRewrite'),
  'connector-requests': { ...sourceHashes, [autopilotPath]: sha256(autopilotBytes), [autopilotOutlinePath]: sha256(autopilotOutlineBytes), [voiceLabPaths.voiceRewrite]: voiceLabSources('voiceRewrite')[voiceLabPaths.voiceRewrite], ...voiceLabSources('patchRewrite') },
  'cli-replies': { ...voiceLabSources('voiceRewrite'), 'shared/catalog/llm-providers.json': sourceHashes['shared/catalog/llm-providers.json'] } }
for (const [suffix, stderr, message, classified = 'cliFailed'] of [
  ['leading-blank', '\n  Request failed.  \nignored', 'Request failed.'],
  ['empty', '', 'The CLI exited without a result.'],
  ['crlf', ' \r\n  Request failed.  \r\nignored', 'Request failed.'],
  ['marker-second-line', '\n  Not logged in\nignored', 'Not logged in', 'cliSignedOut'],
  ['ignored-marker-second-line', 'Request failed.\nNot logged in', 'Request failed.'],
  ['whitespace-only', codePoints(0xFEFF, 0xA0) + '\r\n\t ', 'The CLI exited without a result.'],
  ['unicode-line-separator', 'Request failed.' + codePoints(0x2028) + 'Details.', 'Request failed.' + codePoints(0x2028) + 'Details.'],
  ['carriage-return', 'Request failed.\rDetails.', 'Request failed.\rDetails.']
]) {
  for (const [prefix, connector, stdout, error] of [
    ['claude-malformed', 'claude-code', 'not an envelope', classified],
    ['claude-error', 'claude-code', '{"type":"result","is_error":true}', classified],
    ['codex-error', 'codex', '{"type":"turn.failed"}', classified]
  ]) add('cli-replies', prefix + '-stderr-' + suffix, 'cli-reply', { connector, model: connector === 'codex' ? 'default' : 'sonnet',
    schema: voiceLabPrompts.voiceRewrite.schema, stdout, stderr }, { error, ...(error === 'cliFailed' ? { message } : {}) },
    'doc/spec/ai.md §6.8; §6.9; §6.10', 'LF-only splitting and jsTrim select the diagnostic before marker classification; malformed Claude envelopes use the same selected-line rule.')
}

const bestRequest = canonicalRequest({ feature: 'clipFinder', words: f1Words, lines: formattedF1.lines, choice: 'best' }, prompts)
const testRequest = { feature: 'test', system: catalog.testRequest.system, cachedBlock: null, instruction: catalog.testRequest.instruction, schemaName: catalog.testRequest.schemaName, schema: catalog.testRequest.schema, maxOutputTokens: catalog.testRequest.maxOutputTokens, effort: catalog.testRequest.effort, language: 'en' }
for (const connector of catalog.connectors) {
  const options = baselineOptions(connector)
  add('connector-requests', `connection-test-${connector.id}`, 'connector-request', { request: testRequest, connector: connector.id, options }, renderConnector(testRequest, connector, catalog, options), 'doc/spec/ai.md §10.2; §6')
}
// Exercise the actual schema file passed to Codex, including optional fields inside array items.
for (const name of ['voiceRewrite', 'patchRewrite']) {
  const { schemaName, schema } = voiceLabPrompts[name]
  const request = { ...testRequest, schemaName, schema }
  const expected = renderConnector(request, connectors.codex, catalog)
  const checkRequired = node => {
    if (node.properties) {
      equal([...node.required].sort(), Object.keys(node.properties).sort(), `${name}: Codex requires every property`)
      Object.values(node.properties).forEach(checkRequired)
    }
    if (node.items) checkRequired(node.items)
  }
  checkRequired(JSON.parse(expected.files['<io>/schema.json']))
  add('connector-requests', `codex-strict-${name}`, 'connector-request', { request, connector: 'codex', options: {} }, expected, 'doc/spec/ai.md §2.2; §6.9')
}
const autopilot = autopilotSchemaRequests(clipAutopilot, clipAutopilotOutline)
const momentFields = autopilot.moments.schema.properties.clips.items.properties
const planFields = autopilot.plan.schema.properties
equal(momentFields.kind.enum, ['stretch', 'story', 'showreel'], 'Autopilot moment shapes')
for (const parts of [momentFields.parts, planFields.parts]) {
  equal([parts.minItems, parts.maxItems, ...parts.items.required], [1, 10, 'startWord', 'endWord'], 'Autopilot parts contract')
}
assert(autopilot.plan.instruction.startsWith('Plan the clip made of these parts, in this order: words 45–64, 5–24.'))
for (const [stage, excerpt] of Object.entries(autopilot)) {
  reference.validateSchema(excerpt.schema)
  const request = { ...testRequest, ...excerpt }
  add('connector-requests', `codex-strict-autopilot-${stage}`, 'connector-request', { request, connector: 'codex', options: {} },
    renderConnector(request, connectors.codex, catalog), 'doc/spec/ai.md §6.9; §16', stage === 'moments' || stage === 'plan'
      ? 'Autopilot v12 schema and representative request text; connector replay only.' : 'Autopilot outline v1 and representative request text; connector replay only.')
}
const variants = [
  ['anthropic-no-fallback-beta', 'anthropic', { serverSideFallback: false }],
  ['anthropic-haiku', 'anthropic', { model: 'claude-haiku-5-5' }],
  ['anthropic-legacy-no-effort', 'anthropic', { model: 'legacy-model' }],
  ['anthropic-custom-schema-instruction', 'anthropic', { model: 'custom-model', structuredOutputsSupported: false }],
  ['anthropic-custom-five-effort', 'anthropic', { model: 'claude-fable-5-custom' }],
  ['anthropic-discovered-effort', 'anthropic', { model: 'discovered-model', effortSupported: true }],
  ['openai-legacy-no-effort', 'openai', { model: 'gpt-4.1' }],
  ['openai-custom-reasoning', 'openai', { model: 'o3-custom' }],
  ['gemini-model-path-escaping', 'gemini', { model: 'models/custom/model with space?#' }],
  ['gemini-legacy-no-thinking-level', 'gemini', { model: 'gemini-2.5-pro' }],
  ['ollama-no-thinking', 'ollama', { capabilities: ['completion'], thinkingValues: null }],
  ['ollama-gpt-oss-thinking', 'ollama', { thinkingValues: ['high', 'medium', 'low'] }],
  ['ollama-medium-minimum-thinking', 'ollama', { thinkingValues: ['high', 'medium'] }],
  ['ollama-unknown-thinking-levels', 'ollama', { thinkingValues: ['tiny', 'huge'] }],
  ['ollama-context-cap', 'ollama', { modelContext: 8192 }],
  ['lmstudio-custom-base', 'lmstudio', { baseUrl: 'http://127.0.0.1:2345/' }],
  ['apple-macos-26', 'apple-foundation', { macOSMajor: 26, clipBudget: 5 }],
  ['claude-cli-default-required-flags-only', 'claude-code', { model: 'default', supportedFlags: connectors['claude-code'].cli.detect.help.requiredFlags }],
  ['codex-model-supported-effort', 'codex', { model: 'gpt-6.1-sol', supportedEfforts: ['low', 'medium', 'high'] }],
  ['codex-model-lower-effort', 'codex', { model: 'custom-model', supportedEfforts: ['low'] }],
  ['codex-removed-and-unknown-features', 'codex', { supportedFlags: connectors.codex.cli.detect.help.requiredFlags, features: [{ name: 'shell_tool', stage: 'stable' }, { name: 'plugins', stage: 'removed' }, { name: 'unknown-feature', stage: 'experimental' }] }]
]
for (const [id, connector, overrides] of variants) {
  const options = { ...baselineOptions(connectors[connector], 8), ...overrides }
  add('connector-requests', id, 'connector-request', { request: bestRequest, connector, options }, renderConnector(bestRequest, connectors[connector], catalog, options), 'doc/spec/ai.md §6')
}
for (const effort of ['low', 'medium', 'high']) {
  const request = { ...testRequest, effort }
  const options = { model: 'gemini-3.8-flash' }
  add('connector-requests', `gemini-thinking-${effort}`, 'connector-request', { request, connector: 'gemini', options }, renderConnector(request, connectors.gemini, catalog, options), '2026-10-30 Gemini generateContent thinking reference; ai.md §2.1 total output budget')
}
const specialSystem = 'Quote " slash \\ backspace\b tab\t line\n form\f return\r control\u0001 del\u007F 😀 e\u0301'
const specialRequest = { ...testRequest, system: specialSystem }
const specialExpected = '"Quote \\" slash \\\\ backspace\\b tab\\t line\\n form\\f return\\r control\\u0001 del\\u007F 😀 e\u0301"'
equal(tomlBasicString(specialSystem), specialExpected, 'Codex TOML escaping every control class')
add('connector-requests', 'codex-toml-scalar-escaping', 'connector-request', { request: specialRequest, connector: 'codex', options: {} }, renderConnector(specialRequest, connectors.codex, catalog), 'doc/spec/ai.md §6.9')
const maxSchema = { type: 'object', additionalProperties: false, required: ['name', 'fraction'], properties: { name: { type: 'string', enum: ['yes', 'no'] }, fraction: { type: 'number' } } }
reference.validateSchema(maxSchema)
const schemaRequest = { ...testRequest, schemaName: 'primitive_mapping', schema: maxSchema }
const appleMapping = renderConnector(schemaRequest, connectors['apple-foundation'], catalog)
equal(appleMapping.schema.root.properties[0].schema, { name: 'primitive_mapping_name', anyOf: ['yes', 'no'] }, 'Apple string enum mapping')
equal(appleMapping.schema.root.properties[1].schema, { type: 'Double' }, 'Apple number mapping')
const nestedAppleMapping = appleSchema({
  type: 'object', properties: {
    detail: { type: 'object', properties: { kind: { type: 'string', enum: ['yes', 'no'] } } },
    clips: { type: 'array', items: { type: 'object', properties: {
      detail: { type: 'object', properties: { kind: { type: 'string', enum: ['yes', 'no'] } } }
    } } },
    values: { type: 'array', items: { type: 'array', items: { type: 'string', enum: ['yes', 'no'] } } }
  }
}, 'nested_mapping', 5)
equal(nestedAppleMapping, {
  name: 'nested_mapping', properties: [
    { name: 'detail', isOptional: false, schema: {
      name: 'nested_mapping_detail', properties: [
        { name: 'kind', isOptional: false, schema: { name: 'nested_mapping_detail_kind', anyOf: ['yes', 'no'] } }
      ]
    } },
    { name: 'clips', isOptional: false, schema: { maximumElements: 5, arrayOf: {
      name: 'nested_mapping_clips_item', properties: [
        { name: 'detail', isOptional: false, schema: {
          name: 'nested_mapping_clips_item_detail', properties: [
            { name: 'kind', isOptional: false, schema: { name: 'nested_mapping_clips_item_detail_kind', anyOf: ['yes', 'no'] } }
          ]
        } }
      ]
    } } },
    { name: 'values', isOptional: false, schema: { maximumElements: null, arrayOf: {
      maximumElements: null, arrayOf: { name: 'nested_mapping_values_item_item', anyOf: ['yes', 'no'] }
    } } }
  ]
}, 'Apple recursive full-path schema names and array budgets')
const tightenAppleMapping = appleSchema(aiTighten.output.schema, aiTighten.output.name)
equal(tightenAppleMapping.name, 'tighten_edits', 'Apple tighten root name')
equal(tightenAppleMapping.properties[0].schema.arrayOf.name, 'tighten_edits_edits_item', 'Apple tighten item name')
equal(tightenAppleMapping.properties[0].schema.arrayOf.properties[2].schema.name, 'tighten_edits_edits_item_kind', 'Apple tighten enum name')
add('connector-requests', 'apple-enum-and-number-mapping', 'connector-request', { request: schemaRequest, connector: 'apple-foundation', options: { macOSMajor: 27, clipBudget: null } }, appleMapping, 'doc/spec/ai.md §6.7')
for (const connector of catalog.connectors) {
  const request = { ...testRequest, effort: null }
  const options = baselineOptions(connector)
  add('connector-requests', `null-effort-${connector.id}`, 'connector-request', { request, connector: connector.id, options }, renderConnector(request, connector, catalog, options), 'doc/spec/ai.md §2.1; §6')
}
// effort-requests.json (ai.md §2.1): every connector at every canonical level. Each sends the highest level it supports
// at or below the request (Claude Code's --effort and Anthropic take xhigh; OpenAI, Gemini and the Codex default stop at
// high), or omits effort; xAI, local servers and Apple ignore it.
for (const connector of catalog.connectors) {
  for (const effort of effortLevels) {
    const request = { ...testRequest, effort }
    const options = baselineOptions(connector)
    add('effort-requests', `${connector.id}-${effort}`, 'connector-request', { request, connector: connector.id, options }, renderConnector(request, connector, catalog, options), 'doc/spec/ai.md §2.1; §6')
  }
}
for (const [id, model, efforts, effort, expected] of [
  ['codex-model-lists-xhigh', 'gpt-6.1-sol', { supportedEfforts: ['low', 'medium', 'high', 'xhigh'] }, 'xhigh', 'xhigh'],
  ['codex-model-stops-at-high', 'gpt-5.6-terra', { supportedEfforts: ['low', 'medium', 'high'] }, 'xhigh', 'high'],
  ['codex-model-max-asks-xhigh', 'gpt-6.1-sol', { supportedEfforts: ['medium', 'xhigh', 'max'] }, 'xhigh', 'xhigh'],
  ['codex-model-only-higher', 'gpt-6-luna', { supportedEfforts: ['high'] }, 'low', null],
  ['codex-model-lists-none', 'gpt-6-astra', { supportedEfforts: [] }, 'xhigh', null],
  ['codex-default-lists-xhigh', 'default', { defaultEfforts: ['low', 'medium', 'high', 'xhigh'] }, 'xhigh', 'xhigh'],
  ['codex-default-lists-medium', 'default', { defaultEfforts: ['minimal', 'low', 'medium'] }, 'xhigh', 'medium']
]) {
  const request = { ...testRequest, effort }
  const options = { ...baselineOptions(connectors.codex), model, ...efforts }
  const rendered = renderConnector(request, connectors.codex, catalog, options)
  const sent = rendered.argv.find(argument => argument.startsWith('model_reasoning_effort='))
  equal(sent ?? null, expected === null ? null : `model_reasoning_effort="${expected}"`, `Codex effort ${id}`)
  add('effort-requests', id, 'connector-request', { request, connector: 'codex', options }, rendered, 'doc/spec/ai.md §2.1; §6.9')
}

const wire = wireSet(bestRequest, 5)
equal(wire.anthropic.body.messages[0].content[0].cache_control, { type: 'ephemeral' }, 'Anthropic cache block')
equal(wire.anthropic.body.fallbacks, 'default', 'Anthropic fallback body')
equal(wire.openai.body.prompt_cache_key, 'voxclip-' + sha256(bestRequest.cachedBlock).slice(0, 16), 'OpenAI cache hash')
equal(wire.openai.body.store, false, 'OpenAI store false')
equal(wire.xai.body.messages[1].content, bestRequest.cachedBlock + '\n\n' + bestRequest.instruction, 'joined user content')
equal(wire.gemini.body.contents[0].parts.length, 2, 'Gemini separate user parts')
equal(wire.ollama.body.options.num_predict, 4096, 'Ollama output cap')
const ollamaNeeded = reference.estimateTokens(bestRequest.system) + reference.estimateTokens(bestRequest.cachedBlock) + reference.estimateTokens(bestRequest.instruction) + reference.estimateTokens(JSON.stringify(bestRequest.schema)) + 4096 + 256
equal(wire.ollama.body.options.num_ctx, Math.min(32768, Math.max(8192, Math.ceil(ollamaNeeded / 1024) * 1024)), 'Ollama num_ctx computation')
equal(wire.lmstudio.body.max_tokens, 4096, 'LM Studio output cap')
equal(wire['apple-foundation'].options.maximumResponseTokens, 1500, 'Apple output cap')
equal(wire['apple-foundation'].schema.root.name, 'clips', 'Apple clip root name')
equal(wire['apple-foundation'].schema.root.properties[0].schema.arrayOf.name, 'clips_clips_item', 'Apple clip item name')
equal(wire['claude-code'].argv.slice(0, 4), ['-p', '--output-format', 'json', '--json-schema'], 'Claude argv prefix')
equal(wire['claude-code'].argv[wire['claude-code'].argv.indexOf('--fallback-model') + 1], 'haiku', 'Claude fallback excludes selected model')
assert(!wire.codex.argv.includes('--model'), 'Codex default must omit model')
for (const [id, rendered] of Object.entries(wire)) {
  if (rendered.kind !== 'http') continue
  for (const forbidden of ['temperature', 'top_p', 'top_k', 'thinking', 'thinkingConfig', 'responseSchema', 'reasoning_effort']) {
    if (!['ollama', 'lmstudio'].includes(id) && !(id === 'gemini' && forbidden === 'thinkingConfig')) assert(!JSON.stringify(rendered.body).includes(`"${forbidden}":`), `${id} sent forbidden ${forbidden}`)
  }
}
for (const invalid of [
  { type: 'object', properties: { item: { type: 'string' } }, required: ['missing'], additionalProperties: false },
  { type: 'string', minLength: 1 }, { type: 'integer', enum: [1] }, { type: ['null', 'string'] },
  { type: 'object', properties: {}, required: [], additionalProperties: true }, { type: 'array', items: { type: 'null' } }
]) assert.throws(() => reference.validateSchema(invalid), undefined, 'schema subset must reject invalid schema')

const assertAppleSchema = (schema, names = new Set()) => {
  assert.notEqual(schema.$ref, '#', 'Apple schema must not reference its root')
  if (schema.name !== undefined) {
    assert(!names.has(schema.name), `duplicate Apple schema name: ${schema.name}`)
    names.add(schema.name)
  }
  for (const property of schema.properties ?? []) assertAppleSchema(property.schema, names)
  if (schema.arrayOf) assertAppleSchema(schema.arrayOf, names)
}
assert.throws(() => assertAppleSchema({ name: 'duplicate', properties: [
  { name: 'items', schema: { arrayOf: { name: 'duplicate', properties: [] } } }
] }), /duplicate Apple schema name/, 'Apple duplicate-name guard')
assert.throws(() => assertAppleSchema({ arrayOf: { $ref: '#' } }), /must not reference its root/, 'Apple root self-reference guard')
for (const cases of datasets.values()) {
  for (const test of cases) {
    const apple = test.input.connector === 'apple-foundation' ? test.expected : test.expected.connectors?.['apple-foundation']
    if (apple) assertAppleSchema(apple.schema.root)
  }
}

const json = (value, indent = 2) => JSON.stringify(value, null, indent) + '\n'
const writeFixtures = async directory => {
  await mkdir(directory, { recursive: true })
  for (const [name, cases] of datasets) {
    const data = json({ schema: 'voxclip-llm-fixtures/1', id: name, origin: 'voxclip', sources: datasetSources[name] ?? sourceHashes, cases }, name === 'clip-finder-requests' ? 1 : 2)
    assert(Buffer.byteLength(data) <= 2 * 1024 * 1024, `${name}.json exceeds the 2 MiB synthetic fixture limit`)
    JSON.parse(data)
    await writeFile(join(directory, `${name}.json`), data, 'utf8')
  }
}
const names = [...datasets.keys()].map(name => `${name}.json`).sort()
if (process.argv.includes('--check')) {
  const temporary = await mkdtemp(join(tmpdir(), 'voxclip-llm-fixtures-'))
  try {
    await writeFixtures(temporary)
    const actualNames = (await readdir(output)).filter(name => name.endsWith('.json')).sort()
    equal(actualNames, names, 'fixture filenames (missing or stale JSON)')
    for (const name of names) {
      const actual = await readFile(join(output, name))
      const expected = await readFile(join(temporary, name))
      if (!actual.equals(expected)) {
        const actualLines = actual.toString('utf8').split('\n')
        const expectedLines = expected.toString('utf8').split('\n')
        let line = 0
        while (line < Math.max(actualLines.length, expectedLines.length) && actualLines[line] === expectedLines[line]) line += 1
        throw new Error(`${relative(root, join(output, name))}:${line + 1} differs from regenerated fixture; run npm --prefix tools/fixtures/llm run generate\n- ${actualLines[line] ?? '<missing>'}\n+ ${expectedLines[line] ?? '<missing>'}`)
      }
    }
  } finally {
    await rm(temporary, { recursive: true, force: true })
  }
} else {
  await writeFixtures(output)
  for (const name of await readdir(output)) if (name.endsWith('.json') && !names.includes(name)) await rm(join(output, name))
}
for (const [name, cases] of datasets) {
  const requestCount = cases.reduce((count, test) => count + (test.expected.connectors ? Object.keys(test.expected.connectors).length : test.kind === 'connector-request' ? 1 : 0), 0)
  console.log(`${name}.json: ${cases.length} cases${requestCount ? `, ${requestCount} connector renderings` : ''}`)
}
console.log(`${process.argv.includes('--check') ? 'Checked' : 'Generated'} ${names.length} files; all §13.2–§13.6 vectors and 100000 randomized rounding values passed.`)

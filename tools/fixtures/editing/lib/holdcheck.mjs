// Exhaustive self-check of normalize's hold (editing §5.10 "Normalize"), run by the generator before it writes or checks.
//
// Small one-recording projects with paid scopes laid out around a boundary start from every cut set and every placement of the
// keys at its kept/cut boundaries. Every sequence of 1-3 cut/restore toggles then runs as commits do: the boundaries the toggle
// changed are seated (a key at a fixed placement, or none) unless frozen, then normalize runs with the scopes held. At every step
// and for every scope, the scope's identity must change exactly when what the scope plans changes. The identity is the part of
// voiceTakeIdentity a toggle can move: the cut words in the scope's words and the cut edges its own plan uses. What
// the scope plans is a clip scope's own plan (editing §7.1 with the clip active, words outside it cut), and for a selection
// without an enclosing clip the full-take plan over the selection's span, word edge to word edge.
//
// When two scopes can hold the same key, check the joint run and each scope held alone. Neither may miss a plan change.
//
// The layouts have no cut pauses: a key needs a gap under 0.2 s (CutEdges.maxGap) and a pause needs a gap of at least
// pauseThresholdSeconds. Import sets it to 0.8 or 1.0, the DEBUG harnesses to 0.5-0.8, and nothing changes it later
// (setPauseThreshold has no caller), so no app path puts a cut pause at a keyed boundary. Validation accepts any value in
// (0, 10], so a project file written outside the apps with a threshold under 0.2 s could; this check does not cover that.
import * as ce from './cutedges.mjs'
import { activeCutEdges, cutIdentity } from './voice-take-identity.mjs'

const SETUPS = [
  // 48 kHz: touching words with one 0.04 s gap; every word edge falls on a whole sample.
  { rate: 48000, words: [['w1', 0.30, 0.80], ['w2', 0.80, 1.30], ['w3', 1.30, 1.90], ['w4', 1.94, 2.40]] },
  // 44.1 kHz with 10 ms gaps: the word edges fall on half samples, so a Use word edge pin is half a sample past b.
  { rate: 44100, words: [['w1', 0.30, 0.80], ['w2', 0.81, 1.20], ['w3', 1.21, 1.90], ['w4', 1.91, 2.40]] },
]
// Word positions [first, last, plan]: 'clip' plans the clip alone, 'fullTake' is a selection outside every clip (or the full take).
const LAYOUTS = [
  ['clip start edge', [[2, 3, 'clip']]],
  ['clip end edge', [[0, 1, 'clip']]],
  ['clip with an interior boundary', [[1, 2, 'clip']]],
  ['adjacent clips', [[0, 1, 'clip'], [2, 3, 'clip']]],
  ['adjacent clips at a gap', [[0, 2, 'clip'], [3, 3, 'clip']]],
  ['a clip, then a selection', [[0, 1, 'clip'], [2, 3, 'fullTake']]],
  ['a selection, then a clip', [[0, 1, 'fullTake'], [2, 3, 'clip']]],
  ['adjacent selections', [[0, 1, 'fullTake'], [2, 3, 'fullTake']]],
  ['overlapping clips', [[0, 2, 'clip'], [1, 3, 'clip']]],
  ['a clip overlapping a selection', [[0, 2, 'clip'], [1, 3, 'fullTake']]],
  ['overlapping selections', [[0, 2, 'fullTake'], [1, 3, 'fullTake']]],
  ['a clip and a selection a word apart', [[0, 0, 'clip'], [2, 3, 'fullTake']]],
  ['a clip and a longer selection from its first word', [[1, 2, 'clip'], [1, 3, 'fullTake']]],
  ['a clip and a shorter selection from its first word', [[1, 3, 'clip'], [1, 2, 'fullTake']]],
  ['a longer selection and a clip to its last word', [[0, 2, 'fullTake'], [1, 2, 'clip']]],
  ['a clip and a shorter selection to its last word', [[0, 2, 'clip'], [1, 2, 'fullTake']]],
  ['clips from the same word', [[1, 2, 'clip'], [1, 3, 'clip']]],
  ['selections from the same word', [[1, 2, 'fullTake'], [1, 3, 'fullTake']]],
  ['a clip inside the full take', [[1, 2, 'clip'], [0, 3, 'fullTake']]],
  ['selection', [[1, 2, 'fullTake']]],
  ['selection to the end', [[2, 3, 'fullTake']]],
  ['full take', [[0, 3, 'fullTake']]],
]
// A key 0.05 s into the earlier word, one sample before b, on b's sample (the Use word edge pin), one sample after, 0.05 s into
// the later word.
const PLACEMENTS = ['before', 'b-1', 'b', 'b+1', 'after']
const SEATS = [null, 'before', 'after']
const DEPTH = 3
const DURATION = 3

export function holdSelfCheck({ buildMediaEditPlan, clipTimes, toReferenceSegments, stableByStart }) {
  let steps = 0
  const misses = []
  for (const { rate, words: raw } of SETUPS) {
    const words = raw.map(([id, start, end]) => ({ id, start, end })), n = words.length
    const index = new Map(words.map((word, i) => [word.id, i]))
    const total = Math.round(DURATION * rate)
    const edgeOf = i => (words[i - 1].end + words[i].start) / 2
    const value = (i, place) => {
      const b = edgeOf(i), s = Math.round(b * rate)
      if (place === 'before') return Math.round((b - 0.05) * rate) / rate
      if (place === 'after') return Math.round((b + 0.05) * rate) / rate
      return (s + (place === 'b-1' ? -1 : place === 'b+1' ? 1 : 0)) / rate
    }
    const items = words.map(word => ({ word: word.id, start: word.start, end: word.end }))
    const cutsOf = segments => buildMediaEditPlan(toReferenceSegments(stableByStart(segments)), DURATION, rate).cuts.map(c => [c.startSample, c.endSample])
    const plans = new Map()
    const planned = ([lo, hi, plan], cut, edges) => {
      const key = `${lo},${hi},${plan}|${words.map(word => (cut.has(word.id) ? 'x' : '') + (edges[word.id] ?? '')).join(',')}`
      let result = plans.get(key)
      if (result !== undefined) return result
      if (plan === 'clip') {
        const segments = ce.segments(words, cut, edges, i => i < lo || i > hi)
        const { start, end } = clipTimes(items, lo, hi)
        if (start > 0) segments.push({ id: 'clip-head', kind: 'range', start: 0, end: start, cut: true })
        segments.push({ id: 'clip-tail', kind: 'range', start: end, end: Math.max(end, words.at(-1).end) + 3600, cut: true })
        result = JSON.stringify(cutsOf(segments))
      } else {
        const from = lo === 0 ? 0 : Math.round(edgeOf(lo) * rate), to = hi === n - 1 ? total : Math.round(edgeOf(hi + 1) * rate)
        result = JSON.stringify(cutsOf(ce.segments(words, cut, edges)).map(([a, b]) => [Math.max(a, from), Math.min(b, to)]).filter(([a, b]) => b > a))
      }
      plans.set(key, result)
      return result
    }
    // What a scope's identity and plan are in one state, compared across a step.
    const read = (scope, cut, edges) => {
      const plan = keys => planned(scope, cut, keys)
      const active = activeCutEdges(edges, plan)
      const cuts = plan(edges)
      return [cutIdentity(words, scope, cut, active, cuts), cuts]
    }
    const missed = ([id, plan], [nextId, nextPlan]) => (id !== nextId) !== (plan !== nextPlan)
    // One commit toggling `toggled`: seat the boundaries it changed unless frozen, then normalize with `freeze` held.
    const commit = (freeze, seatAt, cut, next, edges, toggled) => {
      const changed = new Set([toggled]), boundaries = ce.changed(words, cut, next), seated = {}
      if (seatAt) for (let i = 1; i < n; i++) {
        const A = words[i - 1], B = words[i]
        if (boundaries.has(B.id) && ce.qualifies(A, B, next) && !Object.hasOwn(edges, B.id) &&
            !ce.frozen(A, B, next, [edgeOf(i), edgeOf(i)], freeze, index, changed)) seated[B.id] = value(i, seatAt)
      }
      return ce.normalize(words, next, { ...edges, ...seated }, { freeze, changed, sampleRate: rate })
    }
    for (const [layout, scopes] of LAYOUTS) {
      const held = list => ({ paidScopes: list.map(([lo, hi, plan]) => [words[lo].id, words[hi].id, plan]) })
      const joint = held(scopes), alone = scopes.length > 1 ? scopes.map(scope => held([scope])) : null
      const describe = (scope, seatAt, route, edges) => `${rate} Hz, ${layout}, scope ${words[scope[0]].id}-${words[scope[1]].id} (${scope[2]}), ` +
        `seat ${seatAt ?? 'none'}: ${route.join(', ')}, from ${JSON.stringify(edges)}`
      // `own[s]` is the edges with scope s held alone, when the layout has more than one scope. A state already walked with as
      // many toggles left has had every step from it checked.
      const seen = new Map()
      const walk = (seatAt, cut, edges, own, route, depth) => {
        const key = `${seatAt}|${[edges, ...own ?? []].map(e => words.map(word => (cut.has(word.id) ? 'x' : '') + (e[word.id] ?? '')).join(',')).join('|')}`
        if ((seen.get(key) ?? 0) >= depth) return
        seen.set(key, depth)
        const before = scopes.map(scope => read(scope, cut, edges)), ownBefore = own?.map((mine, s) => read(scopes[s], cut, mine))
        for (const toggled of words) {
          const next = new Set(cut)
          if (next.has(toggled.id)) next.delete(toggled.id); else next.add(toggled.id)
          const after = commit(joint, seatAt, cut, next, edges, toggled.id)
          const ownAfter = own?.map((mine, s) => commit(alone[s], seatAt, cut, next, mine, toggled.id))
          steps++
          const path = () => [...route, (next.has(toggled.id) ? 'cut ' : 'restore ') + toggled.id]
          scopes.forEach((scope, s) => {
            const now = read(scope, next, after), ownNow = own && read(scope, next, ownAfter[s])
            if (own && missed(ownBefore[s], ownNow)) misses.push(describe(scope, seatAt, path(), own[s]) + ' (held alone)')
            if (missed(before[s], now)) misses.push(describe(scope, seatAt, path(), edges))
          })
          if (depth > 1) walk(seatAt, next, after, ownAfter, path(), depth - 1)
        }
      }
      for (const seatAt of SEATS) for (let mask = 0; mask < 1 << n; mask++) {
        const cut = new Set(words.filter((_, i) => mask >> i & 1).map(word => word.id))
        const open = []
        for (let i = 1; i < n; i++) if (ce.qualifies(words[i - 1], words[i], cut)) open.push(i)
        const choices = PLACEMENTS.length + 1
        for (let combo = 0; combo < choices ** open.length; combo++) {
          const edges = {}
          for (let k = 0, x = combo; k < open.length; k++, x = Math.floor(x / choices)) {
            if (x % choices) edges[words[open[k]].id] = value(open[k], PLACEMENTS[x % choices - 1])
          }
          walk(seatAt, cut, edges, alone && scopes.map(() => edges), [`start with ${[...cut].join(' ') || 'nothing'} cut`], DEPTH)
        }
      }
    }
  }
  return { steps, misses }
}

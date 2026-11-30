import { isDeepStrictEqual } from 'node:util'
import { normalize, segments } from './cutedges.mjs'

export const ACTIVE_IDENTITY_PREFIX = 'v2:'

export function activeCutEdges(edges, planned) {
  const plan = planned(edges)
  return Object.fromEntries(Object.entries(edges).filter(([id]) => {
    const { [id]: omitted, ...without } = edges
    return planned(without) !== plan
  }))
}

export function cutIdentity(words, [lo, hi], cut, edges) {
  return words.map(({ id }, index) => {
    const inside = index >= lo && index <= hi
    return (inside && cut.has(id) ? 'x' : '') + (index >= lo && index <= hi + 1 ? edges[id] ?? '' : '')
  }).join(',')
}

export function isCurrent(stored, legacy, active) {
  return stored === (stored.startsWith(ACTIVE_IDENTITY_PREFIX) ? active : legacy)
}

export function voiceTakeIdentityVectors(input, project, { clipTimes, buildMediaEditPlan, toReferenceSegments, stableByStart }) {
  const words = project.transcript.words
  const rate = project.media.source.audio.sampleRate
  const duration = project.media.source.durationSeconds
  const items = words.map(word => ({ word: word.id, start: word.start, end: word.end }))
  const apply = (source, operations) => {
    const changed = structuredClone(source)
    for (const { path, value } of operations) {
      const parts = path.split('/').slice(1)
      const key = parts.pop()
      parts.reduce((object, part) => object[part], changed)[key] = structuredClone(value)
    }
    return changed
  }
  const base = apply(project, input.base)
  const compare = (scope, before, after) => {
    const { start, end } = clipTimes(items, scope[0], scope[1])
    const read = ({ edits }) => {
      const cut = new Set(edits.cutWordIds)
      const edges = edits.cutEdges ?? {}
      const plan = keys => {
        const parts = segments(words, cut, keys, index => index < scope[0] || index > scope[1])
        if (start > 0) parts.push({ id: 'clip-head', kind: 'range', start: 0, end: start, cut: true })
        parts.push({ id: 'clip-tail', kind: 'range', start: end, end: duration, cut: true })
        return JSON.stringify(buildMediaEditPlan(toReferenceSegments(stableByStart(parts)), duration, rate).cuts)
      }
      return {
        legacy: cutIdentity(words, scope, cut, edges),
        active: ACTIVE_IDENTITY_PREFIX + cutIdentity(words, scope, cut, activeCutEdges(edges, plan)),
        plan: plan(edges),
      }
    }
    const paid = read(before), now = read(after)
    return {
      sameIdentity: isCurrent(paid.legacy, now.legacy, now.active),
      sameVersionedIdentity: isCurrent(paid.active, now.legacy, now.active),
      samePlan: paid.plan === now.plan,
    }
  }

  const cases = input.cases.map(item => {
    if (!item.set.some(operation => operation.path === '/edits/cutEdges')) return { ...item, sameVersionedIdentity: item.sameIdentity }
    const result = compare([2, 6], base, apply(base, item.set))
    if (item.sameIdentity !== result.sameIdentity || result.sameVersionedIdentity !== result.samePlan) {
      throw new Error(`unexpected identity outcome for ${item.id}`)
    }
    return { ...item, sameVersionedIdentity: result.sameVersionedIdentity }
  })

  const clip = base.edits.clips[0]
  const clips = [
    { ...clip, startWordId: 'w1', endWordId: 'w2' },
    { ...clip, id: 'clip-right', startWordId: 'w3', endWordId: 'w4', selected: false },
  ]
  const paidScopes = [['w1', 'w2', 'clip'], ['w3', 'w4', 'clip']]
  const restored = normalize(words, new Set(), { w3: 1.01 }, { freeze: { paidScopes }, changed: new Set(['w2']), sampleRate: rate })
  const recut = normalize(words, new Set(['w3']), restored, { freeze: { paidScopes }, changed: new Set(['w3']), sampleRate: rate })
  const before = [
    { path: '/schemaVersion', value: 8 },
    { path: '/edits/clips', value: clips },
    { path: '/edits/cutEdges', value: restored },
  ]
  const set = [{ path: '/edits/cutWordIds', value: ['w3'] }]
  const paid = apply(base, before)
  const result = compare([0, 1], paid, apply(paid, set))
  if (!isDeepStrictEqual(restored, { w3: 1.01 }) || !isDeepStrictEqual(restored, recut) ||
      !result.sameIdentity || result.sameVersionedIdentity || result.samePlan) throw new Error('shared-edge counterexample no longer reproduces')
  const sharedKeyCase = {
    id: 'cut-edge-shared-key-reactivated', scope: { kind: 'clip', clipId: clip.id }, before, set,
    sameIdentity: result.sameIdentity, sameRewriteInputs: true, sameVersionedIdentity: result.sameVersionedIdentity,
    why: 'Restoring w2 leaves a shared w3 key held but inactive. A left-clip take paid then is stale only in v2 when cutting w3 activates the key and shortens its audio.',
  }
  return { schema: 'voxclip-voice-take-identity/1', caseCount: cases.length, project: input.project, base: input.base, cases, sharedKeyCase }
}

import { isDeepStrictEqual } from 'node:util'
import { normalize, segments } from './cutedges.mjs'
import { detectPauses } from './voxclip.mjs'

export function activeCutEdges(edges, planned) {
  const plan = planned(edges)
  return Object.fromEntries(Object.entries(edges).filter(([id]) => {
    const { [id]: omitted, ...without } = edges
    return planned(without) !== plan
  }))
}

export function cutIdentity(words, [lo, hi], cut, edges, planned) {
  const active = words.slice(lo, hi + 2).some(({ id }) => Object.hasOwn(edges, id))
  return JSON.stringify([words.slice(lo, hi + 1).map(({ id }) => cut.has(id)), active ? planned : null])
}

export function voiceTakeIdentityVectors(input, project, { clipTimes, buildMediaEditPlan, toReferenceSegments, stableByStart }) {
  const rate = project.media.source.audio.sampleRate
  const duration = project.media.source.durationSeconds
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
    const words = before.transcript.words
    const items = words.map(word => ({ word: word.id, start: word.start, end: word.end }))
    const { start, end } = clipTimes(items, scope[0], scope[1])
    const read = ({ edits }) => {
      const cut = new Set(edits.cutWordIds)
      const edges = edits.cutEdges ?? {}
      const pauses = detectPauses(words, edits.pauseThresholdSeconds).filter(pause => edits.cutPauseIds.includes(pause.id))
      const plan = keys => {
        const parts = segments(words, cut, keys, index => index < scope[0] || index > scope[1])
        parts.push(...pauses.map(pause => ({ ...pause, kind: 'pause', cut: true })))
        if (start > 0) parts.push({ id: 'clip-head', kind: 'range', start: 0, end: start, cut: true })
        parts.push({ id: 'clip-tail', kind: 'range', start: end, end: duration, cut: true })
        return JSON.stringify(buildMediaEditPlan(toReferenceSegments(stableByStart(parts)), duration, rate).cuts)
      }
      const cuts = plan(edges)
      return { identity: cutIdentity(words, scope, cut, activeCutEdges(edges, plan), cuts), plan: cuts }
    }
    const paid = read(before), now = read(after)
    return {
      sameIdentity: paid.identity === now.identity,
      samePlan: paid.plan === now.plan,
    }
  }

  const cases = input.cases.map(item => {
    if (!item.set.some(operation => operation.path === '/edits/cutEdges')) return item
    const before = apply(base, item.before ?? [])
    const result = compare([2, 6], before, apply(before, item.set))
    if (item.sameIdentity !== result.sameIdentity || result.sameIdentity !== result.samePlan) {
      throw new Error(`unexpected identity outcome for ${item.id}`)
    }
    return item
  })

  const words = base.transcript.words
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
      result.sameIdentity || result.samePlan) throw new Error('shared edge must change the plan and the identity')
  const sharedKeyCase = {
    id: 'cut-edge-shared-key-reactivated', scope: { kind: 'clip', clipId: clip.id }, before, set,
    sameIdentity: result.sameIdentity, sameRewriteInputs: true,
    windowsLegacyCheckpointBaseKey: input.windowsLegacyCheckpointBaseKey,
    why: 'Restoring w2 leaves a shared w3 key held but inactive. Cutting w3 activates the key and shortens the left clip, so its take goes stale.',
  }
  return { schema: 'voxclip-voice-take-identity/1', caseCount: cases.length, project: input.project, base: input.base, cases, sharedKeyCase }
}

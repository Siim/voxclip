#!/usr/bin/env python3
"""Generate shared/fixtures/autopilot/plan-look-cases.json (schema voxclip-autopilot-look-cases/1): how the Make it postable
planner's validator reads the reply's look (looks spec 2026-11-28, sections 9.1, 9.4 and 9.5) against
shared/looks/clip-looks.json.

Each case is the reply's look fields (look, lookAmount, lookFix, lookAlternatives, lookReason; any may be absent), the
frames the request carried (null: none; otherwise one entry per sheet frame, its measured light in the Mac's FrameLight
shape or null when unmeasured), and the plan's look with the repairs the validator logs, as sorted [field, action] pairs
(the detail text is not pinned). The rules, written here independently of either Core:

- The look is matched by its letters only, lowercased, against the IDs and labels of the looks the pickers offer (not
  hidden), with the aliases blackandwhite, blackwhite and monochrome for bw and none and asfilmed for original. An unknown
  look becomes original without its reason (a lookUnavailable repair). A reply with no look keeps original.
- lookAmount: missing keeps 100; a number from 0 to 1 is a fraction; it is rounded to the nearest 5 (half away from zero),
  kept within 40-100, and a strong look within 85. A changed or unreadable value is a repair on lookAmount. As filmed has
  no look to blend, so its amount is 100 and never a repair.
- lookFix is kept only when a frame's light was measured; otherwise it is off (a repair on lookFix when it was asked for).
- The dim-face repair: Moody and Teal & Amber become Soft Skin at its planner amount when the median of the frames'
  measured face median lumas is below measure.light.dimFaceLuma; the reason gains "brightened for a dim face" (a repair on
  look).
- lookAlternatives: each matched as the look is; an unknown one, one equal to the look, a repeat, or one past the second is
  dropped (lookAlternatives[i]). An absent or non-list value is no alternatives.

seriesCases are a series' checked clip plans (looks spec section 9.2: a series shares one look and amount; the Fix is per
clip). Each clip is its score, whether its frames show a dim face, and its checked look, in the moments' order; null is a
clip plan that failed. oneSeries false is a 'clips' request without Find Clips' moments, whose clips are planned on their
own and keep their looks. The expectation is the plans in rank order (score, best first, ties in the moments' order), each
with its look and the repairs the series adds, as sorted [field, action] pairs. The rule:

- The series look is the one most clips chose; a tie goes to the look of the best-ranked clip among the tied ones. Its
  amount and reason are those of the best-ranked clip that chose it. A failed clip plan has no say.
- A clip whose look or amount differs takes the series look, amount and reason (a repair on look, or on lookAmount when only
  the amount differs), keeps its own lookFix, and keeps only those of its alternatives from another category than its new
  look's (so the series look itself goes). A clip that already agrees keeps everything, its reason included.
- A dim-faced clip never takes Moody or Teal & Amber from the series: it takes Soft Skin at its planner amount with the
  series reason and the dim-face words added, as the dim-face repair does; a clip already there is unchanged.

Swift ClipAutopilotLookTests and C# ClipAutopilotLookTests replay every case. Deterministic; run from anywhere.
"""
import hashlib
import json
import math
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
LOOKS_PATH = ROOT / 'shared/looks/clip-looks.json'
DESTINATION = ROOT / 'shared/fixtures/autopilot/plan-look-cases.json'
ALIASES = {'blackandwhite': 'bw', 'blackwhite': 'bw', 'monochrome': 'bw', 'none': 'original', 'asfilmed': 'original'}
DIM_FACE_LOOKS = ('moody', 'tealAmber')
DIM_FACE_REPLACEMENT = 'softSkin'
DIM_FACE_REASON = 'brightened for a dim face'

LIBRARY = json.loads(LOOKS_PATH.read_text(encoding='utf-8'))
VISIBLE = [look for look in LIBRARY['looks'] if not look.get('hidden')]
BY_ID = {look['id']: look for look in VISIBLE}
DIM_FACE_LUMA = LIBRARY['measure']['light']['dimFaceLuma']


def key(text):
    return ''.join(character for character in text.lower() if character.isalpha())


def match(name):
    if not isinstance(name, str):
        return None
    wanted = ALIASES.get(key(name), key(name))
    for look in VISIBLE:
        if look['id'].lower() == wanted or key(look['label']) == wanted:
            return look
    return None


def median(values):
    ordered = sorted(values)
    middle = len(ordered) // 2
    return ordered[middle] if len(ordered) % 2 else (ordered[middle - 1] + ordered[middle]) / 2


def round_half_away(value):
    return int(math.floor(abs(value) + 0.5)) * (1 if value >= 0 else -1)


def checked(reply, frames):
    repairs = []
    if 'look' not in reply or reply['look'] is None:
        return {'id': 'original', 'amount': 100, 'fix': False, 'alternatives': [], 'reason': ''}, repairs
    look = match(reply['look'])
    if look is None:
        repairs.append(['lookUnavailable', 'repaired'])
        return {'id': 'original', 'amount': 100, 'fix': False, 'alternatives': [], 'reason': ''}, repairs
    reason = (reply.get('lookReason') or '').strip()
    measured = [light for light in (frames or []) if light is not None]
    faces = [light['faceMedianLuma'] for light in measured if 'faceMedianLuma' in light]
    if look['id'] in DIM_FACE_LOOKS and faces and median(faces) < DIM_FACE_LUMA:
        look = BY_ID[DIM_FACE_REPLACEMENT]
        reason = f'{reason}; {DIM_FACE_REASON}' if reason else DIM_FACE_REASON[0].upper() + DIM_FACE_REASON[1:]
        repairs.append(['look', 'repaired'])
        amount = look['planner']['amount']
    else:
        amount = 100
        if reply.get('lookAmount') is not None and look['id'] != 'original':
            given = reply['lookAmount']
            if isinstance(given, (int, float)) and not isinstance(given, bool) and math.isfinite(given):
                value = given * 100 if 0 <= given <= 1 else given
                amount = min(100, max(40, round_half_away(value / 5) * 5))
                if look['strength'] == 'strong':
                    amount = min(amount, 85)
                if amount != given:
                    repairs.append(['lookAmount', 'repaired'])
            else:
                repairs.append(['lookAmount', 'repaired'])
    fix = reply.get('lookFix') is True
    if fix and not measured:
        fix = False
        repairs.append(['lookFix', 'repaired'])
    alternatives = []
    items = reply.get('lookAlternatives')
    for index, item in enumerate(items if isinstance(items, list) else []):
        found = match(item)
        if found is None or found['id'] == look['id'] or found['id'] in alternatives or len(alternatives) == 2:
            repairs.append([f'lookAlternatives[{index}]', 'dropped'])
            continue
        alternatives.append(found['id'])
    return {'id': look['id'], 'amount': amount, 'fix': fix, 'alternatives': alternatives, 'reason': reason}, sorted(repairs)


def light(face_median=None, median_luma=0.45):
    value = {'medianLuma': median_luma, 'p95Luma': 0.9, 'meanChroma': 0.12, 'neutralMeans': [0.5, 0.46875, 0.4375]}
    if face_median is not None:
        value.update({'faceMeanLuma': face_median, 'faceMedianLuma': face_median, 'faceClippedShare': 0.0})
    return value


LIT = [light(0.5), light(0.46), None]
DIM = [light(0.25), light(0.28), light(None, 0.2)]
CASES = [
    ('a-known-look-with-its-amount-fix-and-alternatives', LIT,
     {'look': 'Warm Print', 'lookAmount': 70, 'lookFix': True, 'lookAlternatives': ['Golden Hour', 'Natural Boost'],
      'lookReason': 'Soft window light suits a memory'}),
    ('an-unknown-look-stays-as-filmed', LIT, {'look': 'Neon Dream', 'lookAmount': 70, 'lookReason': 'Bold'}),
    ('no-look-keeps-as-filmed', LIT, {}),
    ('a-reply-from-before-amounts-keeps-the-whole-look', None, {'look': 'warm', 'lookReason': 'Friendly founder talk'}),
    ('an-amount-as-a-fraction', LIT, {'look': 'goldenHour', 'lookAmount': 0.7, 'lookReason': 'Sunset'}),
    ('an-amount-of-one-is-the-whole-look', LIT, {'look': 'goldenHour', 'lookAmount': 1, 'lookReason': 'Sunset'}),
    ('an-amount-below-the-floor', LIT, {'look': 'goldenHour', 'lookAmount': 33, 'lookReason': 'Sunset'}),
    ('an-amount-rounded-to-five', LIT, {'look': 'goldenHour', 'lookAmount': 72, 'lookReason': 'Sunset'}),
    ('an-amount-above-the-whole-look', LIT, {'look': 'goldenHour', 'lookAmount': 130, 'lookReason': 'Sunset'}),
    ('an-amount-past-any-whole-number', LIT, {'look': 'goldenHour', 'lookAmount': 1e300, 'lookReason': 'Sunset'}),
    ('an-amount-below-any-whole-number', LIT, {'look': 'goldenHour', 'lookAmount': -1e300, 'lookReason': 'Sunset'}),
    ('a-strong-look-at-95', LIT, {'look': 'matteFilm', 'lookAmount': 95, 'lookReason': 'Calm storytelling'}),
    ('an-unreadable-amount', LIT, {'look': 'warmPrint', 'lookAmount': 'seventy', 'lookReason': 'Memories'}),
    ('as-filmed-takes-no-amount', LIT, {'look': 'As filmed', 'lookAmount': 60, 'lookFix': True, 'lookReason': 'A screen demo'}),
    ('a-fix-without-frames-is-ignored', None, {'look': 'naturalBoost', 'lookFix': True, 'lookReason': 'Business talk'}),
    ('a-fix-without-measured-light-is-ignored', [None, None], {'look': 'naturalBoost', 'lookFix': True, 'lookReason': 'Business talk'}),
    ('aliases-and-labels', LIT, {'look': 'black and white', 'lookAlternatives': ['Soft B&W', 'TEAL & amber'], 'lookReason': 'A reflective beat'}),
    ('duplicate-same-and-extra-alternatives-are-dropped', LIT,
     {'look': 'goldenHour', 'lookAlternatives': ['goldenHour', 'Warm Print', 'warmprint', 'Neon', 'Sepia', 'Teal & Amber'],
      'lookReason': 'Travel win'}),
    ('alternatives-that-are-not-a-list', LIT, {'look': 'cleanPop', 'lookAlternatives': 'boldPop', 'lookReason': 'Fast tips'}),
    ('a-dim-face-with-moody-becomes-soft-skin', DIM, {'look': 'Moody', 'lookAmount': 65, 'lookFix': True, 'lookReason': 'A confessional story'}),
    ('a-dim-face-with-teal-and-amber-becomes-soft-skin', DIM,
     {'look': 'tealAmber', 'lookAmount': 70, 'lookAlternatives': ['Soft Skin', 'Moody'], 'lookReason': ''}),
    ('a-lit-face-keeps-moody', LIT, {'look': 'moody', 'lookAmount': 65, 'lookReason': 'A true story'}),
    ('a-dim-face-keeps-other-looks', DIM, {'look': 'warm', 'lookReason': 'Friendly'}),
]


def brightened(reason):
    return f'{reason}; {DIM_FACE_REASON}' if reason else DIM_FACE_REASON[0].upper() + DIM_FACE_REASON[1:]


def series(clips, one_series):
    """The plans of a series in rank order, each (clip index, look, repairs), by the rule in the docstring."""
    checked = [(order, clip) for order, clip in enumerate(clips) if clip is not None]
    ranked = sorted(checked, key=lambda item: (-item[1]['score'], item[0]))
    if not one_series or not ranked:
        return [(order, clip['look'], []) for order, clip in ranked]
    votes = {}
    for _, clip in ranked:
        votes[clip['look']['id']] = votes.get(clip['look']['id'], 0) + 1
    most = max(votes.values())
    pick = next(clip['look'] for _, clip in ranked if votes[clip['look']['id']] == most)
    plans = []
    for order, clip in ranked:
        own = clip['look']
        target = {'id': pick['id'], 'amount': pick['amount'], 'reason': pick['reason']}
        if clip['dimFace'] and target['id'] in DIM_FACE_LOOKS:
            soft = BY_ID[DIM_FACE_REPLACEMENT]
            target = {'id': soft['id'], 'amount': soft['planner']['amount'], 'reason': brightened(pick['reason'])}
        if own['id'] == target['id'] and own['amount'] == target['amount']:
            plans.append((order, own, []))
            continue
        category = BY_ID[target['id']]['category']
        alternatives = [item for item in own['alternatives'] if BY_ID[item]['category'] != category]
        look = {'id': target['id'], 'amount': target['amount'], 'fix': own['fix'], 'alternatives': alternatives, 'reason': target['reason']}
        plans.append((order, look, [['look' if own['id'] != target['id'] else 'lookAmount', 'repaired']]))
    return plans


def clip(score, look, amount, reason, alternatives=(), fix=False, dim_face=False):
    return {'score': score, 'dimFace': dim_face,
            'look': {'id': look, 'amount': amount, 'fix': fix, 'alternatives': list(alternatives), 'reason': reason}}


SERIES_CASES = [
    # The lead's live run (2026-11-29): goldenHour 80, warmPrint 85, goldenHour 80 came back for a three-clip travel series.
    ('a-series-that-disagrees-takes-the-look-most-clips-chose', True, [
        clip(7, 'warmPrint', 85, 'A film memory of the trail', ['goldenHour', 'naturalBoost'], fix=True),
        clip(8, 'goldenHour', 80, 'Warm morning light on the trail', ['warmPrint', 'cleanPop']),
        clip(6, 'goldenHour', 70, 'Late sun over the valley', ['peachTone', 'cinematicSoft']),
    ]),
    ('a-tie-goes-to-the-best-ranked-clips-look', True, [
        clip(9, 'goldenHour', 80, 'Sunlit', ['warmPrint']),
        clip(9, 'moody', 65, 'Rain on the window', ['bw', 'tealAmber']),
        clip(5, 'goldenHour', 75, 'Evening sun'),
        clip(7, 'moody', 60, 'A grey morning', ['softBW']),
    ]),
    ('a-series-that-agrees-is-unchanged', True, [
        clip(8, 'goldenHour', 80, 'Warm trail light', ['warmPrint']),
        clip(7, 'goldenHour', 80, 'The same sun', ['cleanPop'], fix=True),
        clip(6, 'goldenHour', 80, 'Late sun'),
    ]),
    ('a-failed-clip-plan-has-no-say', True, [
        None,
        clip(7, 'warmPrint', 85, 'A film memory', ['naturalBoost']),
        clip(8, 'goldenHour', 80, 'Warm trail light'),
    ]),
    ('a-dim-faced-clip-never-takes-a-darkening-look', True, [
        clip(9, 'moody', 65, 'A night story', ['softBW']),
        clip(8, 'softSkin', 100, 'A quiet confession; brightened for a dim face', dim_face=True),
        clip(7, 'warm', 100, 'Candlelight', ['bw', 'cinematicSoft'], dim_face=True),
    ]),
    ('clips-planned-on-their-own-keep-their-looks', False, [
        clip(7, 'warmPrint', 85, 'A film memory'),
        clip(8, 'goldenHour', 80, 'Warm trail light'),
    ]),
]


def main():
    cases = []
    for identity, frames, reply in CASES:
        look, repairs = checked(reply, frames)
        cases.append({'id': identity, 'reply': reply, 'frames': frames, 'expect': {'look': look, 'repairs': repairs}})
    series_cases = []
    for identity, one_series, clips in SERIES_CASES:
        plans = [{'clip': order, 'look': look, 'repairs': sorted(repairs)} for order, look, repairs in series(clips, one_series)]
        series_cases.append({'id': identity, 'oneSeries': one_series, 'clips': clips, 'expect': {'plans': plans}})
    document = {
        'schema': 'voxclip-autopilot-look-cases/1',
        'description': 'How the planner validator reads the reply\'s look (looks spec 2026-11-28, sections 9.1, 9.4 and 9.5). '
                       'Generated by tools/fixtures/autopilot/generate_plan_looks.py from shared/looks/clip-looks.json; Swift '
                       'and C# ClipAutopilotLookTests replay every case. frames null: the request carried none; a null frame '
                       'entry: a sheet frame without measured light. repairs are sorted [field, action] pairs. seriesCases: a '
                       'series\' checked clip plans in the moments\' order (null: the plan failed) and the plans in rank order '
                       'once the series shares one look and amount (section 9.2); oneSeries false: clips planned on their own.',
        'sources': {'shared/looks/clip-looks.json': hashlib.sha256(LOOKS_PATH.read_bytes().replace(b'\r\n', b'\n')).hexdigest()},
        'dimFaceLooks': list(DIM_FACE_LOOKS),
        'dimFaceReplacement': DIM_FACE_REPLACEMENT,
        'cases': cases,
        'seriesCases': series_cases,
    }
    DESTINATION.write_text(json.dumps(document, indent=2, ensure_ascii=False) + '\n', encoding='utf-8')


if __name__ == '__main__':
    main()

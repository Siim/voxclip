#!/usr/bin/env python3
"""Generate shared/fixtures/autopilot/plan-frames-cases.json (format voxclip-autopilot-frames/1, ADR-R48 and doc/spec/ai.md
section 19.6) and refresh the prompt hash the three hand-derived autopilot fixtures pin in `sources`.

The frames vectors: one clip's frames as the request lists them (the sheet summary, blur candidates B1-B2 and cover candidates
C1-C3), the instruction block the request adds with and without images, and hand-derived reply cases for the reply's `frames`
object: kept choices, unknown and repeated ids, an unknown cover falling back to the local best, and an old reply without
`frames`. A new file of its own (Mac Core replays it in ClipAutopilotFramesTests; the Windows twin of the frames is owed), so
no existing replay's keys or counts change. Deterministic; run from anywhere.
"""
import hashlib
import json
from copy import deepcopy
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
PROMPT = ROOT / 'shared/prompts/clip-autopilot.json'
FIXTURES = ROOT / 'shared/fixtures/autopilot'
HAND_DERIVED = ['plan-validation-cases.json', 'plan-v2-cases.json', 'plan-tone-cases.json']


def prompt_sha():
    return hashlib.sha256(PROMPT.read_bytes().replace(b'\r\n', b'\n')).hexdigest()


def two(value):
    return f'{value:.2f}'


def rect(box):
    return ','.join(two(v) for v in box)


def generated(prompt):
    request = prompt['request']
    summary = '\n'.join([
        'Frames measured on this computer (one per sentence; rects are x,y,w,h of the picture, top-left origin):',
        'F1 1.25 s: face at 0.40,0.20,0.20,0.36, eyes open, quality 0.55, facing camera',
        'F2 4.75 s: face at 0.41,0.21,0.20,0.35, eyes closed, quality 0.48, facing camera',
        'F3 8.25 s: face at 0.39,0.19,0.21,0.36, eyes open, quality 0.62, facing camera, screen with 6 text boxes at 0.62,0.30,0.20,0.40',
        'F4 11.75 s: face at 0.40,0.20,0.20,0.36, eyes open, quality 0.50, facing camera, screen with 5 text boxes at 0.63,0.31,0.19,0.39',
        'F5 15.25 s: no face, dense text with 9 text boxes at 0.10,0.60,0.30,0.20'])
    blur = [{'id': 'B1', 'start': 7.25, 'end': 12.75, 'rect': [0.62, 0.3, 0.2, 0.4], 'frames': 2},
            {'id': 'B2', 'start': 14.25, 'end': 15.0, 'rect': [0.1, 0.6, 0.3, 0.2], 'frames': 1}]
    cover = [{'id': 'C1', 'frame': 3, 'time': 8.25}, {'id': 'C2', 'frame': 1, 'time': 1.25}, {'id': 'C3', 'frame': 4, 'time': 11.75}]
    blur_lines = '\n'.join(request['blurCandidate'].replace('{id}', b['id']).replace('{start}', two(b['start']))
                           .replace('{end}', two(b['end'])).replace('{rect}', rect(b['rect'])).replace('{frames}', str(b['frames']))
                           for b in blur)
    cover_lines = '\n'.join(request['coverCandidate'].replace('{id}', c['id']).replace('{frame}', str(c['frame']))
                            .replace('{time}', two(c['time'])) for c in cover)
    block = request['frames'].replace('{summary}', summary).replace('{blur}', blur_lines).replace('{cover}', cover_lines)

    def choice(blur_items, cover_item):
        return {'blur': blur_items, 'cover': cover_item}

    cases = [
        {'id': 'blur-one-keep-one', 'reply': choice([{'id': 'B1', 'blur': True, 'reason': 'calendar names'},
                                                     {'id': 'B2', 'blur': False, 'reason': 'the slide the creator points at'}],
                                                    {'id': 'C2', 'reason': 'warm smile under the title'}),
         'expect': {'blur': [['B1', True], ['B2', False]], 'cover': ['C2', False], 'repairs': []}},
        {'id': 'ids-read-ignoring-case-and-space', 'reply': choice([{'id': ' b2 ', 'blur': True, 'reason': 'messages'}], {'id': 'c3', 'reason': ''}),
         'expect': {'blur': [['B2', True]], 'cover': ['C3', False], 'repairs': []}},
        {'id': 'unknown-and-repeated-blur-ids-are-ignored',
         'reply': choice([{'id': 'B7', 'blur': True, 'reason': 'x'}, {'id': 'B1', 'blur': True, 'reason': 'names'},
                          {'id': 'B1', 'blur': False, 'reason': 'again'}, {'id': 'C1', 'blur': True, 'reason': 'not a screen'}],
                         {'id': 'C1', 'reason': 'eyes open'}),
         'expect': {'blur': [['B1', True]], 'cover': ['C1', False],
                    'repairs': [['frames.blur[0]', 'dropped'], ['frames.blur[2]', 'dropped'], ['frames.blur[3]', 'dropped']]}},
        {'id': 'unknown-cover-falls-back-to-the-local-best', 'reply': choice([], {'id': 'C9', 'reason': 'made up'}),
         'expect': {'blur': [], 'cover': ['C1', True], 'repairs': [['frames.cover', 'repaired']]}},
        {'id': 'empty-cover-falls-back', 'reply': choice([], {'id': '', 'reason': ''}),
         'expect': {'blur': [], 'cover': ['C1', True], 'repairs': [['frames.cover', 'repaired']]}},
        {'id': 'old-reply-without-frames',
         'expect': {'blur': [], 'cover': ['C1', True], 'repairs': []}},
    ]
    return {
        'schema': 'voxclip-autopilot-frames/1', 'id': 'autopilot-plan-frames', 'origin': 'voxclip',
        'sources': {'shared/prompts/clip-autopilot.json': prompt_sha()},
        'description': 'One clip\'s frames as a plan request lists them (ADR-R48) and hand-derived checks of the reply\'s frames '
                       'object. The clip is plan-v2-cases.json\'s transcript, words 0-29 (0-15 s). Generated by '
                       'tools/fixtures/autopilot/generate_plan_frames.py.',
        'transcriptFrom': 'fixtures/autopilot/plan-v2-cases.json', 'scope': [0, 29],
        'frames': {'summary': summary, 'blur': blur, 'cover': cover},
        'block': block, 'blockWithImages': block + request['framesSent'],
        'cases': cases}


def recording_parts_vector():
    project = json.loads((FIXTURES.parent / 'recordings/reference-recordings.voxclip').read_text())
    project['title'] = 'Synthetic lighthouse takes'
    media = project['media']
    primary, companion = media['source'], media['additionalSources'][0]
    spoken = media['spokenSources'][0]
    media['additionalSources'].append(deepcopy(companion))
    media['spokenSources'].append(deepcopy(spoken))
    opening = 'The lighthouse keeps ships away from the rocks. It worked.'
    turning_point = 'We replaced the old lamp during the winter storms.'
    punchline = 'The smallest bulb saved the largest ship that night.'
    takes = [[opening, turning_point], [opening, turning_point, punchline], [opening, turning_point]]
    spans, offset, cursor = [], 0, 0
    for index, sentences in enumerate(takes):
        source = ([primary] + media['additionalSources'])[index]
        transcript = ([project['transcript']] + [item['transcript'] for item in media['spokenSources']])[index]
        label = f'take-{index + 1}'
        key = str(index + 1) * 64
        source.update(contentKey=key, absolutePath=f'/synthetic/{label}.mov', relativePath=f'{label}.mov')
        if index:
            media['spokenSources'][index - 1].update(sourceKey=key, wordIdPrefix=f'r{index + 1}.', offsetSeconds=offset, label=label)
        words, ranges = [], []
        template = transcript['words'][0]
        for sentence in sentences:
            start = cursor
            for text in sentence.split():
                begin, end = len(words), len(words) + 1
                words.append(dict(template, id=f'w{len(words)}', text=text, start=begin, end=end, rawStart=begin, rawEnd=end))
                cursor += 1
            ranges.append([start, cursor - 1])
        source['durationSeconds'] = transcript['durationSeconds'] = len(words)
        transcript['words'] = words
        offset += len(words) + 1
        spans.append(ranges)

    def part(span, reason=None):
        return dict(startWord=span[0], endWord=span[1], **({'takeReason': reason} if reason else {}))

    alternate, unique = spans[1][0], spans[1][2]
    story = [alternate, spans[0][1], unique]
    reasons = ['“The lighthouse”', None, 'Only take with “the largest ship”']
    moment = dict(kind='story', title='The lighthouse', idea='A small bulb saves a ship.', not_in_take='',
                  captionStyle='karaoke', captionReason='', score=8, verdict='post', scoreReason='',
                  parts=[part(alternate, reasons[0]), part(spans[0][0]), part(spans[0][1], '“A whale knocked it over”'), part(unique, reasons[2])])
    tightened = [[alternate[0] + 1, alternate[1]], story[1], unique]
    last_sentence = spans[0][-1]
    next_sentence = [alternate[0], alternate[0] + 7]
    return dict(project=project, momentsReply={'clips': [moment]}, momentParts=story, momentReasons=reasons,
                crossRecordingReply={'clips': [{**moment, 'parts': [part([spans[0][0][0], alternate[1]])]}]},
                planReply={'parts': [part(span) for span in tightened], 'cuts': []}, planParts=tightened,
                planReasons=[None, None, reasons[2]],
                shapeMinimumCase=shape_case('sentences-stop-at-recording-boundaries', [last_sentence, next_sentence],
                                            [last_sentence, next_sentence], word_text={last_sentence[1]: 'storms'}))


def shape_case(identifier, parts, kept, dropped=None, *, word_text=None, cut_word_ids=None, offered=None, **edits):
    return {'id': identifier, 'reply': {'parts': [{'startWord': start, 'endWord': end} for start, end in parts], **edits},
            'kept': kept, 'dropped': dropped, **({'wordText': word_text} if word_text else {}),
            **({'cutWordIds': cut_word_ids} if cut_word_ids else {}), **({'offered': offered} if offered else {})}


def shape_minimum_vectors():
    text = ('Copper lanterns all glowed brightly beside the pond. '
            'Silver lanterns lit up too. '
            'The keeper shut the gate and walked along the shore.').split()

    case = shape_case

    return {'words': [{'id': f'w{index}', 'text': word, 'start': index, 'end': index + 1}
                      for index, word in enumerate(text)],
            'cases': [
                case('five-second-sentence', [[8, 12], [0, 7]], [[0, 7]], 'parts[0]'),
                case('long-fragment-at-sentence-start', [[13, 21], [0, 7]], [[0, 7]], 'parts[0]'),
                case('long-fragment-at-sentence-end', [[14, 22], [0, 7]], [[0, 7]], 'parts[0]'),
                case('short-after-cut', [[0, 7], [13, 22]], [[13, 22]], 'parts[0]',
                     cuts=[{'startWord': 2, 'endWord': 3, 'reason': 'Trim the aside.'}]),
                case('short-after-speed', [[0, 7], [13, 22]], [[13, 22]], 'parts[0]', speed=1.25),
                case('complete-stretch-at-eight-seconds', [[0, 7]], [[0, 7]]),
                case('complete-story', [[13, 22], [0, 7]], [[13, 22], [0, 7]]),
                case('no-complete-part', [[8, 12]], []),
                case('cut-removes-sentence-opening', [[13, 22], [0, 7]], [[0, 7]], 'parts[0]',
                     cuts=[{'startWord': 13, 'endWord': 13, 'reason': 'Trim the opening.'}]),
                case('cut-removes-sentence-ending', [[13, 22], [0, 7]], [[0, 7]], 'parts[0]',
                     cuts=[{'startWord': 22, 'endWord': 22, 'reason': 'Trim the ending.'}]),
                case('saved-selection-with-cut-edge', [[8, 12]], [[9, 12]], cut_word_ids=['w8'], offered=[[8, 12]]),
                case('saved-selection-with-normalized-cut-edge', [[9, 12]], [[9, 12]], cut_word_ids=['w8'], offered=[[8, 12]]),
                case('unpunctuated-final-sentence', [[13, 22]], [[13, 22]], word_text={22: 'shore'}),
                *[case(identifier, [[0, 7]], [[0, 7]], word_text={7: ending}) for identifier, ending in [
                    ('arabic-question-mark', 'pond؟'), ('closing-guillemet', 'pond!»'),
                    ('quoted-ellipsis', "pond…'"), ('closing-brackets', 'pond.])'),
                ]],
            ]}


def parts_vectors():
    def ranges(parts):
        return [{'startWord': start, 'endWord': end} for start, end in parts]

    def effect(kind, start, end, **payload):
        return dict(kind=kind, startWord=start, endWord=end, reason='Make this beat land.', **payload)

    story = [[36, 43], [0, 7], [24, 31]]
    showreel = [[48, 55], [12, 19], [32, 39], [0, 7]]
    paced_showreel = [[52, 59], *showreel[1:]]
    opener = effect('motionTemplate', 48, 49, template={'name': 'logoSting', 'text': 'Vox', 'from': 0, 'to': 0})
    valid_showreel = {'parts': ranges(showreel), 'effects': [opener], 'musicTrackId': 'saved-bed'}
    music_shape = {'fadeIn': 0.5, 'fadeOut': 1, 'duckDb': -8,
                   'segments': [{'startWord': 14, 'endWord': 18, 'songFrom': 2, 'loop': False, 'gainDb': -3}]}
    return {
        'schema': 'voxclip-autopilot-parts/1', 'sources': {'shared/prompts/clip-autopilot.json': prompt_sha()},
        'transcript': {'words': [{'id': f'w{index}', 'text': f'beat{index}' + ('.' if index in {0, 6, 7, 8, 15, 23, 25, 31, 35, 43} else ''),
                                 'start': index / 2, 'end': (index + 1) / 2}
                                 for index in range(60)]},
        'scope': [0, 59], 'footageSources': {'companion': 12}, 'musicTrackId': 'saved-bed',
        'shapeMinimum': shape_minimum_vectors(),
        'withRecordings': recording_parts_vector(),
        'moments': [
            {'reply': {'clips': [{'kind': 'story', 'parts': ranges(story), 'not_in_take': 'The slogan was not spoken.'},
                                {'kind': 'stretch', 'parts': ranges([[8, 23]])},
                                {'kind': 'stretch', 'parts': ranges([[1, 20]])}]},
             'expect': [{'kind': 'story', 'parts': story}, {'kind': 'stretch', 'parts': [[8, 23]]}]},
            {'reply': {'clips': [{'kind': 'showreel', 'parts': ranges(showreel)}]},
             'expect': [{'kind': 'showreel', 'parts': showreel}]},
            {'wordTiming': {'index': 59, 'start': 30.2, 'end': 31.3},
             'reply': {'clips': [{'kind': 'showreel', 'parts': ranges(paced_showreel)}]},
             'expect': [{'kind': 'showreel', 'parts': paced_showreel}]},
        ],
        'plans': [
            {'id': 'effect-seam-and-footage', 'offered': ranges(story), 'wordSeconds': 1.5,
             'reply': {'parts': ranges(story), 'effects': [effect('motionTitle', 6, 25, text='Crosses the seam'),
                        effect('bRoll', 36, 37, footage={'sourceKey': 'companion', 'start': 1}),
                        effect('screenshot', 0, 1, footage={'sourceKey': 'companion', 'start': 2}),
                        effect('videoStack', 24, 25, footage={'sourceKey': 'companion', 'start': 3}),
                        effect('bRoll', 2, 3, footage={'sourceKey': 'not-offered', 'start': 1})]},
             'expect': {'kind': 'story', 'parts': story, 'seconds': 36, 'effects': ['bRoll', 'screenshot', 'videoStack']}},
            {'id': 'can-tighten-drop-and-reorder', 'offered': ranges(story), 'wordSeconds': 1.5,
             'reply': {'parts': ranges([[1, 6], [26, 31]])},
             'expect': {'kind': 'story', 'parts': [[1, 6], [26, 31]], 'seconds': 18, 'effects': []}},
            {'id': 'adjacent-parts-keep-their-seam', 'offered': ranges([[8, 15], [0, 7]]), 'wordSeconds': 1.5,
             'reply': {'parts': ranges([[8, 15], [0, 7]]),
                       'cuts': [{**part, 'kind': 'filler', 'reason': 'Remove a filler.'} for part in ranges([[7, 7], [8, 8]])],
                       'corrections': [{'word': 6, 'heard': 'beat8', 'text': 'fixed', 'reason': 'Correct the spelling.'}]},
             'expect': {'kind': 'story', 'parts': [[8, 15], [0, 7]], 'seconds': 21, 'effects': [], 'cuts': [[7, 7], [8, 8]], 'corrections': []}},
            {'id': 'cannot-extend-into-gap', 'offered': ranges(story), 'reply': {'parts': ranges([[35, 43]])}, 'expect': None},
            {'id': 'showreel-with-saved-bed', 'kind': 'showreel', 'offered': ranges(showreel), 'reply': valid_showreel,
             'expect': {'kind': 'showreel', 'parts': showreel, 'seconds': 16, 'effects': ['motionTemplate'], 'musicTrackId': 'saved-bed'}},
            {'id': 'showreel-without-music', 'kind': 'showreel', 'offered': ranges(showreel),
             'reply': {**valid_showreel, 'musicTrackId': 'unknown'}, 'expect': None},
            {'id': 'music-shape-on-the-picked-track',
             'reply': {'startWord': 12, 'endWord': 19, 'musicPick': 0, 'music': [
                 {'title': 'Warm pulse', 'mood': 'focused', 'prompt': 'Instrumental warm synth at 100 BPM',
                  'reason': 'Leave room for the words.', 'underVoiceDb': 18, **music_shape}]},
             'expect': {'kind': 'stretch', 'parts': [[12, 19]], 'seconds': 4, 'effects': [], 'musicShape': music_shape}},
            {'id': 'legacy-span', 'reply': {'startWord': 12, 'endWord': 19},
             'expect': {'kind': 'stretch', 'parts': [[12, 19]], 'seconds': 4, 'effects': []}},
        ],
    }


def graphics_vectors():
    def effect(kind, start, end=None, **payload):
        return {'kind': kind, 'startWord': start, 'endWord': start if end is None else end, 'reason': 'Support the claim.', **payload}

    def title(start, end=None, text='Make the stakes clear'):
        return effect('motionTitle', start, end, text=text)

    def card(start, text='The result'):
        return effect('motionTemplate', start, template={'name': 'titleCard', 'text': text})

    def counter(start, end=None):
        return effect('motionTemplate', start, end, template={'name': 'counter', 'from': 100, 'to': 200})

    def case(identifier, effects, kept, repairs, hook='', kept_hook=None, **reply):
        return {'id': identifier, 'reply': {'startWord': 0, 'endWord': 39, 'effects': effects, 'hook': hook, **reply},
                'expect': {'effectStarts': kept, 'hook': hook if kept_hook is None else kept_hook, 'repairs': repairs}}

    too_soon = 'less than 15 seconds after the previous title'
    overlap = 'a title overlaps the counter'
    too_long = 'hook title exceeds 6 words'
    long_title = 'Can we do this in only six weeks?'
    return {'id': 'voxclip-autopilot-graphics/1', 'transcript': {'words': [
                {'id': f'w{index}', 'text': 'word.' if index in {9, 24, 34} else 'word', 'start': index, 'end': index + 1}
                for index in range(40)]},
            'cases': [
                case('hook-word-limit', [], [], [['hook', 'repaired', 'cut to 6 words']],
                     hook='Can we\n do this in only six weeks?', kept_hook='Can we\n do this in only'),
                case('opening-motion-title-word-limit', [title(0, text=long_title)], [], [['effects[0]', 'dropped', too_long]]),
                case('opening-title-card-word-limit', [card(0, long_title)], [], [['effects[0]', 'dropped', too_long]]),
                case('sliding-window-keeps-first-in-playback-order', [title(16), title(2), card(17)], [2, 17],
                     [['effects[0]', 'dropped', too_soon]]),
                case('counter-overlap-keeps-title-and-allows-touching', [counter(4, 5), title(5), counter(6)], [5, 6],
                     [['effects[0]', 'dropped', overlap]]),
                case('hook-reserves-time-and-its-own-overlay', [title(14), title(15), counter(1), counter(2)], [15, 2],
                     [['effects[0]', 'dropped', too_soon], ['effects[2]', 'dropped', overlap]], hook='Can we do this?'),
                case('reordered-parts-use-edited-time', [title(2), title(28)], [28], [['effects[0]', 'dropped', too_soon]],
                     parts=[{'startWord': 25, 'endWord': 34}, {'startWord': 0, 'endWord': 9}]),
                case('part-speed-uses-rendered-time', [title(2), effect('speedForPart', 8, 11, rate=2), title(18)], [2, 8],
                     [['effects[2]', 'dropped', too_soon]]),
            ]}


def main():
    prompt = json.loads(PROMPT.read_text())
    (FIXTURES / 'plan-frames-cases.json').write_text(json.dumps(generated(prompt), indent=2, ensure_ascii=False) + '\n')
    (FIXTURES / 'plan-parts-cases.json').write_text(json.dumps(parts_vectors(), indent=2, ensure_ascii=False) + '\n')
    (FIXTURES / 'plan-graphics-cases.json').write_text(json.dumps(graphics_vectors(), indent=2, ensure_ascii=False) + '\n')
    sha = prompt_sha()
    for name in HAND_DERIVED:
        path = FIXTURES / name
        text = path.read_text()
        document = json.loads(text)
        old = document['sources']['shared/prompts/clip-autopilot.json']
        if old != sha:
            # Only the hash changes, so the hand-derived file keeps its own formatting.
            path.write_text(text.replace(old, sha))


if __name__ == '__main__':
    main()

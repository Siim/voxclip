#!/usr/bin/env python3
"""Generate the v8 frame's version gate and the agent thread wire (ADR-R55). The thread is optional at v8, which cut
edges share (generate_cut_edges_schema.py). Notes need v9 (ADR-R59). One v10 step carries a change row's clipId,
previousLabel, alternates and chosenAlternate (ADR-R60), a picture-mark aim, and the marked region on footage and motion cues (ADR-R61)."""
import json

from generate_spoken_sources_schema import PATH, populate as populate_spoken_sources


def obj(required, optional=None):
    return {'type': 'object', 'additionalProperties': False, 'required': list(required),
            'properties': {**required, **(optional or {})}}


def ref(name):
    return {'$ref': '#/$defs/' + name}


def arr(items, **limits):
    return {'type': 'array', 'items': items, **limits}


def choice(*values):
    return {'enum': list(values)}


def nullable(value):
    return {'anyOf': [value, {'type': 'null'}]}


def populate(schema):
    versions = sorted(set(schema['properties']['schemaVersion']['enum']) | {8, 9, 10})
    schema['properties']['schemaVersion']['enum'] = versions
    populate_spoken_sources(schema)
    for rule in schema['allOf']:
        voice = rule.get('then', {}).get('properties', {}).get('voiceLab', {})
        if voice.get('$ref') == '#/$defs/voiceLabV3':
            supported = rule['if']['properties']['schemaVersion']['enum']
            rule['if']['properties']['schemaVersion']['enum'] = sorted(set(supported) | {8, 9, 10})

    text = {'type': 'string'}
    boolean = {'type': 'boolean'}
    identifier = {'type': 'string', 'minLength': 1}
    integer = {'type': 'integer', 'minimum': 0, 'maximum': 2147483647}
    positive = {**integer, 'minimum': 1}
    patch = arr(ref('agentPatch'))
    roots = 'edits|captions|clipStyle|styleKit|clipControls|clipEffects|music|motionCues|captionTranslations|voiceLab|export'
    token = r'(?:[^/~\[\]]|~[0-3])+'
    selector = rf'(?:\[id={token}\])?'
    path = {'type': 'string', 'pattern': rf'^/(?:{roots}){selector}(?:/{token}{selector})*$'}
    defs = schema['$defs']
    defs['agentThread'] = obj({'id': identifier, 'mode': choice('propose', 'claude', 'askFirst'),
                               'turns': arr(ref('agentTurn'), maxItems=200)})
    # A link that opens Context demo carries the creator's address and range (2026-12-25): only that panel takes them,
    # start and end come together, and a picture is never an address.
    demo_fields = ('url', 'start', 'end', 'source')
    context_demo_link = {
        **obj({'panel': text, 'label': text}, {
            'target': text, 'url': {**text, 'minLength': 1, 'maxLength': 2048}, 'start': {'type': 'number', 'minimum': 0},
            'end': {'type': 'number', 'exclusiveMinimum': 0}, 'source': choice('webPage', 'picture')}),
        'dependentRequired': {'start': ['end'], 'end': ['start']},
        'if': {'anyOf': [{'required': [field]} for field in demo_fields]},
        'then': {'properties': {'panel': {'const': 'contextDemo'}}},
        'not': {'required': ['url', 'source'], 'properties': {'source': {'const': 'picture'}}},
    }
    defs['agentTurn'] = obj({
        'id': identifier, 'kind': choice('agent', 'run', 'outside'), 'createdAt': ref('timestamp'),
        'request': obj({'text': text, 'context': arr(ref('agentContext'))},
                       {'aim': ref('agentAim'), 'skill': obj({'name': text, 'text': text}), 'styleKit': ref('styleKit')}),
        'connector': text, 'model': text, 'summary': {**text, 'maxLength': 600},
        'steps': arr(obj({'tool': text, 'ok': boolean, 'digest': text, 'ms': integer}), maxItems=24),
        'state': choice('queued', 'running', 'pending', 'kept', 'undone', 'partial', 'stopped', 'failed'),
        'changes': arr(ref('agentChange')), 'offers': arr(ref('agentOffer')), 'events': arr(ref('agentEvent')),
    }, {'completedAt': ref('timestamp'), 'revisionOf': nullable(text),
        'check': nullable(obj({'ok': boolean, 'lines': arr(text)})), 'wasKept': nullable(boolean),
        'proposedClips': arr(obj({'id': identifier, 'number': positive, 'title': text}, {'wasKept': boolean})),
        'links': arr(context_demo_link, minItems=1, maxItems=24)})
    unit = {'type': 'number', 'minimum': 0, 'maximum': 1}
    size = {**unit, 'minimum': 0.01}
    defs['frameMark'] = {'oneOf': [
        obj({'kind': choice('box'), 'x': unit, 'y': unit, 'w': size, 'h': size}),
        obj({'kind': choice('arrow'), 'x1': unit, 'y1': unit, 'x2': unit, 'y2': unit}),
        obj({'kind': choice('scribble'), 'points': arr(obj({'x': unit, 'y': unit}), minItems=2, maxItems=256)}),
    ]}
    defs['agentAim'] = {'oneOf': [
        obj({'kind': choice('clip')}, {'clipId': identifier}),
        obj({'kind': choice('moment'), 'seconds': {'type': 'number'}}, {'clipId': identifier}),
        obj({'kind': choice('range'), 'start': {'type': 'number'}, 'end': {'type': 'number'}}, {'clipId': identifier}),
        obj({'kind': choice('words'), 'recordingKey': identifier, 'wordIds': arr(identifier, minItems=1, uniqueItems=True)}),
        obj({'kind': choice('change'), 'turnId': identifier, 'changeId': identifier}),
        obj({'kind': choice('mark'), 'seconds': {'type': 'number'}, 'shape': ref('frameMark')},
            {'clipId': identifier, 'recordingKey': identifier, 'sourceSeconds': {'type': 'number', 'minimum': 0}}),
    ]}
    defs['agentContext'] = obj({'kind': choice('clip', 'part', 'recording', 'words', 'line', 'panel', 'laneItem', 'timeRange')}, {
        'clipId': nullable(text), 'part': nullable(positive), 'sourceKey': nullable(text), 'startWordId': nullable(text),
        'endWordId': nullable(text), 'line': nullable(positive), 'panel': nullable(text),
        'itemId': nullable(text), 'itemKind': nullable(text),
        'startSeconds': nullable({'type': 'number'}), 'endSeconds': nullable({'type': 'number'}),
    })
    defs['agentChangeAlternate'] = {
        **obj(
            {'id': choice('A', 'B', 'C'), 'label': text, 'patch': patch},
            {'check': {'type': 'string', 'minLength': 1, 'maxLength': 140}, 'offerId': identifier},
        ),
        # Free alternates always carry a non-empty patch; paid alternates (with offerId) start empty until generated (#129).
        'if': {'not': {'required': ['offerId']}},
        'then': {'properties': {'patch': {'minItems': 1}}},
    }
    # A version set is modelled whole: A, B, then C in that order, and a chosen version from the set. JSON Schema can't
    # compare chosenAlternate with the IDs present, but the IDs are fixed by position, so the set's length decides which
    # letters it may name.
    lettered = lambda letter: {'allOf': [ref('agentChangeAlternate'), {'properties': {'id': {'const': letter}}}]}
    alternates = {'type': 'array', 'minItems': 2, 'maxItems': 3, 'prefixItems': [lettered('A'), lettered('B'), lettered('C')],
                  'items': False}
    defs['agentChange'] = obj({'id': identifier, 'label': text, 'undoName': text, 'state': choice('applied', 'undone'), 'patch': patch}, {
        'check': {'type': 'string', 'minLength': 1, 'maxLength': 140},
        'review': choice('needsYou', 'applied', 'kept', 'undone', 'revising'),
        'version': positive,
        'previousLabel': {**nullable(text), 'description': 'Schema v10 and later (ADR-R60).'},
        'clipId': {**nullable(identifier), 'description': 'Schema v10 and later (ADR-R60).'},
        'alternates': {**alternates, 'description': 'Schema v10 and later (ADR-R60, ADR-R61). A, B, then C, in that order.'},
        'chosenAlternate': {**choice('A', 'B', 'C'), 'description': 'Schema v10 and later (ADR-R60, ADR-R61). One of the IDs in alternates.'},
        'decidedAt': {**ref('timestamp'), 'description': 'Schema v10 and later (ADR-R60, #113).'},
    })
    defs['agentChange']['dependentRequired'] = {'alternates': ['chosenAlternate'], 'chosenAlternate': ['alternates']}
    defs['agentChange']['if'] = {'required': ['alternates'], 'properties': {'alternates': {'maxItems': 2}}}
    defs['agentChange']['then'] = {'properties': {'chosenAlternate': choice('A', 'B')}}
    defs['agentPatch'] = obj({'path': path, 'before': {}, 'after': {}}, {
        'beforeMissing': nullable({'const': True}), 'afterMissing': nullable({'const': True}),
        'beforeIndex': nullable(integer), 'afterIndex': nullable(integer), 'previousId': nullable(text), 'nextId': nullable(text),
    })
    number_range = lambda minimum, maximum: {'type': 'number', 'minimum': minimum, 'maximum': maximum}
    music_fades = {'fadeIn': number_range(0, 10), 'fadeOut': number_range(0, 10)}
    music_segment = obj({'startWord': integer, 'endWord': integer}, {
        'songFrom': number_range(0, 1800), 'loop': boolean, 'gainDb': number_range(-40, 12), **music_fades,
    })
    defs['agentMusicShape'] = {
        **obj({}, {**music_fades, 'duckDb': number_range(-24, 0), 'segments': arr(music_segment, maxItems=8)}),
        'minProperties': 1,
    }
    defs['agentOffer'] = obj({'id': identifier, 'kind': choice('generateMusic', 'revoice', 'illustration', 'lipSync', 'makeItPostable'),
                              'label': text, 'quoteUSD': {**text, 'pattern': r'^[0-9]+\.[0-9]{2}$'},
                              'state': choice('offered', 'bought', 'declined', 'failed')}, {
        'assetId': nullable(text), 'target': nullable(text), 'brief': nullable(text),
        'words': nullable({'type': 'array', 'maxItems': 500, 'items': text}),
        'musicShape': {**ref('agentMusicShape'), 'description': 'Schema v10 and later (#129).'},
    })
    defs['agentEvent'] = obj({'kind': choice('hand', 'keep', 'undo', 'redo', 'bought'), 'undoName': text,
                              'target': text, 'at': ref('timestamp')}, {'patch': nullable(patch)})
    schema['properties']['agentThread'] = {**ref('agentThread'), 'description': 'Optional in schema v8 and later. Queued turns require schema v10. Core validates patch semantics, distinct ids, and the 2 MiB thread cap.'}
    seconds = {'type': 'number', 'minimum': 0}
    defs['recordingNote'] = obj({'id': identifier, 'recordingKey': identifier, 'seconds': seconds,
                                 'text': identifier, 'spoken': boolean, 'createdAt': ref('timestamp')},
                                {'endSeconds': seconds})
    schema['properties']['notes'] = {**arr(ref('recordingNote')), 'description': 'Creator notes on raw recordings, written in schema v9 when nonempty.'}

    legacy_parts = {'items': {'not': {'required': ['takeReason']}}}
    without_spoken = {'properties': {'edits': {'properties': {'clips': {'items': {
        'not': {'required': ['displacedVersions']}, 'properties': {'parts': legacy_parts}}}}}}}
    rule = {
        'if': {'properties': {'schemaVersion': {'minimum': 8}}},
        'then': {'if': {'properties': {'media': {'required': ['spokenSources']}}},
                 'then': {'properties': {'media': {'required': ['additionalSources']}, 'transcript': ref('transcript')}},
                 'else': without_spoken},
        'else': {'not': {'required': ['agentThread']}},
    }
    legacy_rule = {'properties': {'schemaVersion': {'const': 8}}}
    notes_rule = {'if': {'properties': {'schemaVersion': {'maximum': 8}}},
                  'then': {'not': {'required': ['notes']}}}
    without_region = {'items': {'not': {'required': ['region']}}}
    change_fields = {'not': {'anyOf': [
        {'required': ['clipId']}, {'required': ['previousLabel']},
        {'required': ['alternates']}, {'required': ['chosenAlternate']}, {'required': ['decidedAt']},
    ]}}
    agent_fields_rule = {
        '$comment': 'Change-row clips and alternates (ADR-R60), change-row decision stamps (#113), picture marks (ADR-R61) and queued turns (#112) need v10.',
        'if': {'properties': {'schemaVersion': {'maximum': 9}}},
        'then': {'properties': {
            'agentThread': {'properties': {'turns': {'items': {'properties': {
                'state': {'not': {'const': 'queued'}},
                'request': {'properties': {
                    'aim': {'not': {'required': ['kind'], 'properties': {'kind': {'const': 'mark'}}}}}},
                'changes': {'items': change_fields},
                'offers': {'items': {'not': {'required': ['musicShape']}}},
                'links': {'items': {'not': {'anyOf': [{'required': [field]} for field in demo_fields]}}}}}}}},
            'media': {'properties': {'footage': without_region}},
            'motionCues': without_region,
        }},
    }
    # These rules keep their place among the others: rules written after them (the v11 one) stay after them.
    def ours(existing):
        return existing.get('if') in (legacy_rule, rule['if'], agent_fields_rule['if']) or existing == notes_rule
    at = next((index for index, existing in enumerate(schema['allOf']) if ours(existing)), len(schema['allOf']))
    others = [existing for existing in schema['allOf'] if not ours(existing)]
    schema['allOf'] = others[:at] + [rule, notes_rule, agent_fields_rule] + others[at:]


if __name__ == '__main__':
    import sys
    schema = json.loads(PATH.read_text())
    populate(schema)
    generated = json.dumps(schema, indent=2, ensure_ascii=False) + '\n'
    if '--check' in sys.argv:
        if not PATH.exists() or PATH.read_text() != generated:
            raise SystemExit('project.schema.json is stale; run tools/schemas/generate_agent_thread_schema.py')
    else:
        PATH.write_text(generated)

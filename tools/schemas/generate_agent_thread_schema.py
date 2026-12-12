#!/usr/bin/env python3
"""Generate the v8 frame's version gate and the agent thread wire (ADR-R55). The thread is optional at v8, which cut
edges share (generate_cut_edges_schema.py). Notes need v9 (ADR-R59). One v10 step carries a change row's clipId and
previousLabel (ADR-R60), a picture-mark aim, and the marked region on footage and motion cues (ADR-R61)."""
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
    request = obj({'text': text, 'context': arr(ref('agentContext'))},
                  {'aim': ref('agentAim'), 'skill': obj({'name': text, 'text': text}), 'styleKit': ref('styleKit')})
    defs['agentTurn'] = obj({
        'id': identifier, 'kind': choice('agent', 'run', 'outside'), 'createdAt': ref('timestamp'),
        'request': request,
        'connector': text, 'model': text, 'summary': {**text, 'maxLength': 600},
        'steps': arr(obj({'tool': text, 'ok': boolean, 'digest': text, 'ms': integer}), maxItems=24),
        'state': choice('queued', 'running', 'pending', 'kept', 'undone', 'partial', 'stopped', 'failed'),
        'changes': arr(ref('agentChange')), 'offers': arr(ref('agentOffer')), 'events': arr(ref('agentEvent')),
    }, {'completedAt': ref('timestamp'), 'revisionOf': nullable(text),
        'check': nullable(obj({'ok': boolean, 'lines': arr(text)})), 'wasKept': nullable(boolean),
        'proposedClips': arr(obj({'id': identifier, 'number': positive, 'title': text}, {'wasKept': boolean})),
        'links': arr(obj({'panel': text, 'label': text}, {'target': text}), minItems=1, maxItems=24),
        'continuation': {**obj({}, {'answer': request}),
                         'description': 'Schema v10 and later (#112): the turn waits for the thread\'s spending approval '
                                        'and resumes after Allow, with the answer to its question when it has one.'}})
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
    defs['agentChange'] = obj({'id': identifier, 'label': text, 'undoName': text, 'state': choice('applied', 'undone'), 'patch': patch}, {
        'check': {'type': 'string', 'minLength': 1, 'maxLength': 140},
        'review': choice('needsYou', 'applied', 'kept', 'undone', 'revising'),
        'version': positive,
        'previousLabel': {**nullable(text), 'description': 'Schema v10 and later (ADR-R60).'},
        'clipId': {**nullable(identifier), 'description': 'Schema v10 and later (ADR-R60).'},
        'decidedAt': {**ref('timestamp'), 'description': 'Schema v10 and later (ADR-R60, #113).'},
    })
    defs['agentPatch'] = obj({'path': path, 'before': {}, 'after': {}}, {
        'beforeMissing': nullable({'const': True}), 'afterMissing': nullable({'const': True}),
        'beforeIndex': nullable(integer), 'afterIndex': nullable(integer), 'previousId': nullable(text), 'nextId': nullable(text),
    })
    defs['agentOffer'] = obj({'id': identifier, 'kind': choice('generateMusic', 'revoice', 'illustration', 'lipSync', 'makeItPostable'),
                              'label': text, 'quoteUSD': {**text, 'pattern': r'^[0-9]+\.[0-9]{2}$'},
                              'state': choice('offered', 'bought', 'declined', 'failed')}, {
        'assetId': nullable(text), 'target': nullable(text), 'brief': nullable(text),
        'words': nullable({'type': 'array', 'maxItems': 500, 'items': text}),
    })
    defs['agentEvent'] = obj({'kind': choice('hand', 'keep', 'undo', 'redo', 'bought'), 'undoName': text,
                              'target': text, 'at': ref('timestamp')}, {'patch': nullable(patch)})
    schema['properties']['agentThread'] = {**ref('agentThread'), 'description': 'Optional in schema v8 and later. Queued turns and continuations require schema v10. Core validates patch semantics, distinct ids, and the 2 MiB thread cap.'}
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
    change_fields = {'not': {'anyOf': [{'required': ['clipId']}, {'required': ['previousLabel']}, {'required': ['decidedAt']}]}}
    agent_fields_rule = {
        '$comment': 'Change-row clips (ADR-R60), change-row decision stamps (#113), picture marks (ADR-R61), queued turns and waiting continuations (#112) need v10.',
        'if': {'properties': {'schemaVersion': {'maximum': 9}}},
        'then': {'properties': {
            'agentThread': {'properties': {'turns': {'items': {'not': {'required': ['continuation']}, 'properties': {
                'state': {'not': {'const': 'queued'}},
                'request': {'properties': {
                    'aim': {'not': {'required': ['kind'], 'properties': {'kind': {'const': 'mark'}}}}}},
                'changes': {'items': change_fields}}}}}},
            'media': {'properties': {'footage': without_region}},
            'motionCues': without_region,
        }},
    }
    schema['allOf'] = [existing for existing in schema['allOf']
                       if existing.get('if') not in (legacy_rule, rule['if'], agent_fields_rule['if']) and existing != notes_rule] + [
        rule, notes_rule, agent_fields_rule]


if __name__ == '__main__':
    schema = json.loads(PATH.read_text())
    populate(schema)
    PATH.write_text(json.dumps(schema, indent=2, ensure_ascii=False) + '\n')

#!/usr/bin/env python3
"""Generate the portable Style Kit schema and the embedded project contract."""

import copy
import json

from generate_agent_thread_schema import PATH, populate as populate_agent_thread


def main():
    project = json.loads(PATH.read_text())
    populate_agent_thread(project)
    identifier = {'type': 'string', 'pattern': '^[a-z0-9]+(?:-[a-z0-9]+)*$', 'maxLength': 80}
    style = copy.deepcopy(project['$defs']['clipStyle'])
    style['properties']['captionPicks'] = {'type': 'object', 'maxProperties': 0}
    kit = {
        'type': 'object', 'additionalProperties': False,
        'required': ['id', 'name', 'version', 'clipStyle'],
        'properties': {
            'id': identifier,
            'name': {'type': 'string', 'minLength': 1, 'maxLength': 80, 'pattern': r'^[^\x00-\x1f\x7f]*\S[^\x00-\x1f\x7f]*$'},
            'version': {'type': 'integer', 'minimum': 1, 'maximum': 2147483647},
            'clipStyle': style,
            'look': {'anyOf': [identifier, {'type': 'string', 'pattern': '^[A-Za-z0-9]{1,40}$'}]},
            **dict.fromkeys(('titleTemplateId', 'motionTemplateId', 'intro', 'outro'), identifier),
            'musicTaste': {'type': 'string', 'maxLength': 1000},
            'soundEffectIds': {'type': 'array', 'maxItems': 32, 'uniqueItems': True, 'items': identifier},
            'effectTemplates': {'type': 'object', 'additionalProperties': False,
                                'properties': dict.fromkeys(('title', 'overlay-text', 'look', 'zoom', 'sound'), {'type': 'object'})},
        },
    }
    project['properties']['styleKit'] = {'$ref': '#/$defs/styleKit'}
    project['$defs']['styleKit'] = kit
    PATH.write_text(json.dumps(project, indent=2, ensure_ascii=False) + '\n')
    standalone = {'$schema': project['$schema'], '$id': project['$id'].replace('project.schema', 'style-kit.schema'),
                  'title': 'VoxClip Style Kit', **kit}
    PATH.with_name('style-kit.schema.json').write_text(json.dumps(standalone, indent=2, ensure_ascii=False) + '\n')


if __name__ == '__main__':
    main()

#!/usr/bin/python3
"""The scene replay's Claude Code (scene plan package 5, step 6).

It answers VoxClip's probes as Claude Code signed in with a plan, then makes one directing run through the chat's MCP
server, as Claude Code would: the guide, where the person is, a page with two mistakes, the report, the corrected page laid
out in the area over the body, a look, an edit, a second look, the music's facts, its drop on a word, and the answer. It
writes down every byte VoxClip sent it and every call it made, in the folder VOXCLIP_SCENE_REPLAY_LOG names.
"""
import base64
import json
import math
import os
import sys
from pathlib import Path
from urllib.request import ProxyHandler, Request, build_opener

here = Path(__file__).parent
args = sys.argv[1:]

if args == ['--version']:
    print('2.1.309 (Claude Code)')
    sys.exit(0)
if '--help' in args:
    catalog = json.loads((here.parents[2] / 'catalog' / 'llm-providers.json').read_text(encoding='utf-8'))
    flags = next(c for c in catalog['connectors'] if c['id'] == 'claude-code')['cli']['detect']['help']
    print('\n'.join(flags['requiredFlags'] + flags['optionalFlags']))
    sys.exit(0)
if args == ['auth', 'status', '--json']:
    print(json.dumps({'loggedIn': True, 'authMethod': 'claude.ai'}))
    sys.exit(0)
if '--mcp-config' not in args:
    print(f'The scene replay has no answer for {args}', file=sys.stderr)
    sys.exit(2)

replay = json.loads((here / 'scene-session' / 'session.json').read_text(encoding='utf-8'))
log = Path(os.environ['VOXCLIP_SCENE_REPLAY_LOG'])
prompt = sys.stdin.buffer.read()
(log / 'prompt.txt').write_bytes(prompt)
if '--system-prompt' in args:
    (log / 'system.txt').write_text(args[args.index('--system-prompt') + 1], encoding='utf-8')
server = json.loads(Path(args[args.index('--mcp-config') + 1]).read_text(encoding='utf-8'))['mcpServers']['voxclip']
client = build_opener(ProxyHandler({}))
calls = []


def fail(message):
    (log / 'failure.txt').write_text(message, encoding='utf-8')
    (log / 'calls.json').write_text(json.dumps(calls, indent=1), encoding='utf-8')
    print(message, file=sys.stderr)
    sys.exit(1)


def send(method, params):
    message = json.dumps({'jsonrpc': '2.0', 'id': len(calls) + 1, 'method': method, 'params': params}).encode('utf-8')
    request = Request(server['url'], message, {**server['headers'], 'Content-Type': 'application/json',
                                               'Accept': 'application/json, text/event-stream'})
    # A page's check takes minutes; Claude Code waits as long (MCP_TOOL_TIMEOUT).
    with client.open(request, timeout=900) as response:
        body = response.read()
    number = len(calls) + 1
    name = params.get('name', method).replace('/', '-')
    (log / f'{number:02d}-{name}.sent.json').write_bytes(message)
    (log / f'{number:02d}-{name}.json').write_bytes(body)
    reply = json.loads(body)
    if 'result' not in reply:
        fail(f'{method} {params.get("name", "")}: {reply}')
    result = reply['result']
    calls.append({'method': method, 'tool': params.get('name'), 'sent': len(message), 'received': len(body),
                  'error': bool(result.get('isError', False))})
    return result


def call(tool, arguments, ok=True):
    result = send('tools/call', {'name': tool, 'arguments': arguments})
    text = result['content'][0]['text']
    if result.get('isError', False) == ok:
        fail(f'{tool}: expected {"an answer" if ok else "a refusal"}, got {text[:2000]}')
    return (json.loads(text) if ok else text), [part for part in result['content'][1:] if part.get('type') == 'image']


page = replay['page']
clip_id = replay['clipId']
send('initialize', {'protocolVersion': '2025-11-25', 'capabilities': {}, 'clientInfo': {'name': 'claude-code', 'version': '2.1.309'}})
listed = {tool['name'] for tool in send('tools/list', {})['tools']}
if not set(replay['tools']) <= listed:
    fail(f'tools/list lacks {sorted(set(replay["tools"]) - listed)}')

# The guide, then where the person is before anything is laid out (the guide's rule 2).
call('scene_guide', {})
where, _ = call('read_scene', {'clipId': clip_id})
samples = where.get('person') or fail(f'read_scene gave no person: {where}')


def layout(area):
    """The type size and place that fit `area`: a two-digit number and its label in a row, the digits' ink `air` below the
    area's top (under the chin) and `margin` above its bottom."""
    x, y, w, h = area
    rule = page['layout']
    size = math.floor(min(rule['largestNumber'], (w - 2 * rule['margin']) / rule['rowWidth'],
                          (h - rule['air'] - rule['margin']) / rule['ink']))
    return size, {'left': x, 'width': w, 'top': y + rule['air'] - math.floor(rule['inkTop'] * size)}


# The beats show the words being spoken, so the page hides the captions (rule 9): their place is the page's.
key = 'overCaptionsHidden' if page['captions'] == 'hidden' else 'over'
areas = [area for sample in samples for area in sample[key]]
if not areas:
    fail(f'read_scene gave no over area: {samples}')
# The largest type, and of two areas that give it, the wider one: the row is centred in it.
size, place = max((layout(area) for area in areas), key=lambda item: (item[0], item[1]['width']))
data = json.loads(json.dumps(page['data']))
rule = page['layout']
data['type'] = {'number': size, 'label': max(rule['smallestLabel'], round(size * rule['label']))}
data['place'].update(place)
files = {name: (here / 'scene-session' / name).read_text(encoding='utf-8') for name in page['files']}


def write_arguments(texts):
    return {'clipId': clip_id, 'title': page['title'], 'files': [{'name': n, 'text': t} for n, t in texts.items()],
            'fonts': page['fonts'], 'layers': page['layers'], 'captions': page['captions'], 'beats': page['beats'],
            'data': {page['shape']: data}}


# A page with two mistakes; the report names the first fix and the other.
broken = dict(files)
for mistake in replay['mistakes']:
    broken[mistake['file']] = broken[mistake['file']].replace(mistake['find'], mistake['with'], 1)
report, _ = call('write_scene', write_arguments(broken), ok=False)
missing = [part for part in replay['report'] if part not in report]
if missing:
    fail(f'the report lacks {missing}: {report}')
written, _ = call('write_scene', write_arguments(files))


def look(number, times):
    answer, images = call('read_frames', {'clipId': clip_id, 'picture': 'finished', 'times': times})
    if len(images) != len(times):
        fail(f'look {number}: {len(images)} pictures for {len(times)} times')
    for index, image in enumerate(images):
        (log / f'look-{number}-{index + 1}.jpg').write_bytes(base64.b64decode(image['data']))
    return answer


look(1, replay['looks'][0])
edit = replay['edit']
call('edit_scene', {'clipId': clip_id, 'set': [{'shape': page['shape'], 'pointer': edit['pointer'], 'value': edit['value']}]})
look(2, replay['looks'][1])
call('music_facts', {'clipId': clip_id})
call('place_music_moment', {'clipId': clip_id, 'wordId': replay['music']['wordId'], 'trackSeconds': replay['music']['trackSeconds']})

(log / 'layout.json').write_text(json.dumps({'area': place, 'number': size, 'areas': areas}), encoding='utf-8')
(log / 'calls.json').write_text(json.dumps(calls, indent=1), encoding='utf-8')
print(json.dumps({'type': 'result', 'subtype': 'success', 'is_error': False, 'structured_output': replay['result'],
                  'usage': {'input_tokens': 0, 'output_tokens': 0, 'cache_read_input_tokens': 0,
                                                                       'cache_creation_input_tokens': 0}}), flush=True)

#!/usr/bin/python3
import json
import os
import re
import signal
import subprocess
import sys
import time
from pathlib import Path
from urllib.request import ProxyHandler, Request, build_opener

here = Path(__file__).parent
fixture = json.loads((here / 'harness-session.json').read_text(encoding='utf-8'))
codex = fixture['codex']
providers = json.loads((here.parents[2] / 'catalog' / 'llm-providers.json').read_text(encoding='utf-8'))
catalog = next(provider['cli'] for provider in providers['connectors'] if provider['id'] == 'codex')
args = sys.argv[1:]
assert args[0] == 'exec' and args[-1] == '-'
assert all(args.count(flag) == 1 for flag in codex['requiredFlags'])
assert not set(args).intersection(catalog['forbiddenFlags'])
assert args[args.index('--sandbox') + 1] == 'read-only'
assert Path(args[args.index('--cd') + 1]).resolve() == Path.cwd() and not list(Path.cwd().iterdir())
assert sorted(args[index + 1] for index, value in enumerate(args) if value == '--disable') == sorted(catalog['disableFeatures'])
overrides = []
arguments = iter(args)
for value in arguments:
    if value in ('-c', '--config'):
        override = next(arguments)
    elif value.startswith('--config='):
        override = value.split('=', 1)[1]
    elif value.startswith('-c'):
        override = value[2:].removeprefix('=')
    else:
        continue
    overrides.append(override.split('=', 1))
settings = dict(overrides)
assert len(overrides) == len(settings)
assert set(settings) <= set(codex['configs']) | {'mcp_servers', 'developer_instructions', 'model_reasoning_effort'}
assert all(settings[key] == value for key, value in codex['configs'].items())
server = re.fullmatch(r'\{voxclip=\{url="(http://127\.0\.0\.1:[0-9]+/mcp)",bearer_token_env_var="(VOXCLIP_HARNESS_BEARER_[0-9a-f]{32})",default_tools_approval_mode="approve"\}\}', settings['mcp_servers'])
assert server is not None, 'Expected exactly the VoxClip loopback MCP server'
secret = os.environ[server[2]]
assert secret and not any(secret in arg for arg in args)
assert all('127.0.0.1' in os.environ[key].split(',') for key in ('NO_PROXY', 'no_proxy'))
schema = json.loads(Path(args[args.index('--output-schema') + 1]).read_text(encoding='utf-8'))
assert schema['type'] == 'object' and 'calls' not in schema['properties']
prompt = sys.stdin.buffer.read().decode('utf-8')
assert 'PROJECT DIGEST' not in prompt
client = build_opener(ProxyHandler({}))


def emit(event_type, **fields):
    print(json.dumps({'type': event_type, **fields}), flush=True)


def send(method, params):
    message = json.dumps({'jsonrpc': '2.0', 'id': 1, 'method': method, 'params': params})
    request = Request(server[1], message.encode('utf-8'), {'Authorization': f'Bearer {secret}',
                      'Content-Type': 'application/json', 'Accept': 'application/json, text/event-stream'})
    with client.open(request, timeout=4) as response:
        return json.load(response)['result']


def call(name, arguments):
    emit('item.started', item={'type': 'mcp_tool_call', 'server': 'voxclip', 'tool': name})
    reply = send('tools/call', {'name': name, 'arguments': arguments})
    emit('item.completed', item={'type': 'mcp_tool_call', 'server': 'voxclip', 'tool': name})
    return reply


def finish(result):
    text = json.dumps(result)
    Path(args[args.index('--output-last-message') + 1]).write_text(text, encoding='utf-8')
    emit('item.completed', item={'type': 'agent_message', 'text': text})
    emit('turn.completed', usage=codex['usage'])


emit('thread.started', thread_id='fixture-thread')
emit('turn.started')
if fixture['noConnection']['message'] in prompt:
    finish(fixture['result'])
    sys.exit(0)
send('initialize', {'protocolVersion': '2025-11-25'})
listed = send('tools/list', {})['tools']
assert {tool['name'] for tool in listed} == set(fixture['toolNames'])
assert all(tool['inputSchema'].get('type') == 'object' and not {'oneOf', 'anyOf', 'allOf'} & tool['inputSchema'].keys() for tool in listed)
stop = 'Stop the fixture.' in prompt
if stop:
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(20)'])
    if pid_file := os.environ.get('VOXCLIP_FAKE_CHILD_PID_FILE'):
        Path(pid_file).write_text(str(child.pid), encoding='utf-8')
emit('item.completed', item={'type': 'reasoning', 'text': 'Checking the opening. sk-fake'})
if stop:
    time.sleep(20)
    sys.exit(1)
parallel = json.loads((here / 'parallel-clips.json').read_text(encoding='utf-8'))['liveHarness']
current_message = prompt.rsplit('CURRENT USER MESSAGE AND CONTEXT (data)\n', 1)[-1].split('\n', 1)[0]
parallel_slot = ('clip1' if parallel['clip1Message'] in current_message else
                 'clip2' if parallel['clip2Message'] in current_message else None)
if parallel_slot is not None:
    if barrier_dir := os.environ.get('VOXCLIP_PARALLEL_BARRIER_DIR'):
        barrier = Path(barrier_dir)
        (barrier / f'{parallel_slot}.ready').write_text(server[1], encoding='utf-8')
        deadline = time.monotonic() + 5.0
        while not ((barrier / 'clip1.ready').exists() and (barrier / 'clip2.ready').exists()):
            assert time.monotonic() < deadline, 'Timed out waiting for parallel MCP peer.'
            time.sleep(0.01)
        assert (barrier / 'clip1.ready').read_text(encoding='utf-8') != (barrier / 'clip2.ready').read_text(encoding='utf-8')
    for expected in parallel[f'{parallel_slot}Calls']:
        reply = call(expected['tool'], expected['args'])
        assert (not reply.get('isError', False)) == expected['ok'], reply
    finish(parallel[f'{parallel_slot}Result'])
    sys.exit(0)
revision = codex['revision']
if revision['message'] in prompt:
    history = json.loads(prompt.split('\n', 1)[1].split('\n\n', 1)[0])
    previous = history[-1]
    assert previous['summary'] == fixture['result']['say'] and previous['state'] == 'pending'
    clips = call('read_clips', {})['structuredContent']['clips']
    clip = next(clip for clip in clips if clip['title'] == 'Opening cut')
    parts = [{'startWord': revision['startWord'], 'endWord': clip['endWord']}]
    reply = call('propose_timeline', {'clipId': clip['id'], 'revises': previous['id'], 'parts': parts, 'reason': revision['say']})
    assert not reply.get('isError', False), reply
    finish({**fixture['result'], 'say': revision['say']})
    sys.exit(0)
replay = fixture['staleRead'] if fixture['staleRead']['message'] in prompt else fixture
for index, expected in enumerate(replay['calls'], start=1):
    reply = call(expected['tool'], expected['args'])
    assert (not reply.get('isError', False)) == expected['ok']
    if codex['error']['message'] in prompt and index == codex['error']['afterCalls']:
        emit('turn.failed', error={'message': 'Synthetic failure after a proposal.'})
        sys.exit(1)
    if codex['network']['message'] in prompt and index == codex['network']['afterCalls']:
        emit('turn.failed', error={'message': codex['network']['transportError']})
        sys.exit(1)
    if codex['timeout']['message'] in prompt and index == codex['timeout']['afterCalls']:
        sys.exit(codex['timeout']['exitCode'])
    if codex['modelUnavailable']['message'] in prompt and index == codex['modelUnavailable']['afterCalls']:
        emit('turn.failed', error={'message': 'model_not_found'})
        sys.exit(1)
finish(fixture['result'])

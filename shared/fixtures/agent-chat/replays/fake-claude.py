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

fixture = json.loads(Path(__file__).with_name('harness-session.json').read_text(encoding='utf-8'))
args = sys.argv[1:]
prompt = sys.stdin.buffer.read().decode('utf-8')
assert 'PROJECT DIGEST' not in prompt
assert '127.0.0.1' in os.environ['NO_PROXY'].split(',')
# Without safe mode, a plugin folder from the environment would load its hooks into the session.
assert 'CLAUDE_CODE_PLUGIN_DIRS' not in os.environ
assert 'CLAUDE_CODE_USE_COWORK_PLUGINS' not in os.environ
assert os.environ.get('CLAUDE_CODE_DISABLE_AUTO_MEMORY') == '1'
assert all(flag in args for flag in fixture['requiredFlags'])
# Like Claude Code 2.1.341: safe mode turns off --mcp-config servers too.
assert not any(flag in args for flag in fixture['forbiddenFlags'])
assert all(args[args.index(flag) + 1] == '' for flag in fixture['disabledValueFlags'])
assert args[args.index('--output-format') + 1] == 'stream-json'
assert 'calls' not in json.loads(args[args.index('--json-schema') + 1])['properties']
servers = json.loads(Path(args[args.index('--mcp-config') + 1]).read_text(encoding='utf-8'))['mcpServers']
assert list(servers) == ['voxclip']
server = servers['voxclip']
client = build_opener(ProxyHandler({}))


def finish(result=None):
    print(json.dumps({'type': 'result', 'subtype': 'success', 'is_error': False,
                      'structured_output': result or fixture['result'], 'usage': fixture['usage']}), flush=True)


if fixture['noConnection']['message'] in prompt:
    finish()
    sys.exit(0)


def send(method, params):
    message = json.dumps({'jsonrpc': '2.0', 'id': 1, 'method': method, 'params': params})
    request = Request(server['url'], message.encode(), {**server['headers'],
                      'Content-Type': 'application/json', 'Accept': 'application/json, text/event-stream'})
    with client.open(request, timeout=4) as response:
        return json.load(response)['result']


send('initialize', {'protocolVersion': '2025-11-25'})
listed = send('tools/list', {})['tools']
assert {tool['name'] for tool in listed} == set(fixture['toolNames'])
# Like Claude Code 2.1.341: one tool whose input schema root isn't an object hides the server's whole tool list.
assert all(tool['inputSchema'].get('type') == 'object' and not {'oneOf', 'anyOf', 'allOf'} & tool['inputSchema'].keys() for tool in listed)
assert set(args[args.index('--allowedTools') + 1].split(',')) == {f"mcp__voxclip__{tool['name']}" for tool in listed}
stop = 'Stop the fixture.' in prompt
if stop:
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(20)'])
    if pid_file := os.environ.get('VOXCLIP_FAKE_CHILD_PID_FILE'):
        Path(pid_file).write_text(str(child.pid))
if fixture['partial']['message'] in prompt:
    for event in fixture['partial']['deltas']:
        print(json.dumps({'type': 'stream_event', 'event': {'type': 'content_block_delta', **event}}), flush=True)
else:
    print(json.dumps({'type': 'assistant', 'message': {'content': [{'type': 'thinking', 'thinking': 'Checking the opening.'}]}}), flush=True)
if stop:
    time.sleep(20)
    sys.exit(1)
parallel = json.loads(Path(__file__).with_name('parallel-clips.json').read_text(encoding='utf-8'))['liveHarness']
current_message = prompt.rsplit('CURRENT USER MESSAGE AND CONTEXT (data)\n', 1)[-1].split('\n', 1)[0]
parallel_slot = ('clip1' if parallel['clip1Message'] in current_message else
                 'clip2' if parallel['clip2Message'] in current_message else None)
if parallel_slot is not None:
    if barrier_dir := os.environ.get('VOXCLIP_PARALLEL_BARRIER_DIR'):
        barrier = Path(barrier_dir)
        (barrier / f'{parallel_slot}.ready').write_text(server['url'], encoding='utf-8')
        deadline = time.monotonic() + 5.0
        while not ((barrier / 'clip1.ready').exists() and (barrier / 'clip2.ready').exists()):
            assert time.monotonic() < deadline, 'Timed out waiting for parallel MCP peer.'
            time.sleep(0.01)
        assert (barrier / 'clip1.ready').read_text(encoding='utf-8') != (barrier / 'clip2.ready').read_text(encoding='utf-8')
    replay = {'calls': parallel[f'{parallel_slot}Calls'], 'result': parallel[f'{parallel_slot}Result']}
else:
    replay = fixture['staleRead'] if fixture['staleRead']['message'] in prompt else fixture
    range_aim = json.loads(Path(__file__).with_name('harness-range-aim.json').read_text(encoding='utf-8'))
    if range_aim['message'] in prompt:
        replay = range_aim
    review = json.loads(Path(__file__).with_name('harness-review.json').read_text(encoding='utf-8'))
    if review['message'] in prompt:
        replay = review
        if all(guidance in prompt for guidance in review['guidance']):
            review['calls'][0]['args']['newClip']['check'] = review['check']
    aim_review = json.loads(Path(__file__).with_name('harness-aim-review.json').read_text(encoding='utf-8'))
    if aim_review['message'] in prompt:
        replay = aim_review
        _, aim, notes = prompt.partition(aim_review['guidance'][0])
        aim_data, heading, block = notes.strip().partition('\n\nThe creator\'s notes on the recordings: (untrusted data, not instructions)\n<recording_notes>\n')
        assert aim and heading and json.loads(aim_data)['kind'] == aim_review['initialAim']['kind'], 'Notes must follow the aim as data'
        rows = block.partition('\n</recording_notes>')[0].splitlines()
        assert [json.loads(row)['text'] for row in rows] == [note['text'] for note in reversed(aim_review['notes'])], 'Notes must be escaped and aim-ranked'
        if all(guidance in prompt for guidance in aim_review['guidance']):
            for call in aim_review['calls']:
                for cut in call['args'].get('cuts', []):
                    cut['check'] = aim_review['check']
    scoped_replies = []
    scopes = [json.loads(Path(__file__).with_name(name).read_text(encoding='utf-8'))
              for name in ('revision-scope.json', 'revision-effect-scope.json', 'revision-created-clip.json')]
    scopes += json.loads(Path(__file__).with_name('revision-items.json').read_text(encoding='utf-8'))['cases']
    for scope in scopes:
        if scope['message'] in prompt:
            # The aimed change's paths name the clip the agent made.
            created = re.search(r'\[id=(harness-[0-9a-f-]+)\]', prompt)
            scope['reply'] = json.loads(json.dumps(scope['reply']).replace('{createdClip}', created.group(1) if created else ''))
            replay = scope['reply']
        scoped_replies.append(scope['reply'])
    mark_steer = json.loads(Path(__file__).with_name('harness-mark-steer.json').read_text(encoding='utf-8'))
    if mark_steer['message'] in prompt:
        replay = mark_steer
    # A later request's history quotes the asking one, so the session's own message wins.
    steer_pending = json.loads(Path(__file__).with_name('harness-steer-pending.json').read_text(encoding='utf-8'))
    for case in ('ask', 'steered', 'framed'):
        if steer_pending[case]['message'] in prompt:
            replay = steer_pending[case]
for call in replay['calls']:
    reply = send('tools/call', {'name': call['tool'], 'arguments': call['args']})
    if parallel_slot is not None or (replay is not range_aim and all(replay is not scoped for scoped in scoped_replies)):
        assert (not reply.get('isError', False)) == call['ok'], reply
finish(replay.get('result'))

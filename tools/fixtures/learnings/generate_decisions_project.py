#!/usr/bin/env python3
"""Generate shared/fixtures/learnings/decisions-project.voxclip (#113, review S1/S12).

An old edit is undone after 20 newer changes were kept, so the Undo is the newest decision and is listed first. A
Claude mode turn that kept itself is the newest turn but is not a creator decision, so it is absent. The project is
shared/fixtures/learnings/project.voxclip with a synthetic thread; run from the repository root.
"""
import copy
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
SOURCE = ROOT / 'shared/fixtures/learnings/project.voxclip'
TARGET = ROOT / 'shared/fixtures/learnings/decisions-project.voxclip'


def stamp(minute: int, second: int = 0) -> str:
    return f'2026-11-27T{14 + minute // 60:02d}:{minute % 60:02d}:{second:02d}Z'


def turn(template: dict, turn_id: str, minute: int, label: str, gain: int, *, state: str, review: str,
         change_state: str = 'applied', decided: str | None = None, was_kept: bool = False) -> dict:
    result = copy.deepcopy(template)
    result.update({'id': turn_id, 'createdAt': stamp(minute), 'completedAt': stamp(minute, 30),
                   'summary': f'{label}.', 'state': state, 'offers': [], 'events': []})
    result['request'] = {'text': f'Set the music to {gain} dB.', 'context': []}
    result.pop('wasKept', None)
    if was_kept:
        result['wasKept'] = True
    change = {'id': f'{turn_id}-c1', 'label': label, 'undoName': 'Agent edit', 'state': change_state,
              'patch': [{'path': '/music[id=bed]/gainDb', 'before': 0, 'after': gain}], 'version': 1, 'review': review}
    if decided:
        change['decidedAt'] = decided
    result['changes'] = [change]
    return result


def main() -> None:
    project = json.loads(SOURCE.read_text())
    template = project['agentThread']['turns'][0]
    turns = [turn(template, 'old', 0, 'Music · louder bed', -3, state='undone', review='undone',
                  change_state='undone', decided=stamp(59))]
    for number in range(1, 21):
        turns.append(turn(template, f'r{number}', number, f'Music · {number} dB down', -number, state='kept',
                          review='kept', decided=stamp(number, 45), was_kept=True))
    turns.append(turn(template, 'claude', 50, 'Music · Claude mode bed', -9, state='kept', review='applied'))
    project['agentThread']['turns'] = turns
    TARGET.write_text(json.dumps(project, indent=2, ensure_ascii=False) + '\n')


if __name__ == '__main__':
    main()

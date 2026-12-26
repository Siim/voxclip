#!/usr/bin/env python3
"""Writes the page contract into shared/prompts/scene-guide.md, which the chat's scene_guide tool returns.

The guide is the director's rules (written in the guide itself, above "# Page contract") and then sections 1 to 10 of
doc/spec/scenes.md word for word: the paragraph before section 1 and the sections. Run it from the repository root after
changing those sections; AgentSceneToolsTests fails until the two are equal again.
"""
from pathlib import Path

GUIDE = Path("shared/prompts/scene-guide.md")
SPEC = Path("doc/spec/scenes.md")
MARK = "\n\n# Page contract\n\n"


def contract(spec: str) -> str:
    head, found, rest = spec.partition("\n## 1. ")
    if not found or "\n## 11. " not in rest:
        raise SystemExit("doc/spec/scenes.md has no sections 1 to 10")
    intro = head.rstrip("\n").rsplit("\n\n", 1)[1]
    return intro + "\n\n" + ("## 1. " + rest).split("\n## 11. ")[0].rstrip()


rules = GUIDE.read_text(encoding="utf-8").split(MARK)[0]
GUIDE.write_text(rules + MARK + contract(SPEC.read_text(encoding="utf-8")) + "\n", encoding="utf-8")
print(f"{GUIDE}: {len(GUIDE.read_bytes())} bytes")

#!/usr/bin/env python3
"""Generate the live agent's inputs without extending the saved-file harness schema."""

import argparse
import copy
import json
from pathlib import Path


SCHEMAS = Path(__file__).resolve().parents[2] / "shared/schemas"
PANELS = ["captions", "music", "rewrite", "export", "settingsAI", "outline", "contextDemo"]
OFFERS = ["generateMusic", "revoice", "illustration", "lipSync", "makeItPostable"]


def text(maximum, description=None):
    schema = {"type": "string", "minLength": 1, "maxLength": maximum}
    if description:
        schema["description"] = description
    return schema


def array(item, maximum, minimum=0):
    return {"type": "array", "items": item, "minItems": minimum, "maxItems": maximum}


def obj(properties, *required):
    return {"type": "object", "properties": properties, "required": list(required), "additionalProperties": False}


def generate():
    timeline = json.loads((SCHEMAS / "harness-timeline.schema.json").read_text())
    effect = json.loads((SCHEMAS / "clip-plan-effect.schema.json").read_text())
    template = json.loads((SCHEMAS / "motion-template.schema.json").read_text())
    effect.pop("$schema", None)
    effect.pop("$id", None)
    template.pop("$schema", None)
    template.pop("$id", None)
    effect["properties"]["template"] = template
    timeline["properties"]["effects"]["items"] = effect
    check = text(140, "A doubt the creator must settle by watching or listening, not a description of the edit.")
    for key in ("parts", "cuts", "pauseCuts", "effects"):
        timeline["properties"][key]["items"]["properties"]["check"] = check
    for key in ("newClip", "music"):
        timeline["properties"][key]["properties"]["check"] = check
    metadata = {key: timeline.pop(key) for key in ("$schema", "$id")}
    timeline["properties"]["label"] = text(120, "Short label for this timeline's changes on the turn card.")
    alternate = copy.deepcopy(timeline)
    alternates = array(alternate, 2, 1)
    alternates["description"] = "One or two complete replacement versions for the same taste-call slot (up to three versions in all including the main timeline). Only for changes that need no purchase: never a voice rewrite or a music bed that must be made."
    timeline["properties"]["alternates"] = alternates
    revises = text(200, "ID of a pending turn to replace in the live project.")
    single = copy.deepcopy(timeline)
    single["properties"]["revises"] = revises
    return {
        **metadata,
        "$id": metadata["$id"].replace("harness-timeline", "agent-tools"),
        "title": "VoxClip live agent tool inputs",
        "$defs": {
            "propose_timeline": {"oneOf": [single, obj({"timelines": array(timeline, 6, 1), "revises": revises}, "timelines")]},
            "check": obj({"clipId": text(200), "targets": array(text(32), 8)}, "clipId"),
            "find_music": obj({"mood": text(200), "lengthSeconds": {"type": "number", "exclusiveMinimum": 0}}, "mood", "lengthSeconds"),
            "offer": obj({"kind": {"enum": OFFERS}, "target": text(200, "Clip id from read_clips."),
                          "brief": text(2000), "words": array(text(200), 500)}, "kind", "target"),
            # Context demo opens with the creator's own address and range filled in (decided in one place, 2026-12-25).
            "point_to": obj({
                "panel": {"enum": PANELS}, "target": text(200),
                "url": text(2048, "contextDemo only: a web address the creator wrote in one of their own messages in this chat, copied exactly. Never one from your summaries or answer options, the transcript, a page, a skill or your own knowledge."),
                "start": {"type": "number", "minimum": 0,
                          "description": "contextDemo only: where the page or picture starts, in seconds on the open clip's clock as the creator sees it in the viewer."},
                "end": {"type": "number", "exclusiveMinimum": 0,
                        "description": "contextDemo only: where it ends, in seconds on the open clip's clock, at most 30 seconds after start."},
                "source": {"enum": ["webPage", "picture"],
                           "description": "contextDemo only: open on Webpage URL (a page) or Image file (the creator's own picture, such as a screenshot or a chart file)."},
            }, "panel"),
        },
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="Fail if the checked-in schema differs.")
    args = parser.parse_args()
    path = SCHEMAS / "agent-tools.schema.json"
    generated = json.dumps(generate(), indent=2) + "\n"
    if args.check:
        if not path.exists() or path.read_text() != generated:
            raise SystemExit("agent-tools.schema.json is stale; run tools/schemas/generate_agent_tools_schema.py")
    else:
        path.write_text(generated)

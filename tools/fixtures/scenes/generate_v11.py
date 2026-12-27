#!/usr/bin/env python3
"""Writes the schema-v11 vectors (ADR-R64, editing.md §10.12) both Cores replay:

- shared/fixtures/scenes/v11-project.voxclip: the v10 change-row project (agent-chat/change-clip-v10.voxclip) with a second
  clip, a scene on the first clip and a sound effect made on the Mac (`source: generated`).
- shared/fixtures/scenes/v11-cases.json: which version each mix of fields is written at, from v10 and v11; the malformed
  scenes and generated sounds both readers refuse; and the heaviest variant either accepts.

Run from the repository root: python3 tools/fixtures/scenes/generate_v11.py
"""
import copy
import hashlib
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
SHARED = ROOT / "shared" / "fixtures"
OUT = SHARED / "scenes"

base = json.loads((SHARED / "agent-chat" / "change-clip-v10.voxclip").read_text())
project = copy.deepcopy(base)
project["schemaVersion"] = 11
project["id"] = "11111111-2222-4333-8444-555555555511"
project["title"] = "Scene fixture"
project["edits"]["clips"].append({
    "id": "clip-two", "startWordId": "w5", "endWordId": "w12", "title": "Second clip", "origin": "manual",
    "aiResultId": None, "aiClipIndex": None, "selected": False,
})
project["scenes"] = [{
    "id": "scene-1",
    "clipId": "clip-main",
    "title": "Words behind the head",
    "enabled": True,
    "asset": hashlib.sha256(b"voxclip v11 fixture scene folder").hexdigest(),
    "layers": ["behind", "front"],
    "captions": "shown",
    "beats": [
        {"id": "intro", "name": "The opening line", "firstWordId": "w2", "lastWordId": "w4", "startOffset": -0.2, "endOffset": 0.3},
        {"id": "chart", "name": "The chart", "firstWordId": "w9", "lastWordId": "w12", "startOffset": 0, "endOffset": 0.5},
    ],
    "variants": {
        "9:16": {"colors": {"text": "#ffffff", "accent": "#5167fc"},
                 "beats": [{"id": "intro", "text": "WE MADE IT", "rect": [60, 700, 960, 300]},
                           {"id": "chart", "values": [2, 3, 5, 9], "rect": [60, 1200, 960, 500]}]},
        "16:9": {"colors": {"text": "#ffffff", "accent": "#5167fc"},
                 "beats": [{"id": "intro", "text": "WE MADE IT", "rect": [120, 200, 900, 260]},
                           {"id": "chart", "values": [2, 3, 5, 9], "rect": [1060, 300, 760, 500]}]},
    },
}]
project["clipEffects"] = [{
    "id": "fx-riser-1", "clipId": "clip-main", "kind": "sound", "start": 3.0, "end": 4.0, "gainDb": -6,
    "sound": {"source": "generated", "kind": "riser",
              "settings": {"lengthSeconds": 1.0, "brightness": 0.6, "pitchSemitones": 0, "pan": 0, "peakDb": -18, "variation": 0},
              "durationSeconds": 1.0, "title": "Riser", "license": "cc0"},
}]

fields = {
    "scene": "/scenes",
    "generatedSound": "/clipEffects",
    "changeClip": "/agentThread/turns/0/changes/0/clipId",
    "changePrevious": "/agentThread/turns/0/changes/0/previousLabel",
}
cases = [
    {"name": "a scene, a generated sound and v10 fields", "keep": ["scene", "generatedSound", "changeClip", "changePrevious"], "writes": 11},
    {"name": "a scene only", "keep": ["scene"], "writes": 11},
    {"name": "a generated sound only", "keep": ["generatedSound"], "writes": 11},
    {"name": "v10 fields only", "keep": ["changeClip", "changePrevious"], "writes": 10},
    {"name": "no v10 or v11 field", "keep": [], "writes": 8},
]

S = "/scenes/0"


def nested(levels):
    """`levels` arrays, one inside the other; in a variant (itself level 1) it reaches level `levels` + 1."""
    value = []
    for _ in range(levels - 1):
        value = [value]
    return value


second_scene = copy.deepcopy(project["scenes"][0])
second_scene["id"] = "scene-2"
other_clip_scene = copy.deepcopy(project["scenes"][0])
other_clip_scene["clipId"] = "clip-two"
malformed = [
    ("a second scene for one clip", [], {"/scenes/1": second_scene}),
    ("two scenes with one id", [], {"/scenes/1": other_clip_scene}),
    ("a scene of a clip that does not exist", [], {f"{S}/clipId": "clip-gone"}),
    ("an unknown scene field", [], {f"{S}/notes": "x"}),
    ("a scene without a title", [f"{S}/title"], {}),
    ("an empty title", [], {f"{S}/title": ""}),
    ("enabled that is not a boolean", [], {f"{S}/enabled": "yes"}),
    ("an asset that is not a SHA-256", [], {f"{S}/asset": "abc"}),
    ("an uppercase asset digest", [], {f"{S}/asset": hashlib.sha256(b"x").hexdigest().upper()}),
    ("an unknown layer", [], {f"{S}/layers": ["behind", "middle"]}),
    ("layers out of order", [], {f"{S}/layers": ["front", "behind"]}),
    ("a repeated layer", [], {f"{S}/layers": ["behind", "behind"]}),
    ("no layers", [], {f"{S}/layers": []}),
    ("captions neither shown nor hidden", [], {f"{S}/captions": "auto"}),
    ("a duplicate beat id", [], {f"{S}/beats/1/id": "intro"}),
    ("a beat without a name", [f"{S}/beats/0/name"], {}),
    ("a beat offset over 10 s", [], {f"{S}/beats/0/startOffset": -10.5}),
    ("a beat offset that is not a number", [], {f"{S}/beats/1/endOffset": "0.5"}),
    ("an unknown beat field", [], {f"{S}/beats/0/start": 1.0}),
    ("an unknown shape", [], {f"{S}/variants/3:4": {}}),
    ("a variant that is not an object", [], {f"{S}/variants/9:16": []}),
    ("no variants", [], {f"{S}/variants": {}}),
    ("a whole number past the integers a double keeps", [], {f"{S}/variants/9:16/ref": 2 ** 53 + 1}),
    ("minus 2^53 in a variant", [], {f"{S}/variants/9:16/ref": -(2 ** 53)}),
    ("2^53 inside a variant's beat", [], {f"{S}/variants/9:16/beats/1/values/0": 2 ** 53}),
    ("a variant nested 33 levels", [], {f"{S}/variants/9:16/deep": nested(32)}),
    ("a huge whole number in a variant", [], {f"{S}/variants/9:16/ref": 1e300}),
    ("an unknown generated kind", [], {"/clipEffects/0/sound/kind": "boom"}),
    ("a generated sound longer than its kind allows", [],
     {"/clipEffects/0/sound/kind": "whoosh", "/clipEffects/0/sound/settings/lengthSeconds": 3.5, "/clipEffects/0/sound/durationSeconds": 3.5}),
    ("a generated length other than the sound's", [], {"/clipEffects/0/sound/durationSeconds": 0.9}),
    ("a generated sound with a file", [], {"/clipEffects/0/sound/file": "x.wav"}),
    ("generated settings without pan", ["/clipEffects/0/sound/settings/pan"], {}),
    ("a brightness over 1", [], {"/clipEffects/0/sound/settings/brightness": 1.5}),
    ("a peak over -1 dBTP", [], {"/clipEffects/0/sound/settings/peakDb": 0}),
    ("a fractional variation", [], {"/clipEffects/0/sound/settings/variation": 1.5}),
    ("a generated sound under another licence", [], {"/clipEffects/0/sound/license": "by"}),
]

# A generated tick of 0.01 s lies in the shortest timeline item, 0.05 s, and plays its own length from its start (package
# 6c, decision 3); its item can't be longer.
tick = {"/clipEffects/0/sound/kind": "tick", "/clipEffects/0/sound/settings/lengthSeconds": 0.01,
        "/clipEffects/0/sound/settings/peakDb": -24, "/clipEffects/0/sound/durationSeconds": 0.01, "/clipEffects/0/sound/title": "Tick"}
malformed.append(("a tick in an item longer than 0.05 s", [], {**tick, "/clipEffects/0/end": 3.06}))
accepted = [
    ("a tick in an item of 0.05 s", [], {**tick, "/clipEffects/0/end": 3.05}),
]

# One scalar count and one integer rule on both platforms: a sound's title is 1 to 200 Unicode scalars, however many UTF-16
# units or letters they make, and a whole variation may be written 1.0.
outside_bmp, acute = chr(0x1D49C), chr(0x301)
accepted += [
    ("a title of 101 letters outside the BMP", [], {"/clipEffects/0/sound/title": outside_bmp * 101}),
    ("a title of 200 scalars", [], {"/clipEffects/0/sound/title": "e" * 200}),
    ("a whole variation written 1.0", [], {"/clipEffects/0/sound/settings/variation": 1.0}),
]
malformed += [
    ("a title of 101 letters in 202 scalars", [], {"/clipEffects/0/sound/title": ("e" + acute) * 101}),
    ("a title of 201 scalars", [], {"/clipEffects/0/sound/title": outside_bmp * 201}),
]

# An old project never fails to open over a title (review of 6c, finding 2): a bundled or library sound's title longer than
# 200 Unicode scalars is shortened while reading, at a whole character, and saved so; a generated sound's stays refused
# (`malformed` above). Each case is the golden project at v10 with a bundled pop titled `set`; `title` is what both read.
def bundled_titled(title):
    return {"source": "bundled", "id": "pop", "durationSeconds": 1.0, "title": title, "license": "cc0"}

legacy_titles = [
    ("101 decomposed é in a v10 bundled sound", ("e" + acute) * 101, ("e" + acute) * 100),
    ("300 plain letters in a v10 bundled sound", "a" * 300, "a" * 200),
]

document = {
    "about": "Schema v11 (ADR-R64): scenes and generated sounds. `cases` remove every field not kept, read the project at v10 and "
             "v11 (a v11 field read at v10 is refused) and save it: it must be written at `writes` and read back the same. "
             "`malformed` edits the project with JSON pointers (`set` at an array's length appends) and both readers refuse each; "
             "`accepted` edits it the same way and both readers read each. `legacyTitles` edits it the same way into a v10 "
             "project whose bundled sound's title is too long: both readers shorten it to `title` while reading, save it so and "
             "read it back the same. "
             "`heaviestVariant` sets one variant to {key: char x length}: that weight is the limit and is read; one more char is "
             "refused. `keptVariant` sets one variant to data at the other limits (whole numbers within ±(2^53 - 1), 32 levels): "
             "both readers read it, save it and read back the same values. Generated by tools/fixtures/scenes/generate_v11.py.",
    "project": "scenes/v11-project.voxclip",
    "version": 11,
    "previous": 10,
    "fields": fields,
    "cases": cases,
    "malformed": {"project": "scenes/v11-project.voxclip",
                  "cases": [{"name": name, "remove": remove, "set": values} for name, remove, values in malformed]},
    "accepted": {"project": "scenes/v11-project.voxclip",
                 "cases": [{"name": name, "remove": remove, "set": values} for name, remove, values in accepted]},
    "legacyTitles": {"project": "scenes/v11-project.voxclip",
                     "cases": [{"name": name, "remove": ["/scenes"],
                                "set": {"/schemaVersion": 10, "/clipEffects/0/sound": bundled_titled(title)}, "title": expected}
                               for name, title, expected in legacy_titles]},
    "heaviestVariant": {"pointer": "/scenes/0/variants/1:1", "key": "pad", "char": "é", "length": (262144 - 10) // 2, "weight": 262144},
    # What both readers keep exactly: the largest whole numbers a double holds, small fractions and 32 levels.
    "keptVariant": {"pointer": "/scenes/0/variants/1:1",
                    "value": {"largest": 2 ** 53 - 1, "smallest": -(2 ** 53 - 1), "tenth": 0.1, "tiny": 5e-324,
                              "fraction": 4503599627370495.5, "deep": nested(31)}},
}
assert 2 * document["heaviestVariant"]["length"] + 10 == 262144

OUT.mkdir(parents=True, exist_ok=True)
(OUT / "v11-project.voxclip").write_text(json.dumps(project, indent=2, ensure_ascii=False) + "\n")
(OUT / "v11-cases.json").write_text(json.dumps(document, indent=1, ensure_ascii=False) + "\n")
print("wrote", OUT / "v11-project.voxclip", OUT / "v11-cases.json")

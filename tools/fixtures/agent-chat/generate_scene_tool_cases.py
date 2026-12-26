#!/usr/bin/env python3
"""Writes shared/fixtures/agent-chat/scene-tool-cases.json: the argument rules of the chat's scene and music tools
(scene plan package 5), which the Mac and Windows apps check the same way before anything else.

Each case is one call: a tool, its arguments and the refusal both apps give, or no refusal when the arguments are well
formed. Rules that need the project (an unknown clip, word or picture, a font that isn't bundled) come later on the Mac.
Run it from the repository root after changing a rule; both apps' tests read the file.
"""
import copy
import json
from pathlib import Path

OUT = Path("shared/fixtures/agent-chat/scene-tool-cases.json")

PAGE = """<!doctype html>
<html><head><meta charset="utf-8"><link rel="stylesheet" href="style.css"></head>
<body><div id="word"></div><script src="scene.js"></script></body></html>
"""
SCRIPT = """let data = {}, info = {};
window.scene = {
  ready: () => Promise.resolve(),
  init: (d, i) => { data = d; info = i; return Promise.resolve(); },
  seek: frame => {
    const t = frame / info.fps, word = document.getElementById('word');
    const beat = data.beats.find(b => t >= b.start && t < b.end);
    word.textContent = beat ? beat.text : '';
    return Promise.resolve();
  }
};
"""
STYLE = "html, body { margin: 0; width: 1080px; height: 1920px; overflow: hidden; background: transparent; }\n"

WRITE = {
    "clipId": "clip-two",
    "title": "The number that matters",
    "files": [{"name": "index.html", "text": PAGE}, {"name": "scene.js", "text": SCRIPT}, {"name": "style.css", "text": STYLE}],
    "pictures": [{"id": "own-picture-1", "name": "pictures/desk.png"}],
    "fonts": [{"family": "Anton", "weight": 400, "name": "fonts/Anton.ttf"}],
    "layers": ["behind", "front"],
    "captions": "shown",
    "beats": [{"id": "months", "name": "11 months", "firstWordId": "w2", "lastWordId": "w4", "startOffset": -0.2, "endOffset": 0.3}],
    "data": {"9:16": {"colors": {"text": "#ffffff"}, "beats": [{"id": "months", "text": "11 MONTHS", "rect": [60, 700, 960, 300]}]}},
}

FILE_NAME = "use letters, digits, . _ - and / between parts; no part may be empty or start with a dot, at most 8 parts."


def write(**changes):
    arguments = copy.deepcopy(WRITE)
    for key, value in changes.items():
        if value is None:
            arguments.pop(key, None)
        else:
            arguments[key] = value
    return arguments


def with_file(name, text="x"):
    return write(files=WRITE["files"] + [{"name": name, "text": text}])


def data_916(entry):
    return {"9:16": {"beats": [entry]}}


cases = []


def pointer(parts):
    return "".join("/" + str(part).replace("~", "~0").replace("/", "~1") for part in parts)


def fold(value, path, fills):
    """Long runs of one letter stay out of the file: the string becomes empty and `fill` says how to write it back."""
    if isinstance(value, dict):
        return {key: fold(item, path + [key], fills) for key, item in value.items()}
    if isinstance(value, list):
        return [fold(item, path + [index], fills) for index, item in enumerate(value)]
    if isinstance(value, str) and len(value) > 1000 and len(set(value)) == 1:
        fills.append({"pointer": pointer(path), "letter": value[0], "count": len(value)})
        return ""
    return value


def case(name, tool, arguments, refusal=None):
    fills = []
    folded = fold(arguments, [], fills)
    cases.append({"name": name, "tool": tool, "arguments": folded, **({"fill": fills} if fills else {}),
                  **({"refusal": refusal} if refusal else {})})


# scene_guide
case("guide", "scene_guide", {})
case("guide with an argument", "scene_guide", {"clipId": "clip-two"}, "Unexpected or null argument.")

# write_scene: a whole page
case("a page", "write_scene", WRITE)
case("a page with only what is needed", "write_scene", write(title=None, pictures=None, fonts=None))
case("an unknown key", "write_scene", write(path="/tmp/page"), "Unexpected or null argument.")
case("a null argument", "write_scene", write(pictures=None) | {"pictures": None}, "Unexpected or null argument.")
case("no clip", "write_scene", write(clipId=None), "clipId: name the clip by its id from read_clips.")
case("a clip id that is a path", "write_scene", write(clipId="../clip-two"), "clipId: name the clip by its id from read_clips.")
case("a title on two lines", "write_scene", write(title="One\ntwo"), "title: one line of at most 200 characters.")
case("no files", "write_scene", write(files=[]), "files: one to 64 files, index.html among them.")
case("a file without text", "write_scene", write(files=[{"name": "index.html"}]), "files/0: a name and its text.")
case("no index.html", "write_scene", write(files=[{"name": "page.html", "text": PAGE}]), "files: index.html is missing.")
case("index.html in another case", "write_scene", write(files=[{"name": "Index.html", "text": PAGE}]), "files: index.html is missing.")
case("a file named scene.json", "write_scene", with_file("scene.json", "{}"), "files/3/name: scene.json comes from data.")
case("a parent folder", "write_scene", with_file("../outside.js"), "files/3/name: " + FILE_NAME)
case("a path from the root", "write_scene", with_file("/etc/hosts.txt"), "files/3/name: " + FILE_NAME)
case("an address as a name", "write_scene", with_file("https://example.invalid/x.js"), "files/3/name: " + FILE_NAME)
case("a hidden file", "write_scene", with_file(".secret.js"), "files/3/name: " + FILE_NAME)
case("a backslash", "write_scene", with_file("lib\\x.js"), "files/3/name: " + FILE_NAME)
case("a space", "write_scene", with_file("my page.js"), "files/3/name: " + FILE_NAME)
case("nine parts", "write_scene", with_file("a/b/c/d/e/f/g/h/x.js"), "files/3/name: " + FILE_NAME)
case("eight parts", "write_scene", with_file("a/b/c/d/e/f/g/x.js"))
case("a picture as a file", "write_scene", with_file("chart.png"), "files/3/name: text files only: .html .css .js .svg .json .txt.")
case("an upper-case extension", "write_scene", with_file("chart.SVG"), "files/3/name: text files only: .html .css .js .svg .json .txt.")
case("an svg file", "write_scene", with_file("chart.svg", "<svg xmlns='http://www.w3.org/2000/svg'/>"))
case("a file over 400 KB", "write_scene", with_file("big.txt", "a" * 409_601), "files/3/text: over 400 KB.")
case("a file of 400 KB", "write_scene", with_file("big.txt", "a" * 409_600))
case("two files of one name", "write_scene", with_file("Scene.js"), "files/3/name: another file has this name.")
case("a file named like a folder", "write_scene", with_file("scene.js/more.js"), "files/3/name: another file has this name.")
case("more than 1 MB in one call", "write_scene",
     write(files=WRITE["files"] + [{"name": f"part{i}.txt", "text": "a" * 400_000} for i in range(3)]),
     "The call is over 1 MB: send the page in smaller steps.")
case("pictures not a list", "write_scene", write(pictures={"id": "own-picture-1"}), "pictures: at most 32, each an id and a name.")
case("a picture by path", "write_scene", write(pictures=[{"id": "/Users/someone/photo.png", "name": "photo.png"}]),
     "pictures/0/id: a picture id from read_scene.")
case("a picture by address", "write_scene", write(pictures=[{"id": "https://example.invalid/a.png", "name": "photo.png"}]),
     "pictures/0/id: a picture id from read_scene.")
case("a picture with bytes", "write_scene", write(pictures=[{"id": "own-picture-1", "name": "photo.png", "png": "iVBORw0KGgo="}]),
     "pictures/0: an id and a name.")
case("a picture named .jpg", "write_scene", write(pictures=[{"id": "own-picture-1", "name": "photo.jpg"}]),
     "pictures/0/name: name pictures .png; VoxClip copies each as a PNG.")
case("a picture over a file", "write_scene", write(pictures=[{"id": "own-picture-1", "name": "Style.png"}, {"id": "own-picture-2", "name": "style.png"}]),
     "pictures/1/name: another file has this name.")
case("a font by path", "write_scene", write(fonts=[{"family": "../../Library/Fonts/X", "weight": 400, "name": "fonts/x.ttf"}]),
     "fonts/0/family: a bundled family, as propose_timeline lists them.")
case("a font weight with a fraction", "write_scene", write(fonts=[{"family": "Anton", "weight": 400.5, "name": "fonts/Anton.ttf"}]),
     "fonts/0/weight: a whole number from 100 to 1000.")
case("a font named .css", "write_scene", write(fonts=[{"family": "Anton", "weight": 400, "name": "fonts/Anton.css"}]),
     "fonts/0/name: .ttf, .otf, .woff or .woff2, as the bundled file.")
case("no layers", "write_scene", write(layers=[]), "layers: some of under, behind, front, in that order.")
case("layers out of order", "write_scene", write(layers=["front", "behind"]), "layers: some of under, behind, front, in that order.")
case("a layer twice", "write_scene", write(layers=["front", "front"]), "layers: some of under, behind, front, in that order.")
case("captions off", "write_scene", write(captions="off"), "captions: shown or hidden.")
case("words drawn by the page", "write_scene", write(captions="hidden"))
case("no beats", "write_scene", write(beats=[]), "beats: one to 64.")
case("65 beats", "write_scene",
     write(beats=[{"id": f"b{i}", "name": "Beat", "firstWordId": "w1", "lastWordId": "w1"} for i in range(65)]), "beats: one to 64.")
case("a beat id with a slash", "write_scene", write(beats=[WRITE["beats"][0] | {"id": "a/b"}]),
     "beats/0/id: letters, digits and . _ : - only, at most 64, starting with a letter or digit.")
case("two beats of one id", "write_scene", write(beats=[WRITE["beats"][0], WRITE["beats"][0]]), "beats/1/id: another beat has this id.")
case("a beat without words", "write_scene", write(beats=[{"id": "months", "name": "11 months"}]),
     "beats/0: an id, a name, firstWordId, lastWordId and offsets.")
case("a word index instead of an id", "write_scene", write(beats=[WRITE["beats"][0] | {"firstWordId": 2}]),
     "beats/0/firstWordId: a word id from read_transcript.")
case("an offset over 10 s", "write_scene", write(beats=[WRITE["beats"][0] | {"endOffset": 10.5}]),
     "beats/0/endOffset: seconds from -10 to 10.")
case("a beat name on two lines", "write_scene", write(beats=[WRITE["beats"][0] | {"name": "a\nb"}]),
     "beats/0/name: one line of at most 200 characters.")
case("no data", "write_scene", write(data={}), "data: scene.json for some of 9:16, 16:9, 4:5 and 1:1.")
case("an unknown shape", "write_scene", write(data={"2:3": WRITE["data"]["9:16"]}), "data: scene.json for some of 9:16, 16:9, 4:5 and 1:1.")
case("data that is a list", "write_scene", write(data={"9:16": []}), "data/9:16: an object, as scene.json.")
case("a shape over 256 KB", "write_scene",
     write(data={"9:16": WRITE["data"]["9:16"] | {"notes": "a" * 262_144}}), "data/9:16: over 256 KB a shape.")
case("data without beats", "write_scene", write(data={"9:16": {"colors": {}}}),
     "data/9:16/beats: every beat once, by the ids in beats.")
case("data with another beat", "write_scene", write(data=data_916({"id": "years", "text": "2 YEARS"})),
     "data/9:16/beats: every beat once, by the ids in beats.")
case("data with times", "write_scene", write(data=data_916({"id": "months", "text": "11 MONTHS", "start": 0.6, "end": 3.7})),
     "data/9:16/beats/0: leave out start and end; VoxClip writes them from the words.")
case("a second shape", "write_scene", write(data=WRITE["data"] | {"16:9": WRITE["data"]["9:16"]}))

# edit_scene: a change to the present page
case("a replacement", "edit_scene", {"clipId": "clip-main", "replace": [{"file": "index.html", "find": "<div", "with": "<section"}]})
case("a value", "edit_scene", {"clipId": "clip-main", "set": [{"shape": "9:16", "pointer": "/beats/0/text", "value": "WE DID IT"}]})
case("a value set to null", "edit_scene", {"clipId": "clip-main", "set": [{"shape": "9:16", "pointer": "/beats/1/picture", "value": None}]})
case("a value added at the end", "edit_scene", {"clipId": "clip-main", "set": [{"shape": "9:16", "pointer": "/beats/-", "value": {"id": "x"}}]})
case("an escaped pointer", "edit_scene", {"clipId": "clip-main", "set": [{"shape": "9:16", "pointer": "/a~1b/c~0d", "value": 1}]})
case("beats, pictures and captions", "edit_scene",
     {"clipId": "clip-main", "beats": WRITE["beats"], "pictures": WRITE["pictures"], "captions": "hidden"})
case("nothing to change", "edit_scene", {"clipId": "clip-main"}, "Say what to change: replace, set, beats, pictures or captions.")
case("an edit with files", "edit_scene", {"clipId": "clip-main", "files": WRITE["files"]}, "Unexpected or null argument.")
case("a replacement in a parent folder", "edit_scene",
     {"clipId": "clip-main", "replace": [{"file": "../index.html", "find": "a", "with": "b"}]}, "replace/0/file: " + FILE_NAME)
case("a replacement in scene.json", "edit_scene",
     {"clipId": "clip-main", "replace": [{"file": "scene.json", "find": "a", "with": "b"}]},
     "replace/0/file: scene.json comes from data; change it with set.")
case("a replacement of nothing", "edit_scene", {"clipId": "clip-main", "replace": [{"file": "index.html", "find": "", "with": "b"}]},
     "replace/0/find: the exact text to change, found once in the file.")
case("a replacement without its text", "edit_scene", {"clipId": "clip-main", "replace": [{"file": "index.html", "find": "a"}]},
     "replace/0: a file, the text to find and the text to put in its place.")
case("a replacement over 400 KB", "edit_scene",
     {"clipId": "clip-main", "replace": [{"file": "index.html", "find": "a", "with": "b" * 409_601}]}, "replace/0/with: over 400 KB.")
case("a pointer without a slash", "edit_scene", {"clipId": "clip-main", "set": [{"shape": "9:16", "pointer": "beats/0", "value": 1}]},
     "set/0/pointer: a JSON pointer into the data, such as /beats/0/text.")
case("a pointer with a bad escape", "edit_scene", {"clipId": "clip-main", "set": [{"shape": "9:16", "pointer": "/a~2", "value": 1}]},
     "set/0/pointer: a JSON pointer into the data, such as /beats/0/text.")
case("a pointer at a beat's start", "edit_scene", {"clipId": "clip-main", "set": [{"shape": "9:16", "pointer": "/beats/0/start", "value": 1}]},
     "set/0/pointer: VoxClip writes start and end from the words; change the beat's words or offsets.")
case("a value of an unknown shape", "edit_scene", {"clipId": "clip-main", "set": [{"shape": "3:4", "pointer": "/pop", "value": 1}]},
     "set/0/shape: 9:16, 16:9, 4:5 or 1:1.")
case("a value without a value", "edit_scene", {"clipId": "clip-main", "set": [{"shape": "9:16", "pointer": "/pop"}]},
     "set/0: a shape, a pointer and a value.")
case("an empty list of values", "edit_scene", {"clipId": "clip-main", "set": []}, "set: one to 64 values.")

# read_scene
case("the page", "read_scene", {"clipId": "clip-main"})
case("one file from a byte", "read_scene", {"clipId": "clip-main", "file": "index.html", "offset": 4096})
case("a byte without a file", "read_scene", {"clipId": "clip-main", "offset": 10}, "offset: only with file.")
case("a file in a parent folder", "read_scene", {"clipId": "clip-main", "file": "../../project.voxclip"}, "file: " + FILE_NAME)
case("a negative byte", "read_scene", {"clipId": "clip-main", "file": "index.html", "offset": -1}, "offset: a whole number from 0.")

# music_facts and place_music_moment
case("the clip's music", "music_facts", {"clipId": "clip-main"})
case("a track from find_music", "music_facts", {"clipId": "clip-main", "trackId": "free-0123456789abcdef0123456789abcdef"})
case("a track by address", "music_facts", {"clipId": "clip-main", "trackId": "https://example.invalid/song.mp3"},
     "trackId: a track id from find_music, or none for the clip's own music.")
case("a moment on a word", "place_music_moment", {"clipId": "clip-main", "wordId": "w9", "trackSeconds": 42.5})
case("a moment on quiet spots", "place_music_moment",
     {"clipId": "clip-main", "wordId": "w9", "trackSeconds": 0, "trackId": "free-0123456789abcdef0123456789abcdef", "cuts": "quietSpots"})
case("a moment on a word index", "place_music_moment", {"clipId": "clip-main", "wordId": 9, "trackSeconds": 42.5},
     "wordId: a word id from read_transcript.")
case("a moment before the track", "place_music_moment", {"clipId": "clip-main", "wordId": "w9", "trackSeconds": -1},
     "trackSeconds: seconds into the track, 0 or more.")
case("a moment without its time", "place_music_moment", {"clipId": "clip-main", "wordId": "w9"},
     "trackSeconds: seconds into the track, 0 or more.")
case("cuts anywhere", "place_music_moment", {"clipId": "clip-main", "wordId": "w9", "trackSeconds": 1, "cuts": "anywhere"},
     "cuts: bars or quietSpots.")
case("a moment that buys music", "place_music_moment",
     {"clipId": "clip-main", "wordId": "w9", "trackSeconds": 1, "generateMusic": "A piano bed"}, "Unexpected or null argument.")

document = {
    "about": "Scene plan package 5: the argument rules of the scene and music tools, checked the same way on the Mac and on "
             "Windows before anything else. A case without a refusal is well formed. Windows lists none of these tools; "
             "when the scene switch is on it answers a well-formed call with `windows`. With the switch off, both apps "
             "answer every call to these names with `unknownWhenOff`, as before package 5. Before checking a case, write "
             "each `fill` back: the string at `pointer` (RFC 6901) is `letter` repeated `count` times. Generated by "
             "tools/fixtures/agent-chat/generate_scene_tool_cases.py.",
    "windows": "This step needs VoxClip for Mac: graphics written as a page, and music placed on a word, aren't available on Windows.",
    "unknownWhenOff": "Unknown tool: {tool}",
    "cases": cases,
}
OUT.write_text(json.dumps(document, indent=1, ensure_ascii=False) + "\n", encoding="utf-8")
print(f"{len(cases)} cases, {OUT.stat().st_size} bytes")

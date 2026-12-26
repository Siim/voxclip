"""Writes shared/fixtures/agent-chat/text-over-face-cases.json: made-up geometry for TextOverFace (scene plan, package 2,
item 3), which the Mac and Windows Cores replay. Usage: python3 -I generate_text_over_face.py <output.json>"""
import json, sys
F = {"x": 0.42, "y": 0.30, "width": 0.16, "height": 0.22}
def r(x, y, w, h): return {"x": x, "y": y, "width": w, "height": h}
def s(t, face, boxes): return {"time": t, "face": face, "boxes": boxes}
def b(item, rect, moves=None):
    # The captions are their own case, never an id: their box says "captions": true.
    d = {"captions": True} if item is CAPTIONS else {"item": item}
    d["rect"] = rect
    if moves is not None: d["moves"] = moves
    return d
CAPTIONS = object()
captions = {"kind": "captions"}
over_eyes = r(0.2, 0.25, 0.6, 0.136)
at_chin = r(0.2, 0.50, 0.6, 0.136)
bottom = r(0.2, 0.69, 0.6, 0.136)
top = r(0.2, 0.05, 0.6, 0.136)
title = {"id": "title-1", "kind": "title", "text": "A faster edit"}
times = [1.2, 1.6, 2.0, 2.4, 2.8]
F_away = r(0.82, 0.30, 0.16, 0.22)
cases = [
  {"name": "titleOverTheEyesMovesDown", "items": [title],
   "samples": [s(t, F, [b("title-1", over_eyes, {"down": bottom})]) for t in times],
   "lines": [{"rule": "text_over_face", "severity": "note", "text": "The title “A faster edit” covers the face at 0:01.", "fix": "Move the title down"}]},
  {"name": "titleAtTheChinIsFine", "items": [title],
   "samples": [s(t, F, [b("title-1", at_chin, {"down": bottom})]) for t in times], "lines": []},
  {"name": "oneFrameInFiveIsNotNoticeable", "items": [title],
   "samples": [s(t, F if i == 2 else F_away, [b("title-1", over_eyes)]) for i, t in enumerate(times)], "lines": []},
  {"name": "twoFramesInFiveAre", "items": [title],
   "samples": [s(t, F if i in (1, 3) else F_away, [b("title-1", over_eyes)]) for i, t in enumerate(times)],
   "lines": [{"rule": "text_over_face", "severity": "note", "text": "The title “A faster edit” covers the face at 0:01.", "fix": None}]},
  {"name": "aMoveThatStillCoversIsSkipped", "items": [title],
   "samples": [s(t, r(0.42, 0.40, 0.16, 0.30), [b("title-1", r(0.2, 0.45, 0.6, 0.136), {"down": r(0.2, 0.62, 0.6, 0.136), "up": top})]) for t in times],
   "lines": [{"rule": "text_over_face", "severity": "note", "text": "The title “A faster edit” covers the face at 0:01.", "fix": "Move the title up"}]},
  {"name": "captionsOverTheMouthHaveNoMove", "items": [captions],
   "samples": [s(t, F, [b(CAPTIONS, r(0.1, 0.45, 0.8, 0.1))]) for t in [0.5, 2.5, 4.5, 6.5]],
   "lines": [{"rule": "text_over_face", "severity": "note", "text": "The captions cover the face at 0:00.", "fix": None}]},
  {"name": "noFaceNoLine", "items": [title, captions],
   "samples": [s(t, None, [b("title-1", over_eyes), b(CAPTIONS, r(0.1, 0.45, 0.8, 0.1))]) for t in times], "lines": []},
  # An effect may be called "captions": it is still the title, apart from the captions below the face.
  {"name": "aTitleCalledCaptionsIsNotTheCaptions", "items": [{"id": "captions", "kind": "title", "text": "Captions"}, captions],
   "samples": [s(t, F, [b("captions", over_eyes, {"down": bottom}), b(CAPTIONS, r(0.1, 0.85, 0.8, 0.1))]) for t in times],
   "lines": [{"rule": "text_over_face", "severity": "note", "text": "The title “Captions” covers the face at 0:01.", "fix": "Move the title down"}]},
  # The speaker is high in two frames and low in three: the title at the top covers two, and moving it down would cover
  # the other three, so no move is offered.
  {"name": "aMoveMustClearEveryFrameWithAFace", "items": [title],
   "samples": [s(t, F if i < 2 else r(0.42, 0.62, 0.16, 0.22), [b("title-1", over_eyes, {"down": bottom})]) for i, t in enumerate(times)],
   "lines": [{"rule": "text_over_face", "severity": "note", "text": "The title “A faster edit” covers the face at 0:01.", "fix": None}]},
  {"name": "lowerThirdToTheOtherSide", "items": [{"id": "name", "kind": "lowerThird", "text": "Ada Example"}],
   "samples": [s(t, r(0.10, 0.60, 0.16, 0.20), [b("name", r(0.05, 0.66, 0.40, 0.10), {"otherSide": r(0.55, 0.66, 0.40, 0.10)})]) for t in [62.0, 63.0, 64.0]],
   "lines": [{"rule": "text_over_face", "severity": "note", "text": "The lower third “Ada Example” covers the face at 1:02.", "fix": "Move the lower third to the other side"}]},
  # The timeline tool can't put a sticker in another corner, so no move is offered, even where one would clear the face.
  {"name": "stickerHasNoMove", "items": [{"id": "pop", "kind": "sticker", "text": "🙂"}],
   "samples": [s(t, r(0.75, 0.10, 0.12, 0.18), [b("pop", r(0.74, 0.08, 0.16, 0.2), {"otherCorner": r(0.06, 0.08, 0.16, 0.2)})]) for t in [3.0, 3.5]],
   "lines": [{"rule": "text_over_face", "severity": "note", "text": "The sticker “🙂” covers the face at 0:03.", "fix": None}]},
  {"name": "graphicWithNoClearMove", "items": [{"id": "count", "kind": "graphic", "text": "+40%"}],
   "samples": [s(t, r(0.3, 0.2, 0.4, 0.6), [b("count", r(0.2, 0.4, 0.6, 0.136), {"down": r(0.2, 0.7, 0.6, 0.136), "up": r(0.2, 0.18, 0.6, 0.136)})]) for t in times],
   "lines": [{"rule": "text_over_face", "severity": "note", "text": "The graphic “+40%” covers the face at 0:01.", "fix": None}]},
  {"name": "onlyTheCoveringItemIsNamed", "items": [title, {"id": "name", "kind": "lowerThird", "text": "Ada Example"}],
   "samples": [s(t, F, [b("title-1", over_eyes, {"down": bottom}), b("name", r(0.05, 0.80, 0.4, 0.1))]) for t in times],
   "lines": [{"rule": "text_over_face", "severity": "note", "text": "The title “A faster edit” covers the face at 0:01.", "fix": "Move the title down"}]},
]
covers = [
  {"box": over_eyes, "face": F, "cover": 0.086 * 0.16 / (0.16 * 0.22)},
  {"box": at_chin, "face": F, "cover": 0.02 * 0.16 / (0.16 * 0.22)},
  {"box": bottom, "face": F, "cover": 0},
  {"box": r(0.5, 0.35, 0.2, 0.05), "face": F, "cover": 0.08 * 0.05 / (0.16 * 0.22)},
]
out = {"version": "voxclip-text-over-face-cases/1",
       "note": "Made-up geometry for TextOverFace (scene plan package 2, item 3). Rects are normalized to the output frame, top-left origin; times are seconds into the finished clip.",
       "coverLimit": 0.15, "timeLimit": 0.4, "featureBand": {"left": 0.25, "right": 0.77, "top": 0.24, "bottom": 0.79},
       "featureCases": [{"face": r(0.4, 0.2, 0.2, 0.4), "features": r(0.45, 0.296, 0.104, 0.22)}],
       "covers": covers, "cases": cases}
json.dump(out, open(sys.argv[1], "w"), ensure_ascii=False, indent=1)
open(sys.argv[1], "a").write("\n")

# Looks

`clip-looks.json` (`voxclip-clip-looks/1`) is the one list of clip looks. The Mac and Windows apps, the planner prompt
and the vector generators read it; nothing copies it. The design is the looks spec of 2026-11-28 (sections 4 and 8) and
doc/design.md section 6.9.

## Shape

- `categories`: `{id, label}` in display order (natural, bright, warm, film, cinematic, bw).
- `measure`: the shared numbers for Auto (`auto`) and the planner's light notes (`light`), exactly these keys:
  - `auto`: `frames` and `frameSize` (how many analysed frames, at what long side); `neutralChroma`, `neutralLumaMin` and
    `neutralLumaMax` (a neutral pixel); `balanceScale`, `balanceLimit` and `balanceDeadZone` (Temperature and Tint in
    points: the full white balance times the scale, clamped, and 0 inside the dead zone); `faceTarget`, `frameTarget`,
    `exposureStrength`, `exposureLimit` and `exposureDeadZone` (Exposure); `faceClipLuma` and `faceClipShare` (Exposure
    never rises past that share of bright face pixels).
  - `light`: `dimFaceLuma`, `clippedChannel`, `clippedShare`, `warmCool`, `greenMagenta`, `lowColor` and `highColor`, the
    thresholds of the per-frame light line.
- `looks`: the looks in display order. Each holds `id`, `label`, `category`, `strength` (`light`, `medium` or `strong`),
  `line` (one line for help, screen readers and the prompt), `planner` (`pickWhen` and the `amount` the planner starts at
  on a face), `classic` (one of the eight looks projects used before this file), an optional `hidden`, `base` (one of the
  `look` IDs `original`, `muted`, `warm`, `bw`), `adjustments` (`brightness`, `contrast`, `saturation`, `warmth`) and
  `grade` (`highlights`, `shadows`, `vibrance`, `fade`, `vignette`, `grain`, an optional `curve` and `splitTone`). A
  missing number means 0. Ranges match a project's `colorAdjustments` and `colorGrade`.

## Who reads it

- The planner prompt's `looks` list (`shared/prompts/clip-autopilot.json`) is generated from the visible looks by
  `tools/looks/generate_prompt_looks.py`; `ClipAutopilotPrompt` refuses a prompt whose looks differ. Run it, then
  `tools/fixtures/autopilot/generate_plan_looks.py` (the validator's look vectors, `plan-look-cases.json`) and
  `generate_plan_frames.py` (the prompt hashes) after changing a look. `check_drift.py` runs all three.
- The planner's light line and dim-face repair use `measure.light`; Make it's Fix uses `measure.auto`.

## The test card

`test-card.png` is the synthetic picture looks are shown on before a clip's own frame is ready, or while its source is
offline: a sky, a skin ramp through the spec's skin swatches, sixteen neutral greys, eight saturated hues, and a dark corner
beside the grade vectors' swatches. Goldens, mockups and screenshots use it too; footage never stands in for it. Regenerate
it with `python3 tools/looks/make_test_card.py` (check_drift.py checks its decoded pixels). Do not edit it by hand.

## Tuning

Before the first release a look's values may change in place and its ID stays, except the eight classic looks in
`shared/fixtures/looks/frozen-looks.json`, which projects already use; after a release they are frozen (below). Check a
change on faces before you make it:

- `python3 tools/looks/contact_sheet.py --out DIR PORTRAIT --box x0,y0,x1,y1 [PORTRAIT --box ...]` renders every visible
  look at the planner's amount and at 100% through `generate_clip_grade.py`'s chain, and measures a face patch: the change
  in L*, chroma and hue, and the share of blown and crushed pixels. Judge skin on its faces sheet.
- `python3 tools/looks/grain_check.py --out DIR VIDEO --crop NAME=x,y,w,h` encodes the first 3 s of a clip with and
  without each grain look's grain at 8 Mbps H.264 and reports how much grain is left.

Use synthetic, licensed or generated portraits, and keep them and the outputs outside the repository. After changing a
value, run `python3 tools/fixtures/voice-lab/check_drift.py`, which regenerates the prompt's look list, the planner's
look vectors, the prompt hashes, the look-rule cases and the grade vectors; then the Swift and C# look tests replay them.
`generate_clip_grade.py` asserts the spec's skin table and the maths note's Matte Film numbers, and its `finish` cases
carry Matte Film's and Throwback's values, so a retune of those looks updates them as well. check_drift.py does not
regenerate `shared/fixtures/clip-render/clip-grade-mac-goldens.json`, whose `looksOnSwatches` and `skinCheck` cases
change with any look value: on a Mac, run `ClipGradeRenderTests` (Media) with `VOXCLIP_RECORD_CLIP_GRADE_GOLDENS=1` and
review the diff. The check of 2026-11-29 (looks spec T9) changed no value.

## Rules the Cores enforce

- A look never sets the Fix: `exposure`, `temperature` and `tint` belong to the clip, never to a preset.
- IDs follow labels: for every look but As filmed (`original`), the label with case and non-letters dropped equals the ID
  with case dropped ("Teal & Amber" is `tealAmber`).
- Shipped values are frozen. To retune a look after a release, add it under a new ID and keep the old entry, with
  `"hidden": true` if it should leave the pickers, so a project whose `colorGrade.preset` names it still shows its name.
  `shared/fixtures/looks/frozen-looks.json` holds the last release's looks and both Cores check the file against it.
- Names are generic: no film stock, filter, app or profile names.

A project stores a look's values expanded, never a reference to this file, so editing it never changes an existing
project's picture or export fingerprint.

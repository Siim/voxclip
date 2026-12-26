# Face photos for the text-over-face note

Three 960 × 540 JPEGs of fictional people, from the approved example photos the looks mockup used (generated with an image
model on 2026-11-28 for "colour-look previews", no real person and no footage of anyone). The Mac's
`TextOverFaceVisionTests` runs Apple Vision on them through `AppleFrameVision.faceFeatures` and checks the limits in
`TextOverFace` (scene plan package 2, item 3): a one-line title the app's height that sits half over the chin or the
hairline covers less than `coverLimit` (0.15) of the eyes-and-mouth box; one over the eyes or the mouth covers more.
Measured on 2026-12-25: chin and hairline 0.00 on all three, eyes and mouth 0.40 (a), 0.40 (b) and 0.42 (g). The
landmarks put the eyes and mouth at 0.22–0.29 to 0.74–0.80 of the face box's width and 0.22–0.26 to 0.77–0.81 of its
height; `featureBand` (0.25, 0.77, 0.24, 0.79), used for a face without landmarks, is their mean. `TextOverFaceCheckTests`
turns `face-a.jpg` into a two-second movie to check a title over the face through the export's compositor.

| File | Source |
|---|---|
| `face-a.jpg` | `a-gpt-image-2-16x9.jpg` |
| `face-b.jpg` | `b-gpt-image-2-16x9.jpg` |
| `face-g.jpg` | `g1-gpt-image-2.6-flare-16x9.jpg` |

The arithmetic and the text of the note are in `../../agent-chat/text-over-face-cases.json`, made-up geometry that both
platforms replay; `tools/fixtures/agent-chat/generate_text_over_face.py` writes it.

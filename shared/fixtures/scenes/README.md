# Scene pages (test fixtures)

Pages for the scene helper's tests (`apps/macos/Tests/VoxClipSceneClientTests`), following the page contract in
[doc/spec/scenes.md](../../../doc/spec/scenes.md). They are test fixtures only: the apps never ship them. Windows uses the
same pages when it gets scenes (plan package 8).

- `minimal`: the contract's example (sections 6 and 9), copied verbatim. It must pass the checker.
- `good`: a page that follows the contract; `bad`, `runaway`, `hog`, `never`, `slow`, `idle`, `stopper`, `gesture`: pages
  that break it in one way each.
- `stamp`, `slow`: draw the frame number as white squares (`stampValue` in the tests' `Support.swift`).
- `patches`: flat colours, see-through fills and a grey ramp for the colour tests.
- `seal`, `seal2`, `link`, `loads`, `lan`: hostile pages that try every way out. Every host name ends in `.invalid` or is
  this Mac's own address; the tests listen on this Mac only.

Fonts are not copied here. `good`, `stamp`, `graphics` and `story` use Anton from `shared/fonts/anton/`; the tests copy it into a scratch copy
of the page (`Fixture.pageFonts`). `loads/pic.png` is a generated 1 by 1 picture.

- `backdrop`: inside its beat a flat magenta `under` over the whole frame and a flat green bar in `front`, for the
  compositor tests (`SceneMovesTests`): what is magenta in a frame is not the person, wherever the camera moved it.
- `story`: a page whose every graphic is a beat, for the command line's tests and the finished video
  (`SceneCLITests`): a beat with `text` puts big letters behind the person, a beat with `values` a chart that draws itself
  in front, each beat with its own colours. Its `scene.json` has no beat times: VoxClip writes them from the beats' words.
- `graphics`: a busy page made up from nothing real, for the drawing tests: invented words and numbers, a head and a
  hand that move along closed-form curves, a drawn logo of nobody. Words behind the head, a chart that draws itself, a
  moving camera, blur and glow on many elements in all three layers. It takes about as much drawing as the renderer
  proof's page built from a real recording, which stays outside the repository: 1.2 times its processor time and twice
  its wall time per frame (925 and 750 ms, 237 and 117 ms, three layers at 1080x1920, load 111). Its places are fractions
  of the frame, so the same data fits every size. Its glows are blurred copies and wide see-through strokes, not coloured
  shadows, which recompose up to 3/255 off (doc/spec/scenes.md section 16).

## Schema v11 (ADR-R64)

`v11-project.voxclip` is the v10 change-row project (`agent-chat/change-clip-v10.voxclip`) with a second clip, a scene on
the first clip (two beats, variants for 9:16 and 16:9) and a sound effect made on the Mac (`source: generated`, a riser).
`v11-cases.json` says which version each mix of those fields is written at from v10 and v11, lists the malformed scenes
and generated sounds both readers refuse, and gives the heaviest variant either accepts (`heaviestVariant`: weight
262,144 in two-byte characters; one more is refused). Both Cores (`SceneSchemaTests` on each side) and the project schema
(`tools/schemas/test_v11_fields_schema.py`) replay them. Remake both files with `python3 tools/fixtures/scenes/generate_v11.py`;
never edit them by hand.

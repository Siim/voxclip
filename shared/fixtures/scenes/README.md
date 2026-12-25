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

Fonts are not copied here. `good` and `stamp` use Anton from `shared/fonts/anton/`; the tests copy it into a scratch copy
of the page (`Fixture.pageFonts`). `loads/pic.png` is a generated 1 by 1 picture.

The renderer proof's busy page (`graphics`) is not in the repository: it is built from the owner's own recording. The five
test cases that draw it skip unless `VOXCLIP_SCENE_GRAPHICS_PAGE` names a copy of it.

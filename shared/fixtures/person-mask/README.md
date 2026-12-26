# Person mask photos (test fixtures)

Two generated portraits, approved by the lead as test fixtures for the person mask (`VoxClipMedia/PersonMask`). No real
person is shown, and no user footage is used. The apps never ship them.

- `long-hair.jpg` (1024x576) and `short-hair.jpg` (1024x682).

`PersonMaskTestSupport` (`apps/macos/Tests/PersonMaskTestSupport`) cuts the person out of each photo and moves the
cut-out over a generated background by closed-form motion, so every test video has a known answer for the mask. The
mask tests (`apps/macos/Tests/VoxClipMediaTests/PersonMask`) make those videos in the test process's temporary folder
and read the photos through `VOXCLIP_SHARED_DIR`.

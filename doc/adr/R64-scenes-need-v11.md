# ADR-R64: Scenes and generated sounds need schema v11

Accepted 2026-12-25 · lead decision, package 4b of the scene plan

## Decision

A clip's scene (`scenes`, editing.md §10.9) and a sound effect made on the Mac (`sound.source: "generated"`) are one schema step, v11. The writer picks 11 while either is present and lowers a v11 file whose fields are gone by ADR-R61's rule: 10 with a v10 field, 9 with recording notes, otherwise the v8 frame. Readers accept both only at v11. Both apps read and write v11; only the Mac draws scenes, and no app plays generated sounds before package 6c.

The file holds what a person can change and nothing that could run by itself: the beats' words and offsets and the page's data per shape. The page's folder lives in the app's own data under its digest (`asset`), and whether this Mac allows a page to run lives in the app's data too, never in the file, because a file could claim its own permission.

## Alternatives

**v10.** The owner already has a beta that reads v10; it would call a v10 file with scenes damaged instead of asking for an update. **Times in the file.** A beat's seconds would go stale with every cut; the words are the anchor and VoxClip computes the seconds when it draws. **The page inside the project.** It would make every save and every Undo step carry the fonts and pictures, and a project file could bring code with it.

## Consequences

Saving a clip with a scene or a generated sound makes the file v11, so the v10 beta asks to update. Windows keeps scenes and generated sounds unchanged as their JSON, exports without them and says so before an export. Both Cores replay `shared/fixtures/scenes/v11-cases.json` against the golden `v11-project.voxclip`; the project schema checks the same cases, and a variant's weight, one scene per clip and the clip's existence are runtime rules both Cores check. The agent-chat vector that called v11 "from a newer VoxClip" now uses v12.

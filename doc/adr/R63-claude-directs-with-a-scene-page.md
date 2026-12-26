# ADR-R63: Claude directs a clip by writing a scene page

Status: accepted 2026-12-25 (lead decision, package D). Amends [ADR-R58](R58-live-harness-sessions.md): the live harness keeps its tool surface and its limits, and gains tools that take a page and its data and return pictures. The engine is in the Mac package; the project format, compositor, preview, export, chat tools and screens come later. Page contract and engine: [scenes.md](../spec/scenes.md).

## Context

On 2026-12-25 the owner made the same clip twice from one recording: in the VoxClip chat, and with plain Claude Code. The Claude Code clip was far better. It drew its own graphics for this story as a web page, animated the chart the creator had downloaded, put the music's drop on a word, and looked at rendered frames of the finished clip while it worked. The chat had four graphics templates and no way to see its composed clip. A proof on this Mac drew such a page offscreen in WebKit, two layers at 1080x1920, at 25 fps in one view and 75 to 82 fps in four, the same frame to the same bytes every time.

## Decisions

1. **Claude writes a page, never a program.** The chat still has no shell, no files and no network (ADR-R58). New tools take a page (`index.html` and its files) and its data and return pictures. VoxClip runs the page; Claude only reads what VoxClip shows it.
2. **The page runs in its own helper process** inside the app bundle (`Contents/Helpers/voxclip-scene`), started and ended by VoxClip by process number, with the locks in [scenes.md section 13](../spec/scenes.md#13-locks): its own non-persistent storage, `scene://` serving only the scene's folder, a content security policy, a block-all rule list, WebRTC removed before any script runs, a dead proxy, and every navigation and permission refused. Limits count the page's own processor time, not the clock, so a busy Mac never stops a good page: `ready` plus `init` 10 s, one `seek` 1 s, painting one frame 3 s per picture, 5 s of work while nothing is asked. A page that hangs without working is stopped after 60 s. Memory: 1.5 GB for the helper and its web processes together.
3. **Words, places and times live in data, not in code.** A scene is `index.html` plus `scene.json`: beats with an id, a name, start and end, texts, a rectangle, colours and pictures. The page reads them from `init(data)`. That lets a creator move the chart, fix a word or change a cut without asking Claude again. VoxClip's checker changes each value, draws, and requires that the picture changes.
4. **Times follow words.** A beat's start and end are anchored to transcript words. A cut before a beat moves it; cutting its words removes it or asks. The page only ever sees seconds.
5. **Order in the picture:** the video with its look and zoom, `under` (only when asked for), `behind`, the person, `front`, VoxClip's captions unless the scene draws them, the disclosure. The scene never draws the person or the video.
6. **A scene from someone else's project does not run** until the creator allows it, once per project. Until then the clip plays without it and says so.
7. **It is always possible to go back.** A directed version is one change with Keep and Undo, and the version before stays playable.

## Why the network is shut by the locks and not by the sandbox

The helper runs in an App Sandbox, which keeps it out of the person's files, camera, microphone and location (test `sandboxShutsTheHelperOutOfUserFiles`). But WebKit's own processes do not start in a sandboxed host without `com.apple.security.network.client` (test `webKitNeedsNetworkClient`), so the sandbox cannot be the network wall. The locks are: with CSP, the rule list and the WebRTC removal switched off in a test build, a hostile page reaches a listener on this Mac from inside the sandbox too (test `withoutTheLocksTheCanaryIsReached`); with them on, only a clicked link gets as far as the dead proxy, which carries nothing on. The helper is signed with exactly two entitlements, `app-sandbox` and `network.client`, and `bundle.sh` checks that.

## Consequences

- The release build ships `voxclip-scene` built with `-c release`. Its test switches exist only in DEBUG builds, and `bundle.sh` refuses a helper that has them.
- VoxClip will link `VoxClipSceneClient`, which has no WebKit (nothing links it yet). Without a scene, nothing new starts: no helper, no WebKit process, no folder.
- A sandbox container `~/Library/Containers/com.voxconvo.voxclip.scene` appears the first time a scene is drawn.
- Windows needs the same proof with WebView2 before it gets scenes (package 8); the page fixtures in `shared/fixtures/scenes` are shared for that.
- Still open: priority and speed on macOS 26 and on a quiet Mac, and the leftovers in scenes.md section 16.

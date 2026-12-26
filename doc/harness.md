# Connect your agent to a VoxClip project

On macOS and Windows, the VoxClip command-line tool can give Claude Code or Codex a transcript, clip list, saved decisions and source thumbnails for **one saved `.voxclip` file**. The agent can propose a timeline. It can't change the project, send a provider request, spend money or record voice consent. The agent host can see whatever the server returns, including transcript text and thumbnails. Only connect projects you're comfortable sharing with that host.

## Set up the connection

Save your project in VoxClip first. Use absolute paths to the `.voxclip` file and the CLI.

- **macOS:** `swift build --package-path apps/macos --product voxclip-cli` builds `apps/macos/.build/debug/voxclip-cli`.
- **Windows:** use `voxclip-cli.exe` next to the installed `VoxClip.exe`. Use local paths for the project and source. If the CLI asks for the Windows component terms, run `voxclip-cli --runtime-terms`, then `voxclip-cli --accept-runtime-terms <SHA-256>` if you accept them.

### Claude Code

From the folder where you'll run Claude Code, register a local entry, used only by you in this folder:

```sh
claude mcp add --transport stdio --scope local voxclip -- \
  "/absolute/path/to/voxclip-cli" mcp --project "/absolute/path/to/Talk.voxclip"
```

Start Claude Code from that folder and check `/mcp`. Use `--scope project` only if you want to save the entry in a shared `.mcp.json`. Don't commit personal project paths.

### Reuse editing skills

VoxClip's creator library (`<data dir>/skills`) uses Claude Code's existing
`<name>/SKILL.md` folder layout. You can give Claude Code those skill folders
as-is. If a skill extends other recipes, give it those base folders too;
VoxClip resolves `extends` when it builds an in-app chat request.

### Codex

In a trusted workspace, put this in `.codex/config.toml`. Use `~/.codex/config.toml` instead if you want the entry in every workspace. Restart Codex and check `codex mcp list` or `/mcp`.

```toml
[mcp_servers.voxclip]
command = "/absolute/path/to/voxclip-cli"
args = ["mcp", "--project", "/absolute/path/to/Talk.voxclip"]
```

The executable finds `shared/` in its checkout or app bundle. If you relocate it on its own, set `VOXCLIP_SHARED_DIR` to the absolute path to the matching `shared/` folder in the host's MCP environment. You don't need to configure provider keys for this server. To connect a different VoxClip project, change `--project` and restart the connection.

## Read and propose

| MCP tool | Matching CLI | What it does |
|---|---|---|
| `read_transcript` | `transcript --project Talk.voxclip --offset 0 --limit 200` | Returns transcript items with their zero-based project indices, corrected words, cut flags, recording labels and project-clock seconds. Follow `nextOffset` until it's null. |
| `read_clips` | `clips --project Talk.voxclip` | Lists clips with ids, kinds, parts in play order and their recordings, plus `footageSources` keys for companion footage. |
| `read_takes` | `takes --project Talk.voxclip` | Returns shared beats, alternate takes, aligned spans, delivery flags and solo runs. Its word and beat ids are the ones VoxClip uses. |
| `read_decisions` | `decisions --project Talk.voxclip --clip CLIP_ID` | Reads the clip's saved choices: Find Clips reason where available, opening lead-in, framing and cover controls, captions, effects, zooms and saved music ids. |
| `read_frames` | `frames --project Talk.voxclip --time 2.1 --time 3` | Returns one to four unedited source thumbnails from verified local MP4, M4V or MOV recordings. Request and result times use the same project clock as `read_transcript`; gaps between recordings are rejected. CLI output includes JPEGs as base64. Relink missing media in VoxClip. With `picture` `finished` and a `clipId` (`--picture finished --clip CLIP_ID`), it returns that clip's frames as its export draws them; see [The finished picture](#the-finished-picture). |
| `propose_timeline` | `propose-timeline --project Talk.voxclip < timeline.json` | Stages one to six timelines for new or existing clips. It writes no project edits and returns separate estimates for requested paid actions. |

You might ask: “Read the clips and the transcript. For the clip about editing faster, propose a punch-in on the strongest sentence and a short on-screen title. Don't generate anything.”

The proposal tool takes a [timeline](../shared/schemas/harness-timeline.schema.json) or an object with `timelines` containing one to six timelines. To update an existing clip, use its `clipId`:

```json
{
  "clipId": "clip-2f1c",
  "reason": "Get to the main point faster.",
  "cuts": [{"startWord": 11, "endWord": 11, "kind": "other", "reason": "Remove the aside."}],
  "captionStyle": "vox-bold",
  "title": "A faster edit",
  "effects": [
    {"kind": "motionTitle", "startWord": 9, "endWord": 9, "text": "A faster edit", "reason": "Name the topic."},
    {"kind": "punchIn", "startWord": 14, "endWord": 15, "scale": 1.1, "reason": "Emphasize the takeaway."}
  ]
}
```

To make a new clip, use `newClip` instead of `clipId`. For example, this story plays the later moment first:

```json
{"timelines":[{
  "newClip":{"kind":"story","title":"Start with the result"},
  "parts":[{"startWord":140,"endWord":164},{"startWord":23,"endWord":51}],
  "reason":"Lead with the result, then explain how we got there.",
  "look":{"id":"warmPrint","amount":70},"captionStyle":"vox-bold"
}]}
```

`look.id` is any look ID of [`shared/looks/clip-looks.json`](../shared/looks/clip-looks.json) (the Picture pickers' 24 looks; `original` is As filmed), and `amount` (0–100, 100 when absent) blends it. A look this VoxClip doesn't have is refused at review with "Choose one of VoxClip's looks."

Use inclusive transcript indices from the current project. List nonoverlapping parts in play order: one for a `stretch`, two to twelve for a `story` or `showreel`. `read_clips` returns `kind` and `parts` in that order. Cuts change the source's shared cut list, so overlapping clips also reflect them. Effects need kept spoken-word anchors and use the complete [clip-plan entry schema](../shared/schemas/clip-plan-effect.schema.json), including `blur` (known normalized source `rect`), `bRoll`, `screenshot`, `videoStack`, `illustration`, `soundEffect`, `colourLook` and `speedForPart`. Exact `whoosh`, `pop` and `ding` `soundEffect` queries resolve locally to bundled CC0 sounds without an asset search. Footage uses a `sourceKey` from `read_clips`, with a source start in seconds.

Timeline fields mirror the [shared clip proposal vocabulary](../shared/schemas/clip-proposal.schema.json), including caption font, case and word count, pause cuts, corrections, hook, speed, cover title and post text. `music: {"trackId":"…"}` reuses a saved track; `music: {"brief":"…"}` proposes generating a track. The legacy `musicTrackId` and `generateMusic` fields still work. The tool returns `pricedActions` and `freeActions` with zero-based `timelineIndex` values. A `rewrite` quote is a local list-price estimate for one voice take, not the final price. Rewrites, illustrations and generated music require approval in VoxClip; **Find sound · free** needs its own click. No tool sends an asset request.

### The finished picture

`read_frames` with `"picture": "finished"` and a `clipId` draws the clip as its export would: the crop and turns, the look, zooms, captions, titles, lower thirds, stickers, B-roll, lip sync and the AI voice label. Use it to see whether a title covers a face or text runs off the edge. `times` stay on the project clock that `read_transcript` uses. Each frame in the answer carries `requested` and `actual` on that clock and `clipSeconds`, its time in the finished clip. Each time is drawn as the first output frame at or after it inside the same kept stretch, or the stretch's last frame when none follows, so the start of a stretch never shows the frame of the shot before it and a title or cutaway that starts at the asked time is in the frame; `actual` is that frame's own time. A stretch shorter than a frame is refused. A time that is cut from the clip or outside it, including inside the picture cut out of a revoiced passage, is refused with the nearest time that plays in a stretch with a frame, by the same rule at the export's frame rate, written with as many decimals as it takes to play when it is asked for, so the answer never shows another moment in its place. The JPEGs have the source thumbnails' size and quality, 480 px on the long edge. A call draws at most four frames from one render, built picture only (no sound is read, mixed or written; the timing is the export's), and holds nothing open after it ends or is stopped. Its files are checked off the main thread, and the drawing, the JPEG and the face note's bitmap run on media queues. The check keeps each file's device, inode, size and change time, read from the opened file (a regular file, not a link, opened without waiting, so a pipe can't hold it); a saved illustration goes through the same list. After drawing and before any JPEG is encoded it looks again, and any difference refuses the look. No private copy of a movie is made. A stopped look leaves the compositor's queue without drawing and without touching another call.

```json
{"times": [12.4, 14.0], "picture": "finished", "clipId": "clip-2f1c"}
```

```json
{"picture": "finished", "clipId": "clip-2f1c",
 "frames": [{"requested": 12.4, "actual": 12.4, "clipSeconds": 3.2}, {"requested": 14.0, "actual": 14.0, "clipSeconds": 4.8}]}
```

On the command line, `frames` takes the same choice: `frames --project Talk.voxclip --time 12.4 --time 14 --picture finished --clip clip-2f1c`, with `--proposal ID` for the staged proposal. Its JSON lists every asked time as above, and each frame it shows carries its JPEG as base64 in `jpeg`.

With `proposal` it draws a proposal nobody has kept yet, so the agent can propose, look, correct and only then answer. In the app's chat, name a change id that this request's `propose_timeline` or revision returned (`changes`), including a revised change of an earlier turn; a clip whose pictures changed without a change row (B-roll, a screenshot, a stack) gets its own id there. Its clip is the default `clipId`, and another clip is refused. On the command line and MCP server, name the staged proposal's `id`; a proposal of one clip needs no `clipId`, and one of several timelines on one clip is `id#index`, its zero-based `timelineIndex`, since each is its own **Keep** row. The proposal is applied in memory as **Keep** would apply it, and nothing is written to the project or its sidecar, no undo step appears and nothing is bought. Before anything is drawn the id is checked against the live project: kept or waiting is fine; a change that was undone (also by the editor's Undo), changed since it was handed out, replaced by a later change whose patch overlaps it by the rule Undo uses, or made by another turn, and a staged proposal that was replaced, kept, dismissed or left behind by a project change, is refused with the reason, never drawn as the present state. Paid steps that aren't bought (a voice rewrite, lip sync, an illustration, generated music) aren't in the picture, and `notInPicture` says which.

A finished read opens only what a source read would. Every recording and footage file the render uses is checked by the source read's rule (the saved path, or the path relative to the project, a regular MP4, M4V or MOV file and not a link, of the saved size and content key), each file once and off the main thread, and the render opens exactly the addresses that check gives, with references to media outside the file forbidden and every track it uses held to samples inside its own file, so a movie that points elsewhere fails closed. A file that fails is refused by its place, never its name: “The second recording is missing. Relink it in VoxClip.” The agent never sees the creator's own Context demo picture or recording, or footage a source read can't show (a companion recording outside the project clock, such as an untranscribed screen recording, and a screenshot or stack made from one): the chat doesn't read the creator's files, and only the creator's own Send shares an edited frame with a mark. A frame where one is on screen is listed with `"shown": false`, without its picture, which is never drawn, and `notShown` says so. A caption style that can't load or a frame that can't be drawn is refused in the app's words. Windows has no route to draw a finished frame yet: there the call checks the shape of its arguments first, in the Mac's order and with its refusals (`shared/fixtures/agent-chat/finished-shape-cases.json`), never looks up a clip a proposal may add, and then answers `needsMac`, “This step needs VoxClip for Mac: the finished picture of a clip isn't available on Windows.”

### Make a story from two recordings

`read_transcript`, `read_clips` and `read_takes` list `recordings` with each recording's key, label, duration in seconds, inclusive `firstWord` and `lastWord`, `transcribed` status and `gainDb`. Words and clip parts carry the `recording` label and `recordingKey`. Join the word ids in `read_takes` to the indices in `read_transcript`. Each part must stay inside one recording, but consecutive parts can come from different recordings and play in either order.

For example, if the payoff from recording 0010 is at indices 42–51 and the setup from 0007 is at 9–18:

```json
{
  "newClip": {"kind": "story", "title": "The reporting tool"},
  "reason": "Lead with the payoff from 0010, then explain it with 0007.",
  "parts": [{"startWord": 42, "endWord": 51}, {"startWord": 9, "endWord": 18}]
}
```

A recording marked `transcribed: false` has no project indices yet. For a companion with a cached local transcript, call `read_transcript` with its `recordingKey` (CLI: `--recording-key KEY`) to preview the indices it will have if added. Include `"edits": [{"op": "useRecording", "key": "COMPANION_CONTENT_KEY"}]` in the proposal to add it before applying the parts. Use the recording's actual `key`, not its label or footage key. Only one recording can be added per timeline.

If there is no cached transcript, propose `useRecording` on an existing clip without using the new words yet. **Keep** transcribes using the project's local engine, then adds the recording and applies the other changes as one Undo step. Save and read the updated transcript before proposing parts from the new words. The agent never starts transcription or sends media. If the project only has a cloud engine, VoxClip refuses the operation: “Transcribe 0010 in VoxClip first.”

### Edit existing timeline items

Call `read_decisions` for the clip. Its `timeline` has the editor's item IDs, lanes and rows, word anchors, edited intervals, hidden markers, seam notches, snap targets and current shape. An item's `paid` flag describes the existing asset, not the cost of editing it. Copy the item IDs as returned; use `shape.track` for `setDuck`.

```json
{"clipId":"clip-2f1c","reason":"Start on the next word and let the music trail off.","edits":[
  {"op":"trim","item":"clip:clip-2f1c","edge":"start","toWord":10},
  {"op":"fade","item":"music:music-bed/seg-1","edge":"out","seconds":1.5}
]}
```

Use `toWord` or `atWord` for positions: a trim to an `end` uses the end of that word; other anchors use its start. `fromSeconds` and `atSeconds` identify existing gain points by their item-local time in `shape.gainPoints`. `bySeconds` slips the media under the item. See the [timeline schema](../shared/schemas/harness-timeline.schema.json) for all commands. VoxClip applies them in order as one **Keep timeline proposal** undo step. If any edit is refused, the exact reason appears on that proposal row and none of its changes apply. The CLI also returns the reason in `refusals`. Edits never appear in `pricedActions`.

For new placements, use `fadeIn` and `fadeOut` on supported effects. A sound can also set `gainDb`, `soundFrom` (seconds into the sound), and `volume` points as `[{"word":14,"db":-6}]`. In `music`, either a saved `trackId` or a paid `brief` can set `fadeIn`, `fadeOut`, `duckDb` (zero turns it off) and `segments`, for example `[{"startWord":10,"endWord":15,"songFrom":4,"loop":true}]`. Omit `segments` for the usual continuous bed.

### Motion templates

Add a `motionTemplate` to `effects` with a `template` object, for example:

```json
{"kind":"motionTemplate","startWord":9,"endWord":15,"reason":"Show the improvement.","template":{"name":"counter","from":0,"to":100}}
```

| `template.name` | Parameters | What appears |
|---|---|---|
| `titleCard` | `text`, up to 80 characters | A full-frame card with an animated accent and centered title. |
| `kineticCaption` | `text`, up to 80 characters | Words reveal in sequence, separate from the clip's normal captions. |
| `logoSting` | `text`, up to 24 characters | A wordmark that pops in and settles. Use brand lettering, not a logo file or URL. |
| `counter` | `from` and `to`, integers from −999999 to 999999 | A number counts up or down and holds briefly on the final value. |

A `kineticCaption`, `logoSting` or `counter` can set `position` to `top`, `center` or `bottom`. Leave it out to place the graphic above the measured face in the clip’s crop, or at the top when there is no face data. Counters use title-sized text.

Text must be a single nonempty line with no leading or trailing whitespace. The template starts and ends with the selected words, not the file's start or the render clock. VoxClip draws it locally in the same compositor for preview and export. Templates can't fetch assets, invoke providers, or authorize a charge. Keeping a template uses the same Keep/Undo review as other edits.

## Create and apply without opening VoxClip

On Mac and Windows, `new` and `apply-timeline` are CLI commands, not MCP tools.

```sh
voxclip-cli new --open Talk.mp4 --out Talk.voxclip
voxclip-cli apply-timeline --project Talk.voxclip < timeline.json
```

On Windows, both commands require acceptance of the runtime component terms. Review them with `voxclip-cli --runtime-terms` and, if you accept, run `voxclip-cli --accept-runtime-terms <SHA-256>`. Until then, both commands exit `7` instead of printing their JSON output: they write the terms message to stderr, or with `--json`, the usual JSON error with code `runtimeTermsRequired`.

`new` reads the video's cached transcript and probes the media using VoxClip's import code. It saves the source path, content key, byte size, duration, and video and audio formats. It does not start transcription. If the cache is missing, run `voxclip-cli transcribe --open Talk.mp4 --engine whisper --out Transcription.voxclip` to populate it, then retry. `new` never replaces an existing output unless you pass `--force`.

`new` exits `0` and writes `{"output":"/path/to/Talk.voxclip","words":120}` to stdout. If it can't create the project, it exits `3` with a reason on stderr and leaves any existing project untouched.

`apply-timeline` accepts the same JSON as `propose-timeline`: one timeline or a `timelines` array of one to six. It uses the same validation and local edit path as **Keep**, applies timelines in order, and saves accepted changes together in one atomic write. It neither stages nor clears a proposal. Music generation, voice rewrites, illustrations, and any other paid actions are never run or purchased. A refused action doesn't stop other valid local changes from being applied.

`apply-timeline` never transcribes. A `useRecording` edit needs a cached local transcript for the recording it attaches. If it is missing, first run `voxclip-cli transcribe --open Recording.mp4 --engine whisper --out Recording-transcript.voxclip`. On attachment, `apply-timeline` uses the same local level matching as **Keep** and saves the measured gain with the recording.

After argument parsing and the Windows terms check, `apply-timeline` reports `applied` and `refusals` on stdout. `timelineIndex` is zero-based; `changes` lists the kinds of edits applied, and a refusal names the action in `kind` when applicable. It exits `0` if it saved any changes or `3` if nothing was saved. For example:

```json
{
  "applied": [{"timelineIndex": 0, "clipId": "clip-2f1c", "changes": ["title"]}],
  "refusals": [{"timelineIndex": 0, "kind": "generateMusic", "reason": "Priced actions require approval in VoxClip."}]
}
```

Both commands exit `2` for invalid command-line arguments. Close the project in VoxClip before using `apply-timeline`. The CLI checks whether the saved file changed while applying, but cannot tell whether the app has it open or has unsaved edits. Run only one `apply-timeline` at a time per project; concurrent applies to the same project are not locked against each other.

### Graphics written as a page (switched off)

The chat's scene tools ([scenes](spec/scenes.md) section 19) are off in every build. On the Mac, `--scenes` turns them on for one command; without it each scene command exits `2` and says so.

```sh
voxclip-cli scene-guide --scenes
```

`scene-guide` prints `{"guide": "…"}`: the director's rules and the page contract, as the chat's `scene_guide` returns them.

Pages are written, read and edited on a saved project that is closed in VoxClip. `write-scene` and `edit-scene` read the tool's JSON arguments on stdin, exactly as `write_scene` and `edit_scene` take them, check the page on every shape and save the project in one atomic write, as `apply-timeline` does:

```sh
voxclip-cli write-scene --project Talk.voxclip --scenes < page.json
voxclip-cli read-scene --project Talk.voxclip --clip <clip id> --scenes
voxclip-cli read-scene --project Talk.voxclip --clip <clip id> --file scene.js --offset 65536 --scenes
voxclip-cli edit-scene --project Talk.voxclip --scenes < edit.json
```

They print the tool's answer as JSON and exit `0`. A page with problems, or a call the project's rules refuse, prints `{"refusal": "…"}` with the checker's report or the reason, leaves the project unchanged and exits `3`. More than 2 MB on stdin is refused with "The call is over 1 MB: send the page in smaller steps.". Pages are checked by the scene helper, which needs a logged-in session with a window server.

A page that passes is drawn at the middle of each beat and the answer says where the person is: notes when the person hides the words behind them or the graphics in front cover the face, and under `person` the face and the free areas in the page's pixels; `read-scene` gives them before a first page. A check takes minutes: connecting `voxclip-cli mcp --scenes` to Claude Code yourself, set `MCP_TOOL_TIMEOUT=900000`; to Codex, `tool_timeout_sec = 900` on the server. VoxClip's own chat sets both.

`voxclip-cli mcp --project Talk.voxclip --scenes` lists `scene_guide`, `write_scene`, `edit_scene` and `read_scene` after the harness tools and accepts messages up to 2 MB; a larger one gets the same words in a JSON-RPC error. A page written there is saved into the project at once, like the commands above. `music_facts` and `place_music_moment` are only in the app's chat, where a placed moment is a row that can wait for the creator.

## Review in VoxClip on Mac or Windows

- Save edits before asking the agent to propose. The server reads the saved file, not unsaved edits in the editor.
- The open project shows **Timeline proposal** above its transcript. Expand **Proposed changes** to see the agent's edits and reasons. Each timeline has its own **Keep** and **Undo**. Keep applies that timeline's local changes as one edit; Undo dismisses only that timeline. After Keep, ⌘Z on Mac or Ctrl+Z on Windows undoes the edit as usual.
- Keeping the timeline doesn't send anything. If it includes music generation, open the proposed clip and use **Get price** if needed. The separate **Generate music · $…** button sends the brief to Eleven Music. The estimate returned to the agent isn't approval. Voice consent stays in the app's existing flows and can't be requested or recorded through these tools.
- There's one pending proposal per saved project. New sidecars use the version 2 `timelines` array; VoxClip still reads version 1 sidecars with a single `timeline`. Finish reviewing the series before staging another. If the app says the project changed, dismiss the old proposal, save, and have the agent read the current project again. If an externally edited proposal can't be read, remove only the neighboring `Talk.voxclip.proposal.json` file; leave `Talk.voxclip` in place.

## In-app tool surface

The live host can serve the same MCP protocol on `127.0.0.1` for one chat request ([ADR-R58](adr/R58-live-harness-sessions.md)). The port and bearer secret are generated for that request. The endpoint accepts JSON-RPC over Streamable HTTP, not an external project's path or a request to switch projects. Stdio remains the transport for a separately launched CLI.

Claude Code and Codex use this live endpoint. Both must list the tools before calling them. Codex receives the one server in its `mcp_servers` override, not from user config, and takes the bearer secret from a randomly named environment variable for that session so a user's `.env` does not replace it. The rest of the Codex sandbox is the same as for its step loop.

Both hosts dispatch through Core's `HarnessTools`. The live host supplies the open project snapshot; the CLI still reads one saved file and is the only host that stages a `.voxclip.proposal.json` sidecar. The CLI's tool list and timeline schema do not change.

An answer carries its fields as JSON text and again as `structuredContent`, except an answer with pictures (`read_frames`): it carries them only in the JSON text, before the pictures. Claude Code and Codex give the model only `structuredContent` when an answer has it ([Claude Code](https://code.claude.com/docs/en/agent-sdk/custom-tools#return-structured-data)), and Codex then drops the pictures with the text ([`CallToolResult::as_function_call_output_payload`](https://github.com/openai/codex/blob/main/codex-rs/protocol/src/models.rs), `PreferStructured` by default), so a Codex chat would never see them.

On Windows, the CLI starts inside a job that Stop closes, so even a launcher that immediately starts another process cannot leave it running.

If the connector loses its connection or times out after saving a proposal, the error says the proposal is waiting for review.

A successful session read refreshes the proposal baseline to the snapshot it returned. If the creator changes the words again, proposals are refused until the session rereads the project.

Claude Code must initialize and list VoxClip's tools before it can call them or finish a turn. A reply that skips tool discovery shows “Claude Code couldn't connect to VoxClip's tools. Try again.” inline and does not save a turn.

Stop ends the Claude Code process tree within about one second. On Mac it sends the process group a termination signal and allows half a second before forcibly killing it; Windows closes the process job immediately. Non-interactive process timeouts are unchanged.

- A chat turn's ID is `t<N>-<8 hex>`, the turn's number and eight random hex digits, for turns made since #112 round 25; files from before keep `t<N>`. Use the ID exactly as the project gives it.
- In live `propose_timeline` calls, `label` names the changes on each timeline, `revises` names a pending turn, and `alternates` (1 to 2 alternate timeline objects, up to 3 versions in all, without nested `alternates` or `revises`) supplies alternate versions of one taste-call change slot (hook, ending, pause length, music bed, or part choice), at most once per turn. For a series, put `revises` next to `timelines` and each `label` on its own timeline. New clips have distinct IDs by their original position in the series, even if their edits match. The live reply returns `clipIds` matching the applied proposal and `changes` with their IDs, labels, and affected paths. The CLI refuses `revises` with “Revising is only for the in-app chat.” and does not accept `alternates`.
- `check` takes a clip id and optional export shapes or platform names. If no shape is specified, it checks the clip style's shapes or the project's export shape. It returns each finding's rule, severity, text and optional fix. Before completing the turn, the session keeps a current explicit check if it covers the requested targets. Otherwise it rechecks the same clip and keeps the explicit targets alongside any targets named in the request. The final findings appear on the turn card.
- The plan check flags captions and titles in feed bands, cuts inside words, parts that cross recordings, missing media, clips over X's 2:20 limit when named, pending undo conflicts, and empty clips. It notes clips that exceed the style's Length and music that sits too close to the voice. The exported-file check still runs separately after export.
- On the Mac it also notes text over a face (`text_over_face`, a note, never a blocker): a title, lower third, sticker, graphic or the captions that cover the eyes or the mouth, measured on the finished geometry, the text's box as the export draws it and the face in the output frame after crop, zoom and turns. It looks at up to four frames of each text, spread over the time it really shows (for the captions, the pages and not the gaps between them), at most eight per check, and asks Apple Vision for the eyes and mouth on the compositor's own picture before text: a speaker in the top half of a video stack is measured there, one a cutaway covers is not, and a fade counts as drawn. The captions are their own case, so an effect may be called anything. A text covers the face when it covers at least 15% of the box around the eyes and the mouth, so one at the chin or in the hair doesn't, in at least 40% of those frames. The line names the text and the first such time, and gives a fix only when the tools can make it and it clears the face in every frame where the text and a face show: "Move the title down" or "up", a lower third "to the other side". A sticker gets no move, since the timeline tool can't change its corner. No face, or no recording, gives no line, and a clip with no text on screen renders nothing. The rules are in `shared/fixtures/agent-chat/text-over-face-cases.json`; Windows has them but no measurement yet.
- `find_music` takes a mood and length in seconds. It searches only the free Openverse library and the host-approved Music folder. Track ids can be used as `music.trackId`; the live host supplies the existing free audio importer, which receives only tracks returned by that session's search. Proposal review uses the prepared tracks without adding them to the saved project's music. The reply contains no file paths or download URLs. An empty result points chat to a priced `generateMusic` offer, which only the creator can act on.
- `offer` returns an id and a local quote only. No provider, approval, or spend API is available to the tool. Music and illustration use the same quote as a timeline proposal; the live host supplies the applicable Make it postable cap.
- `point_to` returns a panel link without opening anything. The turn saves each link's `panel`, `label`, and optional `target` in `links`, separate from the step log. Turns without links omit the field. Open Context Demo links may also save `url`, `start`, `end` and `source` (schema v10; see spec/agent-chat-proposals.md, "Open Context Demo").

The [live tool input schemas](../shared/schemas/agent-tools.schema.json) are generated with `python3 tools/schemas/generate_agent_tools_schema.py`. None of the four live-only tools is exposed over stdio.

## Run the offline contract replay

On macOS, install the `jsonschema` Python dependency, then run `python3 tools/schemas/test_harness_contract.py`. It uses the Mac CLI build above and denies network access to every CLI subprocess. To replay only the `edits` timeline, append `HarnessContract.test_edits_use_timeline_decisions_without_spending`. To test the Windows CLI built with .NET on macOS, run:

```sh
dotnet build apps/windows/src/VoxClip.Cli -c Release -m:2
VOXCLIP_CLI="$PWD/apps/windows/src/VoxClip.Cli/bin/Release/net10.0/voxclip-cli.dll" \
  python3 tools/schemas/test_harness_contract.py
```

The Windows CLI's JPEG case needs the project's pinned LGPL FFmpeg 9 libraries built for the test host, beside the DLL. If those libraries aren't available, run individual cases such as `HarnessContract.test_replays_reads_and_stages_schema_valid_proposal` and `HarnessContract.test_places_local_motion_templates_through_mcp_and_cli` with the same `VOXCLIP_CLI` setting. See [ADR-R52](adr/R52-project-harness-mcp.md) for the tool and spending boundary.

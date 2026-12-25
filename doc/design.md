# VoxClip design specification

### Inline wording fit (Mac, 2026-11-04)

Rewrite makes new voice phrases with the fixed label **Eleven v4 · audio tags**.
There is no new-phrase model picker. Previously saved takes retain their models.
All fit work stays in the existing right panel, with no new modal surfaces.

- Running: **Fitting wording to the video · round {r} of 3**, a thin progress
  bar and Stop. Each requested row says **Phrase {n} · ≈ {e} s, slot {s} s ·
  asking for about {k} more/fewer words**. Show **Uses {connector} on your plan;
  nothing is paid until Get Price.** Local connectors omit “on your plan”; an
  API-key connector states that fit requests are billed to its key.
- Send consent, when required: **Fit wording automatically · one request
  · ≈ {send cost}**, with **Fit** and **Skip** inline. Unknown cost is explicit,
  never represented as free. This consent belongs to this reply only.
- Fitted: **reworded to fit · was ≈ {a} s, now ≈ {b} s · slot {s} s**.
  A structured keep decision says **kept your original words · {s} s is too
  short to re-voice**. A change still longer than its slot after the one fit
  keeps the speaker's words too: **kept your original words · the new wording is
  longer than its {s} s in the video** (ai.md §12.9). The footer says **{n} phrases fit · {m} kept as recorded**
  with the existing Get Price action for included voice phrases.
- Still outside the slot: retain the existing recovery row. A short phrase
  now offers **Ask for longer**, alongside surrounding sentence, original
  words and the explicit price override. Stop retains the latest words.
- After a take: **Take {n} · {m} s · slot {s} s · too short/too long**, then
  **Reworded with the measured length: “…”**, the existing priced **Make Take**
  action and **Keep Take {n}**. A key-billed rewording shows its own one-request
  Fit/Skip consent. Preparing a new price never makes a take.

The proposal is visible but not editable during fit work: its change rows show
their words and timing only, with no + Expression, tag removal or recovery
buttons (never shown disabled), and the headline's live line keeps Stop. After
Stop, a change kept as recorded leaves **[Done]** when nothing else is left to
apply. Ask again, a user
edit, changed inputs or close cancel remaining rounds. Buttons have keyboard
focus and accessibility labels. Feedback and consent copy wrap at narrow panel
widths; the headless right-column layout gate covers the surrounding panel.

### Inline voice expressions (Mac and Windows, 2026-11-03)

The speech model popup labels are **Eleven v3 · audio tags** and **Eleven v4 · audio
tags**. Review and voice rows wrap quoted words with small expression chips and a
remove control; transcript text and captions never include chips. Each phrase has
an inline **+ Expression** toggle revealing the shared whitelist. On Mac's takes
panel the quote's words become clickable while it is open ("Click a word to put
the expression before it.", with **At the end**); with no click the tag goes before
the first changed word. Elsewhere a selection appends at the end of the rewritten
words (before trailing unchanged bridge/context words in a full take phrase). On Mac
an expression on a takes-panel phrase changes that phrase only: its takes so far
stay listed as "Before expression", other phrases keep theirs, and its new take is
made by the automatic fixes within their cap. Chosen while a request or takes run,
the tag shows in the quote at once with one line saying when it is added. Removal preserves the remaining anchors.
Controls are keyboard buttons with VoiceOver / Narrator names such as “Add laughs
to phrase 1” and “Remove laughs from phrase 1”. No new sheet, alert, ContentDialog
or dialog-like flyout is used. Windows uses wrapping quoted-word/chip runs above
the take choices; chips have bounded widths, not a fixed-width horizontal row.

Under the rows: “Rewrite suggests tags where your original had a laugh, sigh or
pause. Tags aren't spoken words and don't count in the word check.” For v2:
“Multilingual v2 leaves tags out.” Suggestions remain available for every model;
other incapable models show that tags are left out. The fit-line shape stays
`≈ 4.6 s at natural pace · slot 5.4 s · fits`, including tag allowances. Measured
takes remain authoritative. Before payment, a tag edit retires the exact old quote
and prepares another without synthesis; after payment/in-flight it first uses the
existing inline discard confirmation, and cancelling changes nothing. The new
quote still requires its own explicit paid action. Narrow wrapping and native
VoiceOver / Narrator and listening acceptance require the usual real-window gate.

Status: normative for 0.1.0 (M1), with M2/M3 surfaces marked. Date: 2026-10-26.

This spec covers information architecture, the single-window layouts for macOS and Windows, the transcript editor, the viewer and timeline, the clip list, captions, Rewrite and Voice Lab in context, Home, export and share, onboarding, settings, keyboard shortcuts, states and their exact copy, materials, accessibility, the token system and the design skills used to build it. Tokens live in [`shared/design/tokens.json`](../shared/design/tokens.json); this document explains how to use them. Module placement and threading are in [architecture.md](architecture.md).

Provenance: VoxConvo's web clipper (`vox-web` VoiceRecorder, ClipsPanel, SubtitleOverlay, WordChip, theme), Superscribe's native apps, Apple HIG and WWDC25/26 Liquid Glass sessions, Microsoft Learn WinUI 3 guidance and the skills in section 18, as collected in the planning research (`design.md`).

### Clips-first single-window workspace (2026-10-26; ADR-R29)

This section and the rewritten sections 0, 2, 3, 5, 6 and 7 replace the "Mac workspace correction (ADR-R25)" and "Windows clipping workspace correction" notes, which are withdrawn. The editing contract (editing.md), the document-save and leave boundaries (architecture.md §2.6, editing §10), the export contract (§8 and architecture.md §4), the caption contract (captions.md) and the Voice Lab render contract (voice-lab.md §10) do not change. Everything below is presentation, routing and app-local state.

**Why.** Feedback from the 2026-10-26 review: making clips sat behind a tab or mode that was not active; the start window was a separate window; the interface should follow the platform guidelines. The builds also showed three transport readouts, two different controls labelled "Source", two competing accents, a preview column that was 60% empty, a crowded toolbar, a generic Home with no drop target, a window titled "Untitled", a dense Windows editor and a timeline in which cuts were hard to see.

**The workspace.** Each platform has one window laid out like a music app:

- On the left, a persistent sidebar holds the library (Home) and the open project's clips.
- In the centre, the transcript page is the editor.
- On the right, the viewer and the caption styles share one column.
- Along the bottom, the timeline spans the centre and right columns.
- Export is the one prominent button. It acts on the sidebar row that is selected.

There are no Transcript and Clips modes and no inspector tabs.

**Task walkthrough.**

1. Launch. The window is titled "VoxClip" and shows Home: a drop bar, an AI callout only when one is useful, and recent projects as thumbnails.
2. Drop or import a video. The project opens in the same window. The sidebar shows the project's section with **Full take** selected. The video plays at once, and the transcript shows a skeleton until the words arrive.
3. Cut by words. Select words and press ⌫ / Delete, or use Cut Fillers and Tighten Pauses in Chat or on the transcript selection bar.
4. Make a clip. Select words. A small action bar appears beside the selection. Choose **Make Clip** (⌥⌘K / Ctrl+K). The new clip appears in the sidebar and is selected.
5. Find clips. Choose **Find Clips** (⇧⌘K / Ctrl+Shift+K) and pick a preset. The results appear in the sidebar under **Suggested**, each with Keep and Dismiss.
6. Shape a clip. Select its row. The transcript marks it, the viewer plays only that clip, and the timeline zooms to it. Choose a Frame (9:16) and a caption style.
7. Export. **Export Clip…** (⌘E / Ctrl+E) opens the Mac right-panel Export job with that clip already chosen. Windows opens its Export dialog.
8. Rewrite a clip. Select its row and choose **Rewrite** (⇧⌘R / Ctrl+R), with or without an instruction in the bar above the transcript. The proposed changes show in the transcript and in a panel that replaces Captions. Apply the cuts and fixes at once, or, with Voice Lab on, make your voice from the clip and use takes for the new phrases (§6.3). The new words show inline in the transcript with an AI marker.
9. Choose Home (⌘1 / Ctrl+1) to see the library. The open project stays in the sidebar. Opening another project saves the open one and replaces it in place.

**What stays the same.**

- Word editing: §4.2, the selection rules and undo per command.
- The keyboard model: §11.1.
- The import sheet and the untranscribed state: §7.1.
- Export, the share helpers and the file name pattern: §8.
- Settings: §10.
- The copy rules: §13.
- Project files, autosave, Save As, Move and Rename, and the dirty-close prompts.
- Clip storage: `ClipRange`, `activeClipId` and the AI results cache.
- The burned-in AI MODIFIED label and the disclosure rules.
- The Mac tour stays opt-in (Help → Welcome Tour).
- The Windows runtime-terms gate (§9).

**Platform differences kept on purpose.**

- **Windows.** Ctrl+N still opens a second main window with the same shell. On macOS there is exactly one main window.
- **Selection bar.** Glass overlay on macOS; `CommandBarFlyout` on Windows.
- **Keeping and dismissing suggestions.** Return and ⌫ on macOS; Ctrl+Enter and Delete on Windows. Plain Enter already invokes a `NavigationViewItem`.
- **Viewer bar.** On macOS the time is on the leading side and the transport on the trailing side. On Windows the transport leads and the time trails.
- **Fine tune.** On macOS it is the disclosure label under the style name. On Windows it is the header of an `Expander`.
- **Sizes.** The sizes that follow each platform's type ramp and minimum targets are given per platform.

**Mockups.** The maintainer keeps the reference mockups outside the repository, each as a PNG with the HTML it was rendered from:

- macOS: `mac/editor-dark`, `mac/editor-light`, `mac/voicelab-dark`, `mac/home-dark`, `mac/editor-1280-light-blue`, `mac/editor-compact-dark` and `mac/states-dark`.
- Windows: `windows/editor-light`, `windows/editor-dark`, `windows/voicelab-light`, `windows/home-light`, `windows/home-empty-light`, `windows/home-dragover-light`, `windows/editor-1280-light`, `windows/editor-compact-light` and `windows/states-light`.

Where a mockup and this specification disagree, the specification wins. Some mockups still show options that were not chosen below.

**Choices made where the mockups disagreed:**

- The current style reads **Box highlight · Edited** with the summary **Paper · As said · 3 words** on both platforms.
- **Frame order** is 9:16 · 1:1 · 16:9 · Original on both platforms.
- **The Rewrite diff** sat in the panel on both platforms. Superseded on 2026-10-31: the transcript shows the proposal as tracked changes and the panel lists them (§6.3).
- **Provider lines in Rewrite.** Each "Sends…" line sits under its own action.
- **The 9:16 stage** keeps its 180×320 cap on both platforms, and the gallery scrolls below it.
- **The Windows transcript selection** uses the grey `selection.transcript` wash (the colour macOS derives from the Ink accent) with `text.primary`, never the ink or paper of the playing word. A selected word and the playing word must not look the same.
- **The gallery check badge** is a white check on a 62% black disc on both platforms.

---

## 0. Design stance

1. **The transcript is the editor.** It gets the widest, tallest region and keyboard focus by default. Everything else supports it.
2. **One window, no modes** apart from recording (M2). The library, cutting, clips, captions, Voice Lab and export all happen in the main window. Clips are always visible in the sidebar; they are never behind a tab.
3. **System controls, system chrome, system fonts.**
   - **macOS 26 and later:** `NavigationSplitView` with a Liquid Glass sidebar and toolbar, sheets, popovers and menus.
   - **Windows 11:** Mica, `TitleBar`, `NavigationView`, `CommandBar`, `InfoBar`.
   - **Type:** SF Pro and SF Mono on macOS; Segoe UI Variable and Cascadia Mono on Windows. Bundled fonts appear only inside rendered video (captions and the AI MODIFIED label).
   - **Identity:** VoxConvo's identity shows through the paper-and-ink palette, whose accent is the ink itself, with the icon's coral as the only hue, kept for cuts, the 19/32 transcript page and the voice of the copy. There are no custom chrome materials, gradients or glows, and no card nested inside another card.
4. **Every primary action has a key** (Space, J/K/L, Delete, ⌥⌘K, ⌘E, ⌘Z). Single-letter keys work only when focus is not in a text field.
5. **A cut is instant.** The preview skips a new cut on the next frame. There is no "prepare preview" step.
6. **Local-first.** Import, on-device transcription, cutting, captions, export and manual clips work with no key, no account and no network.
7. **Say what leaves the machine.** Every provider action states what it sends, next to the control that sends it ("Sends transcript text only. No audio or video.").
8. **Nothing is lost.** Every error says the media and edits are still here.
9. **One accent, Ink, spent on state.** Ink marks what is active: the Export button, the playing word, the selected clip, the switch that is on, the playhead and focus. Clip identity is neutral: numbers, brackets and outlines. The only other hues are vermilion for cuts and recording and amber for fillers and warnings. On macOS a user-chosen system accent replaces Ink on standard controls (§14).
10. **Not in v1:** multitrack timelines, keyframes, B-roll libraries, templates, splash animations, onboarding carousels, account walls, telemetry.

---

## 1. Platform baselines

| | macOS | Windows |
|---|---|---|
| Minimum | macOS 26, Apple silicon (arm64) | Windows 10 19041+; designed and tested on Windows 11 |
| UI stack | SwiftUI views in AppKit windows: one app-owned main window with an `NSDocument` per project (§2), and a Settings window; AppKit for native menus, text and video (`NSTextView` TextKit 2, `AVPlayerLayer`) | WinUI 3, Windows App SDK latest stable (pinned), unpackaged, self-contained |
| Materials | Liquid Glass on chrome only, **no fallbacks** (macOS 26 is the floor). `visibilityPriority` requires the Xcode 27 / Swift 6.4 SDK declaration and macOS 26.1+ at runtime; earlier toolchains keep the same toolbar items without that modifier | Mica on the main and Settings windows; Acrylic only for transient surfaces |
| System font | SF Pro (UI), SF Mono (numbers) | Segoe UI Variable (UI), Cascadia Mono (numbers) |
| Fonts | System only: SF Pro (UI and transcript), SF Mono (timecodes, durations, badges). Bundled fonts (DM Sans, Geist Mono, caption fonts) are used only inside rendered video: captions and the AI MODIFIED label | System only: Segoe UI Variable Text and Display, Cascadia Mono. Bundled fonts only inside rendered video |
| Appearance | follows the system; dark is the hero look for screenshots and the README | follows the system; plus High Contrast |

The release build must carry the current SDK in `LC_BUILD_VERSION` (release.md section 2.3). A binary stamped with an old SDK is drawn with pre-Liquid-Glass controls.

---

## 2. Information architecture

```text
Main window (macOS: exactly one. Windows: one per process window; Ctrl+N opens another)
├─ Sidebar (always visible down to the narrow breakpoints, §3.7)
│  ├─ Home ............................................... ⌘1 / Ctrl+1
│  ├─ {Project name}  (only while a project is open, also while Home is selected)
│  │  ├─ Full take ........................................ ⌘2 / Ctrl+2
│  │  ├─ 1 … n   kept clips, in transcript order .......... [ / ]
│  │  ├─ Suggested                                   [Keep All]
│  │  │  └─ n+1 … m   AI suggestions, each with Keep and Dismiss
│  │  └─ actions (editor only): New Clip from Selection ⌥⌘K · Find Clips with AI ⇧⌘K
│  └─ Recent  (Home only: up to 12 recent projects, excluding the open one)
├─ Detail
│  ├─ Home: drop bar · AI callout (when useful) · Recent projects grid  (§7)
│  └─ Editor (Full take, a clip or a suggestion selected)
│     ├─ Toolbar (macOS) / command row (Windows): title + edit summary · Chat and cap ·
│     │     Export Video… / Export Clip… · viewer toggle
│     ├─ Scope bar (above the transcript): scope label · instruction field · Rewrite · AI picker  (§6.3.1)
│     ├─ Transcript page (centre) + selection bar: ✦ Rewrite as · ✦ Ask Claude · Make Clip · Cut · Restore
│     ├─ Right column: Viewer over Captions, Rewrite (§6.3.4), or the Mac Export job (§8)
│     └─ Timeline strip (bottom, under the centre and right columns)
├─ Transient: Import sheet (§7.1) · Windows Export dialog (§8) ·
│     Voice Lab consent and cost confirmations · Keyboard shortcuts
└─ Settings window (⌘, / Ctrl+,): General · Transcription · AI · Export · Accounts (M2) ·
      Voice Lab (M3 beta) · About
```

**Sidebar selection model.** Selection is one value: `SidebarItem = home | fullTake | clip(ClipRange.id)`. On macOS a Recent row is a fourth case, `recent(URL)`: the arrow keys and Return can select it, and it shows Home like the Home row.

- **Full take** sets `edits.activeClipId = null`. **A clip or suggestion row** sets `activeClipId` to that clip. Both use the existing `setActiveClip` command, so a row change is one undo step that pauses playback (editing §6.3, unchanged). The transcript highlight, the viewer, the timeline, the toolbar summary, Cut Fillers, Tighten Pauses, Restore Cuts and Export all follow `activeClipId`, as they already do.
- **Home** does not change `activeClipId`. It pauses playback and shows Home in the detail area. Leaving Home goes back to the project's current scope.
- **Opening a project.** The selection becomes Full take, unless the project was saved with an `activeClipId`; then that clip row is selected.
- **When the selected clip goes away** through Remove or Undo, the selection becomes Full take.

**Clip list model** (presentation over the unchanged `ClipRange` layer):

- **Kept clips** are every clip with `origin == manual`, plus AI clips with `selected == true`. **Suggestions** are AI clips with `selected == false`. The `selected` field no longer has a checkbox. It now means "kept", and "Export all clips" exports the kept clips.
- **Find Clips** appends its AI result and applies `addAIClips` as it does today. Then it applies `setClipSelected(id, false)` to each newly added clip. The whole run is one undo step named "Find clips". The editing reducer is unchanged; the app composes the commands before one project replacement.
- **Keep** applies `setClipSelected(id, true)` ("Keep clip"). **Keep All** applies it to every suggestion as one undo step ("Keep all suggestions"). **Dismiss** applies `removeClip(id)` ("Dismiss suggestion"). The AI result stays cached.
- **Older projects:** an AI clip left unchecked in the old Clips list now appears as a suggestion. A manual clip left unchecked is still a kept clip. No data migrates.
- **Numbers** are display labels, never stored:
  - kept clips are numbered 1…n in transcript order (start word, then creation order);
  - suggestions continue from n+1 in the same order;
  - numbers are recomputed after every change;
  - accessible names lead with the title, not the number.

**One project at a time per window.**

- **Opening a project** from Recent, File > Open, Open Recent, Finder or Explorer, the Dock, or a drop: the open project goes through the existing leave boundary first. Edits freeze, pending autosaves finish and the final save runs. On macOS an untitled project shows the system keep/delete prompt. The new project then replaces it in place. If the save or the open fails, the old project stays open, editable, with an inline explanation (unchanged from architecture.md §2.6 and the Windows leave rules below).
- **Closing.** Closing a project or its window (⌘W / Ctrl+W or the window's close button) runs the same leave boundary. On macOS, ⌘W then shows Home (§11.2).
- **Paid Rewrite work** (Mac, 2026-11-21). Active Rewrite work, including takes and lip sync, refuses the switch before the editor locks. Once work has settled, the leave boundary asks about unused paid results before freezing, saving or closing anything: "Close the project and discard {summary}?" with **Keep Working** and **Discard and Close** (R2 "Closing Rewrite"). The project that would replace the open one waits open for the answer. Quit asks the same way, "Quit VoxClip and discard {summary}?", before the unsaved-documents review. Whatever refuses Close Project while it runs (Chat, Make It, music, Change Voice, Rewrite, an export) refuses Quit too, with the same line and the same Stop in the project's window; stopping it frees Quit. Paid audio Change Voice couldn't save holds Quit once. Windows refuses a leave over paid takes before anything freezes, saves or closes, with the editor's notice "Rewrite has paid takes you haven't used. Use or discard them in Rewrite, then leave this project. They are kept."; a Restart now held this way says so in its own window notice, never as a failed save (R2 "Closing Rewrite").
- **Busy work.** An export, a transcription or a clip search must finish or be cancelled before the project is replaced or closed. On Mac, opening another project waits for the entire export, including Export All's post-text files and final save, before locking the editor. No export can start while a project is leaving, and late results cannot change it.
- **Windows project switches.** Rewrite, lip sync, matching a voice to this video, illustrations, adding music and Make it postable keep the project open through the work and its save. If an illustration is billed before generation fails or is cancelled, save the recorded purchase before the project can close. If both the illustration and its save fail, keep the original error and show the save failure in a separate project notice. A Make it postable series prepares its runs and per-clip budgets before it takes the leave hold. A purchase cannot start once a switch begins. Exports keep the project open through the last video and its post-text file. Once the editor starts the leave, its controls stay disabled through the save and incoming project load; if either fails, the controls are enabled again.
- **Windows Projects drop target.** Dropping on “Drop a video to start a project” accepts one supported video. Drop project files and recording folders elsewhere in the window.
- **Windows Projects rail.** Collapsing Projects, including when the window narrows to a rail, also hides the Clip Style and Claude Mode cards. Reopening Projects restores the applicable card.
- **Windows workspace keyboard focus.** F6 cycles through Projects (sidebar or rail), the toolbar, Chat, the viewer and active Stage tab, the clip strip, the timeline and status. Shift+F6 reverses the order. The clip strip and Clips flyout keep the clip-stepping shortcuts; the Outline rows keep part reorder and removal. After removing or dismissing a clip tile, focus goes to the nearest remaining tile, or to the Clips button if the strip is empty.
- **Windows Transcript tab.** Correct spelling reveals Transcript before opening the word editor. Choosing a story part from the Clips flyout's Outline makes that part active and reveals its position in Transcript.
- **Home** never runs the leave boundary.
- **Windows.** Opening a project that is already open in another Windows main window activates that window.
- **Restart to update (Windows).** **Restart now** (§13) blocks new Settings entry, commits the active Settings text fields, pauses Settings controls and new settings writes, and drains the writes already accepted. Only then does it prepare every open project window on the UI thread: edits freeze, pending autosaves and final writes finish, settings flush and Velopack is invoked once. Busy work, a project transition already in progress, an invalid Settings field, a failed save or cancellation vetoes the restart. A failed updater call restores editing and Settings in every prepared window (architecture.md §13.2).
  - Portable tests cover the settings and project persistence boundaries. A native ARM64 Debug WinUI-thread fake-dispatch probe passed twice with fresh and repeated isolated Settings data, including dispatch-time disk readback of both projects and Settings and restored editability after failures. Native installed-updater termination is still untested.

**Window title.** The project title on macOS: `Project.title`, or the file name without its extension. "VoxClip" while Home is selected. Never "Untitled": an untitled imported project shows the video's file name until it is saved. A saved project's title follows Save As, Rename and Move while it is still the default: unset, the video's file name or the previous file name. On Windows the `TitleBar` title is always "VoxClip", and the project title is the command row heading (§3.3).

**Launch.** The main window opens on Home with no project. Windows still honours Settings → General → "Open last project on launch". A launch carrying a project or video opens it as above. On macOS, after a crash, force quit or power loss, a project that was never saved reopens from its autosave in the main window; saved projects don't reopen.

**macOS document model.** `VoxClipDocument` (`NSDocument`) keeps every save responsibility: autosave in place, versions, Save, Save As, Duplicate, Move, Rename, Revert, per-document undo, the keep/delete prompt for untitled projects, and `NSDocumentController` Open Recent.

- **Window ownership.** The document no longer owns a window. One app-owned main window controller hosts the shell, and whichever document is open is attached to it as its window controller's document. It is detached before that document closes.
- **No empty document.** Home is shell state, not an empty document.
- **File > New Project from Video… (⌘N)** opens a movie picker and imports into the main window.

**Windows window model.**

- One process, single instance through `AppInstance`, as before. Launching the app again without a file activates the current window and leaves its project and edits in place.
- Each main window hosts the `NavigationView` shell, and a `Frame` holds the cached Home and Editor pages. Selecting Home keeps the editor page alive; it is not closed.
- Ctrl+N opens another main window on Home.
- The Settings window is unchanged.

---

## 3. Window layouts

### 3.1 Regions and sizes

**Projects width.** On Windows the dock starts at 224 epx. Clamp `ui.layout.explorerWidth` to 220–320 epx. A drag or keyboard adjustment of `voxclip.explorer.splitter` commits the dock width; resizing the window never does. Use total client width before subtracting the dock. Below 1200 epx the editor uses a temporary 48 epx rail; opening Projects over it doesn't change the saved width. Home closes Projects on startup below 1000 epx or when crossing down through 1000, not on every resize. On Mac the compact overlay threshold remains 1128 pt.

L1 **Chat centre** is the default project workspace on Mac and Windows (ADR-R56). Projects, Chat and Stage are independent regions. In L1, the clip strip and timeline span Chat and Stage, not Projects. See [View layouts and narrow widths](#37-view-layouts-and-narrow-widths) for L2 and L4.

On Mac, opening another project uses the same leave check as Close Project. A running Chat turn, pending key approval or paid job keeps the current project open. An inline notice explains what to finish or stop. Once a switch starts, edits and new jobs stay locked until it completes or fails.

Matching a voice for a video keeps the initiating project open until Voice Lab saves and Rewrite selects the voice, or the match ends without a result.

Project notices and media relinking stay visible when the Stage tab changes. On Windows, the project notice and its Locate action sit above the Stage tabs, outside the panel body, so a missing video leaves the read-only transcript visible. Correct Spelling and Outline jumps reveal Transcript before editing or scrolling. When the full selection bar does not fit, Make Clip, Cut and Ask Claude stay visible for word ranges, and the remaining actions move into More selection actions.

F6 includes the compact Projects rail and the clip strip. Arrow keys highlight Recent rows without leaving the editor; Return opens the highlighted project. The clip strip handles suggestion focus and clip Delete. In Outline, ⌥⌘↑/↓ moves the selected part and Delete removes it.

| Region | Mac | Role |
|---|---|---|
| Window | Default 1280×800; minimum 960×600 | Restores its size and position independently of the project. |
| Projects | 224 pt by default, resizable and collapsible | Below **Projects**, switch between **Library** (default: Recent, Groups and Import history) and **Activity** (projects by status). The switch and **Filter projects** stay above the list. Both views use 40 pt rows with a 36 × 20 poster, title and one status or duration line. **Import video** stays pinned below (editor only on Windows). Opening a project replaces the current one in place. |
| Chat | Flexible, minimum 420 pt | The existing project agent thread and composer. |
| Stage | Viewer above the panel, 300–560 pt resizable | Transcript is the default Stage tab; Captions, Look, Music, Rewrite and other available jobs share its panel host. |
| Clip strip | One 40 pt row above the timeline | Thumbnail, number, edited duration and Pending, Kept, Exported or Not holding together state. A listen-through verdict that reports a problem takes precedence over the normal state. If the check was skipped or an edit clears the verdict, the normal state shows. The strip announces its state to screen readers. The strip and its menus retain the outline, clip actions and suggestion actions. |
| Timeline | Resizable and collapsible | Scrubbing, playback and edits stay scoped to the same selection as the Stage and clip strip. |

In short windows the Stage keeps at least 160 logical pixels for the active panel body, below the project notice, heading and tabs. On Windows at 1024×768, the visible viewer keeps its 120-pixel minimum. At 760×600, the viewer can shrink below that minimum before the timeline gives up its reserved space. The timeline can shrink to its toolbar and one full lane with the overview and ruler (71 logical pixels of lane viewport at the default track size), plus the active edit bar if shown. Recording rows scroll with the lanes, including when the missing-media warning is open. In a scrolling timeline, Shift+wheel pans time.

### 3.2 macOS 26 main window

```text
┌───────────────────────────────────────────────────────────────┐
│ Project title                      View controls · Export   │
├──────────────┬──────────────────────────┬─────────────────────┤
│ Projects     │ Chat                     │ Viewer              │
│ Recent       │ Agent thread             ├─────────────────────┤
│              │ and composer             │ Stage tabs and body │
│ Drop a video ├──────────────────────────┴─────────────────────┤
│              │ Clip strip                                    │
│              │ Timeline                                      │
└──────────────┴────────────────────────────────────────────────┘
```

One app-owned window hosts the Projects split and editor. Each project remains an `NSDocument` attached to that window. The workspace hosts independent Chat and Stage columns above the timeline. Selecting a clip updates the existing scope for the transcript, viewer, timeline and export. The Transcript tab retains the selection bar, cuts, corrections, Find, ⌘K and keyboard focus.

Opening a project or choosing Transcript requests keyboard focus for its text. A Stage panel update does not request it on its own; moving focus to Chat or choosing another Stage tab cancels a pending Transcript focus request.

### 3.3 Windows 11 main window

The diagram below records the previous Windows layout. The Windows L1 implementation follows the three regions in §3.1.

```text
┌────────────────────────────────────────────────────────────────────────────────────────────────────────────┐
│ ≡  ▣ VoxClip                                              (TitleBar on Mica, 48)        ⚙    ─   ▢   ✕    │
├──────────────────────┬─────────────────────────────────────────────────────────────────────────────────────┤
│ ⌂ Home               │ First year at the café                              Chat · $2.00 left │ ◫ Viewer │ ⋯ [Export video…] │
│──────────────────────│ 2:26 after cuts · 11 cuts                                                         │
│ First year at the café│────────────────────────────────────────────────────┬──────────────────────────────│
│ cafe-year-one.mp4    │ 0:31.6 │ Like, u‥h, the first month we sold…          │ ┌ stage ───────────────────┐ │
│▌▭ Full take          │ 0:49.2 │ [2] What changed it was boring…  ]            │ └──────────────────────────┘ │
│   2:26 · AI modified │                                                    │ ↺  (▶)  ↻   [AI modified] 1:37.7 / 2:26.0│
│ ¹▯ Coffee is the easy part                                                 │ Frame   [9:16|1:1|16:9|Original]│
│    0:15 · ✓ Exported │ 1:47.3   ▓Half of what we sell right now…▓        │ Captions                    (●)│
│ ²▯ Opening at six    │          ┌[⌗ Make clip][✂][↺]│[✎ Rewrite…]┐       │ [chip] Box highlight · Edited  Fine tune ⌄│
│ Suggested            │                                                    │ Word by word  [tile][tile] …   │
│ ⁵▯ No second shop yet  ✓  ✕                                               │                               │
│──────────────────────│────────────────────────────────────────────────────┴──────────────────────────────│
│ + New clip from selection  Ctrl+K │ [Edited|Source]  ▕╱╱▏waveform … brackets 1 2 3 4 ┄5┄, playhead          │
│ ✦ Find clips with AI  Ctrl+Shift+K│                                                                        │
└──────────────────────┴─────────────────────────────────────────────────────────────────────────────────────┘
```

How it is built:

- **Window and backdrop.** `<Window.SystemBackdrop><MicaBackdrop/></Window.SystemBackdrop>`, applied once. The window and root grid set no `Background`.
- **`TitleBar`.**
  - Height 48. `Title="VoxClip"`, with the 16 px app icon.
  - `IsPaneToggleButtonVisible="True"`; its `PaneToggleRequested` toggles `NavigationView.IsPaneOpen`. It has no shortcut, because F6 cycles panes.
  - `IsBackButtonVisible="False"`.
  - `RightHeader` holds the Settings gear (`SubtleButtonStyle`, name and tooltip "Settings (Ctrl+,)").
- **`NavigationView`.**
  - `PaneDisplayMode="Left"` at a window width of 960 or more, and `LeftMinimal` below that (set from `SizeChanged`; do not rely on `Auto`). `OpenPaneLength="264"`.
  - `IsSettingsVisible="False"`, `IsBackButtonVisible="Collapsed"`, `IsPaneToggleButtonVisible="False"`: the toggle lives in the `TitleBar`.
  - The items come from the shell view model (§3.4). Clip items carry a `FontIcon` with their number, so a collapsed pane still identifies them.
- **Content layer.** The page paper (`bg.surface`) with `CornerRadius="10,0,0,0"` and a 1 px top and left stroke in `CardStrokeColorDefaultBrush`. Regions inside are split by hairlines (`line.default`), never by nested cards.
- **Content frame.** A `Frame` whose `Content` is set to cached `HomePage` and `EditorPage` instances. Pages are not navigated, so the editor survives Home.
- **`EditorPage` rows:** the command row (56), the work area (`*`) and the timeline (72).
  - The work area's columns are: the transcript (`*`, min 480 plus the gutter), then a splitter (12 epx hit area with a 4×28 grip in `line.strong`, focusable), then the right column (300–560).
  - Window-level notices (the project saved in VoxClip's folder, update ready) use the existing `WindowNotice` `InfoBar` above the content frame. Editor notices (transcription status, provider errors) use an `InfoBar` at the top of the transcript column. No custom banners.
- **Shortcuts.** A `KeyboardAccelerator` on every command. Tooltips show the shortcut.

### 3.4 Sidebar rows

**Library / Activity.** A 28 pt two-way switch below Projects remembers `ui.explorer.view` (`library` by default, or `activity`) across launches, docked and overlay layouts and Windows windows. Left and Right select a view without clearing the filter or closing the overlay. Keep the native list, its keyboard navigation, focus ring and inline recovery actions. Use `voxclip.explorer.viewSwitch` and `voxclip.explorer.view.library` / `voxclip.explorer.view.activity`.

**Project summaries.** `project-summaries.json` in local app data stores the latest summary per project ID, never in the portable project. A successful open advances `lastOpenedAt`; save, rename, move, close, export and transcription outcomes and decision changes refresh the summary. Skip demos and Versions. Closed rows use the last opened date when known and show **Needs review** for pending decisions. Only live editors supply running jobs, progress and cancellation.

**Activity (Dispatch).** Show each project once in **Needs you** (file problems, waiting decisions or failed jobs), **In progress** (live jobs), or **Ready**, in that order. The open editor overrides its cached summary and comes first within its lane; then sort by last open or modification. Omit empty lanes. The 28 pt headers show filtered counts and remember expansion under `ui.explorer.activity.<lane>` (default expanded). Use `voxclip.explorer.activity.<lane>` and `explorer.row.activity.<lane>.<projectID>` with `needsYou`, `inProgress` or `ready`. Keep the Library row, warning precedence and Cancel action. With no matches, offer **Clear**; without a filter show the workspace count.

**Review waiting.** Only on Home in Library, above the footer, show `voxclip.explorer.reviewWaiting` with the number of openable projects waiting for review. Hide it at zero. Open the current project first if waiting, otherwise the most recently opened waiting project. Like activating a review row in Activity, reveal Chat → Changes and open the first waiting change.

**Filter projects (Mac and Windows).** A fixed 28 pt/epx field below Projects stays above the scrolling list, including in the overlay. It belongs to this window, separate from Home search. Trim the query and match literal text without case or accent distinctions in the title, filename including extension or a manual group name. Scan all Recent files (including the open one), manual members and import history in order, even when collapsed. Keep the first matching occurrence per project ID, or per normalized path when the ID is unknown. Show manual group names once in group order, separated by “ · ”. Keep normal metadata when there are none. Warnings and jobs take precedence; include memberships in help and spoken detail.

**Keyboard.** Announce the result count. With no hits show “No matching projects” and **Clear**. Clear or an empty query restores disclosures, selection, focus and scroll position without moving focus back from another region. Escape dismisses an inline edit or repair before clearing the filter and finally closing the overlay. Arrows move between occurrences, including the Windows groups footer. Return invokes the focused row without changing editor selection as the highlight moves. Mac uses one native list and a separate 2 pt `focus.ring`. Windows announces disclosure state and changes to status on the row container.

**Recovery.** Home and Projects check the same uncapped references off the UI thread, once per normalized path per refresh. Nothing on the UI thread asks the disk about a stored path, so a share that stopped answering can't hold up Home. On Mac, file watches use at most 96 descriptors, also while watches are being replaced, shared by path, with room kept for the open project and Recent; every other project is read again when Home or Projects appears, a drive is connected or VoxClip becomes active. Pending checks aren't failures. A file on a drive or share that can't be reached isn't missing: its row says **Can't read project** and recovers when the drive is back. Show first-run guidance only without references; stale files still have rows. Invoking a missing or unreadable project expands repair in place. A click works while a row is still loading: it reads that project file at once, without waiting for thumbnails or media, then opens it through the usual save-before-leaving step or expands repair. A second click on a file that is still opening does nothing. The last click wins: a click on another row, also one that only shows repair, or another way of opening a file cancels an open that is still pending. On Windows a file opens once in the whole app: while one window is opening it, a second window that asks for it brings the first one forward. A Recent row opens whatever project its file holds; a group or import row never opens another project. **Locate…** verifies the saved project ID before updating memberships, matching import records and stale Recent paths in place. An unknown ID disables Locate. A different ID or unreadable choice leaves settings unchanged and explains why inline. Keep healthy copies. **Show in Finder** or **Show in File Explorer** opens the closest reachable parent; explain when none is reachable. **Remove from list** affects only the originating list and **Remove from <group>** only that group. Locate and removal offer inline **Undo** for eight seconds. Undo is refused as out of date, and its line goes in every window, once the list has that project again (at any path; in Recent, that file), the list is gone, or the located file has moved on. A Recent file's "last opened" date moves with Locate and goes with **Remove from list**; Undo brings it back. Neither changes project or media files. A readable project with unavailable video opens the editor's media relink flow instead.

On Mac, the Clips, Outline and Suggested navigation described here is available from the clip strip, its Outline and Clip actions buttons, and clip context menus. The Projects sidebar is for project navigation and import.

**Project groups (Mac and Windows).** This week uses the project creation date (Monday to Sunday, local time). Import sections use the import's source folder and the project's local creation day. Neither automatic section needs setup. Manual groups use an ordered list under `ui.projectGroups` in local app settings, with project IDs and paths; they don't change portable project files. Older settings can omit the list. **Groups +** inserts one focused name row. **Create** stays disabled with "Enter a unique group name." until the name is nonempty and unique (case-insensitive); Return creates, and Escape or a click elsewhere reverts, Escape returning focus to **+**. F2, a double-click on a group's name, or **Rename** in its context menu edits the name in its header with the same check; a click on the chevron only toggles. The group header's context menu holds **Rename**, **Move Up**, **Move Down** and **Delete Group**; at the top and bottom the move items stay, disabled, followed by "This is the first group." or "This is the last group." No rename field, ✓, arrows or trash show inside an open group. Delete and move leave a short line under Groups, such as "Deleted “Field recordings”." with **Undo**; it goes away on the next user edit (including one in another window) or after eight seconds. A duplicate drop gives feedback without restarting the timer or replacing Undo. Automatic path repairs carry over to the restored groups. There is never a dialog. Deleting a group leaves its projects and Recent unchanged.

**Group membership (Mac and Windows).** Recent rows, Full Take, the open project (Mac take header; Windows Project and Full take rows) and members share one membership menu, **Add to <group>** or **Remove from <group>** per manual group, which also opens from the keyboard on Windows (the context menu key or Shift+F10). With no groups it shows **Add to Group**, disabled, and "Create a group with + next to Groups." Dropping a project on a group heading adds it and keeps its other memberships. While a drag is over a group heading it gets a `tint.text` outline, a `tint.selection` fill, a + glyph and "Add to <group>"; a project already in the group reads "Already in <group>", and dropping it changes nothing and says so in the line under Groups ("“Small Hours” is already in Field recordings."). The remove target, "Drop here to remove from <group>", shows only while a member of a manual group is being dragged and removes it from that group only (− glyph, "Remove from <group>" while targeted). Import history never highlights. Leaving a target or cancelling the drag clears the highlight at once. On both platforms cancellation returns focus to the source row unless focus has moved elsewhere. The remove well keeps the same height while targeted. Drop labels keep the verb and shorten only the group name. The connector's **Add to <name>** suggestion sits under the project it acts on: on Mac beneath Full Take, on Windows under the Project row (in the editor, under the open project's Recent row); its acceptance, billing guard and disabled reason are unchanged.

Groups find a moved project by ID. Each member is judged by the latest read of its own file (the Core's `ShelfRecovery`, pinned by `shared/fixtures/project-groups/recovery-cases.json`): when that file is missing, or holds another project, and a verified copy is open or in Recent, the row shows and opens the copy (the open project first, then Recent order). This is worked out each time and never saved, so the row goes back to its own file when that file is back. An unfinished read decides nothing, and a file that can't be read, or whose drive or share can't be reached, keeps its member and offers repair. A group saves a new path only when the user has opened the project and its editor is there: each member that names the project at another path is read there again at that moment, off the UI thread, and takes the opened file's path only when its own file is gone or holds another project. A member changed meanwhile is left alone. Saving the open project somewhere new moves only the memberships that named its old file. If two saved groups have the same ID, the first keeps it; later groups take the first unused numbered suffix starting at `-2`, skipping all existing IDs. Every group keeps its name and members. A file with a different project ID does not replace a group member, even if it uses the same filename. A missing member cannot be opened; its group membership can still be removed. Automatic sections refresh at local midnight, when the time zone changes, and when the window becomes active again. Windows watches for those changes from window startup until close, independently of settings changes.

New imports remember their source folder and project location under `ui.projectImports` in local settings, even after they leave Recent. A folder import keeps the selected folder name when its footage is copied elsewhere. Older settings can omit these records. For a project in Recent without a record, use the media's source folder; a recorded folder always takes precedence.

After import, a configured connector may suggest a group once the first words are available. The request sends only the title and up to 24 opening words. It uses the listen-through billing guard, so unknown billing and metered connectors don't send a suggestion. The **Add to …** chip creates or reuses the named group only on click; without a connector or a suggestion there is no chip. A new suggestion does not interrupt a group rename in progress.

**Library view (Mac and Windows).** Each section lists a project once (the Core's `ProjectShelf`, pinned by `shared/fixtures/project-groups/shelf-cases.json`): groups and import sections by project ID, and Recent by file, so a Duplicate or Save As copy that keeps the project ID still shows. Recent is never thinned by groups. The automatic sections live in a collapsed Import history. Only the open file leaves Recent: on Mac, and on Windows Home, where its Project and Full take rows show it; the Windows editor keeps it in Recent. An expanded group or import section lists all its members as full rows, the open project included, so a project can show in Recent and in its groups at once. A collapsed group only shows its true member count, and Import history hides its empty sections. When nothing is left in Recent, Recent is hidden.

- **Order.** Mac Home: Home, Recent (at most 12), Groups, Import history, Import video. Mac editor: the project's header and Full Take, Recent without the open project (at most 12), Groups, Import history, Import video, then Voices and Exports. Windows Home: Home, the open project and Full take, Recent (at most 12, without the open project), then the groups footer; there is no Import video on Windows Home. Windows editor: Home, Recent including the open project (at most 12), the groups footer and Import video. The Windows editor keeps the open project's Recent row selected by project ID, apart from the clip strip's selection and focus.
- **Metrics.** Content starts 16 from the pane edge (an 8 selection inset plus 8 padding); a member adds one 12 nesting step. Navigation rows and headers are 28, project rows 40 and outline rows 24. 20 before a section head, 8 after it, on a 4 pt rhythm. Only three type sizes: 16 semibold for the Projects title, 13 for titles and actions, 11 for labels and metadata. The values are the `size.shelf` design tokens.
- **Headers.** Every section uses one header: an uppercase 11 pt semibold label in `text.secondary` with 0.55 tracking, a chevron that turns in 120 ms (instantly with Reduce Motion) and the trailing count. Groups adds **+**. Group names, Import history and its sections are items in body type with a folder, archive or calendar glyph and their count. Groups starts open with each group closed; Import history starts closed with its sections open.
- **Rows.** Recent, group members and import members share one template: a 36 × 20 poster, or a film glyph while loading or a broken-file glyph when the project can't open, never an empty tile; a one-line title cut in the middle so a file name keeps its suffix (Windows has no middle trimming, so it measures the real title column, narrower while Cancel shows, and never trims the end again); and one second line. The second line shows the first that applies: a file warning in `status.warning` with a warning glyph (**Project missing** when no file is there, **Can't read project** when the file doesn't read or decode, **Video not found**, **Can't read video**, **Unsaved project**), then **Needs review** for waiting changes or questions in open or closed projects, then **Transcribing 42%** or **Exporting 62%** (no percent when the job reports none), then "2:36 · Today · 3 clips" (no count when there are no clips). A row that can't open stays focusable and doesn't open. A row with a warning speaks its title, then the warning words ("Small Hours, project missing"), ahead of any media state. Every member row keeps open, drag, the membership menu, **Remove from group** in a manual group and **Cancel** while it transcribes. The open project's member row is its project row: on Mac it selects Full Take. Full Take is a 40 pt row of the same kind: "Full Take", then the editor's video warning, **Needs review**, **Transcribing 42%** or **Exporting 62%**, then the edited length; Cancel shows while it transcribes. On both platforms it says "Full take", the warning, Needs review or the job, then the edited length (or "not transcribed" unless transcribing), the export state unless already spoken, and "AI modified". Failed Recent rows are checked again on activation and when the panel reappears, even if the file timestamp is unchanged. They keep the last verified project ID. On Mac a single matching ID from saved groups or imports also works after relaunch. Without a verified identity, membership is disabled with "Open the project to verify it." A path is never saved as a project ID.
- **Chrome.** **New** (accessible name "New project") opens the video picker; it doesn't create an empty file, and ⌘O stays Open. It stays in the Mac compact overlay's title band and in the Windows rail overlay. **Import video** is one quiet line pinned under the list: a click opens the movie picker and a dropped file imports the first supported video, highlighting while a file is over it.
- **Identifiers.** `voxclip.explorer.title`, `voxclip.explorer.new`, `voxclip.explorer.import`, `voxclip.explorer.groups`, `voxclip.explorer.newGroup`, `voxclip.explorer.history`, `voxclip.explorer.group.<group ID>`, `voxclip.explorer.history.<section ID>`, `voxclip.explorer.groupName`, `voxclip.explorer.groupRename.<group ID>`, `voxclip.explorer.groupNotice`, `voxclip.explorer.groupUndo` and the remove target (`voxclip.explorer.removeTarget` on Mac, `voxclip.explorer.removeFromGroup` on Windows), besides the existing ones. Project rows are scoped by section, so a project in Recent and in a group has two: `explorer.row.recent.<file path>`, `explorer.row.group.<group ID>.<project ID>` and `explorer.row.history.<section ID>.<project ID>`, with `.remove` for removal and `.cancel` on the Cancel control on both platforms. Recent uses the full file path so copies remain distinct after reordering. The Windows editor selects the exact open path and project ID, never the first copy by ID.

For a Mac story clip with parts from several recordings, the Outline reads **Clip 1 · 5 parts · from 0007 and 0010**. A part carries a numbered band, a recording dot and label, its first words, and the time inside its recording. Neighbours from the same recording alternate shades. A story from one recording keeps its existing part colours. Part edits use **Add part**, **Move part**, **Remove part**, and **Trim part** as the undo names.

**Add a recording** lists companions as “0010 · in this project as B-roll”, followed by **Choose a file…**. The picker is a free-standing system panel. Dropping a video onto the switcher is equivalent. Transcription is inline, reuses the cache when available, and never switches from local to cloud. Undo **Add recording** keeps the source file and its cached words. A blocked **Remove recording 0010** reads “Clip 1 uses 2 parts from 0010. Remove those parts first.” A missing source reads “0010 is missing. Locate it to use its words.” and offers **Locate…**. A recording without words reads “0006 isn't transcribed yet.” and offers **Transcribe on this Mac** when the local engine is selected.

**Story clips (Mac).** The Clips list shows `6 parts` (the actual count) for a story, or `reel` for a showreel, followed by the edited length after cuts. The Outline replaces its paragraph list with parts in play order: drag grip, numbered colour badge, first words, monospaced `m:ss–m:ss` take range and ×. Its header reads `Clip 2 · 6 parts`. A single stretch keeps the paragraph Outline.

**macOS v2 Explorer.** The flat pane keeps one native `List` in the sidebar style: its system selection is the rounded row inset 8 pt from the pane edges, and hover fills the same inset with `bg.muted` (6 pt radius). In the editor its sections are Take, Clips, Outline, Suggested, Voices and Exports. Voices is hidden entirely when Voice Lab is off, in every build. Each disclosure has an uppercase 11 pt semibold heading and a spoken name such as "Clips, 2 items". The take heading is the project title with no visible count; VoiceOver reads "{title}, 1 item". Clips and Suggested show counts, while Outline shows the open tab’s `scopeName` as trailing context when it fits. Expanded state persists under `ui.explorer.take`, `.clips`, `.outline`, `.suggested`, `.voices`, `.exports`, `.recent`, `.groups` and `.history`, and per group and import section under `ui.explorer.group.<group ID>` and `ui.explorer.history.<section ID>`; this never edits the project. Starting Find Clips or Hook, or focusing a suggestion, expands Suggested. Moving selection to a hidden clip row expands its owning Clips or Suggested section. Home shows Home, Recent, Groups and Import history.

**Voices and Exports (macOS V2b).** These sections stay at the Explorer bottom, collapsed by default, with counts and the same 28 pt uppercase disclosure headers. Expanded library rows are 40 pt per f14 and the V2b review decision (one-line navigation rows remain 28 pt); their two lines are a 13 pt title and 11 pt metadata, each truncated at the tail. Help and VoiceOver carry the complete text. A long expanded library scrolls within a bounded area. The section's VoiceOver group name is “Voices, {n} items” or “Exports, {n} items” (singular “1 item”).

Voices projects `voiceLabSession.visibleRecords` only while `voiceLab.enabled` is on. Each row has a person glyph, voice name, “made {date} from {source}”, and Ready or Needs attention (warning text for the latter, also spoken). Consent records identify video audio or a read-aloud, rather than retaining a project name. **Manage in Settings** opens Settings › Voice Lab; management stays there.

Exports projects the open project's ledger, newest first, one row per target and aspect, retaining the last successful output when a later attempt fails. A row has a 36×20 thumbnail from the exported file, “Clip {n} · {aspect}” (or Full Take), and “{m:ss} · {resolution} · {size} · {time}”. Only the duration uses SF Mono 11; resolution, size and wall-clock time use system 11 pt. Actual duration, dimensions and byte size are saved with new successful outputs. Older records remain readable; missing output facts display “—”. Failed attempts persist with their retry folder and appear even after reopening the app. Only Edited since export and Export failed show a trailing 11 pt `exclamationmark.triangle` in `status.warning`; Exported stays quiet. Clip rows have no export warning glyph. All states remain in help and VoiceOver. A 24 pt reveal button and **Show in Finder** / **Open** context actions use the exported file (disabled if unavailable). **Export again** opens the right-panel Export job with that row's target and aspect; failed rows also offer **Retry** with their saved folder. Neither action starts a render. Removed targets stay visible with their saved name, with export actions disabled. A running export retains its captured target.

A single click previews a clip or suggestion in the one temporary tab. Double-click keeps that tab open; selecting an already pinned tab leaves it pinned. Opening a Rewrite session from any entry point or marking a tab dirty also pins its preview immediately. Preview replacement preserves any remaining session or pending review work before opening the next clip. Return still keeps a suggestion or renames a kept clip, and Delete dismisses or removes it. The Outline uses the take's `TranscriptParagraphs`, filtered by overlap with the open tab, with take time in mono `m:ss` and the first six words. A click scrolls through the transcript's scope-scroll path without moving scope, playhead or word selection. A green dot means pending changes (wired when V14 and V2 are both merged); a blue dot means enabled AI speech in that paragraph. Both states are spoken. Outline Return/Delete do not rename or remove the open clip; ⇧⌘↩ still keeps its suggestion.

**Windows order:**

1. Home.
2. A separator (Windows) or section gap (macOS).
3. The project header.
4. Full take.
5. The kept clips.
6. The "Suggested" sub-header and the suggestions (omitted when there are none).
7. The actions: New Clip from Selection and Find Clips with AI. These are shown only while the editor is showing.
8. On Home only, "Recent" and up to 12 recent projects, excluding the open one.

| Element | macOS | Windows |
|---|---|---|
| Nav row (Home, Recent items) | 28 high; Recent thumbnails 36×20 | 40 high; Recent thumbnails 32×18, two lines (title, then "2:36 · Today" in 12 `text.secondary`) |
| Project header | disclosure, 11/600 uppercase `text.tertiary`, count trailing; project title in the take heading tooltip | `NavigationViewItemHeader`: title 14/20 semibold over the file name, 12 `text.secondary` |
| Full take row | 40 high; 36×20 landscape thumbnail, "Full Take" 13, then one status line (§3.4 Library view): a video warning, Needs review, "Transcribing 42%" or "Exporting 62%", else the edited duration in SF Mono 11; Cancel while transcribing | 44 high; 32×18 thumbnail; "Full take" 14; meta |
| Clip row | 28 high; plain 10 pt mono number, 36×20 thumbnail; title 13, one line truncated at the tail; SF Mono 11 edited duration. Selection, pointer hover or row keyboard focus replaces the duration with two trailing 22×20 borderless icon buttons: **✦** Rewrite and **⋯** More. The blue AI-voice waveform stays | v2 kept row: at least 32 high (52 with export detail), including while idle so the controls do not shift row heights; 24×24 thumbnail with a 16×16 numbered badge; title 14, truncated at the tail; meta 12. Selection or pointer-over replaces the duration with two trailing 32×32 subtle icon buttons: **✦** Rewrite and **⋯** More |
| Selection | native plain `List` selection; system focused/unfocused fill and readable selected text; no badge capsule; thumbnail gets a 1 px white 55% ring | native `NavigationView` pill (Ink through the accent override: ink in light, paper in dark) with the subtle selected fill |
| Suggested sub-header | uppercase disclosure and count, with borderless **Keep All** on the right | `NavigationViewItemHeader` "Suggested", or "Suggested (N)" from 2 up, with a **Keep all** `HyperlinkButton` on the right |
| Suggestion row | 28 high, with a dashed range bar; Keep and Dismiss in the clip bar, ⋯, context menu and accessibility actions; Return/⌫ retained. Selection, pointer hover or row keyboard focus shows **✦** Rewrite and **⋯** More in the duration's place, as on a kept row | as a clip row; two trailing 32×32 subtle icon buttons ✓ and ✕ (tooltips "Keep (Ctrl+Enter)" and "Dismiss (Delete)"). Their `Tapped` handler sets `e.Handled = true`. Selection or pointer-over also shows ✦ and ⋯ in the duration's place; ✓ and ✕ stay |
| Actions | borderless `Button`s in the section footer (not rows, never selectable, never arrow-key stops): 28 high, label 13, glyph `text.secondary`, key hint SF Mono 11 `text.secondary`. Disabled: label and glyph `text.tertiary` at 55% | `NavigationViewItem`s with `SelectsOnInvoked="False"`, the shortcut as trailing 12 `text.secondary` text, `IsEnabled` bound |

**Kept clip row actions.** **✦** runs the row menu's **Rewrite Clip {n}** action on that clip, not an existing word selection, and pins its tab. It appears only when that clip can be rewritten; text Rewrite needs no Voice Lab. Its help is "Rewrite Clip {n} (⇧⌘R)" on macOS and "Rewrite Clip {n} (Ctrl+R)" on Windows. **⋯** is named "More" and opens the same menu definition as right-click, with the same items and enabled states. On macOS these are Rewrite Clip {n}, Captions, Find More Clips, Export Clip…, then Retry export when failed, Rename…, Copy Text and Remove Clip. Windows lists Rewrite Clip {n}, Captions, Find more clips, Export clip…, Rename…, Copy text and Remove clip. Captions selects the clip and shows its Captions job; Find More Clips runs Find Clips with the popover's style (macOS; the popover opens when no AI is chosen) or opens Find clips (Windows). Windows buttons use the suggestion buttons' `Tapped` handling (`e.Handled = true`) so opening More never selects the row. Both platforms keep the buttons out of the List's keyboard tab order. The macOS row stays one combined accessibility element, with named **Rewrite Clip {n}** (when available) and **Export Clip** actions alongside Rename, Remove and Retry export. Windows UIA button names are "Rewrite Clip {n}" and "More". **Suggestion row actions (user, 2026-11-04: "too many click to actually use it"; suggested clips "should also have the same option for the rewrite").** A suggestion shows ✦ and ⋯ under the same rule as a kept row, and the selected row always shows them; the title truncates before the buttons down to the 220 pt minimum sidebar width, and the row height is unchanged. Its ⋯ lists the shared items above, then Keep Clip and Dismiss. **Rewrite** and **Export** on a suggestion keep it first, as one "Keep clip" undo step with no prompt, then open on that clip exactly as on a kept clip; one ⌘Z returns it to Suggested. Its accessibility actions add Rewrite Clip {n}, Captions, Find More Clips and Export Clip to Keep and Dismiss.

**Windows meta line grammar.** On macOS v2 the idle row shows duration, with AI speech as a blue waveform glyph. Export warnings live in the EXPORTS rows (§7), with the same status in help and VoiceOver. Clip rows show no export glyph.

**Story clips (Windows).** The Clips list shows the actual part count, such as `6 parts`, or `reel` for a showreel, beside its edited length. The Outline shows parts in play order rather than transcript order, with a drag grip, coloured number, first words, monospaced `m:ss–m:ss` take time and ×. The header identifies the clip and the part count.

The duration, a separator, then one status:

- The duration is the edited length of the clip or of the full take, from the same edit plan as the viewer and export, as `m:ss` in SF Mono 11 or Cascadia Mono 12, `text.secondary`.
- The separator is " · ".
- The status is one of:
  - **Exported:** `checkmark.circle.fill` or the Segoe Fluent Icons check-circle glyph (11 or 12, `text.secondary`) and "Exported".
  - **AI modified:** "AI modified", when the scope contains accepted AI speech. This shows on Full take too.
  - **Edited since export:** a warning glyph and "Edited since export" in `status.warning`, on its own second line.
  - **Exporting:** "Exporting 42%" with a 12 pt determinate ring.
  - **Export failed:** a warning glyph and "Export failed" in `status.warning`, with a trailing **Retry** text button.
  - **Suggested** (Windows only, in `text.secondary`; macOS shows it through the sub-header).
  - **Transcribing:** "Transcribing · 42%" with **Cancel** (Full take row, while transcribing).
  - **Not transcribed:** "Not transcribed" (Full take row, §7.1).
  - With no status, the duration stands alone.

Export statuses come from an app-local export ledger (§6.2), not from the project file.

**Rewrite on a row** (§6.3). On macOS v2 the kept row's context menu offers **Rewrite Clip {n}**, shown while the clip keeps a word. It opens the clip's tab, lets go of the word selection and runs Rewrite on the clip with the scope bar's field text (§6.3.6 "Start"); the clip's tab is pinned so the session cannot disappear on the next preview. The hover-button rules below describe Windows.

- The selected kept clip's row shows a **Rewrite** button after its meta line. Other kept rows, suggestion rows and Full take show it while the pointer is over them. No row shows it while a task is open. Its target is at least 24 pt (§15), and its accessible name is "Rewrite clip {n}" ("Rewrite full take" on Full take).
- Clicking it selects the row if needed, then runs Rewrite with the scope bar's field text, or with Fix mistakes when the field is empty.
- On a suggestion row, Rewrite first keeps the clip, as its own undo step (Keep, §2), and announces "Clip {n} kept".
- A kept clip's context menu starts with **Rewrite Clip {n}** (⇧⌘R) and a separator (§6.2).
- After an accepted rewrite with voice changes, the meta reads "{m:ss} · AI modified" (the AI modified status above). After cuts and fixes only, the meta is unchanged.
- Windows: a hover `Button` in the `SidebarItems` template, and the `ContextFlyout` item "Rewrite clip {n}".

**Windows badges.** macOS v2 uses a plain number, with no capsule.

- **Neutral, the default:** 16×16 (macOS) or 16×16 overlaid (Windows). Radius 4. Numeral in SF Mono 11/600 or Cascadia Mono 11/600, `text.secondary`, on `clip.badgeBackground`.
- **Selected clip:** the accent fill (macOS `Color.accentColor`; Windows `AccentFillColorDefaultBrush`) with `accent.on` or `TextOnAccentFillColorPrimaryBrush`.
- **Suggestion:** a 1 px dashed `line.strong` outline with a `text.secondary` numeral.
- **Full take scope:** every badge is neutral.

**Thumbnails.**

- A clip shows the first kept frame of the clip (the start of its first uncut word), centre-cropped to 36×20 on macOS and 9:16 on Windows. The full take shows the first kept frame of the edited video at its own aspect.
- Thumbnails are generated off the main thread and cached by `(media contentKey, source time rounded to 0.1 s, pixel size)`. They regenerate when the clip's first kept word changes.
- Border: a 1 px `line.default` hairline, radius 3 on macOS and 4 on Windows.
- Frames come from VoxClip's own decoder, never from the system shell (§5.4.7).
- With no frame, the thumbnail is the caption card at sidebar size: a downscaled card with no plates (§5.4.3). Loading follows the §5.4.5 ladder, and the media states are in §5.4.4.

**Accessibility.**

- Row names:
  - "Clip 2, It has to work on mute, 20 seconds, exported".
  - "Suggested clip 5, One habit for a bad week, 16 seconds".
  - "Full take, 2 minutes 10 seconds after cuts".
- Keep and Dismiss: "Keep suggested clip 5" and "Dismiss suggested clip 5".
- After Keep or Dismiss, announce "Clip 5 kept" or "Suggestion dismissed" and move focus to the next row. If there is none, focus goes to Full take.
- Under Reduce Transparency or Increase Contrast, the sidebar is opaque `bg.elevated` with a 1 px `line.strong` edge. On macOS the system does this; the custom parts follow it.

### 3.5 Toolbar (macOS) and command row (Windows)

**v2 Mac status bar (V11a, 2026-11-01).** The v2 shell carries this information in a full-width, 24 pt row on `bg.statusBar`, with a `line.default` hairline above it. This replaces the Mac subtitle and toolbar summary described below. Items use 11 pt system text; only durations use SF Mono. The bar has 8 pt outer padding, 7 pt item padding, 2 pt between items and 6 pt between a dot or icon and its text.

- Leading: the chosen AI's dot, short name and model; its billing only after detection has run in this app session; then the running task. Before detection the dot is a neutral ring and there is no billing claim. A CLI detected on its plan reads "No extra cost on your plan", a local AI "No extra cost", and an API-key AI "Billed to your key". Rendering the bar never starts detection.
- Running work reads the Director task's own headline and start time, or "Finding clips… 0:12" for Hook and Find Clips. Transcription retains its progress text. A spinner accompanies running work unless Reduce Motion is on.
- When Codex switches from a missing model, the task spot reads "Using {fallback} this session. Codex doesn't offer {model}." when no task is running. In Settings, an older pin reads "Codex CLI {old} is older than {new} on this Mac." with an inline **Use {new}** button. Model choices marked unavailable can't be selected; **Test Connection** saves a new Codex choice only when it works.
- Trailing: "Clip 1 · 0:43 · 8 cuts · 5 changes to review", the clip mode item (§6.6: "✦ Claude does it all · top 3 · ≤$2", "✦ Claude does it all · Finding clips…" while Find Clips runs for a new video, "✦ Claude does it all · 1 of 3 ready · $0.42 / $2" while Claude makes the clips, "Choose how clips are made" until the creator chooses, or "Style: …" in "I'll pick" mode; pressing it opens the clip style card), "16:9 · 1080p30", then the export state. Full Take names itself. Cuts retain the counting rule below. The review count appears only when Rewrite supplies proposal data for this tab, excluding items already left out; V14/V15 will supply the pending-hunk lifecycle. The summary's tooltip and accessibility help retain `summaryDetail`.
- Frame opens the same choices as View › Frame (9:16, 1:1, 16:9, Original), checks the current aspect and changes it through `setAspect` as one undo step. It only reads in a Versions window or while media is unavailable. The resolution and frame rate describe the export output; audio-only projects show the aspect alone.
- The row is one VoiceOver group, "Status", with named items and spoken values; billing belongs to the AI's value. Home has no status items. At narrow widths the bar drops billing, Frame, export, AI and task in that order, retaining the summary and truncating it last. F6 still reaches the status group.

**Edit summary**, scoped to the selected row. It is the subtitle on macOS and the second line of the heading on Windows.

- **Full take:** "{edited} after cuts · {n} cuts", for example "2:10 after cuts · 8 cuts".
- **A clip or suggestion:** "Clip {k} · {edited} after cuts · {n} cuts", for example "Clip 2 · 0:20 after cuts · 2 cuts".
- **No cuts in scope:** "Clip {k} · {edited} · No cuts yet", or "{edited} · No cuts yet" for the full take.
- **Counting:** `n` is the number of maximal runs of consecutive cut words, plus the number of cut pauses, inside the scope. The app computes it; `EditSummary` is unchanged. Use "1 cut" for one.
- **Tooltip:** "{source} source · {w} words cut in {r} places · {p} pauses cut".
- **Busy states:** while a state from §13 holds ("Keep at least one word before exporting.", "Editing is not available in this build…"), the summary shows that text instead.

**macOS toolbar.** All leading space is the title and summary. The trailing cluster is 36 high:

1. **Chat**, with the remaining cap when one applies.
2. **Export Video…** or **Export Clip…** (⌘E), with a painted capsule and `.visibilityPriority(.high)` on macOS 26.1 or later. Light uses `accent.default` with `accent.on`; dark uses `accent.text` with `word.playingForeground`, matching the Windows `AccentButtonStyle` pair. This is the only prominent control. Disabled with the tooltip "Keep at least one word before exporting." when `!canExport`. With a suggestion selected it is disabled with "Keep this clip to export it."
3. **Hide Viewer / Show Viewer** (`sidebar.trailing`, ⌥⌘I).

There is no Play button in the toolbar.

On Home the toolbar shows only the search field (§7).

**Windows command row.** 56 high, padding 16.

- **Heading:** the title in Segoe UI Variable Display 600 18/24, over the summary in 12/16 `text.secondary`. It truncates at the tail.
- **`CommandBar`** (`DefaultLabelPosition="Right"`, `IsDynamicOverflowEnabled="True"`):
  - **Chat**, with the pending turn count when collapsed and the remaining spend cap when one applies.
  - **Viewer**, an `AppBarToggleButton` (Ctrl+Shift+I). Its checked state is restyled to the subtle fill, so it is not a second accent block.
  - **⋯** with: Fix cut edges (always listed; disabled with its reason as help text: "All cut edges are in the quiet", "Waveform still loading" or "Reconnect {recording} to fix its cut edges"; §6.8, editing.md §5.10), Rewrite {scope} (Ctrl+R; "Rewrite selection", "Rewrite clip {n}" or "Rewrite full take", with "…" when the send asks first; §6.3), Make clip (Ctrl+K), Show cut words (Ctrl+Shift+H), Show pauses, Find (Ctrl+F), Undo (Ctrl+Z), Redo (Ctrl+Y), Save project as…, Show project file, Transcribe again…, Keyboard shortcuts (F1).
- **Export** is a separate `AccentButtonStyle` button outside the `CommandBar`: 40 high, padding 0,16, radius 6. It reads "Export video…" or "Export clip…" (Ctrl+E). Its accessible name adds ", contains AI-modified speech" when the scope does. It is disabled with the tooltip "Keep at least one word before exporting." when nothing can be exported, and with "Keep this clip to export it." when a suggestion is selected.

### 3.6 Right column

From the top:

1. **The viewer** (§5.1): the stage, the viewer bar and the Frame row.
2. **A hairline.**
3. **Panel tabs.** On Mac, Transcript opens by default. Captions, Look, Music, Rewrite and other available jobs share the Stage panel, not the Chat region. Tabs that do not fit move to More panels, or all tabs move to Panels when the header is too narrow. The offscreen audit checks the switcher in each form. Switching tabs leaves running work in place.

Chat shows the project's messages, replies and changes in order. New changes are applied as pending proposals; Keep accepts them and Undo takes them back. Individual changes can be undone and redone on the card. Suggested prompts send like typed messages. A priced offer opens the relevant approval flow only when clicked.

⌘L opens and focuses the composer, attaching the selected words if there are any. Return sends or queues a follow-up; ⇧Return adds a line; ⌘Return steers the current turn. Stop or Escape with an empty field stops at the next safe point. View › Chat › Steps controls the display of successful tool steps; failures stay visible.

When Chat can't send, the composer shows the reason and any available fix inline. A key-billed connector asks once per thread and agent before sending. A learning or skill draft asks for the model of the turn it came from, on its own row: the skill row under the turn, or the rule's line in Settings, shows **Allow Claude Code · <model> for This Thread** inline, and the price shows only after it. Allow grants only the agent its row showed; if Settings changed it since, the row shows the new one instead. It appears only where its action could follow, never on a declined or still-checking rule. With the rule's project closed, Approve is disabled with “Open the project this rule came from to draft this skill.” Requests that couldn't go out are quoted above the composer, apart from passing notices, one row each in the order they were sent: “Not sent: “…””, the reason, and that row's own **Edit** and **Dismiss**. Edit puts the request back in the composer whole and is shown disabled with “Send or clear the composer first.” while the composer holds a draft; nothing comes back into the composer by itself. A request refused before the chat took it goes straight back into an empty composer instead, with its reason on the passing line. The quote is kept in memory only. Steers left when the agent asks a question are quoted with “The agent asked a question first. Answer it, or send this again.” A question's card sits under its turn and answers on its own clip while other clips run; it stays visible but disabled while a request runs on its scope, naming that request: “Claude is working on this clip.”, “Claude is working on the full take.” or “Claude is working on Clip 2.”; with “A message for this clip is waiting to go out.” (“A message is waiting to go out.” for the full take) while something on its clip waits, with “A later request came after this question.” once it has closed, and with “Your answer waits behind Run on. Run on, or remove it to answer again.” while Stop holds its answer; and on Windows with “Your answer is below. Use Try Again to send it.” while Try Again still offers its answer that never went out. A turn whose question is still open never folds into its history line, and Changes lists only the cards that can answer now. The question is said once, naming its clip: “Claude asks about Clip 1: …” (“Claude asks: …” for the full take). When Undo can't fit the chat from then, the chat's passing line says “There isn’t room to restore the chat from then. Your chat is unchanged.” on the Mac and “There isn’t room to restore this proposal’s undo history. Your chat and edits are unchanged.” on Windows, until the next send or decision clears it. It is announced; while the chat is hidden, the editor's notice shows it instead on Windows and the stage's notices show it on the Mac. The agent label's billing follows the last check of the agent it shows (the pinned one while busy; while idle, whichever of the picker's probe and the chat's last check is newer): a CLI whose sign-in is unknown reads “billing unknown”, never “on your plan”. A ready Ollama or LM Studio model never asks: it has no key to approve. With no model chosen, Send is disabled and the draft stays. The reason names Settings › AI on the Mac and Settings › Providers & Keys on Windows. Mac Chat offers only a server on this Mac. Clicking a music offer gets the Music panel's quote without making audio; the panel still requires a separate priced approval. A price increase leaves the existing track in place.

On Windows, a tab strip below the viewer opens on **Chat**, with **Captions** and **Music** beside it. Open editor jobs get their own tabs; switching tabs leaves their work running. Chat scrolls independently and shows project-specific starter suggestions before the first turn. Its **Steps** menu defaults to **Hide successful** (folds successful steps) and also offers **Show** and **Hide**. Failed steps remain visible. Turn cards keep review actions and their disabled reasons inline; a priced offer does not run until clicked.

The column background is the page (`bg.surface` on Windows). On macOS it is the window background behind the split, with no card and no inset. Pane padding is 16.

**Fit.** Stage lays its content out at exactly its own width: 300 to 560 in Chat Centre, and at least 300 with more room at wider sizes in the other layouts. Nothing in it may run past the column or the window edge, and nothing is clipped to make it fit. A row that doesn't fit switches to its stacked form: the viewer bar and the Frame row (§5.1), the Captions header and the Fine Tune rows (§6.1), and the Rewrite panel's rows (§6.3.4). The switch is chosen from the content's measured width, not from a fixed breakpoint.

### 3.7 View layouts and narrow widths

**View → Layout** checks the active choice. It is an app setting, not a project setting; existing settings open in **Chat Centre**. On Windows the same three choices are also in the command palette.

- **Chat Centre (default):** Projects, Chat, then Stage. The clip strip and timeline span Chat and Stage.
- **Stage Centre:** Projects, Stage, then Chat. The right Chat column targets 484 at regular widths and 435 in compact mode. The same clip strip and timeline still span Chat and Stage.
- **Two-Pane Focus:** Chat sits beside a larger canvas, with **Viewer + Timeline** and **Transcript** tabs. The existing job tabs remain in the canvas. Projects remains collapsible and keeps its shortcuts in a rail when closed. The clip strip stays reachable below both columns.

Layout switching keeps the open project, the chat and its draft, playback position and selected job. Focus stays on the control where possible, or moves to its region or the canvas tabs. F6 and assistive technology follow the displayed region order. Use the same shortcuts and command buttons in all three layouts.

| Window width | Workspace fit |
|---|---|
| 1440 and 1280 pt | Projects is docked and Stage tabs are available in the Stage header. Chat and the viewer stay visible. |
| Below 1200, including 960 | Projects becomes a rail (56 pt on Mac, 48 epx on Windows) with recent shortcuts and a button to open the full sidebar. Stage tabs fold under Panels as space tightens. The viewer stays available at 960 and Chat still has at least 420. |
| Below 904 pt in Split View | The viewer can collapse; Show Viewer opens it as an overlay. |

If the Stage is resized too narrow for inline tabs, the header uses the same Panels menu. The active tab and the other available jobs stay reachable without pushing the viewer or panel body out of the column.

---

## 4. The transcript editor (primary surface)

On Mac, spoken recordings have a dot and a short name, with their duration and **Transcribed** status in the switcher. **All** shows the recordings in clock order. A multi-recording clip opens in **Clip 1 · play order** with a numbered recording heading per part. **Show surrounding context** works within each part's recording. Choosing a recording does not edit the project. Selecting an Outline part or seeking to another recording on the timeline chooses that recording. VoiceOver announces “Showing recording 0010, 2 of 3”.

**Add a part from 0010** opens an inline strip: “Select words in 0010 to add them to Clip 1 · after part 2”, **Add as Part 3**, and **Done**. Return adds; Esc leaves the strip. The strip stays after adding. The selection bar offers **Add to Clip 1 as Part** alongside **Make Clip** outside pick mode. When the selection crosses a recording boundary: “A part comes from one recording. Select words in 0010 only.” Adding announces “Part 3 added from 0010, after part 2”; moving announces “Part 3 moved to 4 of 5”.

Show **Not transcribed** with **Transcribe on this Mac**, or the priced cloud action **Transcribe with ElevenLabs · ≈ $0.09** (using the actual estimate). While working, say “Transcribing on this Mac · 42%” with the actual progress and **Cancel**. If a recording is level-matched, show “−1.8 dB to match 0007” using the actual gain and recording name.

**Other versions of this line (Mac).** In **Clip 1 · play order**, show **⇄ 2** before a line with two aligned versions in other recordings. No marker means no aligned version elsewhere. VoiceOver reads “Line 1, 2 other versions, in 0010 and 0006”. The marker or **Show Other Versions of This Line** (⌥⌘Y) opens a fold below the line, titled “Line 1 · 2 other versions”. The clip row comes first, marked **In Clip 1**. Each alternative shows its recording chip, local time, changed words underlined, and “0 fillers · longest pause 0.2 s · 168 wpm”.

**▶ Play in Place** auditions across the joins with one second either side and changes nothing. **Use This Version** brings in just the aligned words; strike out any longer tail and say “Brings in only the words that line up, up to “tracking,”.” The swap is one “Use version” undo step. Toast and announce “Line 1 now uses 0010's version · part 1 split”, with **Undo** on the toast. Use **Use in a Copy** when the existing part's paid lip sync must be kept. If the version is missing, leave its actions disabled and show “0010 is missing. Locate it to use its words.” and **Locate…**. If a recording is still transcribing, say “0006's version of this line shows when transcribing finishes.”

**Left-out and unique lines (Mac).** Show a skipped line in place as a dashed row: “restart · left out · “Sorry, where was I… so, so.”” with **Put Back**. It rejoins the parts in one “Add part” undo step and announces “Restart put back in Clip 1.” In a recording's own transcript, show its unique line's inline row just before the words, with **▶** (VoiceOver: “Play There”) and **Insert There**. Use the same placement and disabled reasons as the Outline (§6.2).

### 4.1 Rendering

- **Flowing prose, not chips.** A new paragraph starts after a sentence end followed by a pause of ≥ 1.5 s, or at a speaker change when diarization exists.
- **Gutter.**
  - It shows the paragraph start as a timecode in `m:ss.d`, or `h:mm:ss.d` past one hour, in SF Mono 11 or Cascadia Mono 12, `text.tertiary` (5.23:1 light, 4.56:1 dark). Timecodes are right-aligned.
  - Each clip's rule is 2 wide, running from the clip's first line to its last.
  - Speaker labels sit under the timecode.
  - **macOS:** gutter 84; timecodes end 30 before the text; the rule sits 14 before the text.
  - **Windows v2:** an 80-epx gutter holds the 2-epx clip rule at x 8, take-time `m:ss` (or `h:mm:ss`) ending at x 42, the line's one kind glyph at x 49–63 and its 3-epx pending-change bar at x 66. The text starts at x 80, with 44 epx of right padding. Paragraphs use the shared display-only split in editing §11.5, independently of clip scope.
- **Type and measure.** The transcript is SF Pro or Segoe UI Variable Text, 19/32, with an 18 (macOS) or 20 (Windows) paragraph gap.
  - Zoom runs 13–28 with ⌘+/⌘−/⌘0 (Ctrl+=/Ctrl+−/Ctrl+0), and the line height scales at 32/19.
  - The measure is `min(680, pane − gutter − 32)` on macOS and `min(680, pane − 108)` on Windows, with a floor of 480. That gives 680 at 1440, about 580 at 1280, and 640 at 1024 with the viewer collapsed.
- **Never one view per word.**
  - **macOS:** one non-editable, selectable `NSTextView` using TextKit 2 (`NSTextLayoutManager`), wrapped in `NSViewRepresentable`. Keep a sorted map word index ↔ character range (binary search both ways). Word colours are applied as rendering attributes (no relayout). TextKit 2 does not draw strikethrough or underline from rendering attributes, so a custom `NSTextLayoutFragment` (via `NSTextLayoutManagerDelegate.textLayoutManager(_:textLayoutFragmentFor:in:)`) draws them: the cut strike under Show cuts, the low-confidence underline and the fold dots, each fold a zero-ink kerned span. The selection (`tint.selection`, at text height) and the playhead caret are layers above the page; the platform selection does not draw. A test checks the decorations by pixels on an offscreen render, not by reading attributes back. Selection snaps to whole words in `textView(_:willChangeSelectionFromCharacterRanges:toCharacterRanges:)`. A cut, restore or correction rewrites only the affected paragraphs' text storage; zoom and Show cuts rewrite it once. TextKit 2 lays out only the viewport, so hour-long takes stay smooth.
  - **Windows v2:** retain the virtualised `ItemsRepeater`/`StackLayout` inside one `ScrollViewer`, with one `RichTextBlock` per take paragraph. The body is Segoe UI Variable 16/26 by default, with a 14-epx paragraph gap; saved text-size preferences and zoom remain effective. Source words and display-only proposals are `Run`s, never one control per word. Native selection stays off. A paragraph-local native `TextPointer` span table distinguishes source ranges, display-only text and attachment gaps; inserted words never acquire source IDs or fall back to the preceding word when hit-tested. Selection foreground is set on the source run, including HighlightText in High Contrast, rather than by per-word `TextHighlighter`s. Correction uses a `TextBox` in the paragraph's inline row, not a popup; IME composition owns its confirmation keys.

    One cached Composition overlay per paragraph draws the open clip's line band, gutter range rule, grey removal strike, text-height selection tint, pending-insertion tint, change bars and 2-epx playhead caret. Playback does not restyle the playing word or override selection. Width/zoom/text changes invalidate geometry; frame updates visit only realised paragraphs. Fold dots are sparse 13-epx `InlineUIContainer`s, glued to the preceding word with U+2060 and followed by a break opportunity. Clicking expands only that fold; its inline Restore action restores word and pause IDs in one existing history step. Show cuts reveals grey struck words and unstruck mono pause lengths. Outside-clip text has no fold, pause or proposal markers. The old badges, brackets, AI chips, cut-count tokens, pause chips, playing pill and correction popup are replaced. Native offscreen pixel, frame-budget and bounds acceptance must use this v2 grammar without relaxing the retained probes' limits.
- Right-to-left scripts use natural writing direction, and the gutter moves to the trailing edge.

Word states (each shown by more than colour):

| State | Treatment |
|---|---|
| Normal | `text.primary` |
| Playing | V2 uses a 2-epx playhead caret and no playing-word fill or foreground override. Windows draws it from cached native glyph geometry, including the preceding word's end during a source pause. A simultaneous selection retains its own fill and native High Contrast foreground |
| Selected | A `tint.selection` layer at text height (ascender to descender), radius 2; the platform selection does not draw. Windows uses `text.primary` over the 16% accent tint, and Highlight/HighlightText in native High Contrast, including selected cut or accepted AI words. Playback never overrides the selection |
| Cut | In the open clip each run of removals folds to one 5-epx `fold.dot` in a 13-epx gap glued to the preceding word; a paragraph's leading fold has no preceding word. A filler-only comma folds with it ("include • source"). Show cuts and local expansion show `word.gone` words with a 1-epx grey strike; pauses and the folded comma stay unstruck. Windows expands only the clicked fold and exposes Restore in the same paragraph flow, as one history step. Selected cut words remain visible even when their paragraph is newly realised. Outside-clip words read as said |
| Pause (detected gap), uncut | When Show Pauses is enabled, use an unfilled mono `1.8 s` duration with a nonbreaking space; Windows maps the 11-pt label to 12 epx. No `‖` marker. The project's `pauseThresholdSeconds` remains unchanged (editing spec: 0.8 s with decoded audio, else 1.0 s, set at import) |
| Pause, cut | Part of its fold; when expanded, an unstruck mono duration in `word.gone`, without a chip (4.54:1 dark, 4.97:1 light on `editor.band`). Its marker and Restore action remain available when Show Pauses is off. |
| Suggested filler | No inline underline in v2; Cut Fillers and the existing accessible actions still find them. Windows retains the "Filler · Delete to cut" tooltip |
| Low confidence (if the engine reports it) | dashed underline `word.lowConfidence`; off by default (Settings → General) |
| Corrected | normal text with a 2 pt dot under the first letter (`word.correctionDot`); tooltip "Heard as: {original}" |
| Clip start | macOS: an inline badge before the clip's first word (§3.4 badge rules) and the gutter rule. Neutral unless the clip is selected; selected: an accent badge and an `accent.text` rule. Suggestions: a dashed badge and a dashed rule. Windows: The open clip's line band and 2-epx gutter rule; a suggested clip's rule is dashed. No inline badge |
| Clip end | macOS: a `]` bracket glyph after the last word, `line.strong`, or `accent.text` when selected (dashed for suggestions). Windows: The last covered line ends the band/rule; no `]` text marker |
| Rewrite passage (Voice Lab open) | macOS: an `accent.soft` fill and a 1 px `accent.text` outline, radius 4 Windows: Pending inline changes and per-line change bars (§6.3.5); no outlined passage box |
| AI words (accepted) | macOS: an "AI" chip at the start (§6.3) and a 1 px dashed `accent.text` underline. Description adds ", AI modified" Windows: AI tint plus the line's waveform glyph, without a chip or underline. While changes are pending, only the glyph remains outside the hunks. Selection and High Contrast keep native text colours |
| Outside the selected clip | macOS: hidden by default in kept and suggested clip scopes. **Show surrounding context**, beside Show cuts, restores the outside words in `text.secondary` (6.92:1 dark, 6.56:1 light), **no opacity**. Cut words there keep their outside-context treatment; timecodes stay `text.tertiary`; other clips stay neutral. Windows: `word.outside` (4.87:1 dark, 5.23:1 light on `bg.surface`), without folding, strikes, pauses or change markers; gutter timecodes use the outside brush. No opacity reduction |

Rewrite (§6.3) adds tracked changes to the transcript; §6.3.5 fixes their treatment and original review ordinals. Windows uses the same v2 grammar on its existing native paragraph architecture. The shell consumes the transcript callbacks before the complete Rewrite flow is accepted; native validation remains a separate gate.

Live transcript while recording (M2): partial words in `text.muted` italic; a "Jump to live ↓" pill appears when the user scrolls up.

### 4.2 Interaction

| Gesture | Result |
|---|---|
| Click a word | Caret and selection on that word. When paused, the playhead moves to the word's start so the frame updates |
| Drag / ⇧-click / ⇧← → | Extend the selection by whole words. macOS (v2): a selection across a fold holds the words and pauses the fold removed, so ⇧⌫ restores them, and a fold opens while the selection starts or ends in it (after a cut, or when an arrow key or Find Next lands there) |
| Select one word and type (Mac) | Replace its transcript and caption text in place. The first letter replaces the selection, even J, K or L. **Edit word** in the selection bar opens the same field with the current text selected. Return saves one edit; Esc cancels. Audio and word timing stay unchanged. |
| Double-click a word | **Correct** in place: an inline field sized to the word, text selected. Return saves, Esc cancels, Tab saves and opens the correction field on the next word. Correcting changes caption text only; the audio stays the same |
| Triple-click | Select the sentence |
| ⌫ / Delete on a selection | **Cut.** If the whole selection is already cut, **restore** it (toggle, like VoxConvo's tap to cut, tap again to restore) |
| ⇧⌫ / Shift+Backspace | Restore the selection |
| ⌥-click / Alt-click | Play from that word |
| Right-click | Context menu: Rewrite (⇧⌘R) · Type New Words… · Make Clip (⌥⌘K) · Cut · Restore · Correct Spelling… · Play from Here · Preview This Cut (P) · Copy Text. With a caret between words and Voice Lab on: Insert Words… (§6.3.6) |
| Drop a file on the window | The whole-window overlay (§7). With a project open, it is saved first, then the new video opens in its place |

On both platforms, an inline correction ends when focus leaves its field, on a click elsewhere, when the selection changes, and before any transport action. Save valid typed text on the word the field opened for; drop empty text, text containing a line break, or text beyond the project's correction limit, keeping the word unchanged. Esc cancels. Return and Tab with an unsavable draft keep the field open with its text, on both platforms. Return with valid text saves and closes; Tab with valid text saves and opens the next word's correction field, or closes at the last word. Play/Pause uses the playing state before saving: Space or Pause during playback saves and stays paused, including when the save refreshes the preview.

After every cut the edit summary updates (§3.5) and VoiceOver or Narrator announces "Cut 'um'". Undo groups by command: one Cut Fillers is one undo step.

- **Cut fillers** cuts every item for which the editing spec's `isFiller` is true (section 6.2): VoxConvo's `um+, uh+, erm+, hmm+` with one optional trailing `, . ! ?`, plus unlabeled speech up to 0.6 s; longer spans are kept and shown as `[unclear n.n s]`. The rule is not editable in 0.1.0 (per-language lists are deferred, editing spec section 12). The label carries the count (§3.5); disabled at N = 0.
- **Tighten pauses** cuts every detected pause in the current scope and keeps a breath next to each kept word. The breath is a named choice in Settings → General (`editing.pauseBreath`) that sets the editing spec's `pauseKeepSeconds`: **Tight** 0.05 s · **Natural** 0.15 s (default, the editing spec default) · **Relaxed** 0.30 s. New projects take it at import; changing it applies to every open project (one undo step each).
- **Restore cuts** restores the word and pause cuts in the current scope (the active clip, or the whole take) and keeps spelling corrections and clips.
- **Find** (⌘F / Ctrl+F) opens a find bar above the transcript; matches highlight, ⌘G / ⇧⌘G (F3 / Shift+F3) step, and **Cut all N** cuts every match.

### 4.3 Selection bar

When the user selects one or more whole words with the pointer or the keyboard and stops, a small bar appears next to the selection.

**Contents.**

| | macOS | Windows |
|---|---|---|
| Control | custom glass bar: an overlay in the `NSScrollView` document view's coordinates with `.glassEffect(.regular, in: .rect(cornerRadius: 10))`, 36 high | `CommandBarFlyout` on Acrylic, radius 10, 40 high |
| Items | **✦ Rewrite as ▾** ⇧⌘R · **✦ Ask Claude** · **Make Clip** ⌥⌘K · **Cut** ⌫ · **Cut Fillers** · **Tighten Pauses** · **Restore Cuts** ⇧⌫. Compact edit actions use named icons. | **✦ Ask Claude** · **Make clip** · **Cut** (Delete) · **Cut Fillers** · **Tighten Pauses** · **Restore Cuts** (Shift+Backspace) · **Rewrite…** (Ctrl+R) · **✦ Rewrite as**. Icon commands have named tooltips. |

On Mac, a single editable source word shows **Edit word** first, then **✦ Rewrite as ▾** when available. **More selection actions** holds Ask Claude, Make Clip and Cut. The three edit actions apply only to the selection; when there is nothing to edit, they stay visible and give the reason.

**✦ Rewrite as ▾** (user, 2026-11-05: "it should be immediately understandable all the places where the area of rewrite can happen") shows whenever the editor allows AI actions (`capabilities.ai`, the same gate as Find Clips), with Voice Lab on or off. It is the bar's only Rewrite verb. One click opens the "Rewrite as" strip (§6.3.1) right under the bar (above it when the bar is near the bottom), on `bg.elevated` with a `line.strong` edge, 460 wide: "Rewrite these words as", the hint "runs at once · voice it after: one priced click", the chips with the default first and marked "· your default", and "Type your own…", which opens an inline field whose Return rewrites the words with its text. A chip rewrites the selected words at once (§6.3). ⇧⌘R asks the default tone directly when no Rewrite is open on those words and the field is empty or a chip's text; otherwise it sends the field again. The strip hides with the bar, and Esc closes both. Restore is disabled when nothing in the selection is cut. When the selection already equals a clip, Make Clip's tooltip reads "Clip 2 already covers these words", and choosing it selects that clip (§6.2).

**Placement.**

- The bar sits 8 above the first selected line, starting at the selection's leading x − 4.
- It may cover the line above while it shows, but never the selected words.
- If the line above is under the toolbar or the window edge, the bar flips to 8 below the last selected line.
- On Windows, the flyout also prefers the side that covers only unclipped text when the line above is inside a clip and the line below is not.

**Behaviour.**

- The bar hides while the user drags or scrolls. It reappears 150 ms after mouse-up or after scrolling stops.
- Esc dismisses it.
- It does not appear during inline correction or while the find bar has focus.

**Keyboard.**

- **macOS:** Tab or ⌃F6 from the transcript moves focus into the bar, and Esc returns focus to the selection.
- **Windows:** Shift+F10 or the Menu key opens the flyout in Standard mode with focus on Make clip, and Esc returns to the words.
- All commands are also in the transcript context menu and in the Edit and Clip menus (macOS) or ⋯ (Windows). On macOS they are also VoiceOver custom actions on the selected range.

**Materials.** Under Reduce Transparency or Increase Contrast (macOS), and with Transparency effects off or a contrast theme (Windows), the bar is opaque `bg.elevated` with a 1 px `line.strong` edge (3.31:1 dark, 3.41:1 light on the transcript).

**Motion.** It appears with a crossfade of 150 ms or less and no scale or slide. Under Reduce Motion it appears without animating.

---

## 5. Viewer, transport and timeline

**Review playback.** Opening a change leaves the timeline's visibility and height alone. The timeline and transcript still follow the change’s scope, seek position, ghosts and underlines. The viewer reports what it is showing, not just which option is selected in Chat: for example, Provisional A, Preview B or Before. The controls for that single change live in its reply (§6.11).

### 5.1 Viewer

**macOS v2 transport.** With the timeline hidden, the viewer's hover/focus transport uses `TimelineReadout` in its compact SF Mono style: current / length, for example `0:12 / 0:43`. Edited shows the open scope's output playhead and duration; Source follows the timeline's take time and source duration. The timeline toolbar keeps its SMPTE readout. At narrow widths the speed yields before the time and axis switch.

**Stage.**

- Black (`stage`), radius 10. On macOS it is concentric with the column (`.rect(corners: .concentric)`, with 10 as the design value).
- It sits at the top of the right column with 16 padding. On macOS it starts at y 62.
- Content: the edited result of the current scope. A new cut shows on the next frame (architecture.md §5 and §6).
- **Frames:**
  - 16:9 and Original-landscape fill the column's inner width: 328×184 at 360, 288×162 at 320, and 355×200 on Windows at 388.
  - 9:16 and 1:1 are centred, at most 320 high and never wider than the inner width (180×320 for 9:16). A 9:16 or 1:1 frame is a centre crop of the source with no pillar bars, as in export.
  - On macOS the stage keeps these sizes while the column is at least the stage height plus 320 (every frame at 1280×800 and larger). That 320 holds everything below the stage: the viewer bar, the Frame row, their spacing and padding, the hairline and the Captions panel. In a shorter column only the stage height yields, keeping its aspect and centring, so the area below it keeps that budget.
  - While Rewrite is open and the column is shorter than 760, the stage drops to 220×124 (16:9; other frames fit inside a 124-high box). On Windows the time, the AI tag and the transport stack beside it. On macOS the viewer row stays under it.
- There is no transport pill and no overlay on the stage except the caption overlay and the compositor's AI MODIFIED chip. The one exception: with no video, the stage shows the §5.4.6 overlays (the message, the word rhythm, the audiogram and the status chip). None of them is interactive; Locate… stays in the transcript InfoBar. A preview that can't load or draw shows the preview-failed state over the player, with Reload Preview (§5.4.4 g).
- **Caption position.** The caption block on the stage is draggable and snaps to the centre line and the thirds. While dragging, safe-zone guides for the frame appear (9:16: bands over the top 12% and the bottom 22%, and the right-hand 12% where feeds stack their buttons; 1:1: the bottom 12%; 16:9: the bottom 10%). The export self-check (ADR-R49) warns when a caption card or the title reaches into one of the top or bottom bands (`CaptionSafeZones`); the right-hand column is a guide only.
- **VoxClip's own defaults clear the bands** (2026-11-08). Every bundled style at its default position, and the hook title at its default place, clear every band in every shape.
  - **Captions, one rule in every shape.** A style whose deepest page (the tallest page its layout makes from a long line, at its `maxLines`) reached into a shape's bottom band has that shape's `aspects` y (`portrait`, `square` or `landscape`). It is the lowest position, in thousandths, that ends the deepest page at or above the band's start minus 1%: 0.77 of the height in 9:16, 0.87 in 1:1 and 0.89 in 16:9. Styles that clear a band keep their position there, even when they are within the 1% (Sing-along's 9:16 page ends at 0.779). Only y changes; anchors, looks and an existing override's other fields stay. Measured with the renderer's layout:

    | Style | Shape | y (was) | Deepest page, top–bottom |
    |---|---|---|---|
    | Bold, Bold+ | 9:16 | 0.754 (0.80) | 0.7391–0.7690 |
    | Highlight | 9:16 | 0.746 (0.80) | 0.7229–0.7695 |
    | Pill | 9:16 | 0.725 (0.75) | 0.6800–0.7700 |
    | Typewriter | 9:16 | 0.727 (0.78) | 0.6844–0.7698 |
    | Editorial | 9:16 | 0.731 (0.76) | 0.6922–0.7698 |
    | Subtitle (bottom anchor) | 9:16 | 0.769 (0.90) | 0.7069–0.7690 |
    | Lower third (bottom anchor) | 9:16 | 0.769 (0.90) | 0.6947–0.7690 |
    | Minimal (bottom anchor) | 9:16 | 0.769 (0.86) | 0.7130–0.7690 |
    | Subtitle (bottom anchor) | 1:1 | 0.870 (0.90) | 0.7595–0.8698 |
    | Lower third (bottom anchor) | 1:1 | 0.870 (0.90) | 0.7379–0.8699 |
    | Subtitle (bottom anchor) | 16:9 | 0.889 (0.90) | 0.7790–0.8893 |
    | Lower third (bottom anchor) | 16:9 | 0.889 (0.90) | 0.7573–0.8893 |
    | Minimal (bottom anchor) | 16:9 | 0.889 (0.90) | 0.7898–0.8894 |
    | Pill | 16:9 | 0.809 (0.82) | 0.7292–0.8892 |
    | Sing-along | 16:9 | 0.820 (0.84) | 0.7513–0.8893 |
    | Typewriter | 16:9 | 0.814 (0.84) | 0.7380–0.8899 |

  - **A dragged position is the user's.** `captions.position` and `positionByAspect` win over the style's default, so a project that set one keeps it. A project without one moves with the default.
  - **The title in 9:16** (§6.8 Overlays). A top title's box starts at 13% of the height and grows downwards; a bottom title's box ends at or above 77%. Centre, and every 1:1 and 16:9 placement, are unchanged: the single line's edge stays 14% from the top or 24% from the bottom. Mac `EffectFrames.titleClearOfFeedBands` and Windows `EffectTitleLayout.ClearOfFeedBands` apply this rule.

**Viewer bar.**

- **macOS**, one row 34 high:
  - leading, the edited time in SF Mono 12: "0:22.3 / 2:10.1", with the total in `text.secondary`;
  - when the rate is not 1×, " · 1.5×" in `text.secondary`;
  - when the scope contains accepted AI speech, an **AI modified** tag before the time: 11 pt, 1 px `accent.text` outline, radius 4, `accent.text` text;
  - trailing: **Back 3 seconds** (28 pt, `gobackward.3`, tooltip "Back 3 Seconds (J)"), **Play/Pause** (34 pt round neutral button, Space), **Forward 3 seconds** (28 pt, `goforward.3`, tooltip "Forward 3 Seconds", no key; L is shuttle).
  - `gobackward.3` and `goforward.3` are custom symbols exported from the `gobackward` template and bundled with the app.
  - When the row doesn't fit (the AI modified tag, a rate and long times together), the AI modified tag and then the rate ("1.5×", 11 `text.secondary`) move to a caption line 6 above the row. The row keeps the time and the three buttons at their sizes. The time is never truncated or scaled, and the rate stays out of the accessibility tree as before.
- **Windows**, row 1 is 40 high:
  - leading: Back 3 seconds (32 subtle icon button, name "Back 3 seconds (J)"), Play (40 round, `ControlFillColorDefaultBrush` fill, 1 px `ControlStrokeColorDefaultBrush`, ink glyph), Forward 3 seconds (32, name "Forward 3 seconds");
  - trailing: the AI modified tag (12, 1 px `accent.text`, 16.34:1 light, 14.01:1 dark), then the time in Cascadia Mono 13.
- **Frame row:** 24 high on macOS, 32 on Windows. The label "Frame" (13 or 14 `text.secondary`) leads.
  - The control: macOS `Picker(.segmented)` with `.labelsHidden()`; Windows `CommunityToolkit.WinUI.Controls.Segmented`.
  - When the row doesn't fit, macOS first uses the small control size in the same 24-high row, then puts "Frame" on its own line, 6 above a small picker at the leading edge. Inline rows also start at the leading inner edge. At 1280 (column 320) it stacks; at 360 the small control fits in one row. No label is truncated or dropped.
  - The options, in this order: **9:16 · 1:1 · 16:9 · Original**. The selected label is semibold, as a cue that does not depend on colour. On Windows the selected segment has a white knob with a 1 px `line.strong` stroke.
  - The control reads and writes `export.aspect`, whose persisted values (`portrait`, `square`, `landscape`, `source`) and file suffixes (§8) do not change. Only the label "Source" becomes "Original".
  - Face-tracked reframe (M2) adds a "Follow face" toggle to this row.
- A hairline follows.

**Accessibility.**

- The stage's accessible name: "Video preview, clip 2", or "Video preview, full take". It adds ", contains AI-modified speech" when the scope does. With no video it also adds the media state: "Video preview, full take, video not found", "…, video can't be read", "…, audio only" or "…, demo project" (§5.4.6).
- The time is a live region, updated at most once a second for screen readers.

### 5.2 Timeline strip (72)

**Story clips (Mac).** A numbered transcript band marks each part in its Outline colour. On the edited timeline, a part seam is a 3 pt white line with ↶ (back) or ↷ (ahead) and the take time it jumps to, such as `↶ 8:04`; cuts within parts are coral seams (below). The overview shows each coloured part at its original position in the take. **Show cuts** puts the parts side by side in play order on their own take ranges, with cuts open inside each part. Captions, effects and a single continuous music bed follow the edit. For a cross-seam effect, say “Place it inside one part.” For a cross-seam translation, say “Translate inside one part.”

**Several recordings (Mac and Windows).** V1 and A1 use the recording colours. Label V1 at the part start, “0010 · 0:04”. At a 3 px cross-recording seam say “→ 0007 0:21”; a same-recording seam keeps its jump arrow and local time, or on Mac “↷ 0:29 · restart out” if a restart was left out. A1 shows a level-match badge such as “−1.8 dB”. The overview adds one row per recording, with locally positioned, coloured and numbered parts. Source keeps the recordings on the joined clock, with a hatched “Between recordings” region. Reject drops there with “Lands between recordings · move it onto a recording's words.” Titles and other connected items follow their words; music stays continuous.

Layout, left to right:

- the compact transport, only while the viewer is collapsed (§5.3);
- the **Edited | Source** toggle: native segmented, 24 high on macOS, 32 on Windows, Source selected by default;
- the track, which fills the rest.

There is no time readout and no "after cuts · source" label; the viewer bar owns the time and the toolbar owns the summary.

| Element | Spec |
|---|---|
| Track | 30 high, radius 6, `timeline.track`. In Source mode it covers the whole take (Full take scope) or the clip ± padding (clip scope). In Edited mode each closed cut collapses into a coral seam on Parts (V1) and Voice (A1): 2 pt (Windows 2 epx) of `cut.stroke` ending at the cut between 1 pt (1 epx) `timeline.seam` edges, so the coral never meets the waveform. Each part is a whole number of device pixels, at least one, placed in device space at any display scale, position or orientation (`TimelineGraphics.seamStrokes`) through one rule (`TimelineGraphics.devicePixel`): the whole signed device position, halves away from zero. One shared rule (`TimelineGraphics.seamMarks`) picks the seams both lanes draw, VoiceOver and Narrator read and a double-click restores: only those whose coral, snapped to device pixels as it is painted, is wholly in the lane at the width it is drawn and clipped to, so a cut at the lane's left edge hides nothing and one exactly at its right edge shows, each 5 pt (epx) after the last one drawn; a seam left out is counted on the one before it, which reads "Cut, 1.2 s removed, 2 more cuts close by" and restores only its own cut. On Windows V1's seams sit over the thumbnails, and while a scope change animates its seams wait for the final frame, drawn for the view it ends on; a trim or item press that stops the animation draws them at once for the view it stopped on. A seam reads "Cut, 1.2 s removed" to VoiceOver and Narrator, with a 24 pt (32 epx) target; a double-click within 12 pt on the Mac, or 16 epx on Windows, restores it, only on the open Parts or Voice row where the seam shows: a collapsed strip, the join row or a row scrolled out of view restores nothing. Source mode follows the same rule: a double-click restores the cut word or pause under the pointer only where its hatch is drawn on the open Parts or Voice row, so the blank lane before or after the take restores nothing. A change of recording keeps its 1 pt `timeline.seam` |
| Kept speech | `timeline.keptBackground`, with the measured RMS envelope mirrored about a 1 pt `timeline.tick` zero line on whole device pixel rows at any display scale, position or orientation (`TimelineGraphics.zeroLine`), so true silence is flat on it. With no envelope, one capsule per kept word (§5.4.10) and no zero line: never drawn sound |
| Cut word range | On Source, over Parts and Voice: 16% `cut.stroke` fill, plus a 45° hatch in full `cut.stroke`, a stripe about 2 px across every 6, anchored to the lane. Colour never marks removed material alone |
| Cut pause range | 10% `cut.stroke` fill, plus the same hatch with 2 px stripes every 9. Stripe spacing tells pause cuts from word cuts, not opacity |
| Uncut pause | the track shows through |
| Remaining fillers | a 2 px `word.filler` bar along the base, inside the track |
| Clip brackets | above the track: a 2 px line with 6 px end ticks and a badge at the start, in `line.strong` with the neutral badge (§3.4). The selected clip uses `accent.text` with the accent badge. A suggestion is dashed. Badges: 16 (macOS) or 18 (Windows), radius 4 |
| Word selection | a band in the platform selection colour with 1.5 px `accent.text` edges. Over the tracks a selected range or set of words has a light `tint.wash` and bracket ends: a 1.5 pt `accent.text` edge with a 6 pt tick inward at the top and the bottom |
| Rewrite passage | an `accent.soft` band with a 1 px `accent.text` outline |
| Playhead | a needle: a `timeline.playhead` (ink) line, 1 pt on the Mac and 2 epx on Windows, with a 10.5 × 10.6 head in the ruler. Ink, so it never reads as a coral seam. Edited playback jumps over cuts. In a story clip it stays in the part playing: at the output's end it is the last part's end on Show cuts too, wherever that part lies in the take, and on macOS an edit keeps it on its take time in its part (where the edit cut that time, where the part plays next; at the output's start or end, there) |
| Clip scope | macOS: hide outside media by default in Source and show only the active clip in the overview. The shared **Show surrounding context** toggle restores the whole-take overview and outside Source media; Edited remains the existing clip output. Full Take stays full. Reset context off when entering a different kept or suggested clip; reselecting the same scope or trimming it keeps the current choice. The toggle is independent of Show cuts and changes no project, Undo, source timing, playback plan or export scope. Windows retains its clip zoom and outside dimming with `timeline.scopeDim` until the preference is ported |
| Trim handles (clip scope) | 7×36 in `accent.text` at the clip edges, with invisible 24-wide hit regions. Dragging snaps to word boundaries and applies `updateClip` (one undo step, "Trim clip") |
| Interaction | Windows: click or drag anywhere on the 30 px track to scrub exactly; ⇧-drag snaps to word starts, and Snap governs selection only. Ctrl+drag on the tracks selects words with Snap on, or with Snap off (or Alt held) keeps an exact, frame-rounded range (below); the ruler only scrubs, and Ctrl+N does nothing while a Ctrl+drag is held. macOS: click to place the playhead exactly and drag the ruler to scrub (it selects nothing); a drag on the track selects words, or with Snapping off (or ⌥ or N held) keeps an exact, frame-rounded range (below). Both: from 100 pt/s (epx/s on Windows) A1 ticks each word's start (from the top) and end (from the bottom) in `timeline.tick`, so a word drag shows what it grabs. The ruler adds 0.5 s, 0.1 s and then frame ticks, 3 pt tall, once they are 6 pt apart. The hover tooltip names the word under the pointer ("cadence · 0:12.4"). Double-clicking a cut region restores it |
| Exact range | macOS: a drag with Snapping off, or ⌥ or N held; Windows: a Ctrl+drag with Snap off, or Alt held. It keeps the range on the take's frame grid, in the recording's own seconds and inside the recording it began in; in a story clip it stays in the part it began in, and an In or Out at that part's start or end stays on it even off the frame grid. The band, the ruler's 3 pt bar and the wash draw the range itself; the toolbar reads "0.43 s · 12:04.10–12:04.53" (length in `text.primary`, In and Out in the recording's time in `text.tertiary`). Words wholly inside stay selected underneath, so the transcript highlight matches. A range, a word selection and an item selection replace each other. ⇧-click extends the range or words to the pointer when the button comes up: by frame with Snapping off (Windows: or Alt or N held), by word with it on. Once the pointer moves 3 pt it is the ⇧-drag as before: snapped words on macOS, the word-start scrub on Windows. With timeline focus I and O set the range's In and Out at the playhead (without a range the other edge is the scope's start or end; in a story, of the part the playhead shows, which at a seam is the part that plays next). Esc clears it. Selection changes add no undo step. On Windows the readout shows from 1,100 epx, like the source clock |
| Range actions | macOS: the edit bar after Cut selection. Windows: the edit bar in the item bar's row, shown whenever no item is selected, after **Cut selection**: **Play range** (stops at Out), **✦ Ask Claude** (a range of at least 0.1 s, §6.8), **Add title** (over the range), **Trim item to range** (the title, picture, sound or song the range overlaps most; both edges in one "Trim to range" step, as ⌥[ and ⌥] trim to the playhead), **Make clip** (help "Clip edges follow words": each edge snaps to the nearest word start or end; undo "Make clip"). They act on the exact range, else on the selected words. Each is always shown and disabled with its reason, and drops to its icon when the bar is narrow; a shallow timeline lists them in its **Edit** menu. While a range is set **Cut selection** reads **Cut range**, disabled with "Exact cuts are coming. Turn Snapping on to cut words." With nothing selected the bar reads "Drag across the waveform to select words. Turn Snapping off for an exact range." (Windows: "Ctrl+drag across the waveform to select words. Turn Snapping off for an exact range."). Windows has no title editor yet: Add title places "Title", which the item bar times |

**Lanes and joins (Mac and Windows, issue #136).** The timeline shows Words (CC), Parts (V1) and Voice (A1) at full height by default. The other lanes collapse to 10 pt (epx) slivers with their id, and so does an empty Words row; a sliver keeps its items, accessibility and header button but not its hint. On the Mac an item in a sliver is drawn in it and takes no click, drag or cursor: it is edited after All tracks or once selecting it opens its lane, and VoiceOver's first step on it does that. A lane holding a selected item or a proposal stays open. **All tracks**, a checkbox in the header column beside the ruler ("All" when the headers are narrow), brings every lane back. It is remembered per project in local settings (`ui.timeline.allTracks.<project id>`), never in the project file, and adds no undo step.

A story clip adds a **Joins** row (JN) below Voice. Only parts the edit keeps join, and only to the kept part before them: a part cut entirely leaves a plain splice, with no join. Each join in view is one control centred on its picture edit, at least 24 pt on the Mac and 32 epx on Windows, with its silhouette, its type and length in tabular digits and its incoming part: "J · 0.4 s → Part 2", "Dissolve · 0.5 s → Part 3", "Dip to black · 0.6 s, J · 0.2 s → Part 2", or "Cut → Part 2". Each shows the longest of its texts that fits the lane: in a narrow lane "J · 0.4 s", then just "J" ("L", the transition's name, or "Cut"); when none fits, its shortest, bounded by the lane, so nothing overflows. Controls never overlap: one that would takes its next shorter text that fits, or else the next line of the row, which grows a line at a time. VoiceOver and Narrator read "J-cut, voice leads by 0.4 s into Part 2", "L-cut, voice trails by 0.3 s into Part 3", "Dissolve, 0.5 s into Part 4" or "Cut into Part 2". Selecting it opens the inline join row (editing.md). A control belongs to its join: panning never moves one join's control, or its focus, to another; focus on a control whose join leaves the view returns to the timeline. Opening a collapsed item from VoiceOver plans the joins its reveal brings into view before it scrolls, so the item stays in view; the lead-in before the item is a second, or a quarter of the view when the view spans under four seconds. A join control that a reflow moves out of the tracks hands focus to the timeline, as one that leaves the view does. On Voice a J or L join draws a stepped edge: the picture edge from the top to the middle, then across to the voice edge, which sits the audio offset earlier (J) or later (L), down to the bottom. On Parts a transition draws its silhouette over its duration, centred on the edit: crossing ramps for a dissolve, a V for a dip, a slide for push or whip, always under the part titles ("3 · 0:30"). Steps and ramps are 1.5 pt `accent.text` with a halo in `bg.window`, as are the playhead needle and the range brackets, so each stays 3:1 over the waveform and the wash; hatch stripes have a `bg.window` halo too, and a Windows contrast theme hides the ghosted waveform under the hatch. Range brackets sit at the range's true ends: an end out of view draws none, and a bracket's stroke sits inside its end by at most half the range, so a narrow range never crosses its own brackets. A redraw of an unchanged story reuses its joins and their ink, reading and measuring only the joins near the view; with no waveform, capsules are built only for the words in view. The words, numbers and order of the join and seam text come from whole templates, with seconds in the user's number format ("0,4 s" with a decimal comma). Nothing in the timeline animates beyond what it did before. The shared vectors in `shared/fixtures/timeline-graphics` fix the lanes, join geometry and text, seams, hatch spans and hit targets for both apps.

**Direct editing on Mac.** From top to bottom: CC Captions (follow the words), T1 Titles & effects, B1 B-roll & pictures, FX Zoom, looks & speed, V1 Video (filmstrip and story parts), A1 Voice (waveform and cuts), the join row in a story, S1 Sounds, and M1 Music. Overlapping connected items stack within their lane. Empty lanes at full height keep their label and a hint. Large track height gives the audio lanes more room.

- Click an item to select it; ⇧-click, ⌘-click, or drag a marquee from empty lane space to select several. Item selection replaces word selection. The inline item bar shows exact Start and Length, with Split, Duplicate, Delete and the item's editor. Double-click also opens that editor.
- Drag the body to move; hold ⌥ at mouse-down to drag a copy. Drag either edge to trim. A resize cursor marks the edge and a live readout shows the change. On V1 drag a story part's edge to trim it by word, or drag the numbered band onto another part to reorder. Release to commit one named undo step; Esc cancels, and a drag under 3 pt does not edit.
- Drag a selected picture item's corner dots to change its fades. Drag the B-roll ⇔ grip or ⌥⌘-drag its body to slip the recording without moving its anchor. Set Fade in, Fade out, or Recording from precisely in the item bar.
- In Sounds (S1) and Music (M1), drag the corner dots to fade in or out, or drag the yellow volume line vertically. Overlapping sounds and music segments crossfade. ⌥-click the line to add a keyframe at the pointer; drag a keyframe to move it or change its level. To dip a range, drag across the lower half of a selected item, then pull the line down inside the range. The dip adds four keyframes.
- With one sound or music item selected, Tab and Shift+Tab cycle through its volume keyframes. Click a point to focus it directly. `,` and `.` move it one frame earlier or later; ⌃= and ⌃− raise or lower it by 1 dB. Without a focused point, these keys keep their item-level behavior. VoiceOver offers the move and level actions on each point.
- Esc during a speech range or overview drag restores the previous word selection, exact range, and playhead without an undo step. When no drag is active, Esc leaves keyframe focus before it clears the selected item.
- Drag the ⇔ grip or ⌥⌘-drag the body to slip the sound or song without moving its anchor. On music, turn on **Loop** to trim the right edge past the end of the song; ∞ marks each wrap. An ✕ band marks where overlapping segments crossfade. The lighter contour follows the staged bed's dips under speech, using kept words until the bed is ready.
- Type Fade in/out, Volume, Sound from or Song from in the item bar; on music it also offers **Dips under voice** (−24 to 0 dB, default −12; 0 turns it off), **Loop**, and **Music…**. **Add keyframe** uses the playhead. A disabled field shows why. The Music panel controls track volume; a segment's line shows that level plus its own offset. Return or leaving a field applies the edit; Esc reverts a field or cancels a drag without an Undo step.
- The yellow guide snaps to words, the playhead and item edges within 8 pt. Press N or click Snapping to toggle it; hold ⌥ or N during a drag to suspend it. Bleeps and mutes always follow whole words. Refusals appear inline; they do not change the project or its undo history.
- An item whose words are all cut stays at the seam as a hollow marker. Select it and choose **Restore Words** to bring back its words and the item without moving its anchor.
- Use ⌘=, ⌘−, the zoom slider, or pinch to zoom. **Fit** (⇧Z) shows the entire open clip or full take.
- **Pan and zoom (Mac Motion job).** The FX header's + or a double-click on a "Pan & Zoom" block opens the Motion job in the right panel, titled "Pan and zoom". **Cue** picks "New motion cue" or a saved cue; Source start and end are source seconds inside the open clip. **Keyframe** lists "1 · start", the middle keyframes by their time ("2 · 50%"), and "N · end". Each keyframe has **Time in cue** (when it happens; fixed for the first and last), **Zoom** (100–135%), **Horizontal** and **Vertical** (what stays in view when zoomed in). A new cue starts at the playhead or the selection, 1.00 → 1.15 → 1.00. The note reads "Raise Zoom, then Horizontal and Vertical choose what stays in view. Apply, then play the cue to see it." Choosing a keyframe, opening a saved cue and Apply move the paused viewer to that keyframe's moment, a frame inside the cue, so the applied zoom shows without playing. A moment in a cut shows the nearest kept frame inside the cue; a cue with no kept video leaves the viewer where it is. Pan and zoom is part of the video, so the preview shows it under Reduce Motion too. Edits change the project only on **Add cue** / **Apply** (⌘↩), one Undo step; when there is nothing to apply the footer reads "No unapplied changes.". Undo, Redo, timeline edits of the block, and Agent Chat or Make it undo update the open draft and keep its unapplied edits, value by value ("The saved cue changed. Your unapplied edits are kept."); when the saved keyframes' count or times change (a Split, or Undo of an added or removed keyframe), they replace the draft's keyframes ("The saved cue's keyframes changed. Your keyframe edits were replaced."); a removed cue resets the panel to a new cue with "This cue was removed. Undo restores it." (after an Undo: "Redo restores it."), and **Delete cue** says "Motion cue deleted. Undo restores it."; the Undo or Redo that brings the cue back reopens it in the panel unless the new cue was edited or another cue chosen. Spec: [context-demo.md](spec/context-demo.md#motion).

**Direct editing on Windows.** The same eight lanes keep their order, CC, T1, B1, FX, V1, A1, S1 and M1, collapsed until All tracks as above. Overlapping items stack in their own lane. The inline item bar replaces word selection; Ctrl/Shift+click and a marquee from empty connected-lane space select several. Double-click an effect to Adjust or music to open Music. Ctrl+Shift+drag in empty FX time still marks a range for ✦ Ask Claude. Ctrl+drag on speech selects words, or with Snap off keeps an exact range (§5.2); with no item selected the row below the lanes is the edit bar with the range actions.

- Drag a body to move, an edge to trim, a story band to reorder, or hold Alt at pointer-down to drag a copy. The yellow snap guide reaches 8 epx; N toggles snapping, and holding Alt or N suspends it during a drag. Bleeps and mutes stay on whole words. Escape cancels a drag without an undo step, then clears item selection. A completed edit uses Core's named undo step, including **Trim clip** and **Trim part 2**.
- Drag an audio or picture item's corner dot to fade. S1 and M1 show waveforms and a draggable volume line: Alt+click adds a keyframe, dragging a point moves it, and Delete removes the focused point. Drag the lower half of a selected sound or music item to mark a range, then drag its volume line down to add a four-point dip. Slip an item with its ⇔ grip or Alt+Ctrl+drag; extend music by dragging its trailing edge with **Loop** on. M1 shows segment overlaps and the ducking contour. **Dips under voice** sets its depth from −24 to 0 dB.
- With timeline focus, Enter selects the top item under the playhead; Tab/Shift+Tab cycle items. `,`/`.` nudge by a frame, Shift by a word; with no item selected they step the playhead one frame, Shift to the previous or next word edge. I and O set the exact range's In and Out at the playhead, and Esc clears it. Ctrl+Shift+`[`/`]` trims to the playhead. B splits; Ctrl+Shift+B splits all, including speech. Ctrl+D duplicates; Delete/Backspace deletes. Ctrl+Shift+=/− adjusts audio by 1 dB. The item bar adds a keyframe and accepts exact values; Enter or leaving a field commits, and Esc reverts it. Ctrl+=/− zooms the timeline here (transcript text elsewhere), and Shift+Z fits the current scope. Ctrl+B still opens Explorer and Ctrl+N still opens a new window.
- Narrator reads a selectable item and Slider peers for its edges. Each adjustable peer steps by one word; item help says “Split: B. Duplicate: Ctrl+D. Delete: Delete. Trim to playhead: Ctrl+Shift+[ or ].” Read-only items and refused actions show their reason inline.

**Audio item bar on both platforms.** A selected volume point has a labelled **Keyframe** group with **Time** (seconds from the start of the item) and **Level** (dB). The source-offset field stays visible. **Dip volume** sits beside **Add keyframe**. Opening it replaces the other actions with Start, End and Depth (initially −12 dB), followed by Apply and Cancel. Edits to those three fields stay in the form until Apply; Esc, Cancel, switching items or moving focus out of the form discards them. On Mac, ⌥Return from the timeline focuses the keyframe time, or the item volume if no keyframe is selected.

**Accessibility.**

- The strip is one slider (macOS: `Canvas` with `.accessibilityRepresentation { Slider }`; Windows: a `RangeValue` automation peer). Its name is "Playhead", and its value reads like "22 seconds of 2 minutes 10 after cuts, 8 cuts". ← and → step by one word, ⇧← and ⇧→ by one sentence, Home and End go to the ends.
- Escape during a mouse trim cancels its preview without an edit or undo step. The trim handles are separate adjustable elements, "Clip 2 start" and "Clip 2 end", that step by one word.
- Edited | Source is a two-option picker named "Timeline time".

**Story clips (Windows).** Numbered transcript bands and timeline bands use the Outline colours. On the edited axis, part seams are 3 epx lines labelled with ↶ (back) or ↷ (ahead) and the destination take time. Cuts inside a part are a 2 epx coral seam ending at the cut, between 1 epx edges. The overview marks each part in its original take position. **Show cuts** opens the cuts within each part and puts the parts side by side in play order. An effect that crosses a seam says “Place it inside one part.” A translation that crosses a seam says “Translate inside one part.”

### 5.3 Compact transport (viewer collapsed)

At the strip's leading edge:

- a round Play: 28 pt (macOS) or 32 epx (Windows), neutral;
- the edited time in SF Mono 12 or Cascadia Mono 13, with the total in `text.secondary`;
- then Edited | Source.

Space, J, K and L work as always. The track takes the remaining width.

### 5.4 Media stand-ins

When VoxClip has no frame to show, it shows **the project's own words in the project's own caption style**. This stand-in is the **caption card**. It is used wherever media stands in: Home tiles, sidebar thumbnails, the caption header chip and gallery (§6.1) and the stage (§5.1).

**Mockups.** The maintainer keeps the placeholder mockups outside the repository, each a PNG rendered by a script kept beside it: `before-after.png`, `windows-home-light.png`, `windows-home-dark.png`, `mac-home-light.png`, `mac-home-dark.png`, `windows-editor-light.png`, `windows-editor-light-frames.png`, `mac-editor-dark.png`, `mac-editor-dark-frames.png`, `surfaces-light.png` and `surfaces-dark.png`. Where a mockup and this section disagree, this section wins.

#### 5.4.1 Principle

**Precedence.** Each surface uses the first source that is available:

1. **A real frame.** This is the first kept frame of the scope (§3.4), cached. It always wins: there is no stand-in while transcribing if a frame exists, and none for a video whose first frame is black (§5.4.7).
2. **The caption card.** It needs only the project file and the bundled caption resources, so it works on any computer and after the cache is cleared.
3. **Stage black** with a status chip, when there are no words either (never transcribed, or every word of the scope cut).

Each Core decides this precedence once, with `MediaStandIn.resolve` (Windows: `Resolve`). It takes the scope's `MediaStatus` (the states of §5.4.4), whether a frame is ready, the card, and whether the first 300 ms hold of §5.4.5 is still running. Views draw the result, overlay the status's chip and copy, and never decide precedence themselves. A card without words draws only the style's backdrop, as while transcribing with no frame yet. The shared cases are the `standIns` of `shared/fixtures/captions/cards.json`.

The card replaces every earlier stand-in, and the apps remove them: the shell's file-type icon and the `SymbolIcon Video` fallback on Windows Home, "Your video will appear here." and the DEBUG person-icon "Synthetic preview" frame on the macOS stage, and "Preview unavailable. Your video and edits are still here." on the Windows stage.

#### 5.4.2 The card's words

The words are the **opening caption page of the scope**. They come from the scope's export captions, the caption copy over the edit plan (editing spec §7.6), so cut words and cut pauses are left out and corrections apply.

- **Scope.** Home tiles and the Full take row use the edited take; a clip row uses the clip's own first kept words. The header chip follows the selected row's scope: the edited take or the selected clip. The stage and the gallery never draw the opening card. They draw the caption at the playhead over the card backdrop (§5.4.4, §6.1).
- **Style.** The project's caption style with `captions.overrides`, resolved at the project's export frame (`export.aspect`), so case, punctuation and words per page are what export would draw. An override patch the style rejects is ignored (captions spec §2.4). With captions off, the card uses `captions.defaultStyleId`, or Highlight (`vox-highlight`) when that is off too.
- **Text.** Each word is normalised as the caption renderer normalises it (captions spec §3.1). Characters that no bundled font covers are dropped (captions spec §4.4), and a word left with nothing is skipped.
- **Pages.** Words are paged as captions spec §6.1 pages them, with `layout.maxWords` capped at **4**. The fit waits until the card is drawn (§5.4.3). One-word styles (Bold, Highlight, Bold+, One word) give one word.
- **Weak words** are fillers (the editing filler rule, editing spec §4.11) and the stopwords of the transcript language (`shared/caption-styles/stopwords.json`). A language with no stopword list has no weak words, so its card is its first page as it is.
- **Skipping.**
  - Skip leading fillers, unless every word is one.
  - Use the first page that has a word that is not weak, or the first page when none has.
  - Trim trailing weak words, keeping at least one word.
- **Key word.** The first word with a digit, otherwise the first word that is not weak, otherwise the first word. It gets the style's active-word or emphasis treatment:
  - Karaoke fills up to and including it;
  - Pop and Two-tone colour it;
  - Box highlight boxes it;
  - Editorial uses its gold;
  - Neon dims the words after it.
- **The drawn moment.** A card is one caption frame at a fixed moment, as a gallery tile is (captions spec §15.3). Word *i* runs from 0.4·*i* to 0.4·*i* + 0.35 s, and only the key word carries emphasis.
  - The frame is taken 0.35 × 0.98 s into the key word *k*, at 0.4·*k* + 0.343 s, as a gallery tile's is. A page shows only until its last word ends plus the style's `holdGapSec`, and Bold and Highlight hold nothing, so a frame at the word's end would be empty.
  - Styles that reveal by word or by character (Typewriter, Bounce) are drawn in their last word instead, so every word on the card shows: at its end while the style holds the page after it, otherwise 0.343 s into it.
  - A card never animates.
- **No words.** There is no card when `transcript == null`, when every word of the scope is cut, or when no word survives the rules above (states c and d in §5.4.4).
- **Words hidden.** Settings → General → **"Show transcript words on placeholders"** (`general.showPlaceholderWords`) is **on** by default. When it is off, the card sets the **project title** instead of transcript words, with the same style, skipping and key rules and with no timing breaks. The title already shows under the tile, so nothing new is exposed when sharing a screen. The switch changes only the text: a project with no card still has none, and an untitled project has none.

Each Core implements these rules once, as `CaptionCardText` (VoxClipCore and VoxClip.Core). Both test suites check them against `shared/fixtures/captions/cards.json`, which `tools/captions/gen_cards.py` generates. The generator and both suites also lay out every card and its fit drops, and fail unless the drawn moment shows the key word as the active word, or every word of a reveal style.

#### 5.4.3 Typesetting and backdrop

**Renderer.**

- Cards are always drawn into a bitmap by the **export caption renderer**: CoreText on macOS (`CaptionHandoff`), Skia and HarfBuzz on Windows (`SkiaCaptionRasterizer`).
- They are never drawn as UI text, so bundled fonts still appear only in rendered media (§16).
- Cards are decorative images with no accessible name. The surfaces carry the names (§5.4.9).

**Backdrop.**

- The default backdrop is **stage black** (`stage`, #000000).
- If the style's `preview.background` is dark (relative luminance below 0.10), the backdrop is that colour as a radial (a 78%×92% ellipse) vignetted to stage black: Bold and Highlight `#3A3C45`, Neon `#16171D`, VHS `#21232B`.
- If the style's look is a near-black plate with no preview background (Subtitle, Lower third, Typewriter), the backdrop is `#3A3C45`, vignetted the same way. Otherwise the plate would vanish on black.
- A light preview background is not used (Bold+ `#C9CBD0` would read as a spotlight). Its white text is legible on black.
- Strokes and shadows whose colour is near black (luminance below 0.012) are **not drawn** on a stage-black backdrop. They would only paint black on black, and any mismatch in black level shows as a lumpy plate.
- A 1 px white 10% inner rim separates the card from dark pages. It is decorative.

**Fit.**

| Surface | Size (Windows / macOS) | Text box | Size range | Lines, at most | Plates |
|---|---|---|---|---|---|
| Home tile | 226×127 / 225×126 | centred 176×71 (macOS 175×70) | 24 → 13 px | 2 | yes |
| Header chip | 64×36 | 58×24 | 8 → 5 px | 1 | yes |
| Gallery tile | 173×78 / 160×72 | inset 9, 12 | 13 px × sizeSh / 0.062, at least 9 (macOS: 12 px base) | 2 | yes |
| Full take, Recent | 32×18 / 36×20 | inset 2, centred | 10 (macOS 11) → 4 px | 2 | **no** |
| Clip row | 27×48 / 26×46 | full width minus 4, 15 high, centred on the style's 9:16 caption y, clamped to 0.60–0.78 | 9 → 4 px | 2 | **no** |
| Stage | the stage | the style's position and real size (sizeSh × short edge, with overrides), as export | n/a | the style's | yes |

- **Lines.** A card never takes more lines than the style's `layout.maxLines`, so a one-line style stays one line on every surface.
- **Fitting.** Use the largest size that fits within the line limit. If nothing fits at the smallest size, drop the last word together with any weak words before it, keeping one word. Never use an ellipsis.
- **Sidebar sizes are a downscaled card**, not a bar mark. At 1x they read as the texture of a title card in the project's colours, as a downscaled frame would. The title beside them carries the meaning.
- **No plates at sidebar sizes.** At 18 px high, a boxed word reads as a tag control. The boxed key word takes the box colour as its text colour if its WCAG 2.x contrast against the card backdrop colour (stage black, or the dark preview or plate colour at the centre of its vignette, §5.4.3 Backdrop) is at least 4.5:1; otherwise mix the box colour once 45% toward white in sRGB (`c′ = c + (255 − c) × 0.45` per channel, rounded half-up), so Paper `#F3F0E7` stays unchanged and Box highlight `#7C3AED` becomes `#B793F5`. The box colour's alpha is ignored: the key word is drawn opaque, because translucent text at this size is unreadable. Pill text becomes white.

#### 5.4.4 States

States, per surface. Copy is exact.

| State | Home tile | Sidebar 32×18 / 36×20 | Clip row 27×48 / 26×46 | Stage | Caption previews |
|---|---|---|---|---|---|
| **a · normal** | the first kept frame, with the duration chip (§7) | frame | frame | video | the frame band dimmed 35% (unchanged) |
| **b · loading** | the loading ladder (§5.4.5) | the ladder | the ladder | the caption at the playhead over black at once; a 20 px ring after 500 ms | stage black until the band exists |
| **c · video missing** | card and the **missing chip**; meta "⚠ Video not found." **Locate…** | card; second line "⚠ Video not found" | card (in the editor the InfoBar carries the state; rows don't repeat it) | the caption at its real place over black, still draggable; centred glyph, **"Video not found"** and the file name in mono; transport disabled | samples over the card backdrop, not dimmed |
| **c · never transcribed** | stage black and the missing chip | stage black | n/a (no clips without words) | the glyph, "Video not found" and the file name only | as c |
| **d · transcribing** | frame, the **"Transcribing · 42%"** chip and a 2 px progress line; meta "Transcribing on this {Mac/PC}" **Cancel** | frame and the 2 px line; meta "Transcribing · 42%" **Cancel** | none (clips need words) | the video plays, with no captions | the frame band; each style's own `preview.text` (captions spec §15.3) |
| **d · no frame yet** | the style's backdrop, three dots (no accent: white 100%, 55% and 28%), the chip and the line | three dots | n/a | caption-free black, with the ring rule of b | as b |
| **e · demo** | card and the **"Demo"** chip | card | card | the **"Demo · no video"** chip; the take's word rhythm (§5.4.6); captions at their real place on the synthetic clock | samples on the card backdrop |
| **f · audio only** (`video == null`) | card and the **"Audio only"** chip | card | card | the **"Audio only"** chip; the live audiogram (§5.4.6); captions | samples on the card backdrop |
| **f · corrupt file** | card and the **warning chip**; meta "⚠ Can't read video." **Locate…** | card; meta "⚠ Can't read video" | card | warning glyph, **"Can't read this video"** and the file name; transport disabled | as c |
| **f · black first frame** | the next usable frame (§5.4.7), with no chip | frame | frame | the real (black) video: black is content | the frame band |
| **g · preview failed** (the video is there and readable, but its preview can't load or draw) | unchanged | unchanged | unchanged | over the player, the §5.4.6 message cluster on a media plate, its line naming what failed (§13 "Stage, preview failed"), and **Reload Preview** | unchanged |

**Notes.**

- **Preview failed (g)** is never a silent black box.
  - **When.** The preview fails to load, its item fails, or its frame compositor fails a frame or leaves an overlay out. The compositor reports the first failure of each loaded preview with a fixed, app-authored tag: `caption-layout`, `caption-raster`, `resources`, `title`, `disclosure`, `source-frame`, `lipsync-frame`, `demo-frame` or `frame-buffer`. The editor logs `preview: compositor reason=<tag>`, with no user text or path, and shows the tag's line. Exports never report this way, and they keep failing loudly.
  - **Degrade, don't blank.** In preview only, a caption or title that can't be drawn is left out of the frame, so the picture still plays and the line says so. A required AI voice disclosure is never left out: its frames still fail, and the line says the preview stopped.
  - **The plate.** It sits centred at 36% of the stage height, inset 12 from each side. It holds a 13 px `exclamationmark.triangle` in `chip.warningGlyph` and the line, 13/17 semibold `overlay.foreground` in at most 3 lines. Under them, 6 below, sits **Reload Preview**, a small button that loads the preview again; a load that works clears the state. The plate is `chip.mediaBackground` with a 1 px `chip.mediaStroke`, radius 6, padded 12 by 8, and switches to the opaque tokens as chips do (§5.4.8).
  - **A layer that shows nothing.** When the player's item is ready but the stage's video layer has shown no frame for 4 s while on screen, the layer is re-attached to the player once per item and the app log records `preview: display stalled, layer reattached`. Nothing is shown for it; a stage that stays black with neither that line nor a `compositor reason=` line is a display fault to report.
  - **Accessibility.** VoiceOver reads the line and the button inside the stage. The editor announces the line once when a compositor failure sets it. The stage keeps its one live region, the time.
  - **Where the line shows.** While the stage shows this state, the transcript's notice doesn't repeat the line. With a stand-in (c, e, f) the transcript keeps carrying it.
  - **Windows** (2026-11-07). The same tags, lines and log lines (`PreviewFailureReason`, `PreviewStageState`). The plate is a `Border` named "PreviewError" with the line and **Reload Preview** in the stage, so Narrator reaches both there (the real-window check is owed). A load or frame decode failure the compositor marks shows this state; any other load failure keeps corrupt (f). The display watch checks the image once a second and re-attaches it once per item after 4 s with no frame. Windows reserves `caption-raster` and `lipsync-frame` but produces neither: it rasterises captions with their layout, and renders no lip-synced segment.
- **Home (e)** appears only for a project that carries a demo or sample marker. The DEBUG fixtures never enter Recent, so (e) on Home ships only with a sample project.
- **Locate…** sits in the meta line on Home and in the transcript InfoBar in the editor (§13 "Media missing"). It is never on the stage.
- **Export** is disabled in the missing (c), corrupt (f) and demo (e) states, with its reason as the tooltip and the accessible description:
  - c and corrupt f: "Locate the video to export.";
  - e: "Demo projects have no video to export."

#### 5.4.5 Loading ladder

This ladder applies to every frame-backed surface.

1. **0–300 ms: hold.** Stage black and the rim, nothing else. A frame that arrives now cuts in with no fade, so cached frames never flash.
2. **After 300 ms, if the project file is still unread** (Home only): one neutral sheen sweeps the tile. It is a white 7.5% band at 105° and 40% of the width, sweeping in 2.4 s ease-in-out with a 0.6 s rest. The meta reads "Loading…". The sheen stops when the tile scrolls off or the data arrives.
3. **After 300 ms, words ready, frame pending:** the card, with no chip.
4. **Frame decoded:** a 150 ms crossfade over the card (`motion.standard`, ease-out).

A Home tile or Recent row whose project is read again (a save seen by its file watch, a refresh) keeps its frame until the new one is decoded, so it never drops back to the card in between. The frame goes when the project has no video, its media is missing or unreadable, or the new frame is black.

Home's metadata cache (§7) keeps, for each project, the card inputs or both cards (the transcript card and the title card), whether it has video and whether it is missing. It records the `general.showPlaceholderWords` value and the resolved style id the cards were made with, and re-derives them when either changes, for example when `captions.defaultStyleId` changes while captions are off. Step 2 therefore happens only the first time Home sees a project. Rendered cards stay in memory only, in an LRU capped at 8 MB and keyed by project path, modification date, scope, style id, overrides hash, pixel size and the switch. They are never written to disk.

**Stage.** The caption at the playhead is drawn at once, at its real position. A 20 px ring (a white 20% track and a white 80% arc) appears only after 500 ms. When the video arrives it fades in under the caption, and the caption does not move.

#### 5.4.6 Stage overlays with no video

These overlays are the one exception to §5.1's rule of no overlay on the stage. They are non-interactive: **there is no button on the stage**. Locate… lives only in the transcript InfoBar, so there is one tab stop and one name. The one exception is state g (§5.4.4): **Reload Preview** acts on the preview itself, so it sits on the stage, in the message cluster.

**Message cluster** (states c and corrupt f):

- centred at 36% of the stage height (9:16: 38%);
- a 20 px glyph in `status.warning` dark, `#E3B25C`;
- line 1 in 14/20 semibold (Windows) or 13/17 semibold (macOS), `overlay.foreground`;
- line 2, the file name, in Cascadia Mono 12 or SF Mono 11, white 66%.

**Word rhythm** (state e):

- one capsule per kept word, its width set by the spoken duration and its height 6 px;
- centred at 42% of the height over a 6 s span (9:16: 5 s) around a fixed centre playhead (1 px, white 55%, 30 high);
- played words white 62%, the word at the playhead white 100% at 12 px, upcoming words white 26%;
- no accent and no glow.

**Audiogram** (state f, audio only):

- the cached 10 ms envelope (architecture.md §8.2);
- 2 px bars on a 3.5 px pitch over 14 s (9:16: 9 s) around a fixed centre playhead, a 1 px white line with a 5 px dot;
- bars reach ±12% of the stage height (9:16: ±7.5%), centred at 40%;
- played bars white 72%, upcoming bars white 26%;
- no accent, no glow and no bloom;
- with no envelope, the word rhythm instead.

**Chips** (§5.4.8) sit top-leading, inset 8 (Windows) or 6 (macOS).

**Accessible names** (added to §5.1):

- "Video preview, full take, video not found";
- "…, video can't be read";
- "…, audio only";
- "…, demo project".

#### 5.4.7 Choosing frames

- **Thumbnail time.** Thumbnails come from VoxClip's own decoder at the first kept word's source time, never from the system shell.
- **Black frames.** Decode at 32×18 first. If the mean luma is below 0.06 and its standard deviation below 0.02, retry at +1 s, +3 s and 10% into the scope. If all of these are black, use the card with no chip.
- **Frame cache.** Frames are cached by `(contentKey, time rounded to 0.1 s, pixel size)`. A persisted poster sits in the source's cache entry, under `thumbs/` (architecture.md §8.2).

#### 5.4.8 Chips and progress line

**Chips.**

| Token | Value |
|---|---|
| `chip.mediaBackground` | `#0000009E` (black 62%) |
| `chip.mediaStroke` | `#FFFFFF2E` (1 px, inside) |
| `chip.mediaBackgroundOpaque` | `#1A1A1C`, stroke `#FFFFFF66` (Reduce Transparency, transparency effects off) |
| `chip.mediaForeground` | `#FFFFFF` |
| `chip.warningGlyph` | `#E3B25C` (`status.warning` dark, used on media in both themes) |
| Size, Windows | 24 high, padding 0 8, radius 4, Segoe UI Variable 12/16 semibold; icon-only 24×24 with a 16 px glyph |
| Size, macOS | 20 high, padding 0 7, radius 4, SF 11/14 semibold; icon-only 22×22 with a 14 px glyph |
| Numbers | Cascadia Mono or SF Mono with tabular figures, so "42%" never jitters |

- **Glyphs.** Missing uses `video.slash` (SF Symbols) or the Segoe Fluent Icons video-off glyph. Corrupt uses `exclamationmark.triangle` or the Fluent warning glyph. Audio only uses `waveform` or the Fluent audio glyph.
- **Chip copy:** "Transcribing · {p}%", "Transcribing" (no fraction), "Extracting audio…", "Reading video…", "Aligning words…" (the §13 stages), "Demo", "Demo · no video" (stage) and "Audio only".
- The missing and corrupt chips are icon-only. The meta text beside them carries the words.

**Progress line.**

- 2 px along the bottom edge of the tile or thumbnail;
- a fill of `overlay.foreground` (#F5F4F0) on a track of black 55%;
- a contrast of 4.3:1 or more over any frame, and 19:1 over black;
- it spends no accent and needs no runtime accent derivation;
- **indeterminate** (the engine reports no fraction): a 30% segment slides across in 1.6 s. Under Reduce Motion the line is hidden and the chip reads "Transcribing".

#### 5.4.9 Accessibility

**Names.**

- Tiles and rows with a media state are named "{title}, {state}", with no "·" in names:
  - "Latte art for beginners, video not found";
  - "Grinder shootout, transcribing 42 percent";
  - "…, loading";
  - "…, demo project, no video";
  - "…, audio only";
  - "…, video can't be read".
- Chips have no accessible name of their own, so nothing is announced twice. Cards are decorative.
- Recent rows keep "{title}, video not found", and Return opens Locate… (§7).

**Reduce Motion** (macOS `accessibilityReduceMotion`, Windows `UISettings.AnimationsEnabled == false`):

- no sheen (static black);
- no crossfade (a cut);
- static dots;
- the text "Loading video…" instead of the stage ring;
- the word rhythm and the audiogram page every 6 s or 14 s instead of scrolling;
- the indeterminate segment is hidden.

**Reduce Transparency, Increase Contrast, transparency effects off:**

- chips use the opaque tokens;
- the progress track becomes opaque `#000000` and the fill pure white;
- Increase Contrast raises the chip stroke to white 100%.

**Windows High Contrast:**

- the stage and cards stay black: they are media, and media is never recoloured (§14);
- chips use `SystemColorWindowColor` with `SystemColorWindowTextColor` text, glyph and 1 px border;
- the stage message cluster (§5.4.6) sits on the same plate, radius 4 and padded 12 by 8 on Windows, and its file name drops the 66% opacity;
- the progress line uses `SystemColorWindowTextColor` on `SystemColorWindowColor` (a 4 px track).

**Contrast.**

| Element | Ratio |
|---|---|
| chip text on black | 21:1 |
| chip text over the worst frame pixel | 6.2:1 |
| amber glyph on black | 10.8:1 |
| stage line 1 | 21:1 |
| stage file name (white 66%) | 8.8:1 |
| progress fill against its track | 4.3:1 or more |
| played rhythm (white 62%) | 7.5:1 |
| played audiogram (white 72%) | 10:1 |

- Decorative and carrying no state: the upcoming rhythm and audiogram (white 26%), the rim and the sheen. State is always in a chip, in text or in the accessible name.
- A black tile on a dark page is 1.2:1. It is an image, not a control boundary, and the rim helps as it does for frames.

#### 5.4.10 Timeline without an envelope

When the envelope is missing (state e, or c on another computer):

- each kept word draws its `timeline.keptBackground` bed with one 8 px capsule in `timeline.waveform`, inset 2 at each end;
- cut words and cut pauses keep their hatching;
- the brackets, the scope dimming and the playhead are unchanged.

#### 5.4.11 Copy

The stand-in copy is in §13: the corrupt Recent project, the corrupt file, the two Export tooltips, the demo project, the stage lines and the Settings switch.

---

## 6. Clips, captions and Voice Lab

The inspector and its Captions, Clips and AI tabs are gone. The commands ⌘1–⌘3 and Ctrl+1–Ctrl+3 no longer switch tabs.

- **Clips** live in the sidebar (§3.4, §6.2).
- **Captions** live in the right column (§6.1).
- **Rewrite**, and the Voice Lab steps inside it, open in context: the scope bar above the transcript and the Rewrite panel in the right column (§6.3).
- **M2 AI commands** live in the toolbar and the menus (§6.4).
- **✦ Make it postable** is one click on a clip: Claude decides everything, then one review lists it (§6.7).

### 6.1 Captions (right column)

**Header.** It has two forms.

- **One row, 36 high**, used on macOS when the heading, chip, full style name and summary, and switch fit on one line (about 340 and wider for a short summary):
  - "Captions" 13/600;
  - a 64×36 live chip of the current style on the current frame, or the one-line caption card when there is no frame (§5.4.3);
  - the style name, 13/600, followed by "Edited" in 11 `text.secondary` when overrides exist;
  - under the name, the Fine Tune disclosure label "› {summary}" in 11 `text.secondary`;
  - on the trailing side, a regular switch (38×22).
- **Two rows**, used on macOS when one row doesn't fit, and always on Windows:
  - the header (36): "Captions" on the leading side, a switch on the trailing side;
  - the style row: the chip, the name and "Edited", and the summary under them. On Windows the trailing "Fine tune ⌄" makes this whole row the `Expander` header (`ExpandDirection="Down"`); its tooltip lists the size, case, words, colour and position.

**The switch.**

- **macOS:** `Toggle("Captions", isOn:).toggleStyle(.switch)`, so the label is part of its hit area.
- **Windows:** `ToggleSwitch` with empty `OnContent` and `OffContent`, named "Show captions".
- **Turning it off** sets `captions.styleId = "off"`. The editor remembers the previous style for this session.
- **Turning it on** restores that style, or `captions.defaultStyleId` when there is none.
- **While off:** the chip shows "Off" and the gallery stays visible. Choosing a tile turns captions on with that style. With accepted AI speech, Off keeps the mandatory AI MODIFIED chip, as before.

**Summary grammar.** "{colour} · {case} · {n} words", for example "Paper · As said · 3 words".

- **Colour** is the active-word colour's name (Yellow, Green, Cyan, Pink, Paper, White). It appears only for styles that have an accent.
- **Case** is "As said" or "ALL CAPS".
- **Words** is the resolved words on screen: "1 word", "{n} words", or "Line".
- **"Edited"** shows when `captions.overrides` is not empty or a stored position exists for the current frame.
- Both the style name and the summary come from the current style and its overrides. The sample (Box highlight with Paper) is the correction of the Windows mockup's "Highlight · Edited": Highlight (`vox-highlight`) is one word on a fixed box and has no active-word colour.

**Fine Tune.** A `DisclosureGroup` on macOS and an `Expander` on Windows, collapsed by default. Each control maps to a `CaptionStyle` override defined in the captions spec:

- **Size:** `S · M · L · XL` (segmented).
- **Case:** `As said · ALL CAPS`.
- **Words on screen:** `1 · Phrase · Line`.
- **Keep punctuation** (switch).
- **Colour**, only for styles with an active-word colour. Swatches: Yellow `#FFE14D`, Green `#4BE38A`, Cyan `#5CE1FF`, Pink `#FF6FAE`, Paper `#F3F0E7`, White `#FFFFFF`.
- **Position:** `Top · Middle · Bottom`, with the hint "Drag captions on the video to move them."
- **"Reset to Style"**, a link button.

On macOS each segmented control's label leads it on one line; when they don't fit, the label moves 6 above the control. The hint and caption errors wrap rather than truncate.

There is no separate Fine Tune row and no "Off" tile.

The gallery scrolls inside the column and clips at its own viewport, which always ends above the column's bottom padding, so every style can be scrolled into view at any window height. The Captions header and caption errors stay fixed; Fine Tune scrolls with the gallery. Neither automatic reveal nor manual scrolling may hide a caption error. On macOS the small, fixed catalogue uses eager two-column rows, so every row is laid out before a selection is revealed.

**Gallery.**

- **Control:** macOS eager two-tile `HStack` rows in a `VStack`, with `Button`s and `.accessibilityRepresentation` as a `Picker` named "Caption style". Windows `GridView` with `SelectionMode="Single"` over a grouped `CollectionViewSource`.
- **Layout:** two columns with an 8 gap. Tile width is (inner width − 8) / 2; tile height is round(width × 0.45). That gives 160×72 at a 360 column, 140×63 at 320 and 173×78 at 388. Radius 10. The name sits under the tile with a 4 gap, and rows are 10 apart.
- **Groups**, each with a section header (11/600 `text.secondary`), from the style's tags. A style goes to the first group it matches; within a group, styles sort by `order`:

  | Group | Tag | Styles |
  |---|---|---|
  | Word by word | `one-word` | Bold, Highlight, Bold+, One word |
  | Phrase | `phrase` | Karaoke, Pop, Box highlight, Bounce, Two-tone, Outline, Pill, Gradient, Neon, Emoji, VHS, Marker, Punch-in, Heavy shadow, Glow, Emoji pop |
  | Sentence | `sentence` | Subtitle, Lower third, Typewriter, Editorial, Sing-along, Minimal |

  A style with none of these tags goes into an "Other" group at the end. A test asserts that the bundled styles produce no "Other" group.
- **Tile content.** Each tile renders the real style with the export renderer: the current phrase at the playhead, with that style's word count and casing (captions spec §15.3; fallback: the style's `preview.text`). It is drawn over the band of the current frame behind the style's caption position, dimmed 35%. With no frame, samples sit on the card backdrop (§5.4.3), not dimmed. A tile that cannot render draws exactly the backdrop it would have had: the band of the current frame dimmed 35%, or the card backdrop (design.md section 5.4.3) when there is no frame, and stage black in the loading states (design.md section 5.4.4). It never draws text. In clip scope the playhead is inside the clip. The selected tile is drawn with the active overrides.
- **Selected tile:** a 2 px `accent.text` outline at offset 2, a check badge (a white check on a 62% black disc, 18, top-right, inset 6), and the name "Box highlight · Edited" in 600 `text.primary`. Other names are 11 (macOS) or 12 (Windows) `text.secondary`.
- **Scrolling.** The grid scrolls the selected tile into view when the scope changes, including while Fine Tune is expanded. An external style change, Undo, or closing Fine Tune also reveals it. Clicking a visible tile never moves the gallery. Resizing alone never resumes a reveal interrupted by user scrolling. The scroll view ends 16 above the strip (the pane padding) with a 24 (macOS) or 12 (Windows) fade to the column background.
- **Accessibility.** Options are named "{name}: {description}" ("Box highlight: a box behind the spoken word, a few words at a time").
- **Motion.** Under Reduce Motion, tiles are static; animated styles show their resting frame.
- Captions follow edited time, and phrase grouping does not break at cut seams (captions spec D9). Under Reduce Motion the preview shows animated styles without animation; export keeps them.
- **Roboto Black styles.** Marker, Punch-in, Sing-along, Heavy shadow, Glow, Emoji pop and Minimal (captions spec §17, style set 2) all use Roboto Black, bundled under Apache-2.0. With Bounce they are the caption types the clip style card offers (§6.6).

**Claude's pick.** While the clip style's captions are Auto (§6.6), a line under the style row reads "✦ Claude picked {style} · {reason}" for the active clip, 12 `text.secondary` with the name in 600, wrapping. When clips have no pick yet, a borderless "✦ Pick styles for {n} clips" button follows. It sends through the inline connector confirmation (§6.3), with the verb "Pick styles", and never opens a sheet. While it runs, the line reads "Picking caption styles…" with Cancel. A failure shows as an inline notice in the same place. Choosing a tile in the gallery fixes the clip style's captions to that style, so the line and the button disappear.

### 6.2 Clips (sidebar)

**Locate a spoken recording (Mac and Windows).** If a recording is gone, say “0010 is missing. Locate it to use its words.” If a different file has replaced it, say “0010 changed on disk. Locate the original to use its words.” Keep the transcript and edits, but disable actions that need that recording. Show **Locate…** alongside the recording in Outline, enabled only when the recording needs to be found and the project can be edited. Give the reason when it is disabled. Picking the original file restores the actions without changing any words or edits; show a wrong selection inline. If the original is found at a relocated path, use it even when a different file is still at the saved path.

On Mac, the same Outline flow applies if the first recording in a multi-recording project is replaced while the editor is open. Clips that keep only other recordings can still play and export. If the project lists any companions, including ones outside the spoken timeline, Locate accepts only the original and keeps all companions. Only projects with no companions can still offer **Use It** for a different file.

**Start from (Mac).** With several spoken recordings and no clip, the Outline reads “3 spoken recordings of the same idea” and “11 of 0007's 14 lines are also said in another recording.” List recordings in clock order: **Start from ● 0007 · 1:55 · 14 lines**, then “1 restart left out”. Start from uses the whole recording except restarts and false starts, splitting parts at the skipped lines. It is one “Start from recording” undo step. Toast “Clip 1 made from 0007 · 1 restart left out” with **Undo** and announce “Clip 1 made from 0007, 2 parts, 1 restart left out”. Once a clip exists, the recording row menu offers **Start a New Clip from 0007**. While waiting for a transcript, show “Start from 0006 needs its words. It's ready when transcribing finishes.” and **Cancel**; when not transcribed, show “0006 isn't transcribed yet.” and **Transcribe on this Mac**.

Beside Start from, **✦ Make one clip from the best parts of these 3 recordings** starts a dedicated comparison of the recordings. Without a connector, leave it disabled with “Choose an AI connector in Settings › AI. Start from a recording works without one.” Below the choices, say “or select words in any recording and press **Make Clip** ⌥⌘K”.

**Only in other recordings (Mac).** Below the parts, show **Only in other recordings · 3**, closed by default and remembered per project. List unused unique sentences in clip order; omit restarts and false starts and group adjacent sentences from a recording (“2 sentences”). Each entry shows its recording chip, local time, words and placement: “only in 0010 · fits after “…my personal time tracker” in part 3”. Quote the clip's version of the preceding line. **▶ Play There** auditions with one second either side. **Insert There** splits the part and inserts the line in one “Add part” undo step. Toast and announce “Part 4 added from 0010, after “…my personal time tracker””. If the preceding line isn't in the clip, disable **Insert There** and say ““…my personal time tracker” isn't in Clip 1. Insert it at the end, then move it.” with **Insert at End**. After the first 20 entries, offer **Show all 34** with the actual count.

**Versions, not takes.** A line said in another recording is a **version** in the UI: **Other versions**, **Use This Version**, **Best versions**. Voice Lab's paid output is still **Takes**. Rewrite's change versions are alternative edits, not recordings: show a recording chip on each recording version and identify it as a version “of this line” or “of part 2”. Internal names such as `TakeMatch` do not change.

**Recording controls (Windows).** Above the transcript, **All** shows the recordings in clock order, **Clip 1 · play order** shows a mixed-recording clip part by part, and **Ctrl+Alt+0–6** chooses All or a recording. Outline selection and timeline seeks reveal the corresponding recording; Narrator hears “Showing recording 0010, 2 of 3”. **+ Add a recording** accepts a companion or a dropped video, or opens the system chooser. It reuses a confirmed transcript when available and otherwise runs local or explicitly approved cloud transcription inline. In the Outline, **Add a part from 0010** opens pick mode until **Done** or Esc. Outside pick mode, **Add to Clip 1 as Part** sits beside **Make clip**. Keep, Add recording, Add part, Move part, Remove part and Use version are each one Undo step. Proposal cards show the reason under each chosen part.

The Outline's inline **Other versions** of a part are versions of the words from another recording, not paid Voice Lab Takes or Rewrite change versions. A version shows its recording, local time, changed words underlined, and delivery signals. **Play in Place** auditions the candidate across the neighbouring joins. **Use This Version** keeps the part's slot and is one **Use version** undo step. If it would stop paid lip sync, the action reads **Use in a Copy**: “Part 2 is lip-synced at 0:18–0:23. Using another version makes a copy, ‘Clip 1 copy’, and keeps the paid lip sync in Clip 1.” The copy is selected and announced: “Made Clip 1 copy to keep the lip sync”.

**Rewrite as ▾**, **Revoice Whole Clip**, and **Lip Sync** don't run on a clip or selection using a companion recording. When it is available, show “Voice changes work on 0007's words for now. Open 0010 on its own to change its voice.” and **Open 0010**. When it is missing or changed, show the Outline's reason and **Locate…** instead.

Keep **Play**, **Export**, and **✦ Make it postable** visible when a required recording is missing or changed. Disable them with the Outline's reason, only for scopes whose kept spans use that recording. **Make top postable** counts only eligible clips; if none are eligible, it stays visible with the reason. Once the original is found, rebind the preview before enabling Play.

**Recording shortcuts (Windows).** In an empty Outline, **Start from 0007** makes a clip from that recording, leaving out flagged restarts and false starts. **Put Back** restores a skipped line in one **Add part** undo step. **Best versions** compares recordings when an AI connector is available. In the clip transcript, **⇄ 2** opens other versions of that line; **Ctrl+Shift+Y** uses the transcript caret or the timeline playhead. In the fold, ↑/↓ choose a version, Space plays it in place, Enter uses the aligned words, and Esc closes the fold and returns the caret to the line. These keys don't act in text fields. **Use This Version** is one **Use version** undo step; **Use in a Copy** keeps paid lip sync in the original.

**Only in other recordings** lists unused unique lines in clip order, below the parts. The fold starts closed and remembers its state per project. **Play There** auditions a line across the joins and **Insert There** puts it after the matching line in the clip. When the matching line isn't in the clip, leave **Insert There** visible but disabled and explain why next to **Insert at End**. Both insertions undo as **Add part**. Narrator reads recording names and version counts, and announces line swaps and insertions.

**Editing parts (Mac).** Select a part and press I or O to set its edge at the selected word. Drag the grip (an accent line shows the destination), press ⌥⌘↑/↓, or choose **Move Up** / **Move Down**. Remove a part with ×, ⌫ or **Remove Part**. The row menu also has **Play Part 2** (the actual number), **Show in Take**, and **Make Clip of This Part**. **Add Selection as Part** appends the selected words. With no usable selection, say “Select words outside the clip's parts to add them.” A last part cannot be removed: “A clip needs one part. Remove Clip instead.” The undo names are “Move part”, “Remove part”, “Add part” and “Trim part”. Announce the result, for example “Part 2 moved to 3 of 6”.

**Voice on story clips.** **Rewrite as ▾** and **Only the changed phrases** remain visible, disabled: “Voice changes work on one part at a time. Make a clip of the part first.” **The whole clip in your voice, lip-synced** and **Revoice Whole Clip** remain visible with their price, disabled: “Lip sync can't run across the 5 seams of a story clip yet. Make a clip of the part first.” Use the actual seam count. Under the action: “Not available on a story clip yet. Phrases you already revoiced still play in their parts.” **Make Clip of Part 2** and **Make Clips of All 6 Parts** (actual part number and count) are free, inline actions that make ordinary clips with the same words and cuts. A part edit that would lose paid work makes a story copy and announces it. For a boundary inside a paid lip-sync window, say “Part 3 cuts through a lip-synced stretch. Include all of 2:40–2:57 or none of it.”

On a story clip, keep each translated caption inside one part: “Translate inside one part.”

The sidebar list is the clip range layer (editing §2.5 and §10.6), presented as in §2 and §3.4.

**Editing parts (Windows).** Select a part, then press I or O to set its edge at the selected word. Drag the grip to the accent line or press Ctrl+Alt+↑/↓ to move it. Remove it with × or Delete. The row menu also has **Play Part 2** (the actual number), **Show in Take**, **Move Up**, **Move Down**, **Make Clip of This Part** and **Remove Part**. **Add Selection as Part** appends the selected words; with no usable selection, say “Select words outside the clip's parts to add them.” A last part cannot be removed: “A clip needs one part. Remove Clip instead.” Parts edits use one undo step each: “Move part”, “Remove part”, “Add part” or “Trim part”. Narrator announces the result, such as “Part 2 moved to 3 of 6”. If a part crosses a paid lip-sync window, say “Part 3 cuts through a lip-synced stretch. Include all of 2:40–2:57 or none of it.” with the actual part and time range.

**Voice on story clips (Windows).** **Rewrite as ▾** is visible but disabled: “Voice changes work on one part at a time. Make a clip of the part first.” **Revoice Whole Clip** and **Lip Sync** stay visible with a price but are disabled: “Lip sync can't run across the n seams of a story clip yet. Make a clip of the part first.” Use the actual seam count. **Make Clip of Part n** and **Make Clips of All n Parts** are free and inline; they make ordinary clips with the same source words and cuts.

**Making a clip.**

- **Ways in:** the selection bar's Make Clip, ⌥⌘K or Ctrl+K, the transcript context menu, the sidebar's New Clip from Selection, and Clip > Make Clip from Selection.
- **Result:** one `addClip` undo step ("Make clip from selection"). The title is the first seven words of the selection, which the user can rename.
- **After making it:** the new row is selected and scrolled into view. The transcript keeps its scroll position and the selection. The timeline zooms to the clip. Announce "Clip 3 made".
- **When the selection already equals a clip:** select that row and announce "Clip 2 already covers these words".
- **With no words selected,** the command is disabled.

**Row actions.**

- **Kept clip context menu** (macOS `.contextMenu`, Windows `ContextFlyout`):
  - Make it postable · up to $x (§6.7), Rewrite Clip {n} (⇧⌘R; §6.3), then a separator;
  - Export Clip…;
  - Rename… (macOS: Return on the focused row edits the title inline; Windows: F2);
  - Copy Text;
  - Remove Clip (⌫ or Delete on the focused row; one undo step; announce "Clip 2 removed").
- **Suggestion menu:** Keep Clip, Dismiss.
- **macOS:** `.onDeleteCommand` and `accessibilityCustomActions` mirror these.
- **Reason and score:** a suggestion's reason and score ("8/10 · Strong hook, one idea") are its tooltip and its accessible description.

**Clip keyboard.**

| Key | Action |
|---|---|
| [ and ] | Select the previous or next kept clip, in transcript order. From Full take, ] selects clip 1 |
| Esc in the transcript (no selection bar, no correction field) | Select Full take |
| I and O | Set the selected clip's start or end at the caret (`updateClip`) |
| Return on a focused suggestion (macOS) / Ctrl+Enter (Windows) | Keep |
| ⌫ on a focused suggestion (macOS) / Delete (Windows) | Dismiss |

**Find Clips.**

- **Shape ideas:** the Chat composer offers **Make a story from the whole take**, **Make a 25 s showreel**, **Hooks only**, and **One per topic**. Each sends its label as a creator note, not a mode change. The chips stay visible but unavailable with a reason when the transcript has no words or Chat cannot send. Both apps use `shared/data/agent-shape-chips.json`.
- **Ways in:** the **Find Clips** Chat chip, the sidebar action, ⇧⌘K or Ctrl+Shift+K, and Clip > Find Clips…. They open the same inline form in the Stage on macOS and the existing inline job on Windows. A thin transcript shows a note and offers **Continue anyway** before sending. On macOS, Close returns to an open Rewrite or Voice task without dismissing it. On Windows, if the current job cannot close, the editor explains why Find Clips did not open. The form holds:
  - the title "Find clips in this take";
  - **Connector**: a read-only line, for example "Claude Code · Ready", from the selected `llm.connector` and its status ("● Ready", "● Key missing", "● Not running", "● Not found", "● Not signed in", "● Too old"), with **Change…**, which opens Settings → AI. The status refreshes after a key or server setting changes. It is advisory: Find Clips runs the connector's preflight when pressed;
  - **Instructions**: a field reading "Anything specific? (optional)". Trim surrounding whitespace, then keep at most 500 UTF-16 code units without splitting a surrogate pair. A note steers the search without choosing a mode;
  - the footnote "Sends transcript text with word numbers. No audio or video." For loopback local connectors it reads "Runs on this {Mac/PC}. Nothing leaves it."; for a configured remote local-server connector it reads "Sends these {count} words to {host}.";
  - **[Find Clips]** as the default button.
- **Consent.** The first cloud use runs the existing inline confirmation (ai.md §4.8). A send on an API key, or on a CLI signed in with one, then asks on every send; every other send starts at once (ai.md §4.8).
- **Shape:** the agent chooses a story, showreel, or single stretch. Hook sends "Hooks only" as a note. Saved preset IDs remain readable and are not changed or used to select the search mode. The separate Best versions action still compares recordings.
- **While it runs:** the inline form gives way to progress. The sidebar shows a "Finding clips…" row under the Suggested header, with a spinner (Windows: a fixed-width `ProgressRing`), **Cancel**, and the connector line "{connector} · reading {duration} of transcript" in 11 `text.secondary`. On macOS, Clip > Cancel Finding Clips (⌘.) and Esc in the sidebar also cancel; cancelling is silent.
- **Results:** the new suggestions appear under Suggested and the first is focused (not selected). Announce "Found 3 clips".
- **No connector:** the inline form explains how to set up AI and notes that a clip can still be made from selected words.
- **Failures** show in the same place with **Retry** (§13).

**Export ledger** (app-local, not in the project).

- **Location:** `<app data>/exports.json`, keyed by project id and target ("full" or a clip id). macOS also keys it by aspect, so a row shows the status for the project's current Frame. Windows keeps one record per target.
- **Record:** `{exportedAt, planFingerprint, styleId, aspect, outputPath}`, written after each successful export. macOS V2b adds optional `targetName`, `durationSeconds`, `width`, `height`, `byteSize`, `failed` and `retryFolder`; failures (including cancellation) also replace the latest attempt. Old successful records still decode.
- **Fingerprint:** `planFingerprint` is a SHA-256 over the render inputs both platforms share (`apps/windows/CONTRACTS.md`): the source's content key, duration, oriented size, rotation, frame rate, sample rate and channels; the scoped edit plan; quality and the resolved output encoding; the effective caption style and, when captions are on, the scoped caption words (including their timings), language, overrides and position for the aspect; and the Voice Lab output plan, disclosure and selected assets. SRT intent, titles, share text, the folder, word confidence, speakers, project bookkeeping timestamps and recipe provenance are left out.
- On macOS, the fingerprint and export self-check use the same combined recording transcript and scoped edit as the render.
- **Statuses:**
  - **Exported:** a successful record exists and its `planFingerprint` matches the current one.
  - **Edited since export:** a successful record exists and the fingerprints differ.
  - **Exporting:** taken from the live export queue.
  - **Export failed:** the live failed attempt, or on macOS a persisted failed ledger entry. Windows keeps its live-queue status.
- Clearing app data removes the statuses, never the project.

### 6.3 Rewrite (clip-first) and your voice

0.1.0 ships text Rewrite. Voice Lab is a beta behind its setting: Mac can create your voice, re-voice rewritten words, change the voice of a passage or full take, and lip sync chosen Rewrite takes with fal.ai sync-3; Windows re-voice and lip sync are not available until voice creation is.

The 0.1.0 entry points are **Rewrite…** on selections and in the Edit menu (the Windows editor's ⋯ menu), and **Create Your Voice…** in Settings → Voice Lab and Rewrite. Windows marks voice creation unavailable at both entry points. **Insert Words…** is also later (M3+). Unsupported video choices stay disabled and cannot be accepted or exported. Settings shows only ElevenLabs keys and monthly caps; the stored fal.ai/sync.so keys and caps remain intact for M3+.

The clip-first interface below is planned work specified on 2026-10-31. It does not expand the 0.1.0 release scope above. It replaces the passage Rewrite panel and the separate Create Your Voice sheet as its packages land; each package records its step in `apps/macos/CONTRACTS.md` or `apps/windows/CONTRACTS.md`. This section sets behaviour, copy, keys and accessibility for that interface. The sizes, type, colours and drawing of the scope bar, the panel, the transcript marks and the timeline marks come with the visual redesign, which is merged separately. Until then §3, §4.1 and §5.2 keep today's metrics and marks.

**The clip is the unit of work.** Rewrite acts on a *scope*: a kept clip, a suggested clip, Full take, or a word selection. The selected sidebar row sets the scope (§2), and a word selection inside it narrows it. No text selection is needed.

- **One composer per scope.** The scope bar (§6.3.1) holds the scope's name, one instruction field, one verb (**Rewrite**) and the AI picker. An empty field means the default task, Fix mistakes. A kept or suggested sidebar row repeats **Rewrite** as **✦**, beside **⋯** More, while selected or hovered (also while keyboard-focused on macOS), replacing its duration (§3.4). A suggestion is kept first, in one undo step.
- **One result surface.** While a task is open, the Rewrite panel replaces Captions in the right column (§3.6). Captions return when it closes. The panel only shows work and results.
- **The text change is the hero.** The result shows as tracked changes in the transcript and as a checklist in the panel, with the same ordinals. Each change can be edited before anything is paid for: by Claude in its thread, or in your own words (§6.3 "Talk back to Claude").
- **The voice comes from the clip.** When a change needs a voice and none exists, the panel continues into "Make your voice from this clip" (§6.3.7). There is no separate sheet and no Settings detour. Settings → Voice Lab only manages voices.
- **One primary action per state.** Each state has a headline, at most one note, at most one secondary link and exactly one primary button. A control that cannot act is not shown. A hint appears once. The send line sits next to the button that sends. AI MODIFIED is stated once, at Use.
- **Free work is not beta.** Cuts and text fixes from Rewrite need no voice and work with Voice Lab off. Only phrases in your voice, making your voice and takes carry the Beta tag and need Voice Lab (voice-lab.md §5).
- **No outlines in the transcript.** A clip, a selection and a proposed change are never drawn as boxes.

**Vocabulary.**

- **AI**: the selected connector (`llm.connector`) and its model. Names are plain text, never logos (ai.md §7.1 rule 6). Menus keep "Claude Code (installed CLI)" and "Codex (installed CLI)"; the bar and the panel use the short name.
- **Change kinds** (voice-lab.md §8.2 classes): *cut* (`cut`, free); *fix* (`textOnly`, text only and free); *voice* (`voice`: it needs your voice and takes, so it is paid).
- **Proposal**: the result before anything changes the project, a `ChangeSet` of `ProposalItem`s (§6.5).

**Scope words.** The copy in this section is written for a clip. The other scopes substitute their own words:

| Scope | Title and undo name | "clip {n}" in a sentence | "the {w} words of clip {n}" | "this clip" |
|---|---|---|---|---|
| Kept or suggested clip | "Rewrite clip {n}" | clip {n} | the {w} words of clip {n} | this clip |
| Full take | "Rewrite full take" | the full take | the {w} words of this video | this video |
| Selection | "Rewrite {w} words" | these words | these {w} words | this clip when the selection lies in a clip, otherwise this video |

The V1 speech row and its strip (§6.3.7) are the exception. They describe where the training speech came from, so they name the clip that set `preferRange` (voice-lab.md §6.5.2): for a selection, the clip that contains it. Full take, and a selection outside every clip, have no `preferRange` and use the row's "From this video." variant.

`{AI}` is the AI's short name, `{CLI}` is "Claude Code" or "Codex", `{provider}` is the API-key provider's name and `{host}` is a remote local server's host. `{Mac/PC}` is "Mac" on macOS and "PC" on Windows, as in §13.

#### 6.3.1 Scope bar

A row pinned above the transcript. It replaces nothing: the toolbar keeps its commands.

| Part | Content |
|---|---|
| Label | Kept clip: its badge (§3.4), "Clip {n}" and its edited length `{m:ss}`. Suggested clip: its badge and "Suggested clip {n}". Full take: "Full take" and `{m:ss}`. Selection: "Selection" and "{w} words" |
| Field | Placeholders: a clip "What should change in clip {n}? Or pick a tone ↓" (a suggested clip the same); Full take "What should change in this video? Or pick a tone ↓"; a selection "What should change in these words? Or pick a tone ↓". The pointer names the strip under the bar and is left out while the strip is hidden; the field's accessible name is the question alone. Return runs Rewrite; an empty field asks the default tone. A trailing chevron opens the suggestions |
| Verb | **Rewrite** (⇧⌘R / Ctrl+R). With an API-key connector, or a CLI signed in with an API key, it reads **Rewrite…**, because that send asks first (voice-lab.md §3.1) |
| AI picker | A status dot, the AI's short name ("Claude Code", "Codex", "Ollama", "LM Studio", "Apple on-device", "Anthropic", "OpenAI"…) and a chevron. The dot has three states: ready; asks before each send; unavailable (signed out or not running). The accessible name carries the state in words (§15). With no connector set, it reads "Choose AI" |

**Suggestions.** They appear when the field is focused and empty, or from its chevron. Choosing one fills the field and does not send.

| Suggestion | Instruction sent |
|---|---|
| Fix mistakes (the default for an empty field) | "Fix slips and repeats. Keep my words and my voice; change as little as possible." |
| Make it clearer | "Make it clearer. Keep my words where they work; change as little as possible." |
| Make it shorter | "Make it shorter, mostly by cutting. Keep my words and my voice." |
| Fix grammar and punctuation only | "Fix grammar, punctuation and capitals only. Don't add or change words unless a word is wrong." |
| Recent: "{text}" | The project's last three distinct instructions, most recent first. They are app-local state, never written to the project file |

The instruction is bound into the quote like any instruction (`PatchRewriteRequest.instruction`, at most 1,000 UTF-8 bytes; voice-lab.md §8.1).

**Rewrite as (tones).** User, 2026-11-05: "we should have preset rewrite options available like rewrite in A+++ youtuber viral style". Approved mockups `ux/tones/mockup.png` and `ux/tones/everywhere.png`. One strip, with the same chips in the same order and the same default, shows in every place words can be rewritten:

1. **The scope bar** (Full take or the open clip, kept or suggested): always visible under the clip bar while Rewrite can run, `spacing.chipGap` between chips, wrapping. "Tone", then the chips. The chip whose instruction the field shows is selected (600, `bg.selectedRow`). "+ Save as my tone" (dashed) shows while the field holds text that is not a chip: it turns into a small "Name this tone" field with Save, inline, and keeps the field's text in Settings. Under 440 wide the strip collapses to "Tone: {chip} ⌄", a menu of the same items. While a Rewrite runs the strip is disabled.
2. **The transcript selection bar**: its first verb, ✦ Rewrite as ▾ (§4.3).
3. **A clip row** (kept or suggested) **and the clip bar**: the row's 22 × 20 "Rewrite as" menu beside ✦ and ⋯, and ⋯ › Rewrite As, list the strip as a menu, the default first and marked; the clip bar's scope is the scope bar's strip. A suggestion is kept first, as the row's Rewrite does.
4. **The Make it postable review**: the tone row's Change (§6.7).

**The chips**, in order: the default, marked "· your default" ("· default" in the scope bar) with the AI tint outline; then **Fix mistakes** and **Shorter** (the fix presets' instructions); then the catalogue tones of `shared/data/rewrite-tones.json` — **✦ Viral YouTuber** (hook, punchy, payoff), **Punchy Reel** (≤ 30 s, fast cuts), **Storyteller** (setup, tension, payoff), **Clear explainer** (step by step), **LinkedIn pro** (calm, credible), **Funny** (light, one joke), **Hype launch** (big news, clear ask), **Calm & sincere** (honest, unhurried); then the user's saved tones. The default is the clip style card's Tone (§6.6: the project's `clipStyle.tone`, else Settings `clipStyle.default.tone`); Auto, As I said it, or a tone this Mac does not know make Fix mistakes the default. Changing the Tone on the card re-marks every strip.

**A chip rewrites at once.** It is one click: it runs Rewrite on that place's scope with the tone's exact instruction, and the AI step is free on a plan (an API key still asks inline first). Voicing the result stays a priced click, or the Claude-mode cap. The field then shows the tone's whole instruction, so the creator can tweak it and press Rewrite again; R1 quotes the tone by its title and descriptor. Tone instructions are never recorded as Recent. The fix presets and Recent stay in the field's menu.

**The catalogue.** Each tone has an `id`, a `title`, a short `descriptor` and the exact `instruction`, written as an editor and copywriter would brief it. Every instruction keeps the speaker's facts, names, numbers and meaning and stays speakable by the cloned voice (it ends "Keep my facts, names, numbers and meaning, and keep my voice. Every line must be speakable as is: no emoji, hashtags, links or stage directions."); every one asks for rewritten phrases about as long as the words they replace, and the shortening tones (Viral YouTuber, Punchy Reel, Calm & sincere) say to shorten by cutting and stay near each phrase's slot. `tools/fixtures/voice-lab/generate_rewrite_tones.py` is the source of truth: it writes the file and checks every rule; `check_drift.py` keeps the file byte-exact.

**Saved tones.** "+ Save as my tone" stores `{id, title, instruction}` in settings `rewrite.myTones` (at most 20; ids "my-" and the title's slug, made unique). They show after the catalogue tones in every strip and in the card's Tone menu ("saved"). **Settings › Clips** lists them with Rename (inline field, the id stays, so clip styles keep it) and Delete (a clip style that chose it plans as Auto).

**States.**

- *Idle*: as above.
- *Running*: the field is read-only and shows what was asked. The verb is replaced by a spinner and "Rewriting…", which is status, not a button. An indeterminate progress line runs along the bar, static under Reduce Motion. Stop lives in the panel.
- *Failed* (macOS): the open Rewrite stays available, the verb reads **Rewrite failed** with a warning triangle (also in the narrow icon-only bar), and its accessible label and tooltip name the failure and **Try Again**. The Ask field becomes editable again. The status bar keeps a short warning such as "Rewrite stopped: couldn't reach Claude Code" until retry, replacement or dismissal; clicking it, or pressing it with VoiceOver, opens the session's tab and selects the Rewrite job, showing the right column if hidden.
- *Proposal open*: the field keeps the asked text and stays editable. **Rewrite** sends again and replaces the proposal. When any change was edited, or takes exist, it first asks "Discard these {c} changes?" with **Keep Working** (the default) and **Discard Changes**, inline in the Rewrite job's footer rather than in an alert (Mac; the job comes to the panel to ask and the keyboard moves to Keep Working, wherever it was, with its focus ring and the question as its VoiceOver hint; Return, Space and Esc keep working, and Discard Changes takes a click or VoiceOver; once answered, the keyboard goes back where the question found it, such as the transcript or the Ask field).
- *Another AI run holds the lease* (Find Clips, AI tighten; ai.md §4.7): the verb is replaced by the status "Finding clips…" or "Tightening…".
- *Untranscribed project, or no editable scope*: the bar is hidden.

Narrow-width rules for the bar come with the visual redesign (§3.7).

**Windows.** A `Grid` row in `EditorPage.xaml`:

- the label is a `TextBlock`;
- the field is an `AutoSuggestBox` with `QueryIcon` hidden, its suggestions in `ItemsSource`, and `QuerySubmitted` running Rewrite;
- the verb is a `Button` with `AccentButtonStyle`, with Ctrl+R in its tooltip;
- the picker is a `DropDownButton` with a `MenuFlyout` of `RadioMenuFlyoutItem`s, `MenuFlyoutSeparator`s, and group headers as disabled `MenuFlyoutItem`s.

#### 6.3.2 AI picker menu

Each entry shows its billing on the trailing side. Choosing an entry writes `llm.connector`, the same value Settings → AI shows (ai.md §10.1). It also changes the AI for Find Clips and Tighten with AI, so the menu's header reads "Used for Rewrite, Find Clips and Tighten with AI."

```text
Installed apps · your own sign-in
  ✓ Claude Code (installed CLI)          {model} · no extra cost      (API-key sign-in: "{model} · billed to its API key")
    Codex (installed CLI)                {model} · no extra cost      (signed out: "Not signed in")
On this {Mac/PC}
    Ollama                               {model} · free               (not running: "Not running")
    Apple on-device                      free · English               (macOS only)
Your API key
    Anthropic                            asks before each send        (no key: "Add Key…")
    OpenAI                               Add Key…
─────
    Model                                {model} ▸
    AI Settings…                         ⌘, / Ctrl+,
```

- A remote local server, one that is not loopback (ai.md §8.2), shows "on {host} · free".
- Detection runs only when the menu opens (ai.md §7.1 rule 5).
- Choosing a signed-out CLI, a stopped local server or a key-less provider selects it. The next Rewrite then shows the fix inline in the panel (R1x).

#### 6.3.3 Sidebar

The sidebar's Rewrite button, its hover rule and the row menus are in §3.4 and §6.2.

#### 6.3.4 Rewrite panel

The panel replaces Captions in the right column while a task is open, and Captions return when it closes (§3.6). If the right column is collapsed, opening a task shows it, as Show Viewer does.

From the top:

1. **Header.**
   - The title: "Rewrite clip {n}", "Rewrite {w} words" or "Rewrite full take". In voice steps, a back button named "Back to rewrite" and the title "Your voice" instead.
   - A "Beta" tag, only in voice steps, on takes, and in any state that shows voice rows while Voice Lab is on.
   - In voice steps only, the step counter "Step {i} of 3" ("Step {i} of 4" when a read-aloud is needed).
   - A close button named "Close Rewrite" (Esc).
2. **Context line.** The AI's short name, " · {model}", then " · {state}". The state is one of:
   - "no extra cost": a CLI signed in on a plan, a local server (loopback or remote), or Apple on-device;
   - "billed to your key": an API key, or a CLI signed in with an API key;
   - "answered in {t} s", after a reply.

   The line is read-only; the picker lives in the bar.
3. **Headline**, with an optional sub-line. Every state has one.
4. **Body**: the state's content.
5. **Footer**, pinned: at most one note, at most one secondary link, and exactly one primary button (the default button; §11.2 says when plain Return runs it). The note sits above the button row, with the link at the leading end and the primary at the trailing end.

Rules:

- No disabled buttons.
- Spinner rows keep a fixed width.
- The body scrolls; the footer never scrolls.
- Rows wrap rather than truncate. The exception is a change row's second line, which may truncate and carries its full text as its accessible description.
- The panel is built on the Director task model (§6.5): a `DirectorTask` with `ActivityStep`s, a `ChangeSet` of `ProposalItem`s, and `PanelCard`s for the steps that need the user. Rewrite has no view model of its own.

Windows: `Controls/DirectorPanel.cs`, hosted by `RightColumn` and built from `Grid`, `InfoBar`, `ListView`, `ProgressRing` and `ProgressBar`. The primary is a `Button` with `AccentButtonStyle`.

#### 6.3.5 The proposal in the transcript

The transcript shows a proposal as tracked changes. The panel's change list and the transcript use the same ordinal for each change ("Change 1 of 6"), so they can be matched without sight. The transcript must show, each by more than colour:

| State | What it shows |
|---|---|
| Proposed change | The removed words, marked as removed. Words already cut inside the change are shown as removed too: they are silent in the result either way. The new words follow them as display-only text. Re-voiced neighbours (bridges) are marked as re-voiced. Pause tokens inside keep their own mark |
| Focused change | A mark beside the change's lines, a shape and not only a tint |
| Excluded change (its row unchecked) | The original words. The change's slot keeps a mark, so it can still be focused and included again |
| Voiced, not yet used (takes exist) | The new words only, marked as voiced |
| AI words (accepted) | Unchanged from §4.1 |

The treatments of these states, and of the selected clip and a selection, come with the visual redesign. Their contrast pairs join `tools/design/contrast.mjs` then, and every text pair keeps at least 4.5:1 (§15).

macOS (v2) draws them as a code diff. New words read in `text.primary` on `change.add` at 19 %, at the text's height with radius 2; removed words keep their place in `word.gone` with a 1 pt strike, as under Show cuts; words a change keeps (bridges) stay plain, and words already cut inside it fold like any cut. A 3 pt `change.add` bar at x 66 runs beside every line a pending change touches, at 100 % for the focused change and 50 % for the others; the line's glyph column shows the change's kind (waveform for voice, pencil for a fix, scissors for a cut, in `text.tertiary`), above the AI voice waveform. The focused change shows **Keep ⌘↩** and **Undo ⌘⌫**, 20 pt buttons over a blank the text keeps after its last word, or after the next word or two when they end its clause. An excluded change shows its original words with a dotted `text.tertiary` underline. A fix that only moves punctuation is not drawn; Keep All still applies it. While changes wait for review, AI words outside them lose their marker and underline and keep the gutter glyph. Pending changes are also marks on the overview ruler. **Keep** on a cut or fix applies it as one undo step, "Keep change {i}", whose undo also takes the change back to waiting, or to left out; on a voice change it includes it for takes, with no project change. A kept change is gone like a commit: restoring or correcting its words later never brings it back, and Keep All never applies it again. **Undo** leaves the change out (unchecked in the list) with no project change and no undo step. **Keep All** keeps every change still waiting: the cuts and fixes as one undo step named for the scope ("Rewrite clip {n}"), whose undo also takes the voice changes back to waiting. That undo acts only on its own proposal: after a new Rewrite it undoes the project alone. After Keep or Undo the focus moves to the next waiting change. The proposal belongs to its tab and shows only while that tab is open. VoiceOver reaches Keep, Undo and Talk to Claude through the transcript's custom actions and the **Proposed changes** rotor; the buttons themselves are not elements.

**Inserted words** are display-only runs that map to no word ID.

- macOS: an inserted-range table beside the word-to-character map, rebuilt per affected paragraph.
- Windows: extra `Run`s with no word ID.

Selection snapping skips them. Hit-testing an inserted run focuses its change.

**Change editor.** Click a change, or press Return on a focused change or change row. The 1 November 2026 inline-action decision supersedes the older popup wording; it does not create a new editor window or popup.

- macOS (ADR-R50): Return, F2, a click on a change's new words, Return on its change row and VoiceOver's "Talk to Claude about change {i}" open the change's thread ("Talk back to Claude" below), whose input takes the keys; ⌥E opens it with the input taking your own words. The edit popover is removed: new words come from Claude's versions or from "✎ My own words" in the thread.
- Windows (ADR-R50): F2, Enter, a click on a change's new words and **Edit** on its change row open the change's thread under its paragraph, whose input takes the keys; **Shift+F2** opens it with the input taking your own words (⌥E's twin: Alt+E would reach menu access keys). **Alt+Page Up** and **Alt+Page Down** switch versions (⌥← and ⌥→'s twins: Alt+← is Back, and Ctrl+← and Ctrl+→ already move by sentence). In the input, Enter sends, Shift+Enter is a new line, Esc folds the thread or leaves your own words, Ctrl+Enter keeps the change, and Ctrl+Backspace undoes it while the input is empty (with text it deletes a word, as in any Windows field). The inline correction row ("New words for change {i}", Reject Change) is removed. With no change focused, F2 still corrects the selected word's spelling. Narrator: the thread is named "Talk to Claude about change {i}", **✎ My own words** is a toggle button (its pressed state is the selected state), and since WinUI has no custom actions, the focused change's paragraph names both keys in its help text ("Talk to Claude about change {i}: F2. Type your own words for change {i}: Shift+F2.").

**Timeline.** Proposed voice windows and accepted AI spans are marked on the timeline strip. Their marks come with the visual redesign (§5.2).

#### Talk back to Claude

The user, 9 November 2026: "the bubbles that help me to pick, if this text satisfies me, or the versions how I want to bend it." They pick, or bend, a change by talking to Claude about it, under its words. The mockup is `ux/rewrite-chat/mockup.html`, frame A with D's version arrows and B's "3 more versions" as a bubble (ADR-R50).

**Where.**

- The thread sits under the paragraph of the focused pending change, in the transcript's scroll flow. It is indented to the text column and has a 2 pt left rule in `change.add` at 45 %, with no box ("no outlines in the transcript").
- Only the focused change shows its thread, and it follows the focus. Other changes keep the look above.
- It shows when a Rewrite result arrives, under the first focused change, with just the version row, the bubbles and the input.
- The paragraphs after it move down by its height.
- A change kept or undone has no thread. While the wording fit works on the words, the thread steps aside.

**What it shows**, top to bottom:

1. The last two turns, in 13 pt: "**You**" in `text.secondary`, then your words; "**✦ Claude**" in the AI accent, then its one-sentence note on what it changed. Older turns fold into the versions. A first result's thread has no turns.
2. The version row: "‹ 2 of 2 ›", then "· 3 phrases to voice at Keep", or "· text only, free" for a change with no voice part. Its tooltip is the fit meter line.
3. The bubbles, 24 pt capsules, in this order:
   - **✓ That's it, keep it**, on `change.add`: exactly Keep ⌘↩;
   - up to two **✦** bubbles, Claude's own next steps for this text from its last reply (at most six words each, such as "More suspense before the scammer"), outlined in the AI accent;
   - the steady ones: **Shorter**, **Closer to my words**, **3 more versions**;
   - **✎ My own words**, last, always there while the thread shows. It is drawn as a steady bubble, and selected (`bg.selectedRow`, a `line.strong` edge, semibold) while the input takes your words.
4. Rewrite's inline connector confirmation, when the provider needs one: the Rewrite consent, once per AI (ai.md §4.8).
5. The input, "Tell Claude what to change…", 1 to 4 lines, with ↵ at its end. Beside it in `text.tertiary` is the cost line: "Free on your Claude plan", "Billed to your {provider} key" or "Free on this Mac".
6. An error, in place: the connector's readiness copy (the same words as R1x) and **Try Again**.

**What it does.**

- A bubble click sends its words as your message, ✦ and steady alike. "3 more versions" asks for three alternatives: they become versions n+1 to n+3, and the first one shows.
- Claude's reply becomes version n+1 and goes into the change's place as a local edit: the diff, the kinds, the fit and the cost are worked out again here. It is the reply's own words, so Keep prices and voices it as any Rewrite change.
- A reply with the same words adds no version, and Claude's line says "Kept the words as they are." and why.
- The arrows, and ⌥← and ⌥→, switch the change's text between its versions. Nothing is sent. A switch is not an undo step; Keep is one, as before. Undo ⌘⌫ still returns the change to the recorded words.
- While Claude works, the input shows a one-line spinner, "Claude is working on it", with **Stop**. Stop cancels the request and nothing changes. An error keeps the input's text.
- Nothing is voiced or paid in the thread. Only the version that is kept goes on to the voice and price steps.

**Your own words.** The user approved hand edits back inside the thread on 9 November 2026, after the edit popover went (ADR-R50, "Update: your own words").

- A click on **✎ My own words**, or ⌥E on the focused change in the transcript, switches the input to your own words:
  - it fills with the change's words as the text shows them (the version shown), with the cursor at the end;
  - its placeholder reads "Your exact words · ↵ applies · Esc cancels";
  - the cost line beside it reads "Free · nothing is sent";
  - the bubble shows as selected.
- **↵** puts the words in the change's place as a new version, through the same local edit as Claude's versions, with no request. The version row reads "‹ 3 of 3 › · your words". The turn line reads "You · your own words: “…”", with no Claude line after it. Claude's ✦ bubbles go, because they were for its own words.
  - An empty text turns the change into a cut, as the edit popover did.
  - The recorded words leave nothing to change, so the change is left out, as before.
  - The words already in the text change nothing. A version's exact words show that version.
- **Esc**, or the bubble again, returns the input to Claude with nothing changed, and gives back what it held for Claude. A second Esc folds the thread. A bubble that talks to Claude also leaves your own words first.
- **Takes.** Your words are this Rewrite's words for the change, as Claude's versions are. Keep prices and voices them like any change, and the voice is made from your text. "✓ That's it, keep it" then Use works, with no "Takes are made from the AI's words" stop.
- A later message to Claude carries your words as a version. They are never a message (ai.md §12.10).

**Paid takes** (both platforms, 10 November 2026). With paid takes, a new version for a waiting change discards them, so it waits for the Rewrite panel's inline discard question. The question names what goes, the change's paid takes, not the change. Mac: "Discard {n} paid take(s) for change {i}?" ("Discard your paid takes for change {i}?" while the first ones are still being made), with Keep Working (the safe primary, which keeps the change as it is) and Discard Takes and Continue; VoiceOver hears the question when it is asked and with Keep Working. Windows asks the same for a thread version, in sentence case: "Discard {n} paid take(s) for change {i}?" ("Discard your paid takes for change {i}?" while the first ones are still being made), with Keep working and Discard takes and continue; Narrator hears the question as the row's name. Every other Windows review change keeps "Discard paid takes to change this review?" with Cancel and Discard takes and continue. Every other discard question on the Mac keeps "Discard this change?" / "Discard these {c} changes?" with Discard Changes. That goes for Claude's reply, an arrow and your own words. Until the user answers, the thread says so in place, under the input: "Waiting: this replaces {n} paid take(s). Confirm in the Rewrite panel to use it." ("your paid takes" while the first ones are still being made). Confirming puts the version in as any version: Claude's becomes "‹ k of m ›" with its turns and next steps, and your own words become "· your words" with their "You · your own words: “…”" turn. Keep Working or Cancel changes nothing. The waiting line goes, the thread shows the version in the text, and the input keeps what was typed (your own words stay your own words). Only one version waits: a later one replaces it in the thread and in the panel's question.

**Keys.**

| Key | Does |
|---|---|
| ↵ | Sends the input |
| ⇧↵ | A new line in the input |
| Esc | Folds the thread; the version stays in the text, and focusing the change again opens it |
| ⌥← / ⌥→ | The previous or next version, while the input is empty. In the transcript, once the thread has two versions or more; otherwise they move by sentence as before |
| ⌘↩ / ⌘⌫ | Keep and Undo, also with the input focused |
| Return, F2, a click on the new words | Open the thread and put the keys in its input |
| ⌥E | In the transcript: open the thread with the input taking your own words |
| ↵ / Esc, with your own words | Put them in place / back to Claude with nothing changed |

Windows uses Enter, Shift+Enter and Esc as above; **Alt+Page Up / Alt+Page Down** for ⌥← / ⌥→; **Ctrl+Enter** for ⌘↩ and **Ctrl+Backspace** on an empty input for ⌘⌫; **F2**, Enter or a click for Return; and **Shift+F2** for ⌥E (Change editor above). Keep removes the thread, as on the Mac: the change is kept, still included, priced and voiced. Windows applies every change at Use, so a kept cut or fix shows as kept until then, like a kept voice change, instead of going into the project at Keep. A kept change keeps its words and its glyph with no change bar, offers only Undo, and Narrator reads ", kept" after it; Undo leaves it out, and including it again in the review's change list brings it back waiting, with a new thread.

**VoiceOver.** The thread is a group, "Talk to Claude about change {i}". Each turn reads "You: …" or "Claude: …"; the arrows are "Previous version" and "Next version" beside "Version 2 of 3"; a ✦ bubble reads "{words}, suggested by Claude"; the input is "Tell Claude what to change about change {i}". "✎ My own words" reads "My own words", selected while it is on; the input then reads "Your own words for change {i}". The transcript adds the custom action "Type your own words for change {i}" beside "Talk to Claude about change {i}".

#### 6.3.6 Rewrite flow

**Pre-pay phrase fit (3 November 2026, approved f12 grammar).** Every voice-change row adds a
muted mono duration line: `≈ {estimate} s · slot {slot} s`, then `· fits` only when at least
one video-duration option would be usable. A blocked row has a warning bar and the line
“Too long for its slot. A take won't fit the video.” Below it, inline **Ask for shorter**
and **Keep original words**; the quiet **Price it anyway** text action overrides only that
phrase's estimate. No dialog, provider call, or audio charge happens on an override.
If wording instead falls below the same gate's minimum usable length, say “Too short
for its slot. A take won't fit the video.” and offer **Use surrounding sentence** rather than asking
for fewer words. That footer reads “{n} phrase(s) need(s) wording that fits.”

**Natural pacing (3 November 2026, ADR-R38).** Before pricing, prefer 1.00× speech.
Automatic pace stays on the 0.01 grid in 0.90×–1.10× and moves only for an exact
Keep-source fit. Grow natural generated pauses within the speaker's measured limits,
then offer a safe source-video jump cut; never slow a phrase just to fill its slot.
The muted line reads `≈ 3.1 s · slot 3.9 s · fits` or
`≈ 3.1 s · slot 4.9 s · fits with a video cut`. Only non-default pace adds
`at 1.05× pace`. The complete phrase input and
fresh paid approval bind that pace, and the inline send/price disclosure repeats it.
For dialogue/v4, only 1.0× is supported. If pace cannot fit, the same too-long/too-short
wording recovery applies. Use surrounding sentence reviews the whole replacement and
source range inline, preserving excluded changes and paid takes; it does not approve a
charge. A changed-duration take's **Try another** repeats natural-first exact-fit matching from
its measured pre-fit trimmed length and the selected take's receipt pace, not the original
text estimate. A fresh quote and priced click are still required, including after another
retry quote or a speech-model change.

Duration choices are inline rows for each passage and take. Only valid choices show, and the first valid one is chosen at once (`autoChooseVideo` on both platforms; "Phrase cards show only controls that can act" below):

- **Keep source video duration** — “Adds {s} s of natural pauses in your room's sound. Speech keeps its pace.” Keep the existing verified-fit copy when no pauses are added; disable with the actual reason if natural pause capacity is insufficient.
- **Cut the video to this take** — “Removes {s} s of video at a pause, like a vlog jump cut. Speech keeps its pace.” Show only for a verified safe cut; the rest of the source window gets a 1.06× punch-in after the first jump.
- **Match video to this take's duration** — retain the retime factor and 1.12× crop disclosure. Acceptance prepares the actual composition for both changed-duration routes.

If no eligible boundary pair exists, the cut planner's reason is “No pair of quiet source boundaries can make this video cut clear of the window edges.” Quiet endpoints may surround source speech because the take replaces that audio; each stays in a wordless quiet run of at least 40 ms. Cut uses the take as spoken, without growing pauses to reduce the removed video.

Take detail reads `Take 1 · 3.1 s · 0.8 s shorter · natural pace 1.00×`.
Keep ADR-R36 footer blockers. Windows reports that video cuts cannot render yet,
preserving the saved audio, cut spans and edits without silently retiming them.

The footer counts unresolved included phrases: “1 phrase needs a shorter wording.” or
“{n} phrases need a shorter wording.” **Get Price · {k} phrase(s)** prices only included
phrases that fit or were explicitly overridden; hide the priced action at zero. When all
included phrases fit, the footer reads “Nothing paid yet.” The existing audio-price
approval remains a separate, explicitly priced click.

**Ask for shorter** sends a new text Rewrite of this scope with the shared feedback block
and fresh connector consent/approval checks. Its reply replaces the proposal, resetting
overrides as Ask again does. **Keep original words** excludes the existing change. After
payment, a selected take whose two video-duration choices are disabled also shows both
recovery actions. A new first take is **Make take · ≈ $x**, never **Try another**. Paid
audio remains retained under the normal discard confirmation; no recovery action buys
another take implicitly.

"Announce" means an accessibility announcement: macOS `.announcementRequested`, Windows `RaiseNotificationEvent`.

**Start.**

| Trigger | Result |
|---|---|
| **Rewrite** in the scope bar, Return in its field, ⇧⌘R / Ctrl+R, the sidebar row's **Rewrite**, or "Rewrite Clip {n}" in a menu | Runs Rewrite on the current scope with the field's text, or the default tone (§6.3.1 "Rewrite as") when it is empty. The panel opens in R1 |
| A "Rewrite as" chip: the scope bar's strip, the selection bar's strip, a clip row's Rewrite as ▾ or ⋯ › Rewrite As | Runs Rewrite at once on that place's scope with the tone's instruction, which the field then shows. A suggestion is kept first |
| ⇧⌘R / Ctrl+R on a word selection, or the transcript context menu's Rewrite | The default tone on the selection (see §4.3), else the field's text |
| **Type New Words…** (transcript context menu, a selection) | Opens the edit popover over the selection with its words. No AI. Saving opens the panel in R2 with one change |
| **Insert Words…** (a caret between words, Voice Lab on) | The same as Type New Words, with an empty field anchored at the caret. Hidden until Core can place an insertion (§13) |

- The connector consent (ai.md §4.8) appears before the first send per connector, worded for Rewrite. It is unchanged.
- A send on an API key, or on a CLI signed in with an API key, asks every time (R0b). Every other send starts at once (voice-lab.md §3.1).
- On Mac, a Rewrite on another scope keeps the open session until the new one opens. If the selection, the project or the AI choice changed while Rewrite got ready, nothing opens and nothing is sent, the open session stays, and the status bar says why until the next press: "Rewrite didn't start because the selection changed. Nothing was sent. Press Rewrite again." (or "…the project changed…", "…the AI choice changed…"); VoiceOver hears the same sentence. A close or a send of the open session in that moment says nothing.
- On Mac, opening and accepting a Rewrite use the same scoped input projection. Autosave or Save As (timestamp, writer, title and relative media path), tab choice, Motion/Demo commits, schema/extensions and Voice Lab asset catalogs do not refuse or discard unchanged text. The source transcript/media, pause settings, replacement segments and scoped cuts/corrections/clip bounds remain inputs; a selection also includes the pauses immediately before and after it. Edits outside the scope can finish while the request is in flight. An unavailable stale-connector retry closes the old session and says "Rewrite isn't available right now. Nothing was sent." instead of silently doing nothing.

**R0. No AI chosen** (`llm.connector` is unset)

- Headline: "Who should rewrite clip {n}?"
- A radio list of the connectors detected now, each with a status line:
  - "Claude Code (installed CLI)": "Signed in · Claude plan · no extra cost", or "Signed in · billed to the API key Claude Code uses", or "Not signed in. Run `claude` in Terminal and sign in."
  - "Codex (installed CLI)": "Signed in · ChatGPT plan · no extra cost", or "Not signed in. Run `codex login` in Terminal."
  - "Ollama": "{model} on this {Mac/PC} · free", or, on macOS v2, "Ollama isn't answering at {url}. Start it, then choose Check Again."
  - "Apple on-device" (macOS): "free · English"
  - "Anthropic": "your API key · asks before each send". With no key, a secure field "Paste your Anthropic API key" and **Save Key** appear under the row.
- Note: "Change it any time from the menu above the transcript."
- Link: **Check Again**, which runs detection again. Primary: **Use {name}**.
- With nothing detected: headline "No AI is set up yet". Body: "Rewrite needs an AI: an installed Claude Code or Codex, a local model, Apple on-device, or an API key." Link **AI Settings…**. Primary: **Check Again**.

**R0b. A send that asks first** (an API-key connector, or a CLI signed in with an API key; every send)

- On Mac v2, an inline approval row sits in the slot below the clip bar and pushes the transcript down (v5 f22–f22c). The right panel stays as it was until Send.
- Line 1: “Rewrite sends the {w} words of clip {n} to {provider} with your key.” A CLI on an API key names the CLI and says it is billed to the API key it is signed in with.
- Detail: “No audio or video. {model}. Asks before each send.” Note: “VoxClip can't tell what this costs. Check {provider}'s pricing.” The provider's pricing is linked; no price is invented.
- **Send** (accent), **Cancel**. On first use, one row combines the connector consent and the send: **Allow and Send**, **Not now**. A plan's first-use **Allow and Rewrite** stays neutral (ai.md §4.8).
- A missing key is entered and saved inline; saving makes no request and reveals Send. Return ignores repeat, a keydown before the row, and the first 0.5 s after opening or rewording. ⌘Return sends; Esc cancels and preserves the Ask text. Space plays. A billed button never receives focus automatically.
- Failures after Send appear in the Rewrite job's steps. **Try Again…** reopens this row; a rejected key offers an inline key field and **Save Key and Try Again…**. The Director thread job stays hidden until P1-09.
- Windows retains its native R0b confirmation until its v2 port.

**R1. Running**

- On macOS, a failed proposal keeps the Rewrite job with its existing R1x copy and recovery actions, including **Open Local Network Settings** and **Try Again** for an unreachable CLI. It selects Rewrite automatically only from Rewrite or Captions (including the default job); Voice, Context Demo, Motion, Export and other selected jobs remain untouched. A failure must never discard a recording, cancel a demonstration or clear a cue draft. The status item navigates back to Rewrite on an explicit user press, with the usual leave-job behavior. A connector returning cancellation without a user Stop is a failure: "The rewrite stopped before a reply was received. Try Again. Your edits are saved." Error reporting is bound to the still-open run's revision, including after asynchronous error formatting, not to whether its project or connector snapshot still matches. Try Again and the failed clip-bar action reopen with the current AI/model when the old connector is stale, using a fresh quote and consent route. The clip bar shows failure copy, glyph and accessibility state only for its current Rewrite scope; another scope has its normal new-Rewrite action. Declining consent retains the existing silent restore/close behavior. Successful replies compare the scope's actual inputs, not save timestamps, writer versions, relative media paths or the active tab. A successful reply that no longer fits an open run shows R3 instead of silently closing or restoring an older result. Explicit **Stop** still closes the session silently; a late reply or failure cannot reopen it or replace a newer Rewrite.

- Header "Rewrite clip {n}". Context line "{AI} · {model} · no extra cost" (or "· billed to your key").
- A quote line: "Asked: **Fix mistakes**, fix slips and repeats, keep my words, change as little as possible." For a typed instruction: "Asked: “{instruction}”".
- Headline: a spinner, "Rewriting clip {n}…", the elapsed `m:ss`, then **Stop**.
- Steps, each done, running or waiting, with a detail under each:
  1. "Read clip {n}" · "{w} words · {m:ss}"
  2. "Sent to {AI}" · "Text only. No audio or video." On a loopback local server or Apple: "Running on this {Mac/PC}" · "Nothing leaves it."
  3. "Waiting for {AI}…" · "Changes appear in the transcript when it answers."
  4. "Check that each change fits"
- Footer note by connector:
  - a CLI with a plan: "Sends the {w} words of clip {n} to {CLI} with your sign-in. Counts toward your {Claude plan | ChatGPT plan}."
  - a CLI with an API key: "Sends the {w} words of clip {n} to {CLI}, billed to the API key it is signed in with."
  - an API key: "Sends the {w} words of clip {n} to {provider} with your key."
  - a loopback local server or Apple: "Runs on this {Mac/PC}. Nothing leaves it."
  - a remote local server: "Sends the {w} words of clip {n} to {host}."
- **Stop**, ⌘. or Esc (Windows: Stop or Esc) cancels without changing anything and closes the panel. Cancelling is silent.
- Announce "Rewriting clip {n}" at the start.

The current connectors return one answer, so nothing streams: R1 waits until the reply arrives.

**R1x. Errors.** Headline "Couldn't rewrite clip {n}".

- Body: the `LLMError` user message (ai.md §5), then "Your edits are saved." Primary: **Try Again**, or **Try Again…** when the send asks first.
- Fixes that replace the body:
  - Signed out: "{CLI} isn't signed in. Run `claude` (or `codex login`) in Terminal and sign in, then choose Try Again."
  - CLI server unreachable: “{CLI} couldn't reach its server from VoxClip.” On Mac, a second line says “If it uses a server on your network, allow VoxClip in System Settings › Privacy & Security › Local Network, then try again.” Show the redacted first-line detail as secondary text, with **Open Local Network Settings** inline beside the existing **Try Again**. On Windows, continue with “Check your network or proxy, then try again.” and keep retry, without a settings action. AI spec §6.8 owns classification and timeout rules.
  - No key: a secure field "{provider} API key" with **Save Key and Try Again**.
  - Not running on macOS v2: "{server} isn't answering at {url}. Start it, then choose Try Again." The URL is the address attempted by the connector (Ollama or LM Studio). The clip bar and harness picker retain that same address; no send or edit occurs. Windows retains "Ollama isn't running. Start it, then choose Try Again." (LM Studio likewise.)
- Refused: "The model declined to rewrite this recording." Primary: **Ask for Something Else**, which focuses the field.
- Too large (voice-lab.md §8.1): headline "{Full take | Clip {n}} is too long to rewrite at once". Primary on Full take: **Find Clips**; otherwise none, and the close button closes. The body names the limit that was reached:
  - more than 3,000 entries: "Rewrite works on up to 3,000 words at a time. This {video | clip} has {n}. Choose a clip or select a passage.";
  - more than 20,000 bytes of text in 3,000 entries or fewer: "This {video | clip} has more text than Rewrite can send at once. Choose a clip or select a passage." No count is shown, because the word count is within its limit.

**R2. Proposal**

- Context line "{AI} · {model} · answered in {t} s".
- Headline "{c} changes" ("1 change"). Sub-line "{x} cuts · {y} fixes · {z} phrases in your voice". Zero parts are left out, and singulars are used where needed.
- The change list, in transcript order, one row per change. A row has a checkbox (checked means included), a kind glyph (waveform, pencil or scissors) and two lines:

  | Kind | Line 1 | Line 2 |
  |---|---|---|
  | voice | "“{new words}”" | "Your voice · replaces “{removed words}”"; an insertion reads "Your voice · new words" |
  | fix | "{Commas \| Spelling \| Capitals \| Punctuation} in “{text}”" | "Fix · text only, free" |
  | cut | "Cut “{removed words}”" | "Cut · free" |
  | voice, `checkThis` | as voice | "Check this: it adds something you didn't say.", as a warning with a warning glyph |
  | voice, refused by placement | as voice; no checkbox; excluded | The refusal copy (§13). Too close to a take edge reads "Too close to the {start/end} of the take to blend in. Re-record this sentence instead." |
  | voice, colliding with the change before it | as voice; no checkbox; excluded | "Too close to the change before it to voice separately. Edit them together or leave one out." |
  | voice, Voice Lab off or language uncalibrated | as voice; no checkbox; excluded | "Needs Voice Lab (beta)", or "Your voice works in English projects only for now.", as a warning |

- Unchecking a row restores the original words in the transcript (§6.3.5). Checking it applies the change again.
- Meta line: "AI voice: {v} of {limit} words · about {s} s", with "Takes ≈ ${x}" on the trailing side when Voice Lab is on and the price is known. The limit is min(60, 15% of the take's words), as in voice-lab.md §8.2.
- Voice row, when a consented voice exists: "Your voice is ready" · "{name} · made {date}", plus " from clip {n}" when it was made from this project. With more than one consented voice for the project's language, it is a pop-up, "Voice: {name}".
- Hint, once per app run and only while the edit popover is closed: "Click a change in the transcript to edit it. Nothing is paid for yet."
- Footer:

  | Case | Note | Secondary link | Primary |
  |---|---|---|---|
  | Voice changes included, no voice yet | "Next: make your voice from this clip. Once." | Apply free changes only | **Make Your Voice** |
  | Voice changes included, voice ready | "Sends the {z} new phrases and a short audio check to ElevenLabs with your key. No video." | Apply free changes only | **Make Takes · ≈ ${x}**, or **Make Takes…** when it confirms (at least $0.50, an unknown price, or crossing the monthly cap; voice-lab.md §3.1) |
  | Voice changes, Voice Lab off | "{z} phrases need your voice. Voice Lab (beta) makes it from this clip." | Turn On Voice Lab… | **Apply {k} Free Changes** |
  | Over the voice budget (advisory) | A note: "These changes re-voice {v} words, a lot for a {n}-word {clip \| video}. Long stretches in your voice can sound stitched; Rewrite goes on." The footer is the in-budget one. [Choose yourself…] opens [Change fewer words] [✦ AI suggestions] [Keep text fixes only] and the free-text field. | as in budget | as in budget |
  | Only cuts and fixes included | "No AI voice needed. Nothing is sent." | — | **Apply {c} Changes** |
  | Nothing included | "Check a change to apply it." | — | none; the close button closes |
  | No changes | Headline "No changes needed"; body "{AI} found nothing to change in clip {n}." | — | **Ask for Something Else** (focuses the field) |

- **Apply…** is one undo step named "Rewrite clip {n}". It announces "Applied {c} changes", closes the panel and moves focus to the first changed word.
- On Mac, when Voice Lab is off, a finished proposal with pending text fixes and included new words offers **Apply 1 text fix** or **Apply {n} text fixes** without closing Rewrite. The note says `Claude's new words ("hit", "packed") need your voice and aren't applied yet.` and shortens long phrases with an ellipsis. Applying the cuts and corrections leaves the new words pending and keeps the voice step available. The panel shows and announces "2 text fixes applied. 2 phrases left: they need your voice." ("1 text fix applied." and "1 phrase left: it needs your voice." in the singular). **Undo** undoes that one step and restores the open proposal. Where takes or a voice can be made in the panel, Get Price or Make Your Voice stays the primary action. Text-only proposals still use Apply and close.
- When timing blocks every voice phrase, **Apply {n} text fixes** keeps Rewrite open with the timing fix (**Ask for longer** or **Ask for shorter**) as the next step. A partial **Use {n} of {m}** applies the usable takes and closes Rewrite. The remaining phrases keep their recorded audio; **Bring back** restores their saved proposal without asking Claude again. **Make Takes** can reuse the remaining paid takes and prices only their word checks, even while Undo retains the original take review. Undo still restores that review if the reopened draft has only been priced, not run.
- Before or after applying text fixes, **Leave Claude's new words out…** asks inline; **Keep working** (Return or Esc) dismisses it without changing the proposal. **Leave them out** applies any pending text fixes as one undo step and closes the panel; reopening Rewrite on the same scope brings back the new words without asking Claude again.
- On Mac, the transcript shows “Claude's rewrite of clip 1 wasn't applied.” above that clip's header, or at the top for “the full take” or “these words,” while the scope has a wholly unapplied draft and Rewrite is closed on it. After a partial Use, it shows “1 phrase of Claude's rewrite of clip 1 wasn't applied.” or “{n} phrases of Claude's rewrite of clip 1 weren't applied.” and announces “Used {k}. Bring back the other {n} from the transcript.” (“the other phrase” for one). **Bring back** (also first in the clip's **Rewrite as** menu) restores the proposal without asking Claude again; **Discard** forgets the proposal but keeps paid takes.
- **Automatic fixes** (voice-lab.md §8.2.2). Stuck states resolve themselves; chips are the fallback.
  - Under Get Price's priced button: "Automatic fixes may spend up to ${X} more.", X = max($0.10, the price). That approval covers them; the monthly cap still applies.
  - After takes run, each stuck phrase is fixed with no click, one at a time, with one live line per phrase ("Fixing phrase 1: asking {AI} for a shorter wording…", "Fixing phrase 1: trying another take…", "Fixing phrase 1: making a take of the new wording…") and one **Stop** in the headline for all of it. Stop keeps every take made so far and shows the chips.
  - When done the panel is the normal "Listen, pick a take, then use them." with the best passing take chosen and its video duration chosen; Use is the one action left.
  - At most 3 rounds per phrase. Then "Phrase {n} kept your original audio after 3 tries." [Undo] [Try another for phrase {n}]: no take of it is used, every take stays listed, its text fixes still apply.
  - Past the cap the footer's primary is **[Keep fixing · ≈ ${y}]**, which approves that step.
  - While fixes run the chips wait under **[Choose yourself…]**; they show after Stop, at the cap, or for a phrase whose rounds ended.
- **The takes footer always names the next step**: "Phrase {n} is being reworded…" / "… is being fixed…", [Keep fixing · ≈ ${y}], "Fix phrase {n} above.", "Choose a take for phrase {n}.", the Use button, or, with every phrase kept as recorded, **[Apply {k} text fixes]** (or [Done]), which completes the Rewrite without asking to discard takes. Past those it names what Use waits for: a priced take to approve (its button), "Preparing the matched video…" (prepared again whenever a selection change cleared it, also after lip sync's own preparation refused one, and **[Prepare Video Again]** after a failure) or "Checking takes…". A join advisory never waits for the user (ADR-R39). While another phrase's take waits for its click (ADR-R37), Use names what it applies, **[Use 11 of 12]**, beside "Phrase 12's take waits for your pick; Use keeps its original words.". It never shows "Making takes…" while nothing runs, and never a status alone.
- **Windows whole-take voice** (#13). In Rewrite for Full Take and clips, **How should it sound?** offers **Only the changed phrases** and **The whole take in your voice, lip-synced**, even with no Rewrite changes. **Check whole-clip price** prepares a quote; **Revoice Whole Take · ≈ $x** is the click that approves it. With saved voice, **Check lip-sync price** offers **Continue Lip Sync · ≈ $x**, or **Recover lip sync · No new charge** when no new request is needed. Over the upload limit: "Lip sync takes up to 5 min. Make a clip first." The Windows voice safety check still gates generation; while it is unavailable, the option says "The Windows voice check isn't available yet." During multipart upload, show "Uploading for lip sync · part {n} of {total}". If the upload fails, say "The upload didn't finish. fal.ai didn't charge for this lip sync. Your voice and any earlier paid picture are saved."
  - **Use whole take** and **Compare with Your Recording** stay visible, with an inline reason when disabled. Before a result: "Make a lip-synced take first." While a step runs: "Wait for the current voice step to finish." A stale result says "The take or voice changed. Your paid work is saved." Playback can say "Preview isn't available."
  - After Use: "Your whole take is lip-synced. Redo makes a new version. The one you have stays until you click Use on the new one." **Redo Voice and Lip Sync** and **Redo Lip Sync Only** prepare an inline price for one approving click. Both use sync-3; **Redo Lip Sync Only** reuses the saved voice. **Back to My Recording** restores the original sound and picture without deleting paid work. **Revoice Whole Take, with Lip Sync** and **Redo Voice and Lip Sync** in Ctrl+K and the clip menu reveal the panel with the option selected, without spending.
  - **Settings → Providers & Keys** shows one inline notice for the current fal.ai key if cleanup of a finished result was denied: "This fal.ai key can't delete finished results. Your video stays on fal.ai until it expires. Use a key with the FULL preset to delete it." The result stays usable and the notice is remembered only while VoxClip runs.
- **A matching voice for this video** (2026-11-06, voice-lab §6.13, ADR-R45). Each video can get its own voice, made from its own verified speech, so takes sound like that recording.
  - **The question, once.** While Settings has no answer, a Rewrite with phrases in your voice shows one card at the top of the panel: "Make a matching voice from this video? Your takes will sound like this recording. The previous video's voice is removed. Only your clearest speech from this video is sent to ElevenLabs; no video." with **[Match this video · free]** (the catalogue's price; with none, "price unknown" and a line saying the price list has none) and **[Use siim]** (the anchor's name). The answer is remembered and the card does not come back. It is never shown beside paid takes. ✦ Make it postable and ✦ Claude does it all show it too but never press it: they go on with the anchor until the user answers.
  - **Making it.** With the answer "match", the voice is made before the video's first price: "Finding your clearest speech in this video… Nothing is sent yet.", then "Making a matching voice from {amount} of this video in your ElevenLabs account…". After that the card goes, and the voice choice starts on "siim · {video} (VoxClip)". It is free, its click was the opt-in, and the price that follows is for the takes. Claude mode does the same with no card.
  - **Too little speech.** "This video has only {n} of your own clear speech, so takes use siim. A matching voice needs 30 s." This is said once, in the first Rewrite that finds it. A failure says "Couldn't make this video's voice. {reason} Takes use siim." with **[Try Again]**.
  - **Windows** (2026-11-06). Built with the Mac's copy and rules: the card at the top of the panel ([Match this video · free] [Use siim], the line saying what is sent, the making, too-little and failure lines with [Try Again]), the voice made at the start of Get Price before any price, ✦ Make it postable and ✦ Claude does it all never pressing the card, and Settings › Voices "Each video" (the answer, the video's voice, an owed removal with [Retry now], the match lines). Not shown yet: it all sits behind the closed Windows speaker check (`WindowsNativeParityVerified` false), so no card, row or voice appears and Rewrite keeps the voice it had until that check is verified (apps/windows/CONTRACTS.md).
- **How should it sound?** (Mac, voice-lab §8.14, ADR-R46; approved "Whole Clip, Always" mockup). The inline Voice card sits at the top of the panel in Full Take and in clips, even with no changed words. A pick stays with the proposal it answered; a new proposal or Undo Whole Clip clears it. Claude mode's patch writes no pick (voice-lab §8.17 item 3). Once whole-take voice starts, the card owns the actions and the panel footer is empty: Running has Cancel, Review has Use Whole Clip, and Stopped has its chips.
  - **Choose.** "Voice · Full Take · 0:34" (or "Voice · Clip 7 · 0:31"), then "How should it sound?" and two options:
    - "Only the changed phrases": "{n} phrases in your voice · your recording stays · ≈ $x". With no changes: "There are no changed phrases."
    - "The whole take in your voice, lip-synced": "One voice for all {time}, no seams · voice ≈ $x + lip sync ≈ $y". It voices the words as edited. The line above the button says "Sends the script to ElevenLabs, then {time} of video and the new voice to fal.ai."
    The primary follows the pick: **Make Takes · ≈ $x** or **Revoice Whole Take · ≈ $y**. The latter approves one take and one word check per part, then lip sync, with no retry reserve. Both use the selected authorized voice without a second speaker check; source speech, words and joins are still checked. Beyond the upload limit the whole-take option and its button stay visible and disabled: "Lip sync takes up to 5 min. Make a clip first." Every disabled action names its reason inline.
    When Rewrite can replace a used whole-clip revoice, it disables “Only the changed phrases” and says “Rewrite starts from your recording’s words. The earlier revoice stays until you use the new one.” When the new plan cannot replace the earlier revoice together, show “This part was already revoiced. Undo that revoice to rewrite it.” with a free **[Undo]**, before showing a price.
  - **Running.** "Revoicing the whole clip 0:42" and the step list, each line with its price on the right ("free" for Script and Fit):
    - ✓ Script · 74 words, your edits applied
    - ✓ Voice · 0:30.6 in siim · DJI 0011 · one take
    - ✓ Fit · 0:30.6 for 0:31 of video, video matched (−1.3%). The video is the clip as edited, its cuts and tightened pauses applied (ADR-R46). A shorter voice reads "Fit · 0:27 for 0:31.4 of video, laid out on the clip's pauses (−14.0%)": it is laid out with pauses at sentence ends and never reworded longer. Only a voice too long for the clip reads "· asking for a shorter wording (≈ {n} words)". The voice is kept as generated; a shorter one first speeds the picture up evenly, to at most 1.2×, and the line names it: "Fit · 0:20.2 for 0:31.3 of video, picture 1.20× and laid out on the clip's pauses", or "Fit · 0:28 for 0:31.3 of video, picture 1.12× to fit" (2026-11-08, ADR-R46 "Your own pace"). While Fit matches the picture and checks the lip sync it reads "… · matching the picture"; it shows ✓ only once the lip sync can be offered.
    - ◐ Lip sync · fal.ai sync-3 · usually 1–2 min, with a progress bar. Advance it as each upload part is acknowledged. An upload failure says "Stopped before submitting a lip-sync job. {reason} fal.ai didn't charge for this lip sync."
    The foot reads "You can keep editing other clips." with **[Cancel]**, which keeps the clip.
  - **Review.** "✓ Whole clip revoiced · 0:31 · ≈ {spent} on your keys", then [▶ Play], [A / B with your recording], and the foot "Undo keeps your original audio and video." with [Undo] and the primary **[Use Whole Clip]** (one undo step).
  - **After Use.** "✓ Whole take in your voice, lip-synced", with model, spend and date, then [Play It] and [Compare with Your Recording]. **[Redo Voice and Lip Sync · ≈ $x]** makes a new version from the current words. **[Redo Lip Sync Only · ≈ $y]** keeps the saved voice and prices only the new sync-3 picture. Both work after reopening the project, including a take saved with lipsync-2. Opening, playing or exporting it does not send or buy anything. "Redo makes a new version. The one you have stays until you click Use on the new one." [Back to My Recording] brings back the original audio and video without deleting paid assets. A stopped redo offers [Keep the Earlier Version]; on Review the foot reads "Undo keeps the earlier version."
  - **Shortcuts.** The palette finds these actions on "revoice", "voice" and "lip"; a clip's context menu includes [Revoice Whole Clip, with Lip Sync] and [Redo Voice and Lip Sync]. The shortcuts open the Voice panel with the option picked and spend nothing.
  - **Stopped.** A cancel, a failure or a voice that can't fit shows the steps, the reason, and any spend so far. Try Again shows a separate price for work still needed. Its chips are **[Try Again · ≈ $y]** and [Voice Only the Changed Phrases]: never a dead end.
    - **A voice that can't fit** reads "The new voice runs 0:40 for 0:31 of video, longer than the clip can hold." A shorter wording whose estimate still runs too long is never voiced: "The shorter wording would still run about 0:35.3 for 0:31 of video, so no new voice was made."
    - After either one, while the clip's words are unchanged, **[Voice Only the Changed Phrases]** is the primary and [Try Again · ≈ $y] comes second, because trying again would meet the same fit (2026-11-08). Once the words change, Try Again leads again.
    - **A picture that can't be matched** stops at Fit, before any lip sync: "Part 1's picture can't be matched to its voice on the clip as edited. Nothing was sent for lip sync." or "The picture couldn't be matched to the voice: {reason} Nothing was sent for lip sync." A lip sync that can't start on this Mac says what failed: "Couldn't lip sync: This part cannot be prepared for lip sync. Your original video is unchanged. Nothing was sent to fal.ai." (or "Lip sync needs your fal.ai key."). Never the generic "The job could not be completed." for a reason the app knows (2026-11-08, MVP45).
    - **A billed lip sync that failed** (fal.ai accepted the job; 2026-11-09, MVP46) says what happened and what fal.ai charged: "Couldn't lip sync: fal.ai's video came back 0.2 s shorter than the voice. fal.ai accepted the job (estimated cost: {amount}). Try Again checks the same job for free." The spent total and "Spent so far: {spent}." include that charge. While the result is kept (the file, or a request ID fal.ai still answers) the chip is **[Try Again · free]**: it re-imports the result and pays nothing new; if nothing can be recovered it says so and the next Try Again is priced again. A failure before submission adds no lip-sync spend. If queue acceptance is unknown, show that uncertainty, suppress the paid retry, and keep the quote out of known spend.
    - After a stop that would fail the same way again (those above, a part that can't be placed), the only chip is **[Voice Only the Changed Phrases]**: no priced Try Again. After a provider failure, **[Try Again · ≈ $y]** leads; when the same failure comes twice in a row, **[Voice Only the Changed Phrases]** becomes the primary and Try Again comes second. A voice stop names the part and the check that failed. Verified parts of the same script are kept; the retry price includes only unfinished parts and any lip sync still needed. Spent so far is shown separately. Picture matching runs again after the voice is ready.
    - **The same part fails the word check twice:** “Part {n}: The word check failed twice for these words with this voice.” Name any verified parts kept. Show **[Voice Only the Changed Phrases]** and **[Edit the Words]**, both free, and no Try Again for those words and voice. On a changed-phrase card, show the same reason with **[Edit the Words]** (opens My words) and [Keep original words].
    - **The stopped card's actions** (2026-11-21, amends ADR-R46's stopped actions; voice-lab §8.14 item 6). The first is the primary, and every one can succeed:
      1. Use failed: **[Try Use Again · free]** [Voice Only the Changed Phrases].
      2. A lost submit answer: **[I Checked fal.ai · Lip Sync Again · ≈ $x (fal.ai may charge twice)]**, or "· free" when that lip sync is already paid over this voice and picture, then the patch. Only the user's click starts it.
      3. The paid voice no longer matches: after Undo (or the voice chosen again) **[Try Again · …]**; without a fal.ai key **[Add fal.ai Key…]**; otherwise **[Start Over · ≈ $y]**. The patch comes second. Start Over prices the clip as it is first: over the clicked price nothing is let go or paid, and the button shows the new price for its own click. The card prices a stopped clip again when its script changes.
      4. No voice chosen, Voice Lab not ready, a project that can't be edited now, or an edit of the clip since the Rewrite: the patch only, until that cause changes; then Try Again comes back.
      5. A shorter wording waiting for its click: **[Voice the Shorter Wording · ≈ $y]** (the new voice with the lip sync still due).
      6. A Fit stop a shorter wording could pass: **[Shorter Wording · free]**, only while a round is left and an AI is connected; otherwise the patch only.
      7. Otherwise **[Try Again · ≈ $y]**, only when a retry can pass.

      After a Fit stop over the same script, or the same stop twice, the patch comes first and the other action second. **[Use the Voice Without Lip Sync · free]** comes just before the patch whenever a paid voice for this script can't be lip synced (the run stopped at the lip sync, or at Fit on the lip sync's own check): it puts the voice in as ordinary voiced phrases over the matched picture, with no lip sync (lead decision). The patch reads **Voice Only the Changed Phrases (drops the paid voice)** while a paid voice or paid parts are still held; a voice let go by Start Over counts only in Spent so far.
    - **Its lines** (2026-11-21):
      - Edited: "You edited Clip {n} after its voice was made, so the paid voice (≈ $x) no longer matches. Undo the edit to use it, or start over, which pays for the voice again."
      - Voice switched: "You chose another voice after Clip {n}'s voice was made, so the paid voice (≈ $x) no longer matches. Choose the voice it was made with again to use it, or start over, which pays for the voice again."
      - No voice: "Make your voice in Rewrite first. Nothing was sent."
      - Voice Lab not ready: "Voice Lab can't make takes for this Rewrite yet. Nothing new was sent."
      - Locked: "This project can't be edited right now (its media or transcript isn't available), so the whole clip can't go on. Nothing new was sent."
      - Edited since the Rewrite, nothing paid: "You edited Clip {n} after this Rewrite was made, so its changes may no longer fit. Nothing was sent. Undo the edit to go on, or send the Rewrite again."
      - A shorter wording waiting: "A shorter wording of {n} words fits the clip. Voicing it is a new voice (≈ $y with the lip sync)."
      - Too long before paying: "The script would run about 0:35.3 for 0:31 of video, and no shorter wording came back, so no voice was made."
      - Lip sync gone at Use: "The paid lip sync is no longer on the clip's parts, so nothing was put in. Try Again puts it back for free."
      - Cancel after fal.ai finished: "Cancelled. fal.ai finished the lip sync (≈ $x); it's kept, so Try Again is free."
      - Voice without lip sync failed: "Couldn't put the voice in without lip sync: {reason} Your clip is unchanged."
      - Used without lip sync, the card's done line: "✓ The whole clip's voice is in your clip, without lip sync. Undo takes it back."
    - **Undo after Use** (Mac, 2026-11-21). Use Whole Clip and Use the Voice Without Lip Sync are Rewrite's own commit: the panel stays on the card with its done line ("✓ Whole clip revoiced and in your clip. Undo takes it back."), never R3. The editor's Undo (⌘Z) of that step, with Rewrite open, puts the card back where Use was clicked (Review, or the stop Use the Voice Without Lip Sync was clicked on), its paid voice and lip sync kept and unused again: Use puts them in again for free, and closing asks first ("Closing Rewrite"). Redo puts the commit back and the card's done line shows again.
    - **After a relaunch** (Mac, 2026-11-21; voice-lab §3.5 item 9). A whole clip paid for before VoxClip quit or crashed comes back on its card as a stop, its Script step done, saying what is kept, then "Spent so far: {spent}.": "Your paid whole-clip voice and lip sync from before VoxClip closed are kept." ("Your paid whole-clip voice from before VoxClip closed is kept." when no lip sync was paid) when the journal gives every part back; "{k} of the {n} parts of your paid whole-clip voice from before VoxClip closed {is | are} kept." when it gives some back; "Your paid whole-clip voice from before VoxClip closed can't be put back." when it gives none. The line under it follows the voice chosen now, and its price is the one on the button:
      - Its own voice chosen (the voice and model it was made with), every part back: "Try Again puts it back for its word checks (≈ $x), without voicing it again." ("… back for free, …" when the checks cost nothing). **[Try Again · ≈ $x]** [Voice Only the Changed Phrases (drops the paid voice)]. Try Again adopts the paid parts, re-imports the paid lip sync without paying again, and keeps everything paid before in Spent so far.
      - Its own voice chosen, a part the journal can't give back: "Try Again puts back {k} of its {n} paid parts for their word checks, voices the other part (the other {m} parts) again and lip syncs the clip again (≈ $x)." or, with none back, "Its paid parts can't be put back, so Try Again voices it again and lip syncs it again (≈ $x)." **[Try Again · ≈ $x]** prices each part (a word check, or a new voice and its word check) and a new lip sync, since the paid one was made over the old audio. The click pays no more than that.
      - Another voice chosen, or none: "The voice it was made with isn't chosen now, so it can't be put back. Nothing was sent. Start Over pays for a new voice." **[Start Over · ≈ $y]** ([Add fal.ai Key…] without a key) [Voice Only the Changed Phrases (drops the paid voice)]. The Voice picker stays a picker, and choosing the voice it was made with brings Try Again back; once it is chosen the voice locks, as over any paid work.
      - When the price to put it back rose before anything was sent: "The price to put your paid voice back changed. Nothing new was sent. Review the new price before retrying.", and Try Again carries the new price for its own click.
  - **Mockup line not built.** "Remembered for Claude mode · change in Settings › Voices" is left out: Claude mode decides on its own (§6.7), and Settings has no control for it.
  - **Windows** (2026-11-07). Not built yet: Windows opens, saves and discloses revoiced projects and holds the card's rules, script, fit and prices in Core, but shows no card and runs nothing (voice-lab.md §8.14).
- **Not your voice here** (2026-11-05, voice-lab §6.9, ADR-R40). The use-time voice check can block a phrase before anything is sent. It blocks when the speech nearest the phrase doesn't sound like the voice owner, or when there is too little of that speaker's speech to check. The phrase is then settled for this Rewrite. No retry changes the result, so nothing loops.
  - **The row** says the stop once, as its status line: "This doesn't sound like the voice owner. Voice Lab is only for your own videos. Nothing sent for this phrase." or "There isn't enough speech near this phrase to check that it's your voice. Nothing sent for this phrase." Under it are two inline actions: **● Say it myself** (opens the phrase's recorder; the user's own recording needs no clone) and **Keep as recorded**. It has no expression, price or Try another control.
  - **Checked before the price** (ADR-R41). Get Price runs the check for every phrase first, on this Mac and free, so a blocked phrase is settled before any price or approval covers it; the step reads "Checking it's your voice…". Phrases that sound like the consent recording teach the check this video's voice first, so the creator's other phrases in the same room pass too. The phrase row that passed that way says nothing extra; the spend line may read "Nothing paid yet. Matched your voice from this video."
  - **The run goes on.** The other phrases are voiced as usual. A later plan of the same Rewrite never prices the phrase again; a new reply or Ask again judges it afresh.
  - **The footer** counts and prices only the phrases that can be voiced. "Get Price · {n} phrases" leaves the blocked ones out, and "{n} phrases fit" never shows beside a block. With takes to use, **[Use {k} Takes]** adds the line "Use keeps phrase {n}'s original audio." With nothing left to price, the one primary finishes the Rewrite: **[Apply {k} text fixes]**, or **[Done]**, keeps the blocked phrases as recorded. Its note reads "Phrases {n} and {m} keep their original audio. Nothing was sent." No priced button shows.
  - **Every phrase blocked.** The stop is said once at the top of Rewrite, as a card with **● Say it myself** (the first phrase) and **Keep all as recorded**. Each row then reads only "Not voiced. Nothing sent."
  - **A source that can't be read** as the project says (the selected range is not inside the source audio, no audio track, an unsupported rate or format) is not priced again either. The footer says the problem once, adds "Nothing was sent; your original audio is kept.", and offers the same finishing primary.
  - **✦ Make it postable and ✦ Claude does it all** keep a blocked phrase as recorded with no click, and the rest go on. When nothing is left to voice, they apply the Rewrite's text fixes, if it has any, and end it. The review row reads "Kept your words for “…”" with "It doesn't sound like your voice here, so nothing was sent." (plus "Its text fixes are applied." when it did). A rewrite that voiced the rest says "1 phrase kept as recorded: it doesn't sound like your voice there."
  - **Windows** (2026-11-06). The phrase's card says "Phrase {n}: " and the stop once, with **● Say it myself** and **Keep as recorded**, and no price or Try another. The footer's one primary is **Keep Original Audio for Phrase {n}**, then **Use Reviewed Takes** (or **Apply {k} text fixes** / **Done**). Get Price and Make Takes hide once every phrase is settled. Use keeps blocked phrases as recorded in the same click, and when every phrase is blocked one card at the top says so. Get Price runs the check first, after each phrase's quote and before any price shows ("Checking it's your voice…"), and a phrase matched only through this video says "Nothing paid yet. Matched your voice from this video." While the Windows speaker check is closed (voice-lab §6.6) the check finds every phrase unchecked, so nothing is blocked or learned before the run's own guard.
- **Phrase cards show only controls that can act.** One status line says what happens next: "Takes start after you approve the price.", "Making takes…", the live fix line or the phrase's one-sentence reason. Video duration and lip sync appear once a passing take is selected; only valid choices show, the first valid one is chosen, and it reads "Video: keep source video duration" with [Change] only when another is valid. The quote's marks sit on its first and last words. A voice that can't change reads "Voice: {name}", not a disabled picker. Use surrounding sentence, Ask for shorter/longer and the per-phrase priced Try another appear only among the fallback chips.
- **Next steps** (voice-lab.md §8.2.1). No stuck state is a dead end: each shows chips under the list, and the stuck area ends with exactly one "Tell the AI what to do instead…", scoped to every stuck phrase. A chip that acts on one of several phrases or changes names it.
  - Over the voice budget: as in the table above.
  - A change the estimate holds back from takes: the footer names it, "Change {n} needs a shorter wording before takes.", with **[Keep My Words]** as its primary when nothing else can be priced; its row keeps Ask for shorter/longer, Keep original words, Use surrounding sentence and Price it anyway, and the chips add the ✦ suggestions. It shows only while the one free fit runs or after Stop: the fit keeps a still-long change as recorded by itself (ai.md §12.9), and once takes are paid the estimate holds nothing back.
    - A change already voiced, one whose phrase has a take that passed and fits its slot, is never held back: the speaking-rate recalibration from measured takes re-estimates only phrases not voiced yet, so it never blocks a voiced phrase, its row or Use. The measured take is that change's timing from then on.
    - Once takes run, the resolver handles a held-back takes-plan phrase by itself: it rewords it from its closest measured take and makes a take of the new wording, as for a take too long.
  - A phrase whose takes all failed: one plain reason, "Phrase {n}: Take {k} runs {m} s for a {s} s slot, too long to fit." / "… the word check heard different words in every take." / "… no take sounded enough like your voice." / "… too short to check your voice on its own words." [Try another] [Keep original words] [Use surrounding sentence] (when it can widen) [✦ …], each "for phrase {n}" when there are several. Keep original words keeps every paid take.
  - A refused surrounding sentence: "Change {n} at {m:ss}: Its whole sentence can't fit inside this clip. …" [Leave out this change] [Voice just the changed words] (when its own window is valid) [✦ Rewrite without changing the sentence around it] [✦ …]. Once automatic fixes are armed this resolves itself in that order.
  - A takes plan that could not be made: "Phrase {n} is too close to phrase {m} to voice separately." [Keep original words for phrase {n}] [Keep text fixes only] [✦ Merge with phrase {m}] [✦ …]; the merge is sent once automatically; other failures name themselves with [Get a fresh price], [Choose durations], [Spending limit…] or [Use {k} Takes]. The footer then reads "Phrase {n} needs a fix above." (or "Fix the problem above to go on.") with no price, and always with its step forward as the primary: [Keep Original Words for Phrase {n}], [Choose Durations], [Voice the First {n} Changes], [Get a Fresh Price] (no paid takes), [Done] (nothing to voice) or, once takes are paid, [Keep My Original Audio]. Never "N phrases fit" beside Get Price while the plan is refused.
  - **A take that can't go into the video** (its render recipe or the project refuses it, at Use or while its cut or matched video is prepared): that phrase keeps its original audio with one line, "Phrase {n} couldn't be made part of the video, so it keeps your original audio.", and Use goes on with the rest. Use attributes the refusal to the recipe builder's phrase, or else to the phrase whose leaving out lets the others in. When none is left, the footer finishes the Rewrite ([Apply {k} text fixes] or [Done]). Never a Review card whose only button repeats the failure (MVP32 Clip 7).
  - **A take that can't fit its place.** No video duration carries the take: it is too short to keep the source even with silence and room tone and has no clean cut, it is too long to keep the source and would put the matched speed outside 0.80×–1.25×, or its duration can't be mapped to the source video. That phrase keeps its recorded audio with one line, "Phrase {n}'s take can't fit its place in the video, so it keeps your original audio." ("The takes of phrases {a} and {b} can't fit their places in the video, so they keep your original audio."), said once and with no click, and Use goes on with the rest. A take no duration can carry is never offered as [Choose Take {k}]. A take far too short is never reworded longer, which would only pad (ADR-R42). A take too long is left to the automatic fixes while they are armed: they reword it shorter, wait on [Keep fixing · ≈ $y] at the cap, or after Stop leave the row's own steps and the footer's [Keep Original Audio for Phrase {n}], whose note reads "Phrase {n}'s take can't fit its place in the video."; their rounds end in the same keep. ✦ Make it postable and ✦ Claude does it all settle it the same way, and their review row reads "Kept your words for “…”" with that line. **Windows (2026-11-06)** settles it the same way, with the same copy, and its Make it postable driver keeps it with no click.
  - **A duration a take allows but nobody chose.** The phrase card chooses the first valid duration as it is drawn; when it hasn't yet (a lip sync holds the phrase, so changing it first asks to discard the lip sync), the footer reads "Choose the video duration for phrase {n}." with that choice as its primary: [Keep Source Duration for Phrase {n}], [Cut the Video for Phrase {n}] or [Match the Video for Phrase {n}]. It never asks for a duration no control can choose.
- **Every footer moves forward.** While nothing runs, every Rewrite footer has a primary that moves forward, or Done; a note alone ("Fix the problem above", "needs a shorter wording", "Choose the video duration…") always comes with the control that does it (the Rewrite smoke's I10).
  - A failed Rewrite (R1x with a message): [Back to the changes] when a proposal was replaced, and the field.
  - R3, and a re-ask whose reply came too late: the field; a late or stopped re-ask also shows its line and [Ask again].
  - Chips are bordered capsules that wrap at any column width. An AI suggestion starts with ✦, and VoiceOver reads "Suggested by the AI: {label}". Its label is display text only; clicking sends its instruction.
  - An AI chip or the field re-asks in this session, scoped to its phrases. The headline reads "Asking {AI}: “{label}”" with Stop, and the list waits. Only those phrases can change: every other change, edit, quote and take stays. Afterwards a line says what happened ("{AI} reworded phrase 2.", "Kept your original words for phrase 3.", "Stopped. Nothing changed.").
  - A chip that would discard paid takes asks first with the inline Discard Changes / Keep Working question. No chip is a pop-up.
- **Stale paid takes** (Mac, 2026-11-21; voice-lab §8.15). Only the user's own edits to what the takes are made from make them stale: never a save, the tab, music, captions, colour, motion, clip controls or the AI. A stale plan keeps its paid takes, listed, and they still play: listening is free. Try Another, Make Take and the phrase's lip sync wait until the plan is current again. Use says what changed and the way back:
  - "{Subject} after these takes were made, so they can't go in as they are. {Your {n} paid takes (≈ ${x}) are kept}: {way back} to use {them}, or discard {them} for a fresh price." By cause, the subject and the way back are: "The words or cuts in clip 1 changed" (or "in the full take", "These words or their cuts changed") → "undo the edit"; "The words beside clip 1 changed" → "undo the edit"; "A change these takes voice was left out" → "include the change again"; "Another voice was chosen" → "choose the voice they were made with again"; "Another voice model was chosen" → "choose the model they were made with again"; "Voice Lab's Rewrite settings (ElevenLabs consent or region) changed" → "change them back".
  - Busy: "Rewrite is still working on the wording, so these takes can't go in yet. {Kept}; use them once it finishes." Locked: "This project can't be edited right now, so these takes can't go in. {Kept}."
  - With nothing paid: "{Subject} after this price was made, so nothing was paid. Get a fresh price for the changes as they are." A plan's own check with no cause to name: "The words, cuts, voice or model changed after these takes were planned, so nothing more was sent for them."
  - On a stale Use, a change left out, an edit beside the scope that moved the takes' windows, or a Make Takes refused over stale paid takes, the footer asks with that line, **Keep Working** (the default) and **Discard Takes**, which drops the plan with its takes, lip sync and sentence and prepares a fresh price. An undo, the voice or the setting back makes the takes current again and the question goes. Never asked in R3.
  - A paid take that lands while the plan is stale is kept with the phrase's takes, never chosen automatically, and chosen by a click once the plan is current again. A line under the phrase's take buttons names it: "Take {n} made before your edit", or "Takes 1 and 3 made before your edit". Each such take's VoiceOver label ends ", made before your edit", and its tooltip adds "It was made before your edit: undo the edit to use it." A whole clip's parts made this way are its own again after the Undo, with no click (voice-lab §3.4 item 9).
  - **Windows** shows the line for moved windows, "The words beside {these words | clip {n} | the full take} changed after these takes were made, so they can't go in as they are. {Your paid take is kept | Your {n} paid takes are kept}: undo the edit to use {it|them}.", and has no Discard Takes yet.
- **After a relaunch** (Mac, 2026-11-21; voice-lab §3.5). A Rewrite holding unused paid work is saved beside the project's Voice Lab data as it is paid. When VoxClip closed with it unanswered (a crash, a forced quit), opening Rewrite on the same scope, while its words, cuts and pauses read as they did, shows the proposal again with no AI call: its changes, their inclusions and the kept wordings as the creator left them. A scope edited since starts a new Rewrite as before, and the saved one waits for an Undo.
  - Under the changes, when the journal can still give the paid takes back: "Your paid take from before VoxClip closed is kept: Make Takes uses it again and pays only for the word checks.", "Your {n} paid takes from before VoxClip closed are kept: Make Takes uses them again and pays only for the word checks.", or, when some are gone, "{k} of your {n} paid takes from before VoxClip closed {is | are} kept: Make Takes uses {it | them} again and pays only for the word checks." It names only the takes that can still come back (no failed check, under 60 days); with none, there is no line. **[Make Takes · ≈ $x]** then prices only the word checks.
  - An instruction in the Ask field other than the default or the one the proposal answered waits: "“{instruction}” waits: Rewrite Again asks it, and asks first before your paid work goes."
  - Make Takes clears both lines. VoiceOver hears the first line, or "Your Rewrite from before VoxClip closed is back.", then the waiting one.
  - Until Make Takes adopts them, the takes the line names are unused paid work: closing, Rewrite Again and a change of the proposal ask first, as over any paid takes ("Closing Rewrite"), naming them ("Close Rewrite and discard 1 paid take (≈ $x)?").
  - A whole clip comes back on its card ("How should it sound?", Stopped, "After a relaunch"). With its own voice selected and all parts kept, **Play Saved Voice** plays the local parts in order; **Stop Preview** ends playback. Nothing is sent. If playback fails, show “Couldn’t play the saved voice. Nothing was sent.” If interrupted after provider acceptance, say “Your paid voice is kept. Lip sync was submitted before VoxClip closed. Try Again checks that job without paying for lip sync again.”
  - The saved Rewrite stays until Use or an explicit Discard, so a crash at any step before Use (Make Takes priced, the takes paid, picking takes) brings it back the same way. After a full Use (Use Takes, Use Whole Clip, Use the Voice Without Lip Sync) nothing comes back: the work is in the project. After a partial Use Takes, only the unapplied work comes back.
  - Undo after Use Whole Clip with Rewrite still open on the card puts the card back on Review ("How should it sound?", "Undo after Use"), and its paid work is saved again: after a relaunch it comes back on its card for its word checks, with the lip sync re-imported.
  - On Mac, Undo after a finish that closes Rewrite reopens the proposal and its review and announces “Rewrite is back on clip 1. Nothing was sent.” Undo after a partial **Use {n} of {m}** restores the takes and choices from before Use, even if the remaining draft is already open and unchanged. If Rewrite is open on another scope, Undo saves a draft instead. Redo reapplies the finish and closes the restored proposal only if its review is unchanged, including which takes are selected.
- **Closing Rewrite** (Mac, 2026-11-21; voice-lab §8.16). While Rewrite holds unused or running paid work (takes, a lip sync, a whole clip's voice), closing it asks inline in the Rewrite job's footer, never in an alert. **Keep Working** is the default for Return and Esc and changes nothing; the Discard button goes on with the same action.
  - Close Rewrite, Esc in the panel or the transcript, the panel's X, Done, Stop, R3's Close and a tab's ×: "Close Rewrite and discard {summary}?" [Keep Working] [Discard and Close]. Relinking and re-transcribing wait for that answer, where needed, before they go ahead. If the video goes missing or becomes unreadable, Rewrite stops without asking and keeps the saved paid work. The status bar says why it closed.
  - Remove or Dismiss on the Rewrite's own clip: "Remove this clip and discard {summary}?" [Discard and Remove], or "Dismiss this suggestion and discard {summary}?" [Discard and Dismiss]. Nothing is removed before the answer.
  - Rewrite on another scope, and Rewrite Again after the AI changed: "Start a new Rewrite and discard {summary}?" [Discard and Rewrite] when they would replace paid work. With the same AI, "Discard these {c} changes?" is for paid phrase work or edits to the reply. If only paid whole-clip work would go, name it instead. No question for an untouched reply with nothing paid to lose.
  - Close Project, and opening, importing or recovering another project: "Close the project and discard {summary}?" [Discard and Close] (§2). Quit: "Quit VoxClip and discard {summary}?" [Discard and Quit]; another open project's Rewrite then asks in turn.
  - {summary} names what goes and its cost: "{n} paid takes (≈ ${x})", "1 paid take and a lip sync still running (≈ ${x})", "the takes being made", "the paid whole-clip voice and lip sync (≈ ${x})", "the paid whole-clip voice, still being made".
  - The question shows where it can be answered: the viewer opens, the project comes out of Home, the session's own tab comes forward, then the Rewrite job, and VoiceOver announces it. A close the app starts never replaces a question already up, such as a price to approve.
  - A Rewrite whose clip went away without Remove or Dismiss (an Undo, a Make-it inverse) shows on no tab, so it never asks: it closes, and the status bar says "Rewrite closed with its clip, discarding {summary}."
  - File › Revert, a version from Browse All Versions, or a change of the file on disk: "Revert the project and discard {summary}?" [Keep Working] [Discard and Revert]. Keep Working keeps the project as it is; Discard and Revert discards the Rewrite, then reads the project again. When another question is up in Rewrite (a price to approve, a provider to allow), that one stays and comes forward, the status bar shows "The project changed on disk. Answer the question in Rewrite first; the project is read again after it." beside the other Rewrite notices and VoiceOver hears it, and once it is answered the line goes and the revert comes back: it asks, or reverts when nothing paid is left.
  - Nothing asks once Use put the work in the project.
  - **The AI changed** in Settings or the AI picker: a Rewrite holding paid work stays open as it is, and the status bar says "The AI changed. {kept}; Rewrite Again uses the new AI and asks first." {kept} is "Your {n} paid takes (≈ ${x}) are kept", "Your paid take (≈ ${x}) is kept", "Your paid takes are kept" while the first are still being made, or "Your paid whole-clip voice is kept" when the whole clip holds the only paid work. One with nothing paid closes as before. Use Takes, Use Whole Clip, the take rows (play, Try Another, Make Take), lip sync and the automatic fixes' voice steps keep working. A step that asks the AI waits for Rewrite Again: a reword or a re-ask, and the whole clip's Shorter Wording. Keep All and a phrase's timing choices wait too (voice-lab §8.16 item 9).
  - **The video's voice** is never switched or removed under a whole clip's paid voice or lip sync: Match this video and the per-video cleanup wait. The manual Voice picker locks over any paid work too, except a restored whole clip waiting for its own voice ("After a relaunch").
  - **Windows** (2026-11-21). Esc and the panel's X over paid takes ask inline in the panel's footer, above the disclosure line: "Close Rewrite and discard {n} paid takes?" ("1 paid take", or "the takes being made" while the first are still being made) [Keep Working] [Discard and Close]. Keep Working has the focus, so Enter and Esc keep the takes; Narrator hears the question. With nothing paid they close at once. Leaving the project over paid takes (opening another, closing its window, Restart now) doesn't start: nothing freezes, saves or closes, the editor's notice (Warning) says "Rewrite has paid takes you haven't used. Use or discard them in Rewrite, then leave this project. They are kept.", and the focus moves to the Rewrite panel. Restart now held this way shows its own window notice (Warning), "VoxClip didn't restart: Rewrite has paid takes you haven't used. Use or discard them in Rewrite, then restart. Your projects are still open with their edits.", beside the editor's, and never says a save failed. Opening another Rewrite (the toolbar, the menu, a tone) over paid takes asks in the open one first: its panel comes forward with "Start a new Rewrite and discard {n} paid takes?" [Keep Working] [Discard and Rewrite], which disposes the takes and opens the new one. When the panel can't come forward because a job that stays holds the column, nothing opens and the editor's notice names that job: "Finish or close {job} to see Rewrite, then use or discard its paid takes before starting another. They are kept." ({job} is the job's heading: Export, Find clips, Transcribe, Make it postable, Ask Claude.) With no job to name it says "Rewrite has paid takes you haven't used. Use or discard them in Rewrite before starting another. They are kept." Windows has no whole-clip card, so only takes count.
- **Turn On Voice Lab…** opens the inline Voice job on Mac (voice-lab.md §5). Turning it on approves the own-voice model download with the licence visible; voice rows become available after setup. Windows retains its platform first-use presentation until its inline job lands.
- Announce "{c} changes proposed. {z} need your voice." when R2 appears, and move focus to the first change row.

**R3. The scope changed while the panel was open**

- An edit to any word inside the scope moves the panel to:
  - the headline "Clip {n} changed";
  - the body "You edited clip {n}, so these changes may no longer fit. Nothing was applied, and no takes were paid for." With paid work it never says that (Mac, 2026-11-21): "You edited clip {n}, so these changes may no longer fit. Nothing was applied. {Your paid take (≈ $x) is kept | Your {n} paid takes (≈ $x) are kept | Your paid whole-clip voice is kept} until you close this; Undo brings {it|them} back.";
  - the link **Close**;
  - the primary **Rewrite Again**, with the send line as the note.
- Undoing back to the proposal's revision returns the panel to R2 with every inclusion and take intact.
- Edits outside the scope don't affect the proposal.
- On Mac, a successful reply rejected because the connector or model changed uses the same R3 actions with headline "AI changed" and body "You changed the AI, so these changes may no longer fit. Nothing was applied, and no takes were paid for." It does not claim the user edited the words. With paid work the body ends "Nothing was applied. {Kept} until you close this." The AI never makes paid work stale (R2 "Closing Rewrite").

**Request shapes** (detail in voice-lab.md §8.1):

- A clip or Full take uses `PatchRewriteService`:
  - the entries are the scope's kept items in the ai.md §11.2 item format, with corrections applied; unlike §11.2, which includes every item, cut items are left out;
  - the lines come from `formatTranscript`;
  - each line's character range comes from `VoiceLabLengthBudget`, with the whole line as one replace hunk.
- A selection uses `VoiceRewriteService`, as before.
- Both end in per-change hunks, `placeAll` (voice-lab.md §8.4) and the R2 list.

#### 6.3.7 Your voice, from this clip

**2026-11-02, ADR-R34:** for the project-audio choice, V1 uses the explicit checkbox "I confirm this is my own voice and I consent to creating a voice clone.", plus the existing adult and own-video boxes. **Use Clip Audio** prepares the selected speech locally without a microphone statement. The ready state shows checkbox consent and the training duration, then the separate priced **Create My Voice** action. It uploads selected speech only. Genuine ElevenLabs verification remains a separate possible next step. The statement/Scribe V2–V3 copy below remains for the read-aloud route only; it must not be shown as a mandatory step when using project audio. A failed project consistency check offers the read-aloud, and changed consent/audio invalidates the ready quote. Mac support is implemented first; Windows keeps its current refusal and recorded flow until parity work is validated.

**Mac inline job (V16, v3 f10 and v5 f23).** Rewrite's Turn On Voice Lab / Make Your Voice opens the right panel's Voice job, preserving the proposal. First use contains the beta notice, an inline ElevenLabs key field when needed, and the publisher, exact catalogue download size and licence immediately beside Turn On Voice Lab. That click enables the setting and approves that model download; installed models skip it. Progress, Cancel and Retry stay in the job. Nothing is uploaded. After setup, this Mac finds clear speech, shows the three explicit attestations and display name, and prepares the read-aloud statement before recording starts. The statement and recorder live in the job. Back to Rewrite keeps local work. Settings reuses the inline first-use card and is otherwise management (voices, deletion, storage, spend and turn off); it has no Create Your Voice entry or enrollment sheet. The speaker model's Settings row also places its licence and download action inline. The Mac enrollment flow supersedes the old opt-in and CreateVoiceSheet presentations.


The steps run inside the panel, and the proposal stays in the transcript. On Mac, Beta · Step 1 of 2 covers setup, agreements and recording; Beta · Step 2 of 2 covers the locally prepared quote, creation and result (v3 f10/f11). Back to Rewrite preserves enrollment work. The older three-step numbering below remains a Windows reference until its inline job lands.

The project-audio analysis (`VoiceTrainingSpans.select` with `preferRange` set to the scope's clip; on device and free; voice-lab.md §6.5.1) starts when R2 appears with voice changes and no voice. V1 therefore usually knows the result already.

**V0. No ElevenLabs key** (replaces V1's body)

- Headline "Add your ElevenLabs key". Text: "Your voice is made and spoken by ElevenLabs, with your own key. Create a key just for VoxClip with a monthly credit limit."
- A secure field, "ElevenLabs API key".
- Link **Make a restricted key** opens ElevenLabs key settings; permission guidance is voice-lab.md §2.2.
- Primary **Save Key**.
- Note:
  - macOS: "Saved in the macOS Keychain and used only by VoxClip for Voice Lab. Never passed to Claude Code, Codex or any other AI app. Saving makes no request."
  - Windows: "Saved for your Windows account and used only by VoxClip for Voice Lab. Never passed to Claude Code, Codex or any other AI app. Saving makes no request."

**V1. Agree** (Mac Step 1 of 2; Windows Step 1 of 3)

- Headline "Make your voice from this clip". Sub-line: "Your new words are spoken in your own voice. You do this once."
- The speech row, by the state of the analysis:
  - running: a spinner and "Finding your clear speech in this video…";
  - ok: "{t} of your clear speech found", with the detail "{c} from clip {n}, the rest from this video. Picked on this {Mac/PC}. English only for now." Clip {n} is the clip that set `preferRange`, which for a selection is the clip containing it. Variants of the first sentence: "All from clip {n}." when everything came from the clip; "From the rest of this video; clip {n} has none clear enough." when `preferredMs` is 0; "From this video." when `preferRange` is absent (Full take, or a selection outside every clip). Below it, a strip of the whole take shows the selected spans and, when `preferRange` is set, the clip's range;
  - below 30 s: a callout, "This video has only {n} s of your clear speech, so you'll read a short passage instead.", or "This video has no clear speech to use, so you'll read a short passage instead.";
  - unreadable: "VoxClip can't read this video's audio, so you'll read a short passage instead.";
  - labelled AI modified: "This video is labelled AI modified, so it can't train your voice. You'll read a short passage instead."
- When `voiceLab.providerConsent.elevenlabs` is not stored yet, the voice-lab.md §2.5 provider copy comes first, exactly.
- Then the voice-lab.md §6.1 notice, exactly, with the links **Terms** and **Use policy**.
- Three checkboxes, exactly: "This is my own voice." · "I am 18 or older." · "I will use it only on videos of myself."
- A field, "Your name, as you'll say it". It is prefilled from the account's full name and validated by voice-lab.md §6.1. Its error reads "Use 1 to 60 characters, with no line breaks."
- Rows that appear only when a requirement is unmet:
  - The own-voice check is missing: "Download the own-voice check (27 MB)" · "Runs on this {Mac/PC}. Licence CC BY 4.0." with **Download**. The third-party download confirmation (§10) comes first, then "Downloading… {p}%" with **Cancel**.
  - Plan: "Instant voice cloning needs an ElevenLabs Starter plan or higher." or "Your ElevenLabs account has no free voice slots.", with the link **Open ElevenLabs**.
- Mac primary **Read the Statement** prepares the statement locally after the three agreements; recording starts only on **Record**. No provider request is made here. The plan check belongs to the later priced Create My Voice action.
- Windows legacy presentation, until its inline job lands: "Checks your ElevenLabs plan. Free; no audio is sent." Primary **Continue** stores provider consent and runs the plan check (`GET /v1/user/subscription`, voice-lab.md §2.3). With an unticked box, Continue focuses it and says "Tick all three to continue."
- **Windows, until its speaker check is enabled** (voice-lab.md §6.6): an informational `InfoBar`, "Making a voice isn't available on Windows yet: the on-device check that it's your voice isn't ready. Your free changes still work." The only primary is **Apply {k} Free Changes**.

**V2. Read aloud** (Mac Step 1 of 2; Windows Step 2 of 3)

- Rows:
  - the speech row, done, as in V1;
  - "You agreed: my own voice · 18 or older · only my videos", done, with **Change**, which returns to V1.
- Headline "Read this aloud, in one take".
- The teleprompter shows the voice-lab.md §6.2 statement, generated per attempt, with the four nonce words emphasised.
- The recorder:
  - idle: **Record**;
  - recording: "Recording {m:ss}", a level meter and **Stop**.
  - Space outside a text field plays or pauses the video. ⌘Return activates the current primary. A priced action never receives focus automatically, ignores repeats, and ignores ordinary Return during its first 0.5 s.
  - With VoiceOver or Narrator running, a note reads: "Using a screen reader? Wear headphones so it isn't recorded."
- Note: "Stop after the last word (5 to 30 s). Nothing leaves this {Mac/PC} until you choose Create My Voice."
- Errors show inline while the recorder stays:
  - under 5 s: "That was under 5 seconds. Read the whole statement, then stop.";
  - the 30 s cap: "Recording stopped at 30 seconds. Read a little faster and record again.";
  - silent input, a lost device or an unavailable microphone: the recorder copy in §13;
  - permission denied: "VoxClip needs the microphone to record your statement." with **Open Privacy Settings** (Windows: **Open Microphone Settings**).

**V3. Checking it's you** (on device and free; it runs right after Stop)

- Headline: a spinner and "Checking it's you…". Note: "Comparing {k} stretches of this video with your statement. On this {Mac/PC}; nothing is sent." A determinate bar with "{i} of {k} · about {s} s left".
- **Mismatch**, when fewer than 30 s remain after voice-lab.md §6.6:
  - a callout, "Some of this video's audio doesn't sound like the voice in your consent statement. Record a read-aloud instead.";
  - a done row, "Statement recorded and kept" · "You won't need to read it again.";
  - primary **Record a Read-Aloud**;
  - note "Nothing was sent. The check ran on this {Mac/PC}."
- **Read-aloud** (too little speech, or a mismatch), Step 3 of 4: the headline "Read this aloud, about 90 s", the `scripts-en.txt` text and the same recorder, validated at 60 to 90 s on Mac (the existing bounded recorder); the Windows design range remains 60 to 120 s. Then V3 runs again against the read-aloud, with the voice-lab.md §6.6 floor of 10 s. Below that floor: "Some of these recordings don't sound like the voice in your consent statement.", nothing is sent, and the primary is **Record a Read-Aloud** again.

**V4. Ready to create** (Mac Step 2 of 2; Windows Step 3 of 3)

- Headline "Ready to create your voice". A done row: "It's you" · "{m} of this video matches your statement." For a read-aloud: "Your read-aloud matches your statement."
- Body: "Checks your plan, then sends your statement and {m} of your speech to ElevenLabs to create your voice. No video is sent."
- Primary **Create My Voice · {quote price}**, computed from `preparePlan → plan.quote.estimate`; no hard-coded amount. One click approves plan check, statement verification and creation (voice-lab.md §6.4). Until that click, the statement and training audio stay local. A local mismatch makes no request. Monthly soft-cap warnings appear beside the action without another dialog; an unknown estimate explicitly names ElevenLabs pricing.
- A recorded statement has **Play Statement**. The plan, statement and creation rows show what the click does. A failed verification returns to recording and creates no voice; there are no separate Verify and Create approval steps.
- A durable verified enrollment offers **Resume Creation**, which prepares and displays a creation-only quote. It never automatically executes or repeats the statement transcription. Wrong key, changed region, expired or ambiguous journals retain Core C7's guards.

**V5. Creating**

- Headline: a spinner and "Creating your voice…". Steps:
  - done: "Statement recorded" · "{m:ss} · kept on this {Mac/PC}";
  - done: "It's you" · "{m} matches your statement, checked on this {Mac/PC}. {d} short stretches didn't match and were left out.", with the strip showing the left-out spans;
  - done or running: "Statement read correctly" · "Checked by ElevenLabs";
  - running: "Creating “{name} (VoxClip)” in your ElevenLabs account", with an indeterminate bar;
  - waiting: "Back to clip {n}" · "{z} phrases to voice".
- Footer note: "Sending your statement and {m} of your speech to ElevenLabs with your key. No video. < $0.01". On Mac, **Stop** requests cancellation; it cannot undo a dispatched request. The journal owns reconciliation and recovery (voice-lab.md §6.8).
- The statement doesn't match (WER or nonce): "That didn't match the statement. Read it again, clearly, in one take." The panel returns to V2 with a new statement, and nothing is created. After three tries in 10 minutes: "That's three tries in 10 minutes. Try again at {time}."
- `requires_verification`: "ElevenLabs needs to verify this voice before it can be used. Finish verification on elevenlabs.io, then come back.", with **Open elevenlabs.io** and **Check Again**.
- A local save failure, and recovery: the existing copy and actions (voice-lab.md §6.8), including **Remove This Voice**.

**V6. Done.**

- The job shows "Your voice is ready." with **Back to Rewrite**. Returning shows R2; V18 supplies its priced Make Takes action. Takes never start by themselves.
- Announce "Your voice is ready."

#### 6.3.8 Takes and Use

**T1. Approval.** It is the R2 primary.

- On Mac, discovering a consented voice opens the Voice job in the existing panel host. Voice/model pickers, phrase rows and Review Changes share that job. After a run the Speech model stays changeable while nothing runs: a new model drops the held retry price and applies to the next Try another, and every take already made keeps the model it was made with. The Voice picker stays locked while paid takes are kept; Review Takes returns without another host. Preparing a price sends no synthesis or QA. The priced Make Takes click approves the displayed complete-set quote, not a later replacement. High or unknown estimates ask inline, with Keep Working as the safe primary and the confirmed action labelled as billed to the key. ElevenLabs' first-use privacy consent is inline too and cannot start paid takes.
- One approval covers every included phrase's bounded take set (one candidate per phrase on the first run) and its Scribe QA, as one summed cap (voice-lab.md §8.6). Separately approved retries add to the take list; they don't replace takes.
- The use-time guard (voice-lab.md §6.9) runs first, on device, and is cached per (contentKey, recordId).
- If the guard fails:
  - a danger callout, "This doesn't sound like the voice owner. Voice Lab is only for your own videos.";
  - the note "Checked on this {Mac/PC} against 10 s of speech near each change. Nothing was sent or charged.";
  - primary **Apply {k} Free Changes**. There is no override.

**T2. Generating.**

- Headline: a spinner and "Making takes… phrase {i} of {z}", with **Stop**.
- Rows fill as takes arrive. The first Mac run makes one take per phrase. Under ADR-R51, a take in the selected voice is ready as soon as the words, acoustics and fit pass, without waiting for a pooled voice check. For runs that request the old output check, short takes say “waiting for the voice check” until the completed run or Stop finishes the pool; waiting rows cannot be selected.
- Mac rows retain every failed take and the engine's status, including “Phrase 2 of 3…” and “Take N stopped.” Stop cancels and drains price preparation or generation, retains completed takes, and never starts a replacement quote. A stopped phrase is retried independently; finished phrases are not regenerated.
- Announce "Phrase {i} fits."

Once per phrase, passing short takes use the inline f12 grammar: `Short phrase · words checked · voice checked across 3 takes`, using the actual pooled count. An under-length pool says `voice couldn't be measured (under 3 s of speech)` and explains that selection is allowed for the user's own clone. This is an unavailable measurement, never a failed speech comparison. Wrong words and measured speaker mismatches retain their distinct failure reasons, without the passing-voice summary. A measured mismatch blocks the own-clone unmeasured exception for that record until a later approved run passes a measured check. Unmeasured takes require the user's explicit click; automatic selection prefers measured passing takes and preserves valid explicit selections. Finalizing voice checks preserves specific fatal-error text and names consent/provider failures truthfully. `Use surrounding sentence` remains an optional inline review, available from the advisory estimate before payment as well as after an unmeasured take. No expansion or extra synthesis happens automatically. See [ADR-R37](adr/R37-short-phrase-voice-check.md).

**T3. Ready.**

- Voice line: "Voice: {name} · made {date}", plus " from clip {n}" when it was made from this project.
- Headline "{z} phrases in your voice". Sub-line "Listen, pick a take, then use them."
- One row per phrase:
  - a play button and the quoted new words;
  - then "Take {k} · {d} s · fits", or "· pauses +{x} s".
  - Numbered take rows appear newest first, with Play on each row that has audio. Picking a passing take, including one from an earlier run, does not buy anything. A "Best match" tag identifies the automatic choice. **Try Another · {amount}** uses that phrase's own take-set estimate, written by voice-lab.md §3.1 `format`. It reads **Try Another…** with no amount when that estimate confirms (voice-lab.md §3.1).
- Below the list: **Play Clip {n} with New Voice**, which previews the clip with the selected takes, and the line "Made {t} takes · ≈ ${x} on your ElevenLabs account."
- Mac retries first prepare that phrase's quote with **Try Another…** (or **Try Again…** for an empty row). Its separately priced **Try Another · {amount}** action then appears beside the phrase-only send line. The engine holds one quote; no estimate is invented for another row. A retry requests one candidate for that phrase only. The 1/2/3 keys select a QA-passing slot in the focused phrase; failed slots remain visible but cannot be selected. A failed take with audio has a play button at the start of its reason line ("Take {k}: … Left out."), so the user can hear what the checks refused; playing it does not select it. A take that failed before the checks has no checked mix: its line reads "Take {k} · not checked: … Left out." and its play button plays the paid audio as ElevenLabs returned it. Selection, Stop, price preparation, acceptance, leaving the rows and invalidation stop audition. Nothing autoplays.
- Footer: "Exports show AI MODIFIED on the video. The post disclosure is optional.", and the primary **Use Takes**. The post-caption disclosure remains opt-in and OFF by default; the burned-in export label is unchanged.

**Passed with join advisory (3 November 2026; automatic choice 5 November 2026, ADR-R39).** A take that passes every hard check but exceeds the join-loudness threshold stays visible and playable. Its row carries a note, **Take {n} · join may sound slightly louder · ▶**, with ▶ playing that take; the accessibility labels name the phrase, take and join advisory. No alert or sheet is added. A fitting take whose only issue is the join is **chosen automatically** when it ranks best among the fitting takes (a clean take at the same rank still comes first), in the normal Rewrite flow as in autopilot: the choice records the acceptance for that take, then the normal video-duration choice and Use Takes flow apply with no click. Any other passing take, advisory or not, is chosen with one click on its take number; that click accepts its join. Play does not select it. The note stays visible after the choice and across retries of other takes. **Use anyway** remains only where a choice really needs the user: one's own take whose length changes the video's duration. Words, speaker/pooled voice, clipping and consent failures remain failed rows, without an override.

**Your own words (4 November 2026; Mac).** The user asked to "dictate manually the rephrased sentences since we have video set and just need to add better wording", and chose both options of the approved mockup. Each phrase card has a three-way segmented control under its original line: **✦ Suggested** (the default, as above) · **My words** · **● Say it myself**. Switching segments never discards a take; every take of the phrase, whatever made it, stays in its one take list. No pop-ups, and no control shows that could not act.

- **My words.**
  - One text field holds the new wording; at most one free-text field is visible in the panel, so another phrase in My words reads as "My words: “…”" with **Edit**. The field starts from the phrase's change without its bridge words; the bridge words stay as recorded around what the user types.
  - Below it, live, the plan's own estimate: "Your voice reads this. {n} words · about {s} s, the gap is {g} s ✓". A likely misfit ends "· likely too long" (or "too short") and offers **✦ Shorten my words** (or **✦ Lengthen my words**): the AI fits the user's words to the gap and fills the field; nothing is sent to ElevenLabs. When that AI send is billed to the user's key it asks inline first: "Sends your words to {AI} with your key. It fills the field; no take is made." with **Send · ≈ ${x}** and **Cancel**. Eleven v4 has no pace setting, so no pace control shows.
  - The price follows the words once typing pauses (or on Return); nothing is sent until **Make take · ≈ ${x}**, the existing priced, approved path, with the phrase-only send line beside it. **+ Expression** still works. Typing again drops an unpaid quote; a paid take is never discarded.
  - Footer: "Next: listen, then Use. Lip sync follows if it's on."
  - The user's words are final: the automatic fixes never reword a phrase in My words (or Say it myself), and the word check expects the user's words.
- **Say it myself.**
  - On Mac, **● Record** shows only when a microphone exists, with "Say: “{phrase}”". Microphone access off reads "Microphone access is off for VoxClip. Allow it in System Settings → Privacy & Security → Microphone, then record." with **Open Microphone Settings**; no alert. No microphone reads "No microphone is connected. Connect one to say it yourself."
  - On Windows, **● Record** stays visible, disabled when no microphone is connected. If Windows denies microphone access before or during recording, the row explains why and offers **Open Microphone Settings** (`ms-settings:privacy-microphone`). Use **Record** again after changing the setting.
  - Before recording: with headphones, up to 2 s of the clip's audio before the phrase plays as a cue; without headphones, a three-beep count-in plays, so the clip doesn't bleed into the take.
  - While recording: a red dot, a level waveform, "{t} s / gap {g} s" and **Stop**. It stops by itself at the gap plus 1.5 s.
  - After Stop, "Checking your take on this Mac…": on-device transcription (Apple's speech engine, else the project's Whisper model) gives the words and their timings; the take is trimmed to the speech, its loudness matched to the source, and fitted and joined as a generated take is, with the same join check.
  - The take's row: "Your take · “{recognized words}” · fits {d} s ✓ · free", with **Play**, **Use your take** and **Record again**. Its words are what was said: the transcript and captions use them. A take whose length a video duration can carry but not keep reads "{x} s shorter/longer, the video is cut/matched to it" with **Use anyway**; a join advisory adds "join may sound slightly louder" and the take is still used with **Use your take** (ADR-R39). A take no duration can carry reads "runs {d} s for a {g} s gap, too long to fit. Record again." with **Record again** only. Record again replaces the last own take while it is not the one used.
  - An own take is never chosen automatically: the user clicks Use your take.
  - Footer: "Next: Use, then Export. No ElevenLabs cost for your own take." When only own takes are used, the Use Takes footer reads "Your own take is used as recorded: no AI label unless you add lip sync."
  - The take never leaves the Mac and is never uploaded, except to fal.ai when the user chooses lip sync, as for any take. It needs no voice consent: it is the user's own live voice (voice-lab.md §8.13).

**Edge cases.**

- **A phrase with no passing take.** The row's sub-line reads "These takes didn't sound right. Edit the words or try again.", with **Try Again · {amount}** (or **Try Again…**), priced like Try Another, and **Edit Words**.
  - The phrase is left out of Use: the primary reads "Use {z−1} Takes", and the row says "Left out until a take fits."
- **Length changed.** Retime and lip sync are not rendered in the planned interface. The row says "Take {k} runs {s} s longer than the words it replaces. Shorten the words or try another take." For a shorter take: "Take {k} runs {s} s shorter than the words it replaces. Edit the words or try another take."
  - Lip sync is not a duration choice. It runs after the video-duration choice, on that duration's video (Keep source, Match video and Cut give different frames).
- **Lip sync (Mac, 4 November 2026; fal.ai sync-3 only, no model picker).** Inline in the phrase row, under the duration choice, once the phrase has a passing selected take and a chosen video duration. No sheet or alert; the priced click is the paid approval because the line beside it says what is sent and to whom.
  - Idle: a **Lip sync** heading, "Uploads this phrase's {n} s of video and its new audio to fal.ai (sync-3) with your key. Exports say “Lip movement generated with AI.”" and **Lip Sync · ≈ ${x}**. `{n}` is the upload: the lip-sync window (seams ±1 s, at least 3 s, clamped to the take) and its tail margin (max(0.4 s, 2 %), voice-lab §9.3); the price is VoiceLabPricing's sync-3 rate for it.
  - First fal.ai use: the §2.5 provider consent line above the button: "fal.ai receives this phrase's video and new audio. VoxClip asks fal.ai to delete the result after download, which your key's permissions must allow; uploads and results expire after one hour. Clicking Lip Sync approves the transfer and charge." The monthly spending-cap warning appears inline in the same place.
  - Running: "Lip syncing on fal.ai · m:ss", a thin progress bar, **Cancel**, and "Usually under a minute. You can keep choosing takes for other phrases."
  - Done: "✓ Lip synced · {elapsed}", **▶ Play** and **Undo**, then "≈ ${x} on your fal.ai account. Undo keeps your original video for this phrase." Undo restores the original video and keeps the receipt.
  - No key: "Lip sync needs your fal.ai key." with the link **Open Settings → Voice Lab**.
  - Failed: "Couldn't lip sync phrase {n}: {reason} fal.ai accepted the job (estimated cost: ≈ ${x})." When the paid result is kept it adds "Try Again checks the same job for free." and the button is **Try Again · free** (2026-11-09). A failure fal.ai could not have charged for (for example "No clear face in this part.", from the on-device face check) says "No new lip-sync charge." instead. Cancelled before fal.ai finished: "Lip sync cancelled. fal.ai may still charge ≈ ${x}. Your original video is kept." with **Try Again · ≈ ${x}** (or "· free" when the click buys nothing).
  - **The price on the button** (2026-11-21, voice-lab §9.6). A Lip Sync or Try Again button shows what the click charges. It reads "· free" when the click buys nothing: the window gets back a result this Rewrite already received over the same window, model and upload (after Undo, Keep Original Video, a set-aside or a discarded result), or the phrase's stop kept its paid result. A fully free row says "Gets back the lip sync already paid for this phrase's takes. Nothing new is uploaded or charged." After a relaunch Rewrite remembers no results, so the button shows the price even when the click puts an imported result back for free.
  - **A result that came back late** is kept, never shown as cancelled: "Phrase {n}: Lip sync finished after the takes changed. It's kept: Try Again puts it in for free. fal.ai charged for the job (estimated cost: ≈ ${x}).", or "… Lip sync finished before the cancel reached fal.ai. …" after a Stop or Cancel, with **[Try Again · free]** [Keep Original Video]. A result the user discarded (Discard Lip Sync) returns the phrase to its offer.
  - **A reused result that's gone:** "Couldn't lip sync phrase {n}: The lip sync fal.ai made earlier for these takes is no longer on this Mac. No new lip-sync charge.", and the next offer is priced.
  - **Stopped rows**, each with at least one action that can succeed (`failedActions`):
    - a kept result that can still be had: [Try Again · free] [Keep Original Video];
    - fal.ai still running the earlier job: [Check Again · free] [Keep Original Video];
    - a kept file that failed a check again, or HTTP 422: [Keep Original Video] [Lip Sync Again · ≈ ${x}];
    - HTTP 401 or 403: [Open Settings → Voice Lab] [Try Again · ≈ ${x}];
    - HTTP 402: "Your fal.ai account needs credit (HTTP 402). Add credit at fal.ai, then try again." [Try Again · ≈ ${x}] [Keep Original Video];
    - a lost submit answer: [I Checked fal.ai · Lip Sync Again · ≈ ${x} (fal.ai may charge twice)] [Keep Original Video];
    - a local stop the same inputs meet again (no clear face, a source that can't be prepared, a part outside 3 s to 5 min): [Keep Original Video] only;
    - a missing key: [Open Settings → Voice Lab] [Try Again · ≈ ${x}];
    - an unwritable file or any other stop: [Try Again · ≈ ${x}] [Keep Original Video].
  - A failed fal.ai job reads "fal.ai failed the lip-sync job ({type}) and may still charge for it." A stale offer is never clickable; the rows refresh it, and a button that can't start says why on the row. An error while making offers shows its own copy, is logged as `lipsync offers failure <kind>`, and the row offers **Prepare Lip Sync Again**.
  - Takes footer: **Lip Sync All {n} · ≈ ${x}** beside **Use Takes**, with the note "Uploads video + new audio to fal.ai (sync-3)." and the full disclosure above the footer. Phrases whose windows overlap or touch become one job, priced once. Since 2026-11-21 it charges and uploads only the windows it sends, with the free windows' share taken off by upload seconds; its disclosure says "Uploads {sent} phrases' …" and "One phrase gets its paid lip sync back, for free.", and with every window free it shows the free line and asks no price. A failure, its charge and its free retry belong only to the window that ran; phrases of windows that never ran go back to their offers. While lip syncs run, Use Takes waits ("Waiting for lip syncs. You can cancel them in the phrase rows.").
  - Changing a lip-synced phrase's take, duration or words asks inline first: "Changing this phrase discards its lip sync and any shared window. fal.ai charges are not refunded." with **Keep Working** (primary) and **Discard Lip Sync**.
  - VoiceOver names: "Lip Sync, phrase {n}, approximately ${x}, upload video and audio to fal.ai sync-3" (or "Try Again, …"), "Cancel lip sync, phrase {n}", "Play lip-synced phrase {n}", "Undo lip sync, phrase {n}, keep original video", "Open Settings, Voice Lab, add fal.ai key". Windows keeps lip sync hidden.
- **Provider error.** A callout: "ElevenLabs rejected the key (401). Your edits are saved." It comes with an inline key field, **Save Key** and **Retry**. There is no Settings detour.
- **Rewriting with unused paid takes.** The existing inline discard question protects paid engine takes too. Keep Working is the safe primary; Discard Changes explicitly retires the proposal and takes. No takes approval or discard sheet is added on Mac. Closing Rewrite, the project or VoxClip over paid work asks inline too (R2 "Closing Rewrite").

**T4. Use and done.**

- **Use Takes** applies the selected fitting phrases and every included pending cut/fix as one scoped undo step, "Rewrite clip {n}" (or the selection/full-take name). It uses `RewriteSession.acceptTakes` → C4 `acceptAll` once; stopped, failed and changed-duration phrases are never described as accepted. The review closes and transcript focus moves to the first changed source word. In the same panel host, Voice shows the in-use phrase rows (v3's done frame), with **Play phrase in clip**, the chosen take and fitting duration. Captions remain available in the switcher.
- A toast for 6 s: "Clip {n} rewritten: {z} phrases in your voice, {x} cuts, {y} fix." with **Undo** (⌘Z / Ctrl+Z). The same sentence is announced.
- The in-use footer says **Spent {actual amount} on ElevenLabs for {t} takes. Exports carry an AI MODIFIED label.** with **Undo Voice**. Unknown spend says "Spend unavailable", never a guessed price. Both Undo buttons reverse the entire review, not one phrase; provider spend is not refunded. The feedback is session-only and disappears after a project/revision change. Its Undo never reverses an intervening edit. A stale publication or refused nonfitting set shows no success toast or undo entry.
- The accepted words show as AI words (§4.1). The sidebar meta reads "AI modified", the viewer bar shows the AI modified tag, and the stage shows the preview label at the configured position. Export's accessible name adds ", contains AI-modified speech". The share disclosure is unchanged (voice-lab.md §11.3).

#### 6.3.9 Edge states

Leaving Voice via Back, the job switcher, a tab/scope change, Home, hidden right column or window/owner exit stops and discards an ongoing statement/read-aloud before hiding its controls. Already completed local draft audio survives temporary navigation. Automatic stop is session-owned and handled once even without a mounted view; canceled or late results cannot restore a discarded recording. No background/invisible recording is supported.

Done/Back after successful creation and successful cancellation are terminal: they reset the transient enrollment step, price/plan, recovery presentation and agreement/recording draft. Reopening starts at actual prerequisites/agreement, never stale success. Saved voices and their consent audio survive. An unsaved remote creation must still be saved or explicitly removed; Done cannot silently drop it.

Returning after creation refreshes the existing Rewrite review's voice choices under its current provider consent and selects the new active voice. Pending ElevenLabs verification is not a usable voice: the review explains verification/refresh, without sending takes or rebuilding the proposal. Once takes are paid, voice/model choices are locked; changing inputs by another route invalidates the plan but preserves its paid-review discard guard. A late discovery or generation response cannot revive a stale choice or take.

The priced take plan pins pending cuts/corrections and proposal change content/states too, including corrected bridge speech. Leaving out a pending correction without editing the project invalidates old approval and Use Takes. Unpaid work needs a fresh quote and explicit click; paid work keeps its discard guard. An explicit take selection survives failed/better retries, Stop and slot eviction. Row Play pauses source playback, and source Play/Space stops take audition, including pending startup. Plain paid Return is timed from the actual key event, not delayed delivery; repeat and Space never spend.

Accepted take charges update the local monthly total while review remains open, including stopped/late/unpriced responses. Daily transcription and monthly Voice Lab amounts share one status slot with separate labels, never a combined ledger; pending paid transcription suppresses the harness billing claim. These updates do not refresh a provider account.

| State | Where | Copy and action |
|---|---|---|
| No ElevenLabs key | V0 | §6.3.7 V0 |
| No AI chosen | R0 | §6.3.6 R0 |
| Not enough clean speech | V1, then the read-aloud | §6.3.7 V1, below 30 s |
| Speaker mismatch | V3 | §6.3.7 V3, mismatch |
| A paid step of $0.50 or more, an unknown price, or crossing the monthly cap | inline panel question on Mac; existing presentation on Windows | voice-lab.md §3.1 copy |
| AI on an API key | inline approval row R0b (Mac v2) | §6.3.6 R0b |
| Too much to re-voice | R2 | the over-budget footer in §6.3.6 R2 |
| Not the voice owner | T1 | §6.3.8 T1 |
| Voice Lab off (release) | R2 | the §6.3.6 R2 footer |
| The scope edited meanwhile | R3 | §6.3.6 R3 |
| Scope too large | R1x | §6.3.6 R1x |
| Windows before speaker-check parity | V1 | §6.3.7 V1, Windows |

#### 6.3.10 Removed

Each item goes in the same change that replaces it, on both platforms:

1. The right column's Voice block: "Voice", "No voice yet", **Create Your Voice…** and **Refresh voices**.
2. The disabled **Generate Takes** button, and the send line shown before takes are possible.
3. "Rewrite one passage at a time. Keep one changed passage, then generate takes.", shown twice, and the code path that refuses more than one voice hunk.
4. **Open Settings**, the disabled **Retry** under the connector status, and "Choose a connector in Settings → AI.". Fixes are inline, and Retry appears only in an error state.
5. The disabled **Use Take 1** and the duplicated AI MODIFIED note.
6. **Choose Voice…** and the separate "Use ElevenLabs?" alert before voice discovery, which fold into V1.
7. The panel's "What should change?" field, the plain-text **New words** field and the read-only diff line. The scope bar's field and the edit popover replace them.
8. The separate voice-creation sheet: `CreateVoiceSheet` (macOS), `CreateVoicePage` and `VoiceCreationDialog` (Windows). Their session logic moves into the panel steps; the views are deleted, not kept beside the new ones.
9. On Mac, the separate **Verify statement · < $0.01** and enrollment **Check ElevenLabs account** buttons, merged into the one priced **Create My Voice** action. Settings retains its account-management check.
10. The training-source radio group. Project audio is automatic, and the read-aloud appears only when needed.
11. "Download the own-voice check model in Settings → Voice Lab before creating a voice." The download is inline in V1.
12. Outlined boxes per line for selections, Rewrite passages and changes in the transcript.
13. **Create Your Voice…** in Settings → Voice Lab.

### 6.4 Other AI features (M2) and Voice Lab rows

| Feature | Where |
|---|---|
| Tighten with AI (M2) | Edit > Tighten with AI… and the toolbar capsule's menu, macOS overflow or Windows ⋯. Suggestions show as filler-style dotted underlines. The edit summary area offers **Cut All Suggestions** |
| Clean audio (M2) | Edit > Clean Audio… and ⋯. It opens a right-column panel shaped like Rewrite (§6.3.4): what it sends, the cost button "Clean Audio · ≈ $0.36", progress and Use |
| Voice changer (later, M3+) | Edit > Change Voice… (scope: the selected clip or the full take). It opens a right-column panel: Voice, Takes, disclosure, Use |
| My voice (consent and clone) | 0.1.0: Mac creates voices from Settings → Voice Lab and Rewrite (**Create Your Voice…**); Windows marks creation unavailable. The planned interface moves creation inside Rewrite (**Make Your Voice**, §6.3.7) |
| Lip sync (Mac; Windows later) | per phrase and Lip Sync All in Rewrite's takes, after the video-duration choice (§6.3.8) |

When rewritten speech requires a different video duration, the user chooses Keep source, Match video or Cut for that rewrite (ADR-R28, Voice Lab §8.9), as specified in §6.3.8. Lip sync is a separate, optional step on the chosen video. The current capability guards for unsupported video remain until those paths are implemented and verified.

For already reviewed, saved v3 recipes with unity audio fit and equal-length source video, the editor uses the existing viewer, timeline and Export controls:

- **Playback.** Preview duration and scrubbing follow the prepared Voice Lab timeline. Source cuts beneath an enabled replacement stay dormant.
- **Export scope.** The Full video export ignores a selected clip row.
- **Captions.** They show the replacement words. Captions Off keeps the mandatory AI MODIFIED chip and the export provenance.
- **Missing or changed asset.** A missing or changed generated asset clears the preview and explains how to restore it.
- **Unsupported cases.** Unsupported video treatments, duration fit and unreviewed recipes stop with an inline explanation, keeping the video and edits.

### 6.5 Director (Phases 1–2, reserved)

The Director will run an AI session that proposes cuts, clips, rewrites and captions with VoxClip's own tools. Its behaviour, copy and the rules for agentic use are specified with `doc/spec/harness.md` in Phase 1, not here. Phase 0 fixes only the shapes that the Director reuses, so the Rewrite surfaces don't need rebuilding:

- **Composer.** The scope bar's field (§6.3.1) becomes the Director's composer, and the AI picker becomes its picker. There is no second field and no second picker.
- **Task model.** The Rewrite panel (§6.3.4) is a one-turn task on the shared model:
  - `DirectorTask` holds the scope; its state (choosing an AI, running with `ActivityStep`s, a proposal, voice steps, takes, changed, or an error); the context line; and the footer (note, link, primary);
  - a proposal is a `ChangeSet` of `ProposalItem`s;
  - a step that needs the user is a `PanelCard`.

  Phase 1 feeds session events into the same model. Phase 0 adds no Rewrite-only view model.

### 6.6 Clip style ("How should clips be made?")

Settings › Clips also shows **Claude mode skill** and **Make it postable skill**
as inline choices. Default follows the shipped binding and its available
override. If a preference can’t run, one inline line names the shipped recipe
being used. Chat shape chips show the recipe alongside the shape, such as
**Story · story-clip**; tapping one sends its recipe with the request.

**Style kits.** Settings › Style kits lists named kits with Search and **+ New kit**. Open a row to see its parts, rename or duplicate it, set it as the default, export it or delete it. **Import…** opens one `.voxclipkit`; a bad field is named inline. In chat, `@` shows **STYLE KITS** above the composer. A dot marks the current kit, and the selected kit appears as a removable `@name` tag next to any skill. Eligible effect cards offer **Save this to my style** and confirm “Saved to {name}” inline. The clip style card shows **Update to latest kit** when a project has a snapshot, disabled with an explanation until a newer version is available.

One small card decides how clips are made: who makes them (the mode), caption type, music, length, shapes and rewording. Claude fills in what is left on Auto. The choices are data in `shared/data/clip-styles.json`, a project stores them as `clipStyle` (project schema), and Settings keeps the last choice as `clipStyle.default`. Both Cores expose `ClipStyle` and `ClipStyleCatalog`, so the clip autopilot planner reads the same values the card writes.

**Who makes the clips (the mode).** User, 2026-11-05: "it should always be clear / understandable to select if we want that opus does the full loop of clipping and rewriting since i don't wanna click the options all the time". One remembered choice, Settings `clips.mode`:

- **"✦ Claude does it all"** (`claude`): every newly opened video runs the whole loop with no clicks (§6.7, "Claude does it all"). Its two settings are `clips.autopilot.count` (Top 1 / 3 / 5 per video, default 3) and `clips.autopilot.capUSD` (up to $0 / $1 / $2 / $5 per video, default $2). The cap covers generated illustrations, music, and voice work (including lip sync). $0 means no paid steps. On Mac the creative proposal card shows actual spend against that allowance; changing a proposal does not reset it.
- **"I'll pick"** (`pick`): Claude suggests clips, and the creator presses ✦ Make it postable on the ones they want, as before.
- **Not chosen** (the key is missing): card A asks once.

**Card A, "Who makes the clips?"** Inline at the top of the Clips section, never a pop-up, on a newly opened video (from the moment it starts transcribing) or once an editable project has clips, until the creator chooses. It shows two choices, each a button: "✦ Claude does it all" in `ai.tint` on a 12% `ai.tint` fill ("Every new video: best moments, cuts, rewording in your voice, captions, music and shape. You review and Export." and the meta line "Top 3 clips · up to $2.00 per video for voice and music · Opus, extra high"), and "I'll pick" ("Claude suggests clips; you press ✦ Make it postable on the ones you want."). Under them: the primary **✦ Claude does it all · up to $2.00** (no amount at $0) and a ghost **I'll pick**, then "Next: choose one. Change it any time: the status bar's mode item, or Settings › Clips." Choosing stores `clips.mode` for every new video and is never asked again until changed. While card A shows, the clip style card does not, and the status bar's item reads "Choose how clips are made".

**Settings › Clips** mirrors the mode ("Every new video": ✦ Claude does it all / I'll pick, plus "Not chosen yet" until chosen), "Clips per video" and "Spend per video".

**Where it shows.**

- **When.** Inline at the top of the Clips section of the sidebar (§6.2), above the clip list. In "I'll pick" mode it appears the first time an editable project has clips and no `clipStyle` yet; in Claude mode only when reopened (Claude decides the rest). It is never shown as a sheet or a dialog. A read-only project never shows it.
- **Collapse.** Choosing a chip, or Done, stores the style and collapses the card. Changing a row stores the style and keeps the card open.
- **Reopen.** The status bar's trailing clip mode item always names the mode: in Claude mode "✦ Claude does it all · top 3 · ≤$2" (while Find Clips runs, "✦ Claude does it all · Finding clips…"; while Claude makes the clips, "✦ Claude does it all · 1 of 3 ready · $0.42 / $2", counting each clip as it is ready); in "I'll pick" mode, once the project has a clip style, "Style: {preset} · ≤{length} s · {shapes}" (for example "Style: Auto · ≤60 s · 16:9+9:16"), named "Clip style". Pressing it reopens the card (opening the sidebar first on Windows). The item is in the status bar's drop order, so it drops before the essentials when the bar is narrow.

**Layout.** The card uses the `bg.surface` fill, a 1 px `line.default` border and the pane radius. Its padding is `spacing.cardPadding`, with `spacing.labelGap` above and below. Inside it, groups are `spacing.groupGap` apart and rows `spacing.labelGap` apart.

- **Header.** "How should clips be made?" (13/600, heading), then a borderless "Done" on the trailing side.
- **Mode.** A two-segment control on top: "✦ Claude does it all | I'll pick" (12; the selected segment 600 on `bg.selectedRow`, Claude's in `ai.tint`). It writes `clips.mode` at once.
- **Claude mode rows** (one vertical stack): **Clips** ("Top {1, 3, 5} per video"), **Spend** ("Up to $1.00 per video", or "No paid voice or music ($0)"), **Transcript** (the transcription choice, below), **Rewording** (the row below), **Style** (the preset chips collapse to one menu: "✦ Auto · Claude decides", "Punchy talking head"…; choosing one keeps the card open) and **Shape**, then the **Tone** row (its own view, as in "I'll pick" mode). Captions, Music and Length are Claude's (the preset sets them). The footer reads "Free on your Claude plan; the cap covers ElevenLabs voice and generated music. Claude never spends past it. Next: Done, then drop a video."
- **"I'll pick" rows:** the chips and rows below, as before, with the footer "Claude suggests clips; ✦ Make it postable on a clip uses this style. Next: Done."
- **Chips** ("I'll pick" only). These wrap in a flow layout and are 24 high. The selected chip is 600.

  | Chip | Detail | Preset |
  |---|---|---|
  | ✦ Auto | Claude decides | `auto` |
  | Punchy talking head | | `punchy` |
  | Calm story | | `calm` |
  | Demo / tutorial | | `demo` |
  | My style | Your saved choices | `mine` |

- **Rows.** Each row has a 68-wide label (11 `text.tertiary`) and a menu showing its value (12, up to 3 lines):
  - **Transcript** (Claude mode, read-only). On Mac: "Apple Speech → Whisper" when the draft engine is ready, with "Apple Speech if available → Whisper" before it's checked. Without an Apple pass, including on Windows, show "Whisper on this device". If the selected engine is Scribe, add "(approval required)". The existing inline transcription controls handle changes and approval; the row does not start a send or change the voice/music cap. If configured to ask, show "Ask before transcribing".
  - **Captions.** "Auto · Claude picks per clip", "Off", or a library style shown as "{name} · {font}" (for example "Marker · Roboto Black"), in gallery order.
  - **Music.** "Auto" (tooltip: "Free library first, generated if nothing fits, then your folder") or "No music".
  - **Length.** "Up to {30, 45, 60, 90, 120} s".
  - **Shape.** Toggles for 16:9, 9:16 and 1:1. At least one shape stays on.
  - **Rewording.** "Never reword", "Fix only what sounds wrong" or "Tighten freely".
  - **Tone.** "✦ Auto · Claude picks per clip", "As I said it" (no tone change), the catalogue tones ("✦ Viral YouTuber", …, each with its descriptor) and the saved tones ("saved"). It is the tone Make it postable and "Claude does it all" write each clip's words in, and every "Rewrite as" strip's default (§6.3.1). It is stored as `clipStyle.tone` (omitted at Auto) and with `clipStyle.default`. "Never reword" disables the row, whose tooltip says "Rewording is “Never reword”, so Claude keeps your words as said. Change Rewording to use a tone."; the planner then gets As I said it.

  Changing any row makes the style the user's own, `mine`. A preset chip keeps the card's Tone (presets have none). On Windows the card is a code-built panel, 224 wide, in the explorer column. It uses `ComboBox` rows and `ToggleButton` chips, with automation ids `ClipStyle.*`.

**Presets** (`shared/data/clip-styles.json`):

| Preset | Captions | Music | Length | Shapes | Rewording | Excluded from the AI's choices |
|---|---|---|---|---|---|---|
| Auto | Auto | Auto | ≤60 s | 16:9 + 9:16 | Fix only | none |
| Punchy talking head | Punch-in | Auto | ≤45 s | 9:16 | Fix only | none |
| Calm story | Minimal | Auto | ≤90 s | 16:9 + 9:16 | Fix only | emoji styles |
| Demo / tutorial | Subtitle | No music | ≤120 s | 16:9 | Never reword | emoji styles |
| My style | the Settings default, else as Auto | | | | | none |

A new project's card starts from the Settings default, or from Auto when there is none.

**Rules.**

- **Each clip's caption look.** Every clip renders with its own pick when one applies, else the project's captions (`captions.styleId`, the project default). `Project.captionSettings(forClip:)` resolves it once for the preview, the export, Export all, the SRT, the export fingerprint, the CLI and the Explorer row's thumbnail, so three clips export in three styles. A pick is `captionPicks[clipId] = {styleId, reason, overrides?, by?}`: `overrides` are that clip's caption overrides (Make it postable's case, words per line and font; without them a pick keeps the project's overrides only when the styles match), and `by: "user"` marks the creator's own choice (Claude's picks omit it). The creator's pick always applies; Claude's applies while captions are Auto, or when it keeps the style the creator fixed. The position stays the project's.
- **Choosing a style.** With a clip open, a gallery tile, the Export picker, the CC lane's switch or the card's Captions row makes that style the clip's own pick (`by: "user"`, one undo step "Change caption style"); it stays whatever the project default or Claude does later. With no clip open (Full Take), it changes the project default, which clips without a pick follow, and fixes the clip style's captions, so Claude's picks of another style stop applying. The Captions panel's fine-tune edits the open clip's pick while one applies, else the project's captions.
- **Which applies.** Under the Captions STYLE row, with a clip open: "This clip: Bold Pop · Claude's pick" (Claude's reason after it), "This clip: Glow · your pick", or "Project default". While the clip has its own pick, **Use project default** drops it as one undo step.
- **Fixed captions.** A caption style fixed on the card with no clip open is the user's fixed choice for every clip without their own pick; no AI pick of another style overrides it: `recording(picks)` is a no-op unless captions are Auto, and the pick request is never sent. Choosing a gallery tile while the preset is Auto makes the style `mine`.
- **Auto.** With Auto captions, Pick styles (§6.1) sends one request for all clips, at most 24. The request uses the versioned prompt `shared/prompts/caption-pick.json` (AI spec §17) at decision (extra high) effort and goes through the inline connector confirmation. The reply gives `captionPicks[clipId] = {styleId, reason}`, never replacing the creator's own pick; each clip then renders with its pick. If the user fixes a style while the request is running, the reply is dropped.
- **Persistence.** Each choice is one undo step. Settings saves `clipStyle.default` without `captionPicks`. Picks for deleted clips are pruned at the next pick. The mode, count and cap are Settings only (`clips.mode`, `clips.autopilot.count`, `clips.autopilot.capUSD`), never in the project; both Cores replay `shared/fixtures/clips-mode/clips-mode-settings-cases.json` (from `tools/fixtures/clips-mode/generate_clips_mode.py`).
- **Tone storage.** `clipStyle.tone` is optional in every project schema version and needs no bump: 0.1.0 is unreleased, the field is omitted at Auto, and it is never written as "auto" (`tools/schemas/generate_clip_style_tone_schema.py`). Readers check its shape only, since a saved tone lives in the settings of the Mac that chose it; an id a reader does not know plans as Auto.
- **Still owed.** Claude-sourced emoji for Emoji pop (it uses the keyword rule for now). The Windows Pick styles action and its consent (Windows records and applies picks, but has no button yet). Music, Length, Shape and Rewording are stored for the planner and music packages, which consume them.

### 6.7 Make it postable

The planning worker shows **Checking** while the connector reads the clip as a viewer will hear it: after cuts, in playback order, with the part boundaries marked. Find Clips suggestions get the same check. If a clip doesn’t hold together, the planner tries once to restore the missing setup or smooth the transition, then checks it again. A clip that still fails stays in the list. Find Clips keeps the original suggestion if the repair duplicates another suggestion or breaks the preset’s overlap rule.

Existing clip rows show **Holds together**, **Doesn’t hold together** with a short reason, or **Not checked**. If the check times out or cannot return a valid result, the row says **Check unavailable**. The check is not a priced action: it and the repair are skipped on connectors that charge per request, and the row says **Not checked: the connector is billed per request**. Neither skipped outcome starts a repair. The project saves the outcome; older projects still open without it. Editing the heard wording, including applying a voiced rewrite, clears the verdict without sending another check. When Claude mode maps draft clips onto the confirmed transcript, it only keeps a draft verdict for identical heard wording and part boundaries.

Rerunning Make it postable checks existing voiced rewrites in place of their source words. When confirmed wording differs from the draft, Find Clips checks it and can try one repair using the confirmed transcript and the selected preset. This work uses the time left in the original 60-second Find Clips check budget.

User, 2026-11-04: "still too hard. too many click to actually use it. claude code should make the best decisions. in extra high effort level." The approved mockups "One-click postable clips" (parts 1–3 and 5) and "Fewer moves, music and captions" (part A) set the target: **four moves from drop to post** (drop, click a clip, ✦ Make it postable, Export). Questions never block; the review says "Claude chose X · Change". The planner is ai.md §16.

**Before the click.**

- **On drop,** transcription starts when the chosen engine is free (on this Mac), as before. When it finishes, Find Clips starts by itself if the AI is free too: a CLI on its plan, a local server or Apple on-device. An API-key connector still waits for Find Clips and asks inline first.
- **Suggested** ranks its rows by score, best first: the planner's once it scored the clip, else Find Clips' own. On Mac each suggestion shows its shape, length, score and reason. A story has a duration-weighted parts strip in play order, labeled with source times where they fit. When Custom finds that something isn't said, show **Not in this take: …** separately from the reason. A stretch shows its source range.

**Ways in.**

- the selected (or hovered, or focused) clip row's **✦**, kept or suggested. It is 22 × 20 like ⋯, so a 176 pt row keeps its title. Its tooltip and spoken name carry the price: "Make it postable · up to $0.06". Rewrite Clip {n} moves to ⋯, the context menu and the row's accessibility actions;
- the clip bar's first verb, **Make it postable** (wand icon), on a kept clip's tab and after Keep and Dismiss on a suggestion's;
- **Clip › Make It Postable** (so the command palette), titled with its price, on the selected row's clip, else the open tab's;
- **✦ Make top 3 postable**, a row at the top of Suggested when there are two or more suggestions. Claude reads the take and picks up to that many moments before planning them. A moment can be a story made of beats from across the take, a showreel, or one stretch. The planner uses only each moment's parts and keeps their play order. Each clip has its own cap and undo step and is kept before its other decisions are applied.

A suggestion is kept first, in the same undo step as everything the run applies.

**Automatic looks.** In Make it postable and Claude mode, Claude places zooms, punch-ins, motion titles, lower thirds and emoji pops on the words they serve. The review lists the reason for each placement; undo stays part of the clip's edit. These effects need no separate click or spend. Claude can also choose a short title for the exported cover only. Caption styles and their catalog order stay the same; the planner's default font is Roboto Black unless the creator fixed another font.

**Motion templates.** Use a title-sized counter when a number carries a beat. Automatic placement puts counters, kinetic captions and logo stings above the measured face in the final, zoomed crop, or just below it if there is no room above. It avoids active captions and falls back to the top if there is no room in either band. An explicit top, center or bottom position overrides this in preview and export.

**The cap.** The button's amount is an upfront ceiling, and the click approves it. It is the voice for up to the planner's rewrite limit on this clip's length (`maxRewrites` × `maxRewriteTextWords` words, at most the clip's own words, at the clip's mean word length, Eleven v4), doubled for Rewrite's automatic fixes. It adds a generated track for the clip's edited length when the clip style allows one. When nothing can cost anything (no voice can be made and no track may be generated), the button has no amount. Inside the cap, every paid step goes through the existing quote, approval and spend-ledger paths. Before a step runs, its price is checked against what is left, and a step past the cap does not run. Paid takes are never discarded.

**The run** (the right column's **Make it postable** job, which stays in view while the run drives Rewrite):

1. "Reading the clip…" (for a series, "Waiting for Claude…", "Reading clip 2 of 3…", "Planned clip 2 of 3."), driven by `ClipAutopilotProgress`: the planner at extra high effort (ai.md §16), holding the project's AI lease. An API key's send asks inline first, as every send does. The request carries the clip style's fixed caption style, if any, and a note with its Length ("Keep the finished clip at most 60 s.") and Rewording.
2. "Cutting 6 fillers…" (or "Making N cuts…"): the corrections (`EditCommand.correct`), cuts, pause cuts, clip span, title, captions (Roboto Black applies; it is bundled), the clip's look and speed (clip controls, §6.9: the speed normalised as the Clip section's slider is), zooms, the hook's title card and post text apply as one change.
3. "Voicing 2 fixes…": each rewrite opens Rewrite's own session on its words, with the planner's text as the reply. The driver then presses what a creator would, in Rewrite's own controls: Get Price or Make Takes, Choose Take, Use Takes, a priced Make Takes within the cap, and Keep fixing within it. It never presses Discard, Done, Keep original words, Ask again or Try again, with one exception: a phrase the voice check blocks is kept as recorded on its own, and when nothing is left to voice the driver applies the text fixes or ends the Rewrite ("Not your voice here", §6.3). A take whose only problem is the join's loudness is used (lead decision), and its row says "Join may sound slightly louder · ▶". A missing voice, a consent, or a step past the cap stops that rewrite: its row says why, and Rewrite stays open on it.
4. "Picking music…": `MusicPanel.suggest` with the plan's mood, then the first free track (library or folder), or a generated one within the cap when the style allows. Then `use`, `settled()` and the level `underVoiceDb` under the voice.
   A series waits for all its plans before buying music, shares one new bed per mood, and names each bed once in the summary: “Music: ‘Warm piano’ for 3 clips”.
   A story or showreel gets one continuous bed whether it is made on its own or in a series.

**Clip shapes.** Every newly proposed stretch or story part must span a complete sentence and play for at least 8 s after cuts and pacing; showreels keep their shorter beats. Claude uses at most one jump per 30 s outside showreels, and in takes under about six minutes of speech it prefers one continuous stretch and explains any join.

**Pacing.** Claude mode and Make it postable tighten pauses of 0.4 s or longer within each story or showreel part to 0.12 s, leaving single stretches and the creator’s pause edits alone. Turning a story or showreel into one stretch disables its pacing cuts. A pause restored in the full take or a single stretch stays restored when a story or showreel uses it. The Pace line and duration checks count restored pauses at their full length. One Undo reverts the plan and its pacing cuts together. Undo on the pacing row leaves pauses the creator later restored or cut again as they left them.

The active story or showreel shows its paced pauses inline, even below the project’s pause threshold. Restore an individual pause from its transcript marker. Undo on the pacing row reverses only the pause changes made by that row, leaving later pause edits alone. Series discovery checks the lengths of multi-part clips and showreel parts after pacing, not against the recorded spans.

**Stop** ends at the next safe point and keeps what is done. ⌘Z during a run stops it too.

**Undo.** The whole run, the keep included, is **one undo step** named "Make it postable". Each decision also has its own Undo in the review, which takes back only that one as its own step: cuts restore, the clip and title go back, captions return to before, the look or the speed goes back to the clip's before the run (the other clip controls stay), the zoom and post text go, the hook's title card goes (the post text keeps the hook), the music goes back to the previous track, and a voiced rewrite's segment is turned off, its paid take kept. **Undo All** takes back every decision still applied as one step.

**The review** (one panel, no pop-ups). On Mac, Claude does it all and Make it postable use the same creative proposal card. Claude can pick a single stretch, a story, or a music-led showreel inside the offered material. The card shows the shape, title, length, score, ordered parts and cuts. **Opens**, **Picture**, **On screen**, **Extras**, **Captions** and **Music** each expand to explain Claude's reasons. Free and paid asset chips sit above the spend line ("$0.39 of your $2 limit"). **▶ Play** starts with the first part in play order.

**Keep** accepts the proposal (the run is one editor undo step). **Undo** takes back its decisions and leaves the card available for **Change…**, without deleting paid files. Taking back Claude's pause cut puts the pause back as it was: it doesn't count as the creator keeping that pause from Tighten pauses, so the undone project matches the one before the run. **Change…** opens a field and chips directly under the card ("Shorter", "Calmer music", "No graphics", "End on the telecom deal", "Make it a story instead"). Return sends the existing revise template with the previous plan; Esc closes. The new card marks changed rows. Existing paid assets are reused when still requested, at no new charge; anything new uses the same allowance. No sheet or alert opens.

- **Length and score** use the length the export renders: the clip's edited length (voiced phrases at their takes' length) divided by its speed. The verdict has Claude's reason ("Worth posting · One clear idea with a payoff").
- **Decision controls** on Mac (or the original per-decision review on Windows) show each decision with its reason, then ▶ (jump 1–1.5 s before it and play), Undo, and Change where they act:
  - "Cut “uh”"; "Tightened a pause"; "Tightened the clip to 0:46";
  - "Claude chose the title “…” · Change" (inline rename);
  - "Corrected “Tvilio” → “Twilio”", with ▶ and Undo;
  - "Claude chose Vox Bold captions, UPPER, 3 per line · Change" (Captions). A font that is not bundled reads "· {family} {weight} once bundled";
  - "Claude chose Warm Print at 70% · Change" (the label alone at 100% and for As filmed; "Claude's look wasn't available; kept as filmed" when the plan named a look this build lacks) and "Claude chose 1.1× speed · Change", applied, each with ▶ (play from half a second before the clip starts) and Undo. The look row's detail is Claude's reason, plus "· Fix: temperature −12" when the Fix measured on the sheet frames was applied (looks spec 2026-11-28 §9.6). Change shows chips in the row: for the look, Claude's alternatives as "✦ Golden Hour", up to three other looks of the same category, As filmed, the amounts 50%, 70%, 85% and 100% other than the current one, and "All looks in Picture ›" (Mac; on Windows once it has a Picture tab); for speed, the Clip section's presets, 0.75×–2×. A chip applies at once as one undo step ("Change look", "Change speed"), the row reads "You chose …", and the headline's length follows the speed. The row's Undo still goes back to the clip before the run: for the look, its whole colour state (base look, fine-tuning and grade). The original look at 1× adds no row;
  - "Zoom to 1.15× · Change" (Motion);
  - "Voiced “…” in your voice · Change" (the phrase card, opening Rewrite on those words);
  - "Claude chose music “…” · Change" (Music, the labelled button beneath the viewer on Mac);
  - "✦ Claude wrote it as {tone} · ▶ · Undo · Change" when the plan was written in a tone (the clip style's Tone, or Claude's pick under Auto; ai.md §16.5), first in the list, with "{what the tone changed} · voiced {n} phrases, {spent}" such as "Hook first, two lines tightened · voiced 2 phrases, $0.18". ▶ plays from half a second before the clip. Undo takes the tone's rewording back (every voiced rewrite of the run turned off, paid takes kept) as one step. Change shows the tones as chips in the row (the catalogue's, the saved ones, then As I said it; not Rewrite's fixes). A tone takes this clip's decisions back and plans it again in that tone, all as one undo step ("Change tone"); voicing its lines follows the run's price and cap rules. As I said it takes the tone's rewording back as one step ("As I said it") and the row reads "You chose As I said it";
  - "Claude chose the hook “…” · Change", with "Title card for the first 2 s · the post text keeps it", ▶ and Undo. The hook is an Ask Claude title (§6.8, `ClipEffect` kind `title`, position top, Roboto Black, the caption family of the clip styles) over the clip's first ~2 s as it renders: from one overlay fade (0.12 s) before the clip's first frame, so the first frame and the thumbnail show it whole, to the source time two rendered seconds later, cuts skipped and at the clip's speed (`ClipHookTitle`); a clip shorter than that shows it to its end. Change opens a text field in the row (at most 80 characters); Return applies it to the card as one undo step ("Change hook") and the row reads "You chose the hook “…”"; Escape closes it. The row and the post text read the card as the project has it now, not the run's stored hook: an undo of Change, inline chat Adjust, or any other edit of the card shows at once ("Claude chose …" while it reads Claude's words, else "You chose …"). A press on the card in the timeline's E1 lane opens this review with the hook's field. Undo removes the card; the post text keeps the hook it last showed. A second run on the same clip replaces its card. The card shows on the timeline's E1 lane as "Title".
- **A question** shows "Claude chose “X”" with Change. Change shows the other answers as chips in the row. Picking one takes this clip's decisions back and plans it again with that answer as the note.
- **Post text** (with the music's credit line) shows in a read-only field with **Copy**. It opens with the hook on its own line unless the post already says it, and keeps it after the card's Undo.
- **Top clips** (after ✦ Make top 3 postable): rank, title, "8/10 · Worth posting", and Waiting, Making…, Ready, Stopped or Failed. A row shows that clip's review.
- **The footer names the next step:** "Next: wait, or Stop to keep what's done." · "Next: Export. The post text is copied with it." · "Next: wait for the export." · "Next: try again, or edit the clip yourself." Its primary is **Export · 16:9 + 9:16** (the clip style's shapes), Stop while it runs, or Try Again after a failure. On Mac, Undo for a finished clip is on its proposal card.

**Export** is one click. The clip renders once per shape of the clip style (`beginExport(targets:folder:aspects:)`) into the export folder. The post text, including the music credit, is copied as the export starts.

**Clip style** (§6.6). The run reads `project.clipStyle`, else the style a new project starts with (`catalog.initial(saved:)`). A fixed caption style is the planner's `captionPreference.styleId`, and Auto leaves it to Claude. Off keeps the project's captions and adds no captions decision. Music Auto allows a generated track when no free one fits; Off adds no music. Length and Rewording go to Claude in the request's note, and the review flags a clip longer than Length. Rewording Off keeps the speaker's words: rewrites show as "Claude suggests …" and nothing is voiced. Shape is Export's shapes.

**Spoken retakes (Mac and Windows).** After a newly imported video's first transcription, VoxClip applies detected spoken retake cuts as one undoable edit, before automatic Find Clips. The transcript editor shows one inline row: "Cut 1 spoken “cut this” retake" or "Cut {n} spoken “cut this” retakes". **Keep** dismisses the row and leaves the cuts. **Undo** restores those words without undoing other edits; when it is unavailable, the button stays visible with a reason. Claude does it all keeps the cuts automatically, with no row. No commands means no row, and reopening a project never repeats the pass. See [Editing §5.1a](spec/editing.md#51a-spoken-edit-commands).

**Claude does it all** (User, 2026-11-05; approved mockup "Claude does it all", frames A–D). In Claude mode (§6.6) a newly opened video runs the whole loop with no clicks:

1. **Transcription and moments.** Claude reads the transcript and picks the strongest moments for a series, even after a paid transcription if the AI send itself is free. When one story runs across the take, Claude starts with its strongest beats. Manual Find Clips is still available.
2. **Make top N postable** starts when the moments are ready. `clips.autopilot.count` is the maximum, and the clips share one per-video budget. Each plan gets the moment's parts in play order and the clip style's effective tone. Claude Code and Codex plan at most three at once. A rate-limited clip shows "Waiting for Claude (rate limited) · retrying in 8 s" with its actual delay. If the retries run out, the clip shows Failed and the rest continue. Each plan is applied as soon as it is ready, one clip at a time. **Review** is available as soon as the first clip is ready. Later clips turn Ready in their own rows without changing the clip under review.
3. **The run card (C)** replaces card A at the top of the Clips section: "✦ Claude is making 3 clips" with a small **Stop**, step lines ("✓ Transcribed 5:48", "✦ Finding clips…" while Find Clips runs, then "✓ Found the best moments · 7 · top 3 kept", "✓ Clip 1 “Most founders price wrong” ready · 0:41", "✦ Clip 2: rewording 2 phrases in your voice… · $0.18", "○ Clip 3 waits"), a thin `ai.tint` progress bar, and "Spent $0.42 of $2.00 · Next: wait, or Stop to keep what's done." Clip rows show a pill: Ready (`status.success`), Making… (`ai.tint`) or Waiting. The creator can keep editing and playing; their edits are their own undo steps while Claude waits. The look and its review row wait for the assembled series, with one look and amount and a per-clip Fix. If Stop or a planner abort ends the run first, the clips kept Ready choose their shared look the same way. The look joins each clip's existing undo step. Export stays visible but disabled while colour is pending: "Next: wait for the series colour before exporting."
4. **The cap.** A step that needs more than is left stops the run at the cap with an inline row, "Needs about $0.40 more" and the priced primary **Continue · $0.40**, and "Continue approves exactly $0.40 more for voice or music on this video." The same block (the line, **Continue · $0.40** and the approval line) also sits in the Make it panel's footer while that run waits, under "Next: Continue, or Stop to keep what's done."; both press one action, `continueClaudeMode()`. Continue approves exactly that amount (rounded up to the cent) and the step goes on; Stop keeps the creator's words for it ("Kept your words … would pass this video's cap"). Nothing is ever spent past the cap plus what Continue approved. At $0 nothing is voiced or generated and nothing asks: rewrites read "Claude suggests …" with "Spend is $0 per video, so your words stay. Change voices it in Rewrite."
5. **Done (D):** "✦ 3 clips ready", "Spent $0.61 of $2.00 · 4 phrases in your voice · music from the free library", the primary **Export all 3 · 16:9 + 9:16** and a ghost **Review** (the Make it postable job on the first clip, whose Top clips list reaches the others), "Next: Export. Each post text is copied beside its video.", and a dashed note, "Drop the next video: Claude starts on its own." After Stop the headline reads "✦ Stopped · 1 clip ready" and Export all takes the ready ones.
6. **Export all** renders every ready clip in its style's shapes into the export folder (`beginExport(…, postTexts:, keepGoing: true)`). Each video gets its post text beside it as `<video name>.txt`; the first clip's is copied. One progress line ("Rendering 3 of 6 · 42% · about 1 min left"); a file that fails is named inline ("Clip 2 · 9:16: …") and the others still render. Then "Next: post them. The first post text is copied; each is beside its video."

Both CLIs also apply the other edits as plans arrive and wait for the assembled colour before exporting.

If you undo a clip's Make it postable step before the series finishes, Redo restores that clip's edits, its look and the "Claude chose …" row together once the series finishes. Undo takes them back together again. If you picked a different look while waiting, it stays on the clip; undoing your look brings back the series colour and its review row. If you press Stop or planning fails, only Ready clips you still have kept and haven't undone choose and receive the shared look. If none remain, no shared look is added. **Review** opens or switches to the first Ready clip still kept, and **Export all** only counts those clips. If none are left, **Review** is disabled ("No ready clips to review.") and the footer says "Next: ✦ Make it postable on a clip."

**Revoice the whole clip** (2026-11-07, ADR-R46). When a clip's planned rewrites would sound stitched (40% of its spoken words re-voiced, or 2 phrases that can't fit), Claude revoices the whole clip in place of patching if the price fits what is left of the cap. The review row reads "Revoiced the whole clip in your voice, lip synced", with the rule's line, "video matched (−1.3%) · sync-3 · {spent}", and Undo. Over the cap it patches as before. A choice row "Patched your phrases in your voice" then says why and "Revoicing the whole clip passes this video's cap; nothing is spent until you click it." Its action is **[Revoice the Whole Clip · ≈ $x]**, and that click approves exactly that price.

**Paid work is handed back** (Mac, 2026-11-21; voice-lab §8.17, amends ADR-R46's "Claude mode patches on its own"). Claude never discards paid work and never pays for the patch on top of a paid whole clip.
- A whole clip that stops takes at most one automatic Try Again: free when its lip-sync result is kept, or the unfinished voice part when it fits what is left of the cap. Never after a stale stop, a changed voice input, an unconfirmed submission or a stop that waits for a voice, Voice Lab, an editable project or an Undo, and never I Checked fal.ai, Start Over or Use the Voice Without Lip Sync.
- A paid whole clip it still can't finish stays in Rewrite: the row reads "Finish the whole clip in Rewrite: its paid voice is kept" with the stop's line and **[Show in Rewrite]**. What it cost is charged to the run, no phrase is voiced on top, and music still runs.
- Only a stop with nothing paid patches: "Voiced only the changed phrases: the whole clip couldn't be revoiced here" or "Voiced only the changed phrases: the whole clip didn't finish", with the reason. A lost lip-sync submit answer reads "Stopped to check the lip-sync charge" and stops the batch.
- The phrase driver never presses Keep My Original Audio, Discard Takes or a close's Discard. An open Rewrite holding paid work stops a run with "Finish the open Rewrite first. {Your {n} paid takes (≈ ${x}) are kept | Your paid whole-clip voice is kept}.", and Use that couldn't put paid takes in stops with "Use couldn't put the takes in: {why}. Your paid takes are kept in Rewrite." A Rewrite whose every phrase keeps its recorded audio applies its text fixes or presses Done and closes with no question.

**When it does not start.** A reopened project never starts (its video is not new; the run is not stored in the project), nor does a read-only one, nor a second time on the same video. If the AI isn't set up, card C says so with the one action that fixes it: "Claude isn't set up yet. Choose Claude Code in Settings › AI, then Claude starts on its own." with **Set Up Claude Code…** (Settings › AI). A chosen Claude Code or Codex that nothing has checked yet is not missing: Claude mode runs its free status check (the one Rewrite runs; it sends nothing) as the video opens, and card C waits on "Checking Claude Code…" until it answers. Only a check that found it missing, signed out or too old shows the set-up card, each in its own words: "Claude Code isn't installed on this Mac. Install it, then check it in Settings › AI.", "Claude Code isn't signed in. Sign in once in Terminal, then check it in Settings › AI." or "Your Claude Code {version} is too old for VoxClip. Update it, then check it in Settings › AI.". A card blocked on set-up looks again, and goes on by itself once clear, when a status check finds a sign-in, a send through the AI succeeds (a Rewrite's answer), Settings closes, or the chosen AI or its path changes. For an API-key AI, or a CLI signed in with one, "… bills each send to your key, so Claude waits for your OK to find clips." with **Find Clips** (the inline send confirmation).

**When Find Clips stops.** If a request says the model is unavailable or the CLI is signed out, the same card shows the reason with **AI Settings…**. The unavailable-model message names the model and tells the creator to pick another or refresh the list. If the send needs approval, show **Find Clips** to ask inline. If it finds nothing or fails otherwise, show the reason with **Find Clips Again**. Only a connection failure or timeout retries on its own, at 2, 8 and 30 seconds, and only for a send that needs no new approval (AI spec §16.13).

**Timeline.** On Mac the eight-lane timeline starts between 300 and 346 pt, capped at 40% of the work area. It leaves room for the 16:9 viewer where possible; in a shorter window, scroll the lanes, resize the pane, or use Maximize Timeline.

- **Windows.** The row ✦ is Make it postable and Rewrite moves to the row's menu, under "✦ Make it postable · up to $x". The Suggested header shows "✦ Make top N postable" from one suggestion up. The clip bar shows the verb, titled with its cap, or "✦ Review" once the open clip's run has finished. The palette has "clip.makeIt" and "clips.makeTop". The run and the review are an inline job in the right column (`MakeItPanel`), with no dialog. A first or billed AI send asks inline: in Find Clips for moment selection, in Make it postable for planning. Windows renders zooms (motion cues, in the Mac's order: orient, look, censors, motion, overlays; a preview holds still with Windows' animation effects off) and music; the review's zoom row ("Zoom to 1.20×") has ▶ and Undo, and its music row ▶, Undo and Change. The cap prices the voice; a generated track uses only what the cap has left. Each clip exports in its own caption look: Make it records the style and overrides as the clip's pick, a style chosen with a clip open is that clip's own ("your pick"), and Fine tune edits the open clip's own look. Context-demo placements (screen recordings) render as on the Mac (§6.9): over their placement on the scope's edited clock, upright, in the Mac's order. Ctrl+Z restores everything except the post text, since Windows keeps post texts outside undo history; the review's Undo all restores the post text too. Claude mode runs on Windows (cards A–D, Settings › Clips, the status bar item). Windows still asks how to transcribe a new video. When the transcript arrives, Claude takes over and picks moments once per video. The cap covers voice only. The review's tone row and the Rewrite-as strip (§6.3.1) are built: the selection flyout, Ctrl+R, the clip rows' menus, the scope bar's Tone menu with "+ Save as my tone", and Settings › Clips › Your tones.

#### 6.7.1 Claude sees the picture (approved 2026-11-07; part 1 built the parts, part 2 shows them)

The user approved this mockup on 2026-11-07, and agreed that small frames may be sent to the chosen AI. ADR-R48 and
ai.md §19 hold the rules. Part 1 (track/v2-eyes-1) built the analysis, the decisions, the frame sheet and the image
wires; part 2 (track/v2-eyes-2) shows them in Make it postable and Claude mode and writes the cover on export.

- **When.** The frames are looked at once per video, on this Mac, as soon as the transcript exists and while Find Clips
  runs, so they are ready when a clip's plan is sent. A video VoxClip cannot read goes on as text only.
- **Review rows,** first in the review (after the tone row), in this order, each with ▶ and Undo (each Undo is one step of
  its own) and saved with the project:
  - "Opens on a clear look at you", with "Your eyes were shut on the first frame, so the clip starts in the pause 0.4 s
    earlier" ("You were looking away on the first frame", "The first frame was blurred" or "Your face wasn't in the first
    frame" when that is why) and the two frames (the first one tagged "eyes shut" when it is). The start
    moves only inside the silence before the first word, never across a word, and only when the first frame is not a clear
    look and one there is. No row when the start stays.
  - "9:16 follows your face" ("1:1 follows your face" for a square clip): the crop centres on the measured face instead of
    the middle of the picture, for the 9:16 and 1:1 exports; 16:9 is unchanged. No face measured, or no 9:16 or 1:1 in
    the clip style's shapes, no row.
  - "Blurred the phone screen at 0:12–0:16" with Claude's reason, one row per screen Claude chose to blur, with Undo ·
    Change. Change lists every screen it measured with inline Blur toggles. When the AI was text only, nothing is blurred and
    the row reads "Phone screen at 0:12–0:16 left sharp" with an inline Blur.
  - "Cover frame chosen" with Claude's reason (or "Eyes open, the clearest look measured on this Mac") and " · saved next
    to the export as a cover image", and its thumbnail. Change shows the three candidates inline; a click picks one.
- **The send line,** under the score line, says what went to the AI, the count and phrase in bold:
  - "{AI} read the clip's words and **24 small frames** (one per sentence, 320 px) on your Claude plan. Faces were measured
    on this Mac." ("on your ChatGPT plan" for Codex, "billed to your key" for an API key, nothing for a free local model).
  - A connector without images (Apple Intelligence, Ollama, LM Studio), or a key whose run cap could not cover the images:
    "{AI} read the clip's words and **a text summary of 24 frames**. Faces were measured on this Mac."
  - The count is the clip's (fewer for a short clip). Under it, a strip of up to five of the frames sent; a click seeks the
    preview.
- **Claude mode** applies all four within its cap, as it applies every other decision.
- **The cover on export.** The frame at the cover's time, exactly as the export shows it (crop, captions, titles), is
  saved as `<export name>-cover.jpg` beside the video and embedded as the MP4's cover art; the video's streams are
  unchanged (doc/publishing.md §7).
- **Windows** (W6) has the same rows, order and copy, with "this PC" for "this Mac" ("Faces were measured on this PC.", "the clearest look measured on this PC"). It differs in three ways:
  - An API key always gets the text summary, because Windows has no image prices for the run cap.
  - There is no frame strip under the send line and no row thumbnails. The cover's Change lists the other candidates as "Frame N at m:ss" chips.
  - The rows and the send line appear only once the face models are on.
- **Privacy.** Faces, eyes and screens are measured on the Mac. The frames sent are 320 px stills, one per sentence; no
  video, audio, file name or recognised text is sent. Frames go only with a Make it postable send the user started (or
  Claude mode's run), to the connector the user chose; the connector confirmation names them.

### 6.8 ✦ Ask Claude on a selection, clip or time range

The user points at part of the video and says what they want in plain words ("blur the invoice on screen and add a pop"). Every **✦ Ask Claude** entry opens Agent Chat (§6.11) with the pointed-at context attached; the standalone Ask Claude panel is retired on both macOS and Windows. Proposed effects are stored as the project's `clipEffects` (project schema v4) and `motionCues`, render identically in preview and export, and are reviewed and adjusted inline as effect cards in the chat thread (`spec/agent-chat-proposals.md`). The Core toolbox, wire schema and vision building blocks remain AI spec §18.

**Where it opens.** On both macOS and Windows, every **✦ Ask Claude** entry opens Chat, sets the aim to the selected words, exact time range, or clip, and focuses the composer. It leaves manually attached context alone. Chat displays any AI setup, unsupported-connector, or read-only gate inline—no entry opens a sheet, dialog, pop-over, or separate panel.

**Aim tag.** An orange-wash tag inside the message box shows what the next message is about: for example, `0:42–0:51 · Clip 2`, `0:47 · paused`, or `“said we could bring…” · 8 words`. The placeholder follows the aim. Pausing sets a moment only if Chat is still aimed at the clip. Dragging a range or selecting words changes the aim; the timeline shows the aimed range and the transcript washes selected words orange. A send keeps the aim; × returns to the clip. Shift-click the timeline ruler to insert its time at the message caret. A range uses the edited time of the open clip, or the edited project time in Full Take.

At the start of a turn, a range is resolved to the source it covers. An earlier cut in the turn never brings more words into scope. Steering with a new aim switches the rest of the turn to that aim and updates the turn's tag.
To tighten an untouched pause, aim at the silence itself; the words on either side need not be in the range. If the pause has already been shortened, aiming at the remaining silence alone is refused: “This pause is already tightened. Point at the words around it, or ask.”
If the aimed words disappear, Chat returns to the clip and shows “The words you pointed at are gone. Aiming at the clip.” In Full Take it says “Aiming at the full take.” instead. If a trim or delete cuts a marked frame, Chat returns to the clip and shows “The marked frame was cut. Mark it again.” These resets go for good once the composer's aim moves on. A queued message or steer checks its mark when it goes out: if the frame was cut meanwhile, it goes without the mark (no picture or coordinates) and the composer shows “A message’s marked frame was cut, so it went out with its clip.” If a mark's picture can't be read at Send, Chat sends its position and shows “Picture not available for that message, so Claude gets the mark’s position.” If more than 3 marked messages go out in one request, at most 3 carry pictures and Chat counts what went: “3 pictures went with those messages, so Claude gets the other mark’s position.” These notices are about the message that went out, so they show only once it goes out, show once per step (a retry after a network failure doesn't bring one back) and stay when the composer points elsewhere. Any decision clears them: Keep or Undo on any clip card in the chat, Keep, Remove or Dismiss on a proposed clip from the sidebar, the Clip menu or the clip bar, Keep All and Export, or a mode change. While a request is checked or runs, the sidebar's Remove and Dismiss and the Clip menu's Remove Clip on a proposed clip are disabled with “Stop the running turn to change this proposal.”, Keep All and Export (including an Export dialog opened before the turn started, and Mac's Try again and Make it postable's Export) says “Stop the running turn to export.” on both platforms when it would keep pending turns, editor Undo and Redo disable with “Stop the running turn to undo.” and “Stop the running turn to redo.” (and never discard receipts for charges already made), and on the Mac, already-opened priced offers disable with “Stop the running turn to approve this offer.” and an open Undo Both confirmation stays open and disabled with “Stop the running turn to undo a change.”. A Discard and Remove confirmed after a request started keeps the question and the takes and shows the same reason under it. On Windows, session notices such as **Try Again** and **Continue** take priority, and the aim-reset note clears on the next send.
In Full Take, a selection across recordings leaves **✦ Ask Claude** visible but disabled: “Select words from one recording”.
**Ask again** restores the turn's saved aim before focusing the message box. It does not bring back attachments from that turn.

- Effects are judged by their anchors; a sound's natural tail may play beyond the range.
- A word cut includes its de-click handles, up to 100 ms on either edge.
- A correction changes one source word; every clip that uses that word displays the correction.

- **Selection bar.** "✦ Ask Claude" is in the word selection bar (on macOS, after ✦ Rewrite as and before Make Clip; on Windows, the selection flyout's first item with a divider after it). In a story transcript, the aim contains only the visible words selected, not the hidden words between parts.
- **Viewer.** The viewer's ✦ button aims at the paused moment; while playback runs it shows why it is unavailable.
- **Timeline range.** Dragging across empty timeline time marks a range of at least one frame; the timeline toolbar/edit bar then enables **✦ Ask Claude** for "0:12–0:15". Clicking elsewhere clears the timeline selection, but not the chat aim. macOS: the exact range (§5.2, Snapping off or ⌥) is the range, and so is a drag with Snapping on that selects only a pause; a drag over words asks about the words. **✦ Ask Claude** sits in the timeline's edit bar (the toolbar in a shallow timeline). Windows: Ctrl+Shift+drag in FX time still marks this range; an exact range (§5.2) is the range too, and its **✦ Ask Claude** is in the edit bar, so the toolbar button hides while it is set.
- **Clip row.** A kept clip row's ⋯ menu has "Ask Claude…", which aims Chat at the whole clip.

**Windows Chat composer.** The field grows up to six lines. It reads “Tell VoxClip what to make…” before the first turn and “Tell VoxClip what to change…” afterwards. While a turn runs, it reads “Queue a follow-up…”. Use `@` to attach a recording, clip, part or panel. Remove an attachment without clearing the draft. The mode, agent and cap stay visible under the field, and a disabled control shows its reason inline and to Narrator. The first billed send asks “Use your API key for this thread?” with **Allow for This Thread** and **Not Now**. The chat never buys an offer on its own, in either mode. Switching tabs leaves the draft and the active job alone. Narrator announces mode changes, attached context, turn progress, pending proposals and priced offers.

**Effect cards in chat** (`spec/agent-chat-proposals.md`). Each proposed blur, pixelate, overlay text, zoom, emoji or sound renders as its own inline card in the thread with state badge (`Preview`, `Kept`, `Undone`, `Changed`, `Removed`), time range, detail, and **▶ Play**, **Keep**, **Undo**, and **Adjust** (**Done** while open):

- **▶ Play** previews the effect's range on the clip's edited clock with up to 0.75 s on either side, respecting the recording playback hold.
- **Keep** and **Undo** act on that card alone. **Undo all** removes the turn's remaining actionable effects in one undo step without disturbing clips or other changes; **Edit › Redo** restores that batch until another edit occurs.
- **Stale-card guards.** An effect edited outside chat becomes **Changed** (showing the proposed values) and refuses card actions with “This effect changed outside the chat.” An effect removed outside chat becomes **Removed** (not **Undone**) with “This effect was removed outside the chat.”
- **Ask again / Done.** Under an effect turn, **Ask again** reattaches the turn's context and focuses the composer; **Done** closes inline Adjust when open.
- **Whole-clip changes and paid offers.** Non-effect clip changes (speed, look, captions, trims) stay as turn change rows, and paid actions (voice rewrites, generated music, illustrations, Make it postable) stay as priced offer rows that hand off to their existing Rewrite, Music, Illustration, or Make it postable approval flows.

**Adjust.** Inline inside the effect card, each edit one editor undo step:

- **Target and Follow (blur / pixelate).** Shows “Claude chose … · Change Claude’s choice” and a **Target** picker over locally detected faces (Vision on macOS; `WindowsAskClaudeVision` `FaceDetector` on Windows; no frames sent) or a free box. **Follow** picks “Hold still”, “A face”, or “The moving subject” (Windows follows faces only and notes that “The moving subject” holds the box still).
- **Box on the viewer.** Blur, pixelate, arrow and circle draw a dashed box on the viewer that maps through the open clip's flip and quarter turns (`ProjectClipControls.mapRect`, §6.9) and the export crop of the turned picture; dragging the box moves it, dragging any of the four corner handles resizes it, and arrow keys nudge it while focused. Edits map back (`unmapRect`) and store the rect as filmed. Inline Box buttons also move and scale the box.
- **Time.** Nudge **Start** and **End** by 0.1 s (sound effects fix End to the sound's duration).
- **Text.** Titles and lower thirds edit their text inline with **Apply** and pick a **Position** (top, centre or bottom for a title; bottom, bottom left or bottom right for a lower third).
- **Emoji.** A **Size** stepper in 25 % steps (50–300 %).
- **Sound.** Bundled **Whoosh**, **Pop**, or **Ding**.
- **Zoom.** **Edit the zoom in Motion ↗** opens the motion cue in the Motion job (§5.2) on macOS, or switches to the clip, reveals the viewer, and focuses the zoom cue on the timeline on Windows.

**On the timeline.** E1 “Effects”, below M1, draws each effect as a labelled block. On Mac, click a block to edit the saved effect in **Titles & effects**; **Titles & effects** above the tracks lists every effect in the current view, including overlapping blocks, even after reopening a project, and can also add a title at the playhead. On Windows, double-clicking a timeline FX block opens inline **Adjust** on its actionable chat effect card (revealing Chat) when present; non-chat effects (e.g. from older v4–v6 projects or the CLI harness) are moved, trimmed or deleted directly on the timeline. FX Motion remains the lane for pan and zoom.

**Manual cuts and trims on Mac.** Drag across the waveform, check the highlighted words or pauses, then choose **Cut selection**. A drag inside a detected pause selects just that pause; a range across several words includes intervening pauses. **Trim clip** exposes the first and last word and their source edge times, with one-word buttons for moving either edge earlier or later. Dragging a ruler bracket previews the edge the edit will actually save, including the clip’s normal lead or tail. These transcript edits do not split a word at the pointer. With Snapping off a drag keeps an exact range instead; it can be played, titled, used to trim an item or to make a clip, but not cut yet. On Edited the frame step, the ruler scrub, I and O and the exact range follow the render plan, so they reach the open clip's lead-in before its first word and its tail after its last; a word drag still snaps to the clip's words. Play range is disabled with "Everything in this range is cut, so nothing plays." for a range wholly inside cut words, and stops where Out plays on the output, so a story part played before an earlier one stops at its own end. In a shallow timeline, the same actions are in its **Edit** menu. Titles, effects, and trims open in the inspector. **Done** returns to the previous panel and puts keyboard focus back on the timeline when it is visible.

**Cut edges on Mac** (editing.md §5.10, issue #42; beside the manual cuts above). A cut between touching words ends in the quiet between them: the edge moves to the nearest quiet point as the cut is made, in the same undo step, with no extra click. The edit bar above the tracks shows at most one cut edge row after the selection text, separated by a divider, in the bar's secondary text with a borderless action:
- With a cut word selected whose edge sits on a quiet point: "Cut edge: quiet point · **Use word edge**" (one undo step, "Use word edge"). Its reverse reads "Cut edge: word edge · **Use quiet point**" ("Use quiet point"); when it can't run it stays, disabled, with the reason beside it: "No quiet point near this edge", "Waveform still loading", "Reconnect {recording} to fix its cut edges", or "Kept beside a voice patch" when paid voice work sits beside the edge.
- Otherwise, while older cuts could move: "{N} cuts can land in the quiet · **Fix cut edges**" ("1 cut can…"). One click, no sheet, one undo step "Fix cut edges"; the row then reads "Moved {N} cut edges into the quiet · {K} kept beside voice patches" (the second part only when K > 0) until the next edit.
- In a narrow bar the drag hint and a reason give way first. A shallow timeline's **Edit** menu lists the same actions; under a disabled range or cut edge action its reason is a line of its own (once for a run of actions that share it), so the menu shows it and VoiceOver reads it. Edit ▸ **Fix Cut Edges** is always in the menu bar.

**Cut edges on Windows** (the same seat, rows, copy, reasons and undo names as on Mac). A new cut lands in the quiet in its own undo step, whichever command made it. The timeline toolbar shows the one cut edge row after the selection's length, behind a divider, in its secondary text with a borderless action: the selected cut's "Cut edge: quiet point · **Use word edge**" or "Cut edge: word edge · **Use quiet point**", the result line of Fix cut edges, or "{N} cuts can land in the quiet · **Fix cut edges**". A disabled action keeps its reason beside it; below 1100 wide the reason gives way to the row's tooltip. The command row's **⋯** always lists **Fix cut edges** (§3.5).

**What Claude can do** (the toolbox, AI spec §18.2):

| Group | Change | Status on Mac |
|---|---|---|
| Censor | Bleep (a 1 kHz tone), mute (silence), each with 10 ms ramps at exact word bounds; captions show × for each letter, on the Voice Lab path (a clip with voiced phrases) and in the CLI's export too | Rendered |
| Censor | Blur, pixelate: a box, held still or tracking a face or the moving subject | Rendered |
| Overlays | Title (Roboto Black; a title wider than 92 % of the frame wraps into balanced lines, at most three, shrinking from 7.5 % to 5 % of the frame's short side, the box growing inwards from the top or bottom; in 9:16 clear of the feed's bands, §5.1), lower third (DM Sans Bold), emoji (bundled Noto), arrow, circle, progress bar | Rendered |
| Timing | Freeze frame (up to 5 s), zoom (a motion cue), jump cut | Rendered |
| Timing | Speed: the clip's own speed, or a different rate for a kept phrase | Rendered |
| Overlays | Colour look and generated illustration, placed over a kept phrase | Rendered; illustration needs a priced click |
| Words | Fix a word (correction) | Applied |
| Words | Rewrite in your voice | Paid row, hands off to Rewrite |
| Words | Translated captions | Rendered (captions and SRT, on both platforms) |
| Sound | Whoosh, pop, ding (bundled CC0), or a credited Openverse sound, mixed under the voice | Rendered; library search has a free click |
| Sound | Music change: "Find music · free library first" opens Music with Claude's mood; nothing is bought | Row with one click |
| Sound | Duck the music | Applied when the clip has music |

**Rules.**

- **Defaults.** A project without `clipEffects` renders exactly as before; every effect is off until Claude or the user adds one.
- **Scope.** Censor effects apply wherever their words or time appear, in every clip and the full edit. Other effects belong to the clip they were made in.
- **Edits.** Removing a clip removes its effects; replacing the transcript clears them.
- **Windows.** Windows opens, saves and validates projects with effects and renders every kind in preview and export through its one compose path, as the Mac does: bleeps and mutes silence the voice over the words' edited bounds with 10 ms ramps and a bleep adds its 1 kHz tone on the rendered clock; blur and pixelate (Skia, strength by region size, edges clamped to the frame) follow the stored track, or hold the stored box when the effect has no track (Windows runs no tracker at render, as the Mac doesn't); titles, lower thirds, emoji, arrows, circles and the progress bar draw after the look and before captions, titles wrapping into the Mac's balanced lines and both text overlays set from the bundled font file's own metrics (HarfBuzz advances, hhea ascent and descent, OS/2 cap height) drawn as positioned glyphs, so their boxes match the Mac's on every Skia text backend; freezes hold the picture at their start while the voice plays on; bundled and library sound effects mix on the rendered clock. Captions and the SRT show × for bleeped words, on the Voice Lab synthetic caption path too.
- **Windows entries and vision.** Every ✦ Ask Claude entry (the selection flyout's first item, Ctrl+Shift+drag or an exact range in the timeline, and a kept clip row's ⋯ "Ask Claude…") focuses Agent Chat with the selection attached; the legacy right-column Ask Claude panel is retired. Windows Vision (`Services/WindowsAskClaudeVision.cs`: `FaceDetector`, `OcrEngine` on the upright frame) supplies face detections and traces face blurs at 0.25 s for inline chat Adjust; it has no saliency tracker, so “The moving subject” holds the box still and the card notes this. The timeline places effects in their respective T1, B1, FX or S1 lane (§5.2), and double-clicking a timeline FX block opens inline Adjust on its chat effect card when actionable.

### 6.9 Clip controls (Clip section)

User request (2026-11-05): "the video speed. It should be a clip speed. We should be able to modify it. Some really basic things like this. They shouldn't be screaming into the screen, but we definitely want to have some standard features of video editors." Approved mockup "Clip controls and Ask Claude", part A.

**Where.** On macOS, **Picture** beneath the viewer opens the selected clip’s looks and Fine-tune (below, "Picture panel"). On Full Take, Picture reads "Open a clip to choose its look." and lists clips to choose from. Right-click a selected transcript phrase and choose **Illustrate phrase…** to review a timed illustration. **Music** opens its own browser. The remaining **Clip** controls sit in the Captions panel: a hairline, an uppercase 30 pt heading "CLIP" with a summary of what differs from the defaults ("1.25× · Muted"), and a chevron. It shows only while a clip is open (never on Full Take). It opens and closes in place; nothing in it opens a pop-up. Gaps use the §16.1 tokens (label gap between rows, chip gap between chips).

**Rows** (open):

| Row | Control | Values |
|---|---|---|
| Speed | a mini slider and its value, then preset chips | 0.5–2.0×, hundredths; presets 0.75×, 1×, 1.1×, 1.25×, 1.5×, 2× |
| Shape | "As the project" or "This clip only", then chips | 16:9, 9:16, 1:1, 4:5; the chosen chip again goes back to the project frame |
| Look (Mac) | the Picture panel's look controls at compact density: the Look row with Compare, Amount, one row of Suggested tiles (as many as fit, at most 6) and **All looks and Fine-tune in Picture ›**, which opens Picture at the clip's look | the 24 looks of `shared/looks/clip-looks.json`; Amount 0–100% |
| Volume | a mini slider and "−3 dB"; while muted, "Source muted · Unmute" | −24 to +12 dB, half decibels |
| More ▸ | folds Fade in, Fade out, Mute source, Flip and Rotate | fades 0–5 s in tenths; Rotate turns 90° clockwise and shows "90° → 180°" |

Rotate shows only when the source has a picture. A footer reads "Speed keeps the voice's pitch; captions, cuts and music follow it."

On Mac, the Picture panel and the Clip section use one view, `ClipLookControls`, at two densities; Fine-tune is only in Picture (looks spec 2026-11-28, section 3.6). The Clip section's summary names the look and its amount ("1.25× · Warm Print 70%"). An audio-only recording keeps the Look row with "This recording has no picture to color."

**Picture panel (Mac; looks spec 2026-11-28, sections 3, 7 and 10; approved mockup frames 1–7).** One scrolling surface:

- **Claude line**, after Make it postable chose the clip's look: "✦ Claude chose Warm Print · 70% · {reason}", with "Fix: temperature −12." when it fixed the light. After a hand change it reads "✦ Claude's pick: Warm Print · 70%" with **Use it**, one step "Use Claude's look". The pick is held for the session, not in the project.
- **Look row**: "Warm Print · 70%" (no amount at 100), "Warm Print, edited · 70%" once a non-Fix value differs from the look's, "Custom", or "As filmed"; **Compare** (`square.split.2x1`) at its right, which drops its label where the whole value wouldn't fit beside it; the value wraps rather than truncate "edited". **Amount** under it. Both stay pinned while the panel body is at least 300 pt tall; in a shorter body (960 × 600 with the viewer shown) they scroll, and the title row reads "Picture ▾ · Warm Print, edited · 70%" with Compare, its switcher folded into the job's menu.
- **Category chips**: Suggested (the default; As filmed, Claude's pick and alternatives marked ✦, the clip's look, then Natural Boost, Soft Skin, Warm, Golden Hour, Warm Print, Soft B&W and Clean Pop, at most 8), All, then the file's six categories. The choice is per window and not an undo step.
- **Tiles**: square, at least 56 pt, 6 apart, as many columns as fit (4 at 296 pt, 6 at 376, 8 at 532), each with its label below on one line. The applied look has an accent ring and ✓, an edited one a dashed ring and ✓. A click applies the look at 100% (Claude's pick at Claude's amount) and keeps the Fix, as "Change look"; on the applied tile it moves focus to Amount; on an edited one it puts the look's values back and keeps Amount and the Fix.
- **Tile pictures** are each look at 100% with the clip's Fix, cut square around the stored face anchor (else the middle) from the paused frame before the grade (`ClipStillFrame.tile`, the export's own path), at 2× the tile's points up to 144 px, without grain. They render off the main thread, the visible category first, and are kept in memory for the open clip and the last two, keyed by the clip, the still, its framing and Fix, and the tile size: choosing a look draws nothing again. Before a frame is read they show `shared/looks/test-card.png`; with the video offline the line reads "Previews need the source video. Looks still apply when it's back.", and with an unreadable frame "Showing looks on a sample picture: this frame couldn't be read."
- **Previews**: resting 120 ms on a tile, or keyboard focus on it, shows that look at 100% with the clip's Fix on the paused viewer, badged "Preview · Golden Hour"; moving from tile to tile keeps the last preview until the next shows, and leaving the grid, Escape or playback ends it. During playback hover does nothing, a tile's help reads "Pause to preview on the viewer" and "A click still applies the look." shows under the tiles; the tile pictures follow the playhead only while paused. Holding **Compare**, holding the backslash key anywhere in the editor but a text field or a correction (there the key types, and never fires the menu item), or View ▸ **Compare with As Filmed** (a toggle, from the menu or the command palette) shows the clip as filmed, badged "As filmed"; a hold during playback pauses it and the release resumes. Amount and slider drags show their values. Each is the export's frame with that colour (`ClipStillFrame.still(colorOf:)`) over the paused player, which nothing reloads; a release commits and reloads once.
- **Fine-tune ▸**, remembered per app (`ui.pictureFineTuneOpen`) and opening by itself for a custom or edited look, with **Back to {look}** at its right (every non-Fix value back to the look's; Amount and the Fix stay). Four groups, each heading with **Reset** (back to the look's values; the Fix to 0): **Fix · stays when you change look** (Exposure "+0.40 EV", Temperature, Tint, and **Auto**, which sets them from the clip's frames measured on this Mac, "Fix light and color"), **Light** (Brightness, Contrast, Highlights, Shadows), **Color** (Vibrance, Saturation, Warmth) and **Effects** (Fade, Vignette, Grain). A tick in `accentText` above the track and knob marks the look's own value. The toning row ("Toning from Warm Print · curve and split tone · Remove") shows while the look has a curve or split tone. **Clear all color** removes the look, the fine-tuning and the Fix.
- **Input**: a drag commits once on release; ←/→ step 1 and Shift 10; a double-click or Delete returns a slider to the look's value (Amount to 100); clicking a value types one ("+20", "−15", "0.4 EV"). Tiles and categories are one keyboard stop each: focus enters the tiles on the one under the pointer, else the applied or edited look, else the first, with a ring and its preview; arrows move (and preview), Home and End jump, Return or Space apply. VoiceOver reads tiles as "Warm Print, Film look" with "Selected, amount 70 percent", "Selected, edited" or "Claude's pick", Amount as "Look amount" and steps it by 5, and Compare as a toggle announcing "Showing as filmed" and "Showing Warm Print"; it turns off when focus leaves the panel.
- **Disabled, with the reason as an inline `text.tertiary` line, plus help and the VoiceOver hint**: Amount ("As filmed has no look to blend"), Compare ("Nothing to compare: the clip is as filmed"), Vibrance and Saturation on a black-and-white look ("No effect on black and white"), a group's Reset ("Nothing to reset"), Back to ("· Matches Warm Print" beside it, or under it where the row is narrow), Clear all color ("Nothing to clear") and Auto ("Measuring the picture…", "VoxClip couldn't read this video's frames", "The light and color already look even", "Fix matches the measurement"). With the video missing or waiting for confirmation every control is disabled with "Locate the video to change the look." or "Confirm the video to change the look."; a timed look from Ask Claude shows "A timed B&W from Ask Claude replaces this look at 0:12–0:15 · ▶ · Remove".
- **Undo names**: "Change look", "Change look amount", "Change exposure" … "Change grain", "Reset fix", "Reset light", "Reset color", "Reset effects", "Back to {look}", "Remove toning", "Clear color", "Fix light and color" and "Use Claude's look"; setting a value a control already has is no step. Each is announced ("Look Warm Print", "Amount 70 percent", "Vibrance plus 20").
- **Commands**: View ▸ **Open Picture** and View ▸ **Compare with As Filmed** (\), both in the command palette.

**Status.** The panel header shows the speed ("1.1×", text.secondary, semibold small) after the clip's name when it isn't 1.

**Undo and input.** Each change is one undo step named for it ("Change speed", "Change look", "Change clip shape", "Change clip volume", "Change fade", "Mute source", "Flip", "Rotate"). A slider drag commits once when it ends; keyboard and VoiceOver steps (speed 0.05×, volume 0.5 dB, fades 0.1 s) commit each step. Every control has a VoiceOver name ("Speed", "Speed 1.25×", "Rotate 90 degrees clockwise") and value, and each change is announced ("Speed 1.25×"). Setting a value a control already has is no step.

**Contract.** One `clipControls` entry per clip in the project (schema v4, omitted when empty, never stored at its defaults): `speed`, `shape` (null keeps `export.aspect`; 4:5 exists only here), `look`, `gainDb`, `fadeInSeconds`, `fadeOutSeconds`, `muteSource`, `flipHorizontal`, `rotationDegrees`. Non-neutral color values go in optional `colorAdjustments` (`brightness`, `contrast`, `saturation`, `warmth`). A look from the library saves its base `look`, those values and, when it needs one, a `colorGrade` (schema v8, below); `look` stays one of the four base IDs. Existing projects and planner look IDs are unchanged. Removing a clip, or replacing the transcript, removes its controls. Generator `tools/schemas/generate_clip_controls_schema.py`; shared vectors `shared/fixtures/clip-controls/`.

**Looks library and colour grade** (looks spec 2026-11-28, sections 4 to 9):

- **The library.** `shared/looks/clip-looks.json` (`voxclip-clip-looks/1`, described in `shared/looks/README.md`) holds the 24 looks in 6 categories, the planner's text and starting amount for each, and the `measure` thresholds for Auto and the light notes. Each look is one of the four `look` bases with `adjustments` and a `grade`. Both Cores load it as `ClipLookLibrary` and refuse a file in which a preset sets the Fix, a label and its ID disagree (for every look but As filmed, the label with case and non-letters dropped is the ID with case dropped), or a value is out of range. A shipped look never changes: a retune ships under a new ID and the old entry stays with `"hidden": true`, checked against `shared/fixtures/looks/frozen-looks.json`. The eight looks projects used before the library (`classic`: the four bases, Soft Light, Clean Pop, Vintage Fade and Cool Film) keep their IDs, labels and values; both apps' pickers show every visible look of the file. The original look is called **As filmed** on both platforms; Make it postable names it "as filmed".
- **`colorGrade`.** An optional object in a `clipControls` entry, schema v8 only, in whole points: `preset` (the look's ID, display only; 1–40 ASCII letters and digits), `amount` (0–99, omitted at 100), always all nine of `exposure`, `temperature`, `tint`, `highlights`, `shadows`, `vibrance` (−100 to 100) and `fade`, `vignette`, `grain` (0–100), then an optional `curve` (`master`, `red`, `green`, `blue`, each five values 0–1000 that never decrease) and `splitTone` (hues 0–359, saturations 0–100, balance −100 to 100). It is never neutral: with every slider 0, no curve or split tone and the full amount it is omitted, so a preset alone stores nothing, and the eight classic looks at 100% with no Fix write none. The values are expanded, so retuning a look never changes an old project.
- **Version.** The first `colorGrade` makes the file schema v8 through the one `requiredVersion` (editing §10.4); a project without one keeps its version and bytes, and an older build refuses a v8 file as made by a newer VoxClip. A `colorGrade` below v8 is refused.
- **Setting a look.** `ClipControlsProject.settingLookPreset` (`SettingLookPreset` on Windows; `ProjectClipControls.applyLook` / `WithLook` on one entry) writes the look's base, adjustments and expanded grade with its `preset` and `amount` as one change. The Fix (exposure, temperature, tint) stays unless a new one is given; As filmed stores no preset and a full amount. The clip's other controls are kept.
- **Matching.** A look shows as applied when the clip's `look`, `colorAdjustments` and `colorGrade` equal its base, adjustments and grade, leaving out the amount, the preset and the Fix. A clip whose `preset` names a look but whose values differ shows "{look}, edited"; a preset this build doesn't know, or values no look has, shows Custom. Both Cores replay `shared/fixtures/looks/look-cases.json` (generator `tools/fixtures/looks/generate_look_cases.py`) and `shared/fixtures/clip-controls/clip-controls-color-grade-cases.json`.
- **The grade recipe.** `ClipGradeRecipe` (both Cores) holds a clip's grade as per-frame constants in double with the reference arithmetic the renderers match, on encoded values: the Fix as one gain per channel (`2^(0.25t + 0.1k)`, `2^(−0.2k)`, `2^(−0.25t + 0.1k)` for temperature `t` and tint `k` in hundredths, normalised to keep grey's luma, times `2^(0.009 × exposure)`) with a shoulder above 0.8 on any channel it brightens, so white lands on 1; then the base look and the adjustments with no clamp between them; then a clamp, Highlights and Shadows as a monotone five-knot curve on luma, Vibrance (dull colours first, red-to-yellow hues spared, luma kept, never clipping), the preset's curves, split toning and Fade; then a clamp. Amount mixes that over the Fix's output, `f + a(g − f)`, so the Fix always applies in full and amount 0 skips the look. After the motion crop and companion footage come the vignette (an ellipse through the corners, up to 60% darker) and grain (2-pixel cells on frames whose short side is 720 or more, a PCG hash of each cell and the rendered frame index `floor(t × fps + 0.5)`, identical integers on both platforms), both scaled by the amount; grain skips the context demo's rectangle mapped through the motion crop. Without a Fix, new controls or a partial amount the chain is exactly the base look and adjustments above. The formulas are the looks spec's section 5; both renderers draw the recipe (Rendering below, and the Windows paragraph).
- **Auto and the light facts.** `ClipColorFix.measure` reads up to 8 frames of the framed picture: Temperature and Tint are 60% of the white balance that makes the neutral pixels (chroma under 0.08, luma 0.2–0.9) grey, clamped to ±40 with a ±5 dead zone; Exposure takes 70% of the way from the face's median luma to 0.52 (the frame's to 0.42 without a face), clamped to ±50 with a ±5 dead zone, and never rises when more than 2% of the face is above 0.95. `ClipLightFacts` gives each frame its luma median and 95th percentile, the face's mean, median and clipped share, the neutral pixels' means and the mean chroma, summed up as one line such as "light: face a little dark · warm-yellow cast". The numbers are the looks file's `measure` block. Both Cores replay `shared/fixtures/clip-render/clip-grade-cases.json` (generator `tools/fixtures/clip-render/generate_clip_grade.py`), and `shared/looks/test-card.png` (`tools/looks/make_test_card.py`) is the synthetic picture looks preview on when a clip's frame isn't available.
- **Tuning** (2026-11-29, looks spec T9). `tools/looks/contact_sheet.py` renders every visible look on portraits through the reference chain of `generate_clip_grade.py` and measures a face patch; `tools/looks/grain_check.py` encodes the grain looks at 8 Mbps H.264 and measures what grain is left. The 24 looks were checked on generated portraits of light, medium and deep skin (face L* 63, 61 and 47), the deep one darkened by one stop (L* 34, the spec's deep swatch) and two stops (L* 24, very deep), and the light one brightened by half a stop (L* 72); no value changed. At the planner's amounts no colour look turns the face's hue by more than 10° or darkens it by more than 4 L*; at 100%, Moody takes very deep skin 6 L* darker. Matte Film's chroma loss grows with skin depth: at its planner 75% it takes 22% of light skin's chroma, 26% of the deep portrait's, 31% at deep and 36% at very deep (40% and 47% at 100%). That grey veil on the darkest faces is accepted as the look's matte character. A retune would lower Fade and the Saturation adjustment (Fade 20 with Saturation −5 gives 14% light and 27% very deep), not the shadow split tone (at 0, very deep still loses 28%). Faces up to L* 64 have at most 0.7% of the patch blown (a channel at 255); on the L* 72 face Clean Pop and Warm blow 35% and 19%, Peach Tone and Natural Boost 4% and 2%, and Bold Pop 0.8% at its planner 85% and 14% at 100%. Grain was checked with VideoToolbox only, so Windows' encoders (Media Foundation, NVENC, Quick Sync, AMF) are unchecked, on a near-still clip (0.06 levels between frames) and on the same clip with a push-in and handheld shake (3.7 levels). Grain at 20–45 mostly fades in an 8 Mbps encode (correlation 0.2–0.4 with the grain added) instead of turning to blotches (under 0.9 levels in 8 × 8 means). On the moving clip, where both encodes took 8.3–8.6 Mbps, grain costs 1–3 dB of PSNR against the same encode without grain, and 4 dB for Throwback at 100% (9.7 Mbps). The still clip's 2.5–8 dB compares encodes whose rates differ by 10–17% (grain 8.5–8.8 Mbps, plain 9.4–9.8), and a repeat run moved single encodes by up to 1.5 dB. The look labels still need a formal trademark clearance before release (release.md §4, step 3d). Before the first release a look other than the eight classic looks of `frozen-looks.json` can be retuned in place under its ID; after it, a retune needs a new ID (above).

**Rendering** (Mac; preview and export share one path, `CompositionBuilder` and `FrameCompositor`):

- **Speed.** The voice is staged at 1× through the graph's own mix (join fades, or the Voice Lab mix), stretched in a scaled composition read with `AVAudioTimePitchAlgorithm.spectral` so it keeps its pitch, and inserted in place of the voice track; the whole composition is then time-scaled. Words, caption pages, cuts and motion cues keep their 1× edited times: the compositor multiplies each rendered frame time back by the speed before it looks up captions, motion and Voice Lab layers, the preview clock does the same, and subtitles are written at page times ÷ speed. The music bed is never sped up; it is staged for the rendered length and ducks under the voice as it plays.
- **Voice Lab phrases** keep their own pacing: a phrase's retime or wording fit is planned at 1×, then the clip's speed applies on top, so a phrase retimed to 1.1× in a clip at 1.25× plays at about 1.375× its take.
- **Volume, fades and mute** act on the clip's voice track (the source with any Voice Lab phrases already mixed in), in rendered time, before the music bed measures that voice for ducking. A muted clip's bed doesn't dip.
- **Looks** are fixed colour recipes (`ClipLookRecipe`): Muted is 35% less saturation with blacks lifted 4%; Warm is red ×1.06, green ×1.01, blue ×0.9, +0.01; B&W is Rec. 709 luma with the cubic 0.7x + 0.9x² − 0.6x³ (0, ½ and 1 stay put). They grade the framed picture before any Ask Claude effect (§6.8) and before motion and captions, so blurs cover graded pixels and arrows, circles, titles, lower thirds, emoji and the progress bar keep their own colours.
- **Color adjustments** follow the base look. For encoded RGB and Rec. 709 luma, first interpolate about luma with saturation factor `1 + 0.01 × saturation`. Then scale about 0.5 by `1 + 0.005 × contrast` and add `0.0016 × brightness`. Multiply red by `1 + 0.0018 × warmth` and blue by `1 − 0.0018 × warmth`; green and alpha keep their respective values from the earlier steps. Neither look nor adjustment changes the overlays drawn after that stage.
- **The grade** (looks spec 2026-11-28) renders the recipe above in `ClipPicture.grade` on the framed picture, where the look always graded: the Fix, then the base look and adjustments as the classic built-in filters, then the tone steps and the Amount mix, so a clip with only a classic look and adjustments renders byte for byte as before. `ClipPicture.finish` adds the vignette and grain after the motion crop and companion footage and before titles, by output pixel (rows counted from the top) and the frame index of `compositionTime`; grain skips a context demo's rectangle. The Fix, tone, mix and finish are VoxClip's own Core Image kernels (`ClipGradeKernels.ci.metal`), precompiled by `tools/looks/build_mac_kernels.py` and embedded in the app, because hosted CI's virtual GPUs may not compile Metal at run time. A Mac without a Metal GPU, or whose kernels fail to load, can't render a grade that needs them: the export stops before it starts with "Looks need a Metal GPU on this Mac." and the preview shows its couldn't-draw state; the classic looks still render. `ClipGradeRenderTests` keep every case of the shared grade vectors within 2 of the recipe and within 1 of the Mac goldens (`clip-grade-mac-goldens.json`). At amount 0 with no Fix the picture is as filmed and the export keeps its source-only path.
- **Stills** for the looks' tiles and the viewer's previews come from `ClipStillFrame`: it captures the frames the compositor gets at one rendered time through the render's own composition, then draws `stillBeforeGrade()` (the framed picture the grade starts from), `still(colorOf:)` (the whole frame with another look, adjustments and grade over the render's own framing, byte for byte the export's frame with them; nil is Compare's As filmed, still flipped, turned and reframed) and `tile(controls:center:pixels:)` (a look's square of the framed picture, graded as the export grades it, then scaled to the tile and vignetted at tile size, without grain), all at the export's output size.
- **Flip and rotate** mirror, then turn, the oriented source before the frame's crop, so every shape fills; a framing anchor turns with it, and so does an Ask Claude blur, pixelate, arrow or circle box (`ProjectClipControls.mapRect`), which stays on the content it covers, and the box Adjust draws on the viewer (§6.8).
- **Context demos are exempt** (decision, 5 November 2026). Flip and rotate correct the camera's picture: a selfie shot mirrored, a phone held sideways. A context demo is a separate screen recording captured upright; mirrored, its text reads backwards, and turned, it lies on its side. So, as in any editor where a clip's transform never reaches an inserted B-roll clip, a demo keeps its own orientation and fills the clip's frame, turned or not, by its own centre crop. The source frames around it and their lip-sync frames flip and turn.
- **Ask Claude effects at a speed** keep their edited times and land on the rendered clock: a bleep's tone and silence on the word's bounds ÷ speed (the tone stays 1 kHz, placed, never resampled), a sound effect at its time ÷ speed, an overlay over its window ÷ speed. The edited-audio export is the voice at 1× and keeps the bleeps' silence. With the project frame on Original, a quarter turn swaps the frame's width and height.
- **Defaults** render exactly as before: no staged voice, no scaled time, no colour filter.

**Commands** for the planner and Ask Claude (`EditorModel+ClipControls.swift`): `setSpeed`, `setLook`, `setShape`, `setGain`, `setFade(in:out:)`, `setMute`, `setFlip`, `setRotation`, `resetClipControls`, and `apply(look:)` and `apply(speed:)` with the planner's `ClipAutopilotPlan.Look` and `.Speed`. Each takes an optional `clipID` (the open clip by default), returns whether it changed anything, and is one undo step. Pure steps that set a look or speed inside a larger change (Make it postable's run, an Ask Claude answer) use the Core rules `ClipControlsProject.settingLook` and `settingSpeed`, which keep the clip's other controls.

**Windows.** Opens, validates and saves clip controls unchanged and renders them in preview and export through the one compose path (`FrameComposer`, `RenderedAudioReader`, `Exporter`, `PreviewEngine`), with the Mac's decisions (shared vectors in `shared/fixtures/clip-render/`): the flip and quarter turns before the frame's crop, the clip's own frame (4:5 is 1080 × 1350), the same `ClipLookRecipe` numbers per pixel before effects and captions (within 1 of the Mac's Core Image goldens), and the voice silenced for bleeps, stretched with a waveform-similarity overlap-add (WSOLA) that keeps its pitch, then volume, fades and mute on the rendered clock. The export writes edited ÷ speed seconds and the SRT on that clock; the preview transport shows rendered time while positions stay edited; the edited WAV is the voice at 1× with bleeps silent. Background music mixes on the rendered clock (§6.7). A context demo keeps its own orientation under the clip's flip and quarter turns: the composer draws the screen recording over its placement after the source's crop and before the look, effects and motion, upright by the recording's own rotation only (`ContextDemoRendering`, `ContextDemoFrames`). Each recording is checked (canonical path without links, size, MP4 brand, SHA-256, pixel size) and copied privately while a render holds it; a missing or changed one stops the render ("A screen recording this video shows is missing or has changed, so it can't be rendered. Your media and edits are unchanged."), and placements that no longer fit the edited narration stop it too. Windows has no recording or placement UI: it renders what a Mac placed. At the defaults a render is byte-identical to before.

Windows also preserves `colorAdjustments` and `colorGrade` when opening, saving or editing a Mac project, including when changing the base look in Windows. Its looks and sliders live in the **Picture** tab (looks spec 2026-11-28 §3.7, mockup frame 4), the right column's fourth compact tab after Voice (Segoe Fluent Color, E790), shown only for a source with a picture; Windows has no Clip section, so the tab is its home for looks. `PicturePanel` follows the Mac panel's order and copy, with "this PC" for "this Mac". Claude's line, the Look row and Amount stay pinned above a 16 epx scroll view while the panel is at least 300 epx tall; in a shorter panel they scroll with it and the column's header carries the look ("Clip 2 · Warm Print, edited · 70%") and a ◐ Compare. The panel holds Claude's line ("✦ Claude chose Warm Print · 70% · {reason}", after a hand change "✦ Claude's pick: Warm Print · 70% · Use it"), the Look row ("Warm Print, edited · 70%", Custom or As filmed) with **Compare** (held, or the backslash key anywhere but a text field, shows As filmed on the paused viewer; a hold during playback pauses it and the release plays on; Narrator and Enter get it as a toggle that switches off when focus leaves the tab), **Amount** (a slider and a value field that commits on Enter), the category toggles (Suggested, All and the six categories, one tab stop) in the app's flow layout, the tiles (an `ItemsWrapGrid` of square tiles of at least 56 epx, the paused frame before the grade graded by `ClipLookTiles`, the test card when the frame can't be read or the source is offline; drawn again when the clip's framing, Fix or source changes, not when a look is chosen; a tile that moves up in Suggested keeps its focus), and the inline **Fine-tune** fold (remembered in `ui.pictureFineTuneOpen`, opening by itself for a Custom or edited look) with the Fix, Light, Color and Effects groups, each slider with a value field, an accent tick at the look's value, Delete or a double-click back to it, and Shift+arrows by ten as one step; the toning row, **Back to {look}**, the group resets, Fix › **Auto** (measured on the clip's sheet frames from the frame pass, else the paused frame; an empty read during playback or offline is tried again when paused) and **Clear all color** are hyperlink buttons, and Ask Claude's timed looks show with ▶ and Remove. A hovered (120 ms) or keyboard-focused tile, Compare and a slider or Amount drag draw `StillAsync` over the paused player with the badge ("Preview · Golden Hour", "As filmed"); nothing reloads. A disabled control shows its reason on an inline tertiary line and as its Narrator help (§10 of the looks spec), except "Nothing to reset", which is help only; the reason the whole tab is blocked shows once at its top, and the tiles and Use it stay in view, disabled with it as their help. Previews come back as soon as the video is relinked. Tiles read "Warm Print, Film look" with "Selected, amount 70 percent", "Selected, edited", "Claude's pick" or "Claude's alternative"; group headings are level-3 headings ("Fix, stays when you change look"); each change is announced. In high contrast the applied ring uses the system highlight and an edited tile adds "edited" to its label. The palette has **Open Picture** and **Compare with As Filmed** (`picture.open`, `picture.compare`), and Make it postable's **All looks in Picture ›** opens the clip's tab. Preview and export render the whole grade from `ClipGradeRecipe` (`ClipPicture.Grade` and `Finish`), reading the frame's bytes once and writing them once: the Fix folds into the per-byte tables of the base look (or, without one, the adjustments), the adjustments follow without an intermediate 8-bit frame, and the tone, color and fade steps and Amount's mix run four pixels at a time (`Vector128`, the same float arithmetic on x64 and ARM64). The vignette and grain then act on the output frame after the motion crop and companion footage and before titles and captions, with the rendered frame index's grain, which is left out of a context demo's rectangle. Bytes are within 1 of the shared grade vectors, grain totals are exact, and the eight classic looks keep their bytes. An adjustment or grade alone is a picture change and affects only that clip's export fingerprint. With the Original look, no adjustment and no grade, or at amount 0 without a Fix, the color stage leaves the frame untouched (`HasColorGrade`). For Picture, the preview engine takes stills of the paused frame without presenting or reloading anything: `StillAsync` is the export's frame with another color state, `StillBeforeGradeAsync` the framed picture before the grade, and `ClipLookTiles` cuts and grades a tile from it, with the vignette at the tile's size and no grain. Grade and finish have an opt-in budget of 6 ms at the 95th percentile at 1080 × 1920 with every control on (`VOXCLIP_PERF_TESTS=1`).

---

### 6.10 Harness proposal assets

Mac uses the same creative proposal card as §6.7 for each harness timeline, with **Keep**, **Undo**, and a visible, disabled **Change…**. The message names the terminal agent when known, otherwise "Ask Claude Code or Codex in your terminal to change it." Undo dismisses just that timeline. Free local edits apply on Keep; priced actions are shown separately under **After Keep**. The terminal agent cannot spend.

Keeping a timeline proposal applies its local edits without sending requests. On Mac, asset rows read **Proposed illustration** or **Proposed sound effect**; Windows shows the prompt or query inline. **Find sound · free**, **Place saved illustration** or **Generate illustration · up to $X** is a separate click beside **Dismiss**. If pricing or a key is missing, keep **Generate illustration** disabled and show **Illustration pricing isn't available.** or **Add a fal.ai key in Settings to generate an illustration.** While checking, show **Checking for a fal.ai key…**. A changed project disables the action with **The edit changed. Ask for a new timeline proposal.** See [harness.md](harness.md) for the proposal and music review contracts.

### 6.11 Agent chat

**Changes.** Chat and Changes share one column and the existing proposal bar. Changes shows Needs you, Safe · Applied, Working, and folded Done sections. The Changes badge counts judgment calls and waiting questions, not all edits. Select a row, timeline mark or reply change to reveal Chat, expand the owning reply and focus its one change card. Use ↑ and ↓ to step and Esc to return. **Keep safe** applies only to safe rows. **Keep turn**, **Keep all turns** and export of pending turns are separate from the card. Check with me uses the same preference here and in AI settings.

**Clip cards.** A proposal shows one card per clip, in proposal order. The card shows the clip's current number, title, edited length, aspect, parts, state and saved listen-through verdict. A story's part times and labels are under **Story outline**, collapsed by default. **Keep** and **Undo** use the same clip edits as the strip; **▶ Play** plays the edited clip from the start; **✦ Ask about this clip** attaches the clip and focuses Chat. The saved thread references clips by ID, so cards reflect later changes and remain as disabled entries when a clip is removed.

**Effect cards.** Proposed blurs, pixelations, overlay titles and lower thirds, zooms, emoji reactions and sound effects render as individual cards in the thread (`spec/agent-chat-proposals.md`, §6.8) with **▶ Play**, **Keep**, **Undo**, inline **Adjust** (plus viewer drag/resize/nudge box and Mac Motion / Windows timeline zoom handoff), turn-level **Undo all** + **Edit › Redo**, **Ask again** / **Done**, and stale-card guards (**Changed** / **Removed**).

The macOS DEBUG scene audit captures `chat-frame-1` through `chat-frame-6`; the last frame shows Chat at 960 pt.

**Open Chat.** Every ✦ Ask Claude entry (selection bar/flyout, timeline range or clip row) opens Chat and focuses the composer with the selection attached on both macOS and Windows; the separate Ask Claude panel is retired. Opening or focusing an empty Chat doesn't create a thread or change the project.

**Suggestions by the composer.** **Cut Fillers**, **Tighten Pauses**, and **Restore Cuts** act on the open scope as local, undoable edits without sending a message. **Find Clips** opens the usual inline Find Clips form, and **Make it postable** uses the open clip's existing planning and spend cap. Unavailable suggestions remain visible with a reason. The edit and clip menu commands and their existing shortcuts remain. The toolbar still offers **Keep All and Export** while turns are pending.

Each action appears once. If a clip suggests cutting its fillers, that suggestion is the local **Cut Fillers** action.

**Tighten Scope** cuts fillers and tightens pauses together as one Undo step. It is also available in the Mac Edit menu (⇧⌘T) and the Windows command palette (Ctrl+Shift+T).

On Windows, keyboard and screen-reader focus stays on a suggestion while its label changes. If that suggestion is disabled or removed, focus moves to the next available suggestion or back to the composer.

**Composer.** “Tell VoxClip what to make…” The row shows **Propose**, “Claude Code · on your plan” and “$2.00 left” when applicable. Return sends; while a turn is running, the field reads “Queue a follow-up…”, Return queues, and ⌘Return steers. Chat and Changes share one Working list: one waiting row and one running row per request, not a second copy in the thread. The running row's **Stop** stops that request. **Stop all (N)** stops every running request and check. With one run and waiting work, **Stop and hold** (Escape) stops the run and keeps the queue behind **Run on**. A check with no running row still shows **Stop**. The clock does not announce each second.

**Thread and preview.** The newest reply names what changed. Tool calls fold under “▸ 6 steps · 14 s”. Failed steps, questions and offers never fold. **Before | Proposed** compares the same viewer and **▶ Play** plays the proposed cut. The card, proposal bar, dashed lane ghosts and transcript underlines show the same pending turn. **Keep turn** accepts it; **Undo turn** takes it back. Inside the reply a single selector names each option and checks the selection. Revision v2 is separate from the provisional, kept or undone state. The selected option supplies both context and check reason. **Replay B** plays the selection; **Before / After** compares it with the original. Only **Keep B** commits that option. **✕** undoes a single change such as “Warm look”; the row stays struck through with **Redo**. A hand trim on a proposal or the open clip appears as “You trimmed part 3's end by 1.2 s · Trim part” under the reducer's undo name.

**Offers.** “♪ Generate a track for 1:47 · $0.40 · $1.60 left”. The agent can't press it. A click opens the existing Music quote and spend ledger flow. If the cap is too low, show “$0.25 is left of this video's $2.00 cap. The free track stays.” and **Continue · $0.15**. The free track stays until the paid track arrives.

**Paid versions (off in 0.1.0).** Generating a paid version on the change card is turned off on both platforms (`AgentPaidVersions.generationEnabled`): Chat offers free versions only. A saved project that already holds paid versions keeps them. For one that isn't bought, the generate button is disabled, and Preview and Keep are off, all with “Paid versions come later. Use Rewrite or Music for now.” One that is bought reads and places as described below. On Windows an unbought version shows only on its card, not again in the turn's list of offers. The rest of this section describes the card with the switch on.

An unbound paid version on the change card carries a quiet price: `about $0.05` for a voice and `$0.02` for music. On Mac that price is a secondary caption, a bound version reads **Ready**, and one that is paid for but not placed reads **Paid**. On Windows the price is appended to the row (`Soft piano · $0.02`) and drops once the version is placed. The action sits in the scrolling card, under the version rows and above the check. Compare, Revise, Undo and Keep stay pinned. The rules are in [agent chat proposals](spec/agent-chat-proposals.md#paid-versions-on-the-change-card).

- Inside the cap: **Generate to hear · about $0.05** (voice) or **Generate to hear · $0.02** (music).
- Over the cap, that button stays disabled with “$0.25 is left of this video's $2.00 cap.” and **Raise cap by $0.04 & Generate**.
- While it runs the button reads **Generating…**. On Mac any other unpaid version on the card waits with “Wait for the other version to finish.”
- On Mac, Undo, Redo and Revert wait with “Wait for the paid version to finish.” Closing or switching the project, closing the window and Quit wait for the receipt and the audio, with “Finishing the paid version before this project closes.” and **Stop Generating** in the notice row (also on Home).
- A higher price before the charge updates in place and charges nothing: “Price updated to $0.06. Click Generate to hear again.”
- A bought version with nothing placed keeps Preview and Keep disabled. **Place paid take** and **Place paid track** are free. If the file is missing, Mac says “Already paid. The saved audio isn't available to place.” Windows says “The paid take is saved but isn't ready to place.” or “The paid track is saved but isn't ready to place.”
- The generate button stays visible when it can't run. Mac: “Add an ElevenLabs key in Settings to generate a voice take.”, “Turn on Voice Lab Rewrite in Settings to generate a voice take.”, “Allow ElevenLabs in Voice Lab before generating a take.”, “Verify a voice in Settings › Voices to generate a voice take.”, “Add an ElevenLabs key to make an original track.”, “Eleven Music pricing is unavailable right now.”, “This project can't be edited.”, “Stop the running turn to generate this version.”, “This chat is full. Start a new chat or remove queued requests.”, “This version was withdrawn, so its take wasn't placed. The take and its receipt are kept.” Windows: “This video is read-only.”, “Add an ElevenLabs key to generate this version.”, “Turn on Voice Lab Rewrite to generate this version.”, “Verify a voice before generating this version.”, “Stop the running turn to change this proposal.”, and the same chat-full line.
- Preview (`\`) is disabled with “Generate to hear this version first.” Keep (`K`) is disabled with “Generate this version before keeping it.”

On Mac, when the card is still on that version, playback starts and VoiceOver hears “Version B is ready.” A placement that fails after a charge says “Couldn't place this version. Any paid audio is kept.” When a track is stored but its details file isn't, the card says “The paid track is saved, but its details couldn't be written. You can still place it for free.”

**Export.** “Keep All and Export · 16:9 + 9:16”. The line underneath reads “Keeps the 2 pending turns, then exports what you hear.” A plan check runs before the button is enabled. The existing export self-check runs separately on each finished file. If a recording is missing, show “0010 is missing. Locate it to export parts 1 and 4. Your edits are all here.” and **Locate 0010…**.

**Disabled controls.** Show the reason on the line under the control, not in a pop-up.

| State | Copy |
|---|---|
| No connector | “Choose an AI in Settings › AI to chat. Start from a recording, the panels and Export work without one.” **Set Up Claude Code…** **Set Up Codex…** |
| Agent too old | “Codex 0.164 can't use VoxClip's chat tools. Update Codex, or switch to Claude Code.” **Switch to Claude Code** |
| No clip | **Tighten it to 60 s**. “Needs a clip. Make one first.” |
| Only one spoken recording | **Make one clip from the best parts**. “Needs two spoken recordings. Add a recording to compare versions.” |
| Posting requested in Chat | “I can't post for you. Export, then Share to X or LinkedIn… in the Export job opens X with the post text.” **Open the Export Job** |
| A web page, app window or picture over the video requested in Chat | One sentence, such as “Open Context Demo to record that page over 0:08–0:13; the address and times are filled in.” **Open Context Demo** opens the Context demo job on Webpage URL or Image file, with “From the chat: 0:08–0:13.” under the duration. Windows: “Recording a web page or adding a picture over the video needs VoxClip for Mac.” and no link (spec/agent-chat-proposals.md, "Open Context Demo"). |

**VoiceOver.** Announce turn start, finish, Keep, Undo and new offers. For a proposal, announce its name, that it is pending and that Keep and Undo are available. For an offer, include the price and the remaining cap.

---

## 7. Home

**macOS v2 export state.** The Explorer’s Exports section (§3.4) owns the trailing 11 pt `exclamationmark.triangle` in `status.warning` for Edited since export and Export failed. Exported has no glyph; a target with no ledger record has no Exports row. Clip rows have no export warning glyph. Export state remains in help and VoiceOver, and failed exports retain Retry in the Exports context menu (and Retry export in the clip context menu).

Home is the sidebar's first row, in the main window. It is never a separate window. While Home is selected the window title is "VoxClip" (macOS) and the open project, if any, keeps its sidebar section (rows only, no action footer).

### First run: no projects

On macOS and Windows, when there are no recent projects and no card import is staged, Home opens with the **VoxClip Home** eyebrow, **“Drop a video. Get a post.”** and **“Start with one take. You keep control of the cut.”** **Open project…** sits on the trailing side of the header (beside **Import folder…** on Windows). While an import runs, file actions stay visible but disabled below “Importing video…” and Cancel. On Windows this row covers reading the source and saving the new project.

Below the header, the **Bring your footage.** card pairs the generated 16:9 example still (tagged **EXAMPLE FOOTAGE**, never real user footage) with the **01 / Source video** eyebrow, **“Bring your footage.”**, **“Drop a video or folder here, or choose a movie from your computer.”**, the primary **Import video…** button (⌘O on Mac, Ctrl+O on Windows), and the supported formats caption (“MOV, MP4, M4V” on Mac, “MP4, MOV, M4V, MKV, WEBM” on Windows). At narrower widths the image and copy stack vertically.

Under the card, **From take to clip** lays out three short steps with coral step numbers (`tint.text`):

- **01 · Import a take** — Start from the recording you already have.
- **02 · Review the cut** — Play through the edit and adjust the parts you want.
- **03 · Export a clip** — Choose a format and save your finished video.

A compact **Claude does it all** banner stays visible (“In Claude mode, Claude picks the structure and makes the first cut. Review it before you post.”, showing “Connect to enable” until the selected connector is ready, then “Connected”), followed by “Media and edits stay on this Mac/PC” and any AI setup or sign-in callout when due. On Windows, returning to Home rereads the cached connector status without probing.

A video or folder can still be dropped anywhere in the window. On First run with no open project, drag-over highlights the **Bring your footage.** card with a dashed border, shows “Drop your source video” and “Import the take” with the supported formats, and scrolls the card into view. On Windows, while a video import is running, drag-over rejects the drop and the progress row says “Importing video… Wait or cancel before dropping another video or folder.” Cancel stays visible, and the extra message clears when the drag ends. Folder selection opens “Pick recordings” in Home with Copy and open, Open in place, and Cancel. No recordings are imported until a selection is confirmed.

### With projects: “Your workspace”

When recent projects exist (with or without a project currently open), Home shows **Your workspace**:

- **Header:** **VoxClip Home** eyebrow, **“Your workspace”** headline, **“Pick up a cut or start with a new take.”** subtitle, and **Open project…** on the right (plus **Import folder…** on Windows). A staged card import renders inline under the header and disables competing open/import actions until closed.
- **Continue editing:** a large featured card for the most recently opened project (hidden while searching or staging a card import).
  - **Left:** 16:9 still from its Full Take (`MediaThumbnail`, keeping missing/unreadable/transcribing/audio-only status chips), with a **FULL TAKE / MM:SS** pill in the bottom-left corner.
  - **Right:** **Continue editing** eyebrow, saved project title, clip count and edited duration (“3 clips · 2:36 edited” when transcribed; falls back honestly to source duration without “edited” when untranscribed), **“Last opened `<relative day>`”** from local `ui.recentOpenedAt` (recorded on each successful open, never written into the project file; falls back honestly to “Edited `<relative day>`” when not yet recorded, or “Open now” while open), and the **Open project** button. Missing/unreadable videos show the inline warning with **Locate…**; active transcriptions show **Cancel**.
- **Recent projects:** shown below Continue editing when more than one project exists or while searching.
  - **Header:** “Recent projects” with a **Last opened** / **Name** sort menu on the right.
  - **Search:** macOS keeps the toolbar search field (`voxclip.home.search`, “Search projects”); Windows places an `AutoSuggestBox` (`voxclip.home.search`, “Search projects”) beside the sort button. Searching hides Continue editing and filters every recent project by title. With no matches, Home shows “No projects match “{query}”.” with an inline **Clear** button.
  - **Grid:** a 3-column responsive card grid (dropping to 2 columns at medium width and 1 column when narrow). Each card displays its 16:9 thumbnail with bottom-right duration chip, saved title, and “{n} clips · {relative day}” (using `lastOpenedAt` when recorded, else modified date, or “Open now” for the open project; “No clips yet” when zero).

**Whole-window drop target.**

- Dragging a file over the window anywhere on Your workspace or in the editor shows an `overlay.drop` fill with a 2 px dashed `overlay.dropBorder` border, radius 14, inset 12 (resting dashed drop borders on `bg.sunken` use `line.strong`, 3.49:1 dark, 3.12:1 light). Inside: a download glyph, "Drop to transcribe" (17/600 or 20/28), and a line in `text.secondary`:
  - macOS: "One video at a time · MOV, MP4, M4V";
  - Windows: "{file name} · VoxClip makes a new project next to the video".
- With a project open, the line reads "{project} is saved first."
- Unsupported types show "VoxClip can't open {ext} files on {Mac/PC} yet…" (§13) on drop.

**AI callout.** One line, shown only when it gives a next step.

- **macOS:** a custom callout row on `status.infoBackground`, radius 10, with a sparkles glyph.
- **Windows:** `InfoBar Severity="Informational" IsClosable="False"` with an `ActionButton`.
- **Copy by readiness of `llm.connector`:**
  - none chosen: "Find Clips with AI isn't set up yet. You can still make clips by hand." [Set Up AI…];
  - a CLI not signed in: "{CLI} isn't signed in, so Find Clips with AI can't run. You can still make clips by hand." [Sign-in Help];
  - a key missing: "Add your {provider} key to use Find Clips with AI. You can still make clips by hand." [Set Up AI…];
  - a local server not running: "{Ollama/LM Studio} isn't running, so Find Clips with AI can't run." [Check Again].
- **Hidden** when the connector is ready.
- **No transcription-model line on Home:** model readiness moved to Settings → Transcription and the import sheet (§7.1).
- **Updates:** on macOS, "VoxClip {version} is available." [Download] uses the same callout slot, above the AI callout. On Windows, "VoxClip {version} is ready. Restart to update." [Restart now] stays in the window-level `InfoBar` (§3.3), which sits above Home.

**Recent projects grid.**

- **Header:** "Recent projects" (15–16/600 or 20/28), with a sort menu on the trailing side: Last opened ⌄, Name.
- **Layout:** a responsive 3-column card grid (2 columns at medium width, 1 column narrow, 16 gap). While idle, the most recently opened project sits above in Continue editing and the remaining projects fill the grid; while searching, Continue editing hides and every matching project appears in the grid.
- **Card thumbnail:** 16:9 inside a rounded card (`bg.window`, 1 px `line.edge` border, radius 10), showing the first kept frame or the caption card when there is none (§5.4). The duration sits as a mono 11/600 chip at the bottom trailing corner, on black at 62% with white text.
- **Card text:** the title (13/600 or 14/20 semibold), then a meta line in `text.secondary`: "{n} clips · {relative date}" on both platforms (using `lastOpenedAt` when recorded, else the modified date). "No clips yet" when there are none, and "Open now" for the open project.
- **Missing video:** the caption card (§5.4) with the icon-only missing chip. The meta line becomes "⚠ Video not found." in `status.warning` with **Locate…** (a link button, 32 high on Windows).
  - Locate… opens the project in place and immediately runs the existing relink flow (§13 "Media missing"). Cancelling leaves the project open in its missing-media state.
  - In the sidebar, the same project's Recent row shows the card, with "⚠ Video not found" in `status.warning` on its second line. Its accessible name is "{title}, video not found", and Return opens Locate….
- **Unreadable video:** the caption card with the icon-only warning chip. The meta line becomes "⚠ Can't read video." in `status.warning` with **Locate…**, and the Recent row shows "⚠ Can't read video".
- **Transcribing:** the thumbnail keeps its frame and gains the chip "Transcribing · 42%" and a 2 px progress line (§5.4.8). Neither is interactive. The meta line reads "Transcribing on this {Mac/PC}" with **Cancel** (a 32-high `HyperlinkButton` on Windows, a link on macOS), where Locate… sits for a missing video.
- **Card actions:**
  - click or Return opens the project in place (§2);
  - the context menu offers Open, Show in Finder or Show in Explorer, and Remove from List.
- **Accessibility:** the card's name is the project title, followed by its media state when it has one ("Latte art for beginners, video not found"; §5.4.9). Its description is "{duration}, {n} clips, opened {date}".
- **Metadata loading:** thumbnail, duration, clip count and missing state are read lazily from each project file and its media, off the main thread, and cached by the project file's modification date. The cache also keeps the card inputs, or both cards, with the switch value and resolved style id they were made with, and re-derives them when either changes (§5.4.5). Reading metadata never saves a project, because saving changes the date Home shows.

**Sidebar on Home.**

- Home is selected.
- The open project's section (rows, no actions) follows, if there is one.
- Then "Recent", with the other projects (36×20 thumbnails on macOS, 32×18 with two lines on Windows), up to 12.
- Arrow keys move through all rows. Return on a Recent row opens it.

Recording (M2) adds **Record…** (`⌥⌘N` / `Ctrl+Shift+N`) next to Import Video… in the drop bar.

### 7.1 Inline Transcribe and the untranscribed state

If the transcript is too thin, Find Clips and Claude mode offer **Transcribe again…** inline instead of sending a request. When the transcript has `[unclear n.n s]` markers, **Transcribe these spots again** is the preferred action beside it. The same action in a marker’s word menu retries just that marker.

The retry uses the project’s transcription engine and processes only the chosen stretches in their own recordings, with up to 0.15 seconds of surrounding audio on each side. The action says **Free on this Mac** or **Free on this PC** for a local engine. On Mac, **Upload and Transcribe with ElevenLabs · {price}** shows the estimated price for those excerpts inline. Selecting that action approves the upload and charge without another prompt. On Windows, the ElevenLabs retry shows the estimated price and asks before uploading. A project that used Apple Speech on Windows shows a disabled retry and explains why. Choose **Whisper · Free on this PC** or **ElevenLabs** at the displayed price; no audio is uploaded until the paid retry is confirmed.

Each recovered word belongs to one marker, based on where the word’s midpoint falls. Overlapping markers are resolved together so recovered words stay in source-time order without moving either marker’s start or end. An empty recovery leaves the marker in place. Other words keep their IDs, timings and corrections. Clip and story part boundaries, cut ranges, and pause decisions stay in place, including after reopening the project. A cut marker stays cut across gaps between its recovered words. If a marker’s timing, neighbours, cut state, or cut edge changes during recognition, or the marker is corrected, the retry leaves that marker alone and says its results weren’t applied. Unchanged markers still receive their results. Undo restores all the markers changed by one retry.

Opening a video makes it playable at once. On Mac v2, Transcribe is part of the transcript buffer (v5 f20–f21/f25), with no sheet, fill, ring or radius. Its text starts on the transcript's x 80 text column; glyphs sit in the gutter. The block pushes existing words down for Transcribe Again. Windows retains its current import dialog until this flow is ported.

- A free installed engine starts on open with no choice block. English on this Mac defaults to Apple Speech, listed first; it needs no third-party model download. Settings' **On this Mac** routes English to Apple Speech and other languages to Whisper. A Whisper model explicitly chosen in the block remains the choice for that run.
- Show the choice block when a model or Apple speech assets need downloading, the engine is paid, Settings says **Ask each time**, or the language cannot be detected locally. Auto with an installed multilingual Whisper model can run its local detection; without it, ask which language is spoken.
- **Language:** recent languages, then the full alphabetic list, plus Auto for local detection. **Remember for new imports** writes only `transcription.language`; the engine for future imports comes from Settings.
- **Engine:** Apple Speech first, On this Mac with the Whisper model picker, then ElevenLabs Scribe. Apple Speech's locale check waits at most 15 s for the system speech service; with no answer, Apple Speech is not ready (never unsupported): the block and Settings' Apple speech row say “Apple Speech didn't answer. Try again, or choose On this Mac.” with **Retry**, which asks again, and the other engines stay choosable. A later answer changes nothing already shown. Keep ElevenLabs discoverable without a key: show a secure field, **Save Key**, the restricted-key link, and the priced transcription primary. **Save Key** stays visible and disabled while the field is empty or saving. The transcription primary stays visible and disabled until a key is saved and the existing media, readiness and price checks pass; say “Paste your ElevenLabs key above, then choose Save Key.” Saving makes no request and never approves an upload.
- **Speakers and key terms:** ElevenLabs' folded advanced controls keep Off, Auto and 1–32 speakers, plus comma/newline separated keyterms (at most 100, each at most 50 characters). Keyterms multiply the catalogue estimate by 1.2.
- Before a third-party model download, show its publisher, size, licence, source page and “By downloading you accept the publisher's terms.” **Download and Transcribe** is approval; there is no second confirmation. While downloading, language, engine and model remain editable. Completion starts the currently selected ready free engine. Selecting ElevenLabs pauses automatic continuation; the downloaded model stays installed.
- Downloads show byte progress and Cancel. Failure replaces the download line, with retained bytes and **Retry** / **Not now**. Cancel preserves resumable partial files. **Not now** folds the block to “This video isn't transcribed yet. [Transcribe…]”. The video keeps playing and exports remain available without captions.
- **Every new ElevenLabs upload requires a priced click**, including after `transcription.cloudConsent.elevenlabs` is stored: **Upload and Transcribe · ≈ $X**, calculated from duration × catalogue rate, plus the keyterms surcharge. No audio goes before this click. First use combines privacy and approval: “Uploads this video's audio to ElevenLabs with your key.” and “{duration} of sound, no video frames. ElevenLabs stores it under its terms and may use it to improve its services unless you opt out in your ElevenLabs account. Asked once.” Later runs omit the terms but keep the priced primary.
- If alignment fails after ElevenLabs returned words, show inline: “Couldn't finish aligning the words. ElevenLabs' words are saved. Your media and edits are safe.” and “Retry aligns the saved words on this computer. Nothing is uploaded or billed.” **Retry** runs only alignment and doesn't require a key or a paid approval. **Change Options…** returns to transcription setup without clearing the cached words. This also applies inside the existing Windows transcription setup.
- A paid primary never focuses itself. Space plays; a Return must be fresh, not repeat, postdate the row and arrive at least 0.5 s after it appears or changes. ⌘Return approves from the block. Saving a key resets the guard. Esc in the block or ⌘. cancels the current download/run.
- Running steps cover reading, extraction, upload, transcription and alignment, with progress and six skeleton lines. Before upload: “Nothing has been sent yet. Cancel now and nothing is billed.” After upload starts: “If you cancel now, ElevenLabs may still bill audio it already received.” Cancel discards partial results and keeps the video. The status bar suppresses the harness's cost item during a paid transcription and shows ElevenLabs' daily estimate plus pending spend; canceled/failed uploads remain an upper bound. These are estimates, not invoices.
- **Transcribe Again…** opens the block above the existing transcript: “This replaces the transcript and removes {n} cuts, {m} corrections, {k} clips and the AI suggestions.” The neutral **Transcribe Again** action starts with focus on **Cancel** and has no default or ⌘Return shortcut. Cancel keeps every edit. For ElevenLabs it reads **Transcribe Again · ≈ $X**, stays neutral, and the explicit click approves the upload and replacement. Successful replacement clears the named edits and suggestions in one undo step, “Transcribe video”; failure or cancellation keeps them. Existing exports stay.

---

### 7.2 Card import (Mac)

The primary reads **✦ Make clips from {n} new · up to ${cap}**. The offer reads “{connector} receives your transcript, recording names and selected still frames. Metered AI sends ask first. Voice and lip sync stay within the ${cap} card cap.” With no connector, keep the primary disabled and show **Choose an AI connector in Settings › AI.** Under **Pick recordings**, **Copy selected without making clips** needs no connector. First-use consent and metered requests are inline during import. The cap comes from the Clips spend-cap setting and stays fixed for the card. See [the footage spec](spec/footage.md).

Under **Pick recordings**, show **✦ Make one clip from these {n} · up to ${cap}**. Its offer reads “{connector} receives the transcripts of the {n} recordings, their names and selected still frames, to pick the best version of each line. Metered AI sends ask first.” With one recording, disable it and say “Select two or more recordings to make one clip from them.” With no connector, say “Choose an AI connector in Settings › AI.” and offer **Make one project from these** for free.

When ranking finds retakes, name the recordings that look like versions of the same idea and make the one-clip action the primary. The **retakes merged** fold also offers **Or make one clip from the best parts of each take**. The combined project is saved before any AI send. Show the **Best versions** story proposal with **Keep**, **Undo**, and **Change…**. The free project opens without a clip. In the Outline, the **✦** chip starts **Best versions** directly.

---

## 8. Export and share

macOS: Export is a job in the right panel, below the existing reframed viewer (v3 f14). The header reads **Export · Clip 1** (or the captured full-edit/batch target) and keeps the panel switcher. The title-row **Export Video…** / **Export Clip…**, File > Export… (⌘E) and Explorer Export/Retry open that job with their requested target. There is no Export window or sheet. Windows also uses an [inline Export job](windows-v2-workflows.md). Existing export capability reasons still apply: keep at least one word, resolve missing/unreadable video, and leave demo projects before exporting.

With pending agent turns, the Export button and the toolbar/menu action read **Keep All and Export · 16:9 + 9:16** (using the actual output aspects). The job says “Keeps the 2 pending turns, then exports what you hear.” For one: “Keeps the pending turn, then exports what you hear.” The action keeps all pending turns in one undo step, then starts the usual export. Cancelling or failing the render does not undo Keep All.

Before keeping, the job checks the selected clips and output aspects. Notes do not block. A blocker disables the render and shows its reason and fix inline, such as **Centre captions**. For missing media: “0010 is missing. Locate it to export parts 1 and 4. Your edits are all here.” **Locate 0010…** opens the existing locate flow.

On Mac, **Centre captions** resets the position used at the output size. This includes an aspect-specific position when **Original** has that aspect.

For Mac projects with an agent thread, export checks only the companion footage used by the target's render plan. Export checks and rendering look for that footage in the same places, including beside the project file. A same-named replacement must match the original recording's content, or export asks you to locate it.

Export only asks for missing spoken recordings that the selected output actually uses. A recording cut entirely from Full Take does not block that export.

A conflicting pending change blocks Mac export with “A pending change conflicts with a later edit. Undo the later edit, then export again.” It does not show a resolution button while the chat UI is unavailable.

Claude mode's **Export all** also reads **Keep All and Export** with pending turns. It shows export blockers inline and only copies the first post text after the export starts.

When posting to VoxConvo is enabled, the Mac export button reads **Keep All, Export & post · 16:9** (with the selected aspect) if turns are pending, or **Export & post** otherwise.

Setup uses the Captions job's flat spacing, 16 pt inset, 24 pt property rows, 12 pt labels, 11 pt metadata and hairlines. Settings scroll; the footer stays visible.

- **What:** This clip (number, title, duration), All N kept clips in transcript order, or Full video. The requested target is captured when the job opens. Export still uses `.fullEdit` or one `.clip(id)` per target.
- **Aspect:** segmented **9:16 · 1:1 · 16:9 · Original**, with “Reframed on your face, preview above”. Values and suffixes remain `9x16`, `1x1`, `16x9`, `source`.
- **Captions:** burn-in switch, the existing style picker including Off, and **Also save .srt**. Switching captions off preserves the last non-Off style for switching back on.
- **Quality:** **Standard / High**, the engine's real option. f14's resolution/frame-rate rows map to read-only derived output size and fps. No new encoding options or persisted size/fps fields are introduced.
- **Loudness:** every export (both platforms, the app and the CLI) lands at social loudness, ADR-R47 (amended 2026-11-08): −14 LUFS integrated by one gain within −20…+12 dB measured on the exported mix (voice, clip levels, music, effects and bleeps), with a transparent true-peak limiter holding plosives and clicks at −1 dBTP. Nothing under the ceiling is compressed. When the limiter would have to take more than 9 dB, the gain stops there and the clip lands quieter rather than squashed. There is no control in the panel; the CLI's `--loudness off` keeps the mix as composed. The app logs the numbers per export. Preview plays the mix as composed, so an export can sound louder than its preview by the gain.
- **Save to:** current folder and **Choose…** using the permitted system directory picker.
- **File name:** editable job-specific pattern, initialized from Settings. `{project}-{clip}-{aspect}` uses the existing base-name sanitization, 100-character cap, fallback, safe folder containment and collision suffixes (` 2`, ` 3`). `{clip}` is `full` for a full edit.
- Aspect, quality, SRT, folder and caption style edit the existing project settings. The file-name pattern and requested target belong to the job. Panel/tab switches preserve setup state and share drafts. Calling Export again while idle re-targets to the active tab when it differs and clears the old result; a running export resumes its captured target. Choosing This clip captures the active clip for both the header and render.
- **AI speech:** when an export includes AI voice, the read-aloud notice remains “This video contains AI-modified speech. It will show AI MODIFIED.” The mandatory burned-in video label and provenance are unchanged. The post line is optional, separately controlled below.
- Footer: **0:38 · about 24 MB · H.264**, estimated from target edited duration and the resolved video/audio bitrates. The primary reads **Export Clip 1**, **Export 4 Clips** or **Export Full Edit**; after failure it reads **Try again**.

On Mac, **Save editable timeline (.fcpxml)** is a separate action in the scrollable Export setup. It uses the same scope and destination but does not render an MP4 or add a finished video to export history. It is disabled with **Checking the editable timeline…** while the document and any voice or picture companions are being prepared. Unsupported edits show the reason while the button is still disabled. When ready: **Keep the timeline and any companion media together. It isn’t a video to share.** See publishing.md §2.4.

While running, inline progress reads “Rendering 1 of 2 · 42% · about 1 min left” and exposes **Cancel**. The status bar continues showing its export progress. Switching panel or tab leaves the editor-owned export task running. Errors appear inline, and Retry in the Explorer opens setup for the failed target and folder. A successful target still records the export ledger (§6.2).

After export the result is **Exported · file name · Show in Finder · Done**. **Done** returns to the previous available panel job, falling back to Captions. A new Rewrite session or turn brings Rewrite forward while Export remains available in the switcher. Sharing is optional: **Share to X or LinkedIn…** starts collapsed, and its open/closed state is remembered in `ui.export.shareExpanded`. Done never prompts about sharing.

An **Export self-check** warning says what to do next. **Centre captions and re-export** moves captions into the middle of that shape and exports that clip again without replacing the original file. Word and timing warnings jump to the marked time with **Listen**; sound and title warnings say what to adjust.

For a finished clip batch, **Posting help** offers **Ask Claude for a posting plan** with its billing path on the button. It says that clip names, lengths and excerpts of edited words go to Claude and nothing is posted. When Claude answers, show the ordered clips, suggested times and an X / LinkedIn / VoxConvo picker with **Copy post text**. A saved plan is shown without another paid click (publishing.md §2.5).

Inside that section, the editable caption retains the X weight (`/280`) and LinkedIn scalar (`/3,000`) counters, **Copy caption**, **Open X**, **Open LinkedIn**, drag-out files, and “VoxClip copies the caption and reveals the file. Add the video in the browser; nothing is posted automatically.” For targets with a generated AI-voice disclosure line, the plain toggle **Add 'AI MODIFIED' line to the post** is **OFF by default always**, including AI-voiced exports. Turning it on adds the exact line from the rendered export after a blank paragraph, with an uncut fallback if share-text rules are unavailable; turning it off removes it with no interstitial or warning. Only an export with AI-voiced phrases shows “Your video still shows the AI MODIFIED label.” A target without AI voice has no generated post-line control or hint. The burned-in video label remains unchanged. “Caption copied.” resets after two seconds. Browser opening accepts only HTTPS URLs at X or LinkedIn. Optional post text and truncation rules are in voice-lab.md §11.3 and publishing.md §2.1.

Missing-media relinking uses an inline work-area banner: “This file looks different. Use it anyway?” and the candidate file name, **Use It**, **Choose Another…**, and **Cancel**. Only Use It confirms different media. Cancel or cancelling the system picker leaves the project unchanged. Duration mismatches beyond 0.05 seconds still refuse; a successful relink is one undo step. VoiceOver announces the banner and candidate name when it appears. Use It relinks the current project, preserving any intervening edits or tab scope changes. Cancel or Choose Another retires the candidate; a closing/closed project cannot relink, and a refused confirmation keeps its banner with an inline explanation. Until the video is found and confirmed the Mac editor only reads (editing.md §10.3, v5 f24c and f24): the transcript, selection, Explorer, timeline and caption position work; the clip bar keeps Rewrite, Tighten, Hook and the Ask field in place, dimmed, with the reason as their tooltip; an open Rewrite closes and none starts; Export and its entries are refused ("Locate the video to export.", "Confirm the video to export."); and the status bar shows "Read-only until you locate the video" or "Read-only until you confirm the video" with an alert glyph where a running task shows. A video is missing only once its check answers: as a project opens or reverts, Locate… and the read-only note wait for that check, so a slow or external volume shows neither.

On Mac, **Also post to VoxConvo @handle** is off by default and available for a single MP4 when the account is connected. Opting in shows the post text field and changes the primary action to **Export & post**. The action exports locally first, then uploads the file and its edited transcript. While a VoxConvo post is running, export controls wait and say “Wait for the VoxConvo post to finish.”, and **Centre captions and re-export** does not move captions. If posting fails, the saved export stays available and the review gives the reason inline. If this build cannot post, the disabled option shows “Direct posting isn't available in this build. You can still export your video.” See publishing.md §3 for the production gate and the rule against automatically retrying the final post.

---

## 9. Onboarding (first launch, skippable)

On Windows, before this optional onboarding or any project, media, model, provider or key access, a native blocking dialog titled **Windows component terms** explains: “VoxClip includes Microsoft Windows components. Review and accept their terms to use this Windows build. VoxClip itself remains open source under MIT.” It displays the full bundled Windows App SDK 2.5.1 terms offline in a scrollable read-only field that stays usable with keyboard scrolling and display scaling. **Accept and continue** records the exact current terms hash for this user; **Quit**, Escape and closing the dialog or its host window leave normal app features unavailable. The default button is Quit. No checkbox is preselected. The prompt reappears only when the terms hash changes or the receipt is absent or invalid; an accepted receipt opens the normal window directly. About → Licences continues to show the complete root notices. This dialog may initialize WinUI before the decision; it does not start normal application services.

A 560×480 sheet over Home in the main window (macOS: opt-in from Help → Welcome Tour; ADR-R29 keeps this part of ADR-R25) or a centred `ContentDialog`-sized page over Home (Windows). Three steps with a dot indicator; **Skip** is always in the top-trailing corner and lands on Home with local defaults. Reopen from Help → Welcome Tour.

```text
Step 1 of 3   Cut video by its words.
              How should VoxClip transcribe?
              (•) On this {Mac/PC}       Private and free. Downloads a model once ({size}).
                  Language  [ English ▾ ]   (Estonian picks TalTech's model)
              ( ) ElevenLabs Scribe      Your key. Sends the audio track to ElevenLabs, which keeps it under its terms.
                  [ API key ………………… ] [ Test ]   Get a key at elevenlabs.io
              ( ) Apple on-device        (macOS, supported languages only)
              [ Download model now ]   or later, when you import              [ Continue ]

Step 2 of 3   Find clips with AI (optional)
              ( ) API key                Provider [Anthropic ▾]  [ API key ……… ] [ Test ]
              ( ) On this computer       Apple Intelligence · Ollama · LM Studio
              ( ) Installed CLI          ( ) Claude Code ● Ready   ( ) Codex ● Not found
              Sends transcript text only. No audio or video.
              You can always make clips yourself: select words, press ⌥⌘K.   [[ Not now ]] [ Continue ]

Step 3 of 3   Five keys to know
              Space play · ⌫ cut · ⌥⌘K clip · ⌘Z undo · ⌘E export
              [ Open a video… ]                                                     [ Done ]
```

- Step 2 preselects **nothing** (AI spec section 7.1 rule 8, `llm.connector` starts empty). **Not now** is the default button; **Continue** is disabled until an option is chosen. Choosing Installed CLI also requires picking Claude Code or Codex explicitly. Continue stores only `llm.connector`; onboarding grants no consent. The AI spec section 4.8 sheet appears before the connector's first request (Find Clips, Rewrite or Settings → Test), once detection reports the connector ready, so a CLI sheet words its billing sentence from the detected sign-in. Windows, until its redesign merges: cloud and CLI connectors also show the checkbox "I understand what this connector sends and want to use it.", and Continue stores `llm.cloudConsent.<id>`. The redesign keeps the checkbox but stores only `llm.connector`.
- Keys go straight to the Keychain / DPAPI (architecture.md section 11.4). Once saved, a key is never shown again; the field shows "Saved in the Keychain; paste to replace".
- **Test** makes one minimal call through the normal path and shows the result in `status.success` or `status.warning`: AI connectors as AI spec section 10.2 ("Works · {model} · {seconds} s" / "Failed: {message}"), ElevenLabs as the transcription spec's key test. CLI rows show the local detection and sign-in status first (AI spec section 6.10).
- If the user skips step 1, the first import asks inline: "Transcribe on this {Mac/PC} (download {model}, {size})" or "Use ElevenLabs (add key)".
- Step 3 on Windows reads "Space play · Delete cut · Ctrl+K clip · Ctrl+Z undo · Ctrl+E export".
- No telemetry question: there is no telemetry.

---

## 10. Settings

macOS: one retained native Settings window hosting a toolbar-style SwiftUI `TabView` with `.formStyle(.grouped)`, minimum 600×480, resizable. The Settings command reopens that window after close; appearance updates while it is open and follows System when selected. Closing it preserves app-owned model downloads and text-field drafts. Windows: a separate Settings window on Mica with a left `NavigationView` (inside the Settings window only) and `SettingsCard` / `SettingsExpander` rows (Windows Community Toolkit); default 760×600, min 560×480.

**Skills** has **Search skills** and **New skill**, then the library grouped by recipe category. Each row shows the on/off switch, then name, version and description, then the star and the time last changed. Opening a row expands its Markdown, inheritance, version history, **Reset to shipped**, and **Save** inline. **Save as skill** under a finished chat turn opens a draft here. API-key sends ask for one priced confirmation under the turn. Closing the window or switching projects waits for a paid request already going out. Its draft stays **Unsaved** here, even after reopening the app, until **Save** or **Discard draft**. Only **Save** adds it to the library.

In the skill editor, each passage an approved learning added gets a quiet monospaced note under the text, beside its line number: "Line 7: Keep music at least 12 dB under my voice.  ← learned, approved today" ("yesterday", or a date such as "Dec 3"). VoiceOver and Narrator read "Line 7: Keep music at least 12 dB under my voice. Learned, approved today."

**Learnings** follows Skills. Its tab reads **Learnings 2** while two rules are new (Windows: an info badge; Narrator and VoiceOver hear "Learnings, 2 new"). Rules are listed newest first. Each row has the rule as an editable line (Return or leaving the field saves it, only when the text changed; the row updates in place, so focus and the next click are kept), a **Skill** picker over the creator's and shipped skills, and the evidence: "You said: “…”", "You undid: <change>" or "You kept: <change>". Evidence for a change opens that change in its project's chat while the project is open; otherwise it is plain text. **Approve** and **Decline** come last. An API-key connector shows "Billed to your key." with **Approve · up to $0.02** and **Not now**, inside the video's cap. States read "Working the rule into <skill>…", "Approved. It’s in <skill> as a new version.", "Declined." with **Undo**, "Not saved. <reason>", and "Interrupted. The last try may have been charged." with **Try again** in place of Approve (**Try again · up to $0.02** once priced). A rule whose save may already be in its skill, until VoxClip has checked that skill, is read-only: its actions, rule box and skill picker are disabled with "Checking the saved skill. Try again when Skills are available." Approve saves the rule box first; if it can't, the row says why and nothing is sent. Without the project open, a paid Approve is disabled with "Open the project this rule came from to approve it with an API key." The empty list says "No learnings yet. When you state a preference, or keep undoing the same kind of change, Claude may offer a rule for one of your skills here."

```text
macOS                                                    Windows
┌ General  Transcription  AI  Export  About ┐            ┌ Settings ──────────────────────────────── ─ ▢ ✕ ┐
│ ┌ Appearance ───────── System ▾ ┐          │            │ ◧ General       │ Transcription                   │
│ │ Transcript text size  19 ─●── │          │            │ ◧ Transcription │ ┌ Engine ───── On this PC ▾ ┐   │
│ │ Pause breath   Natural ▾      │          │            │ ◧ AI            │ ├ ElevenLabs key  ●Ready      │   │
│ │ Default caption style  Highlight ▾│      │            │ ◧ Export        │ │  [ •••••• ] Save Test Forget │   │
│ └───────────────────────────────┘          │            │ ◧ About         │ ├ Models ─────────────────── ▾ │   │
│                                            │            │                 │ │  TalTech Estonian · 574 MB ✓ │   │
│                                            │            │                 │ └──────────────────────────────┘   │
└────────────────────────────────────────────┘            └────────────────────────────────────────────────────┘
```

| Pane | Rows |
|---|---|
| **General** | Appearance: System · Light · Dark (`general.appearance`). Transcript text size (`general.transcriptTextSize`). Pause breath: Tight 0.05 s · Natural 0.15 s · Relaxed 0.30 s (`editing.pauseBreath`). Show low-confidence words (`general.showLowConfidence`). Default caption style (`captions.defaultStyleId`). Open last project on launch (Windows only, `general.openLastProject`). Check for updates automatically (`update.autoCheck`). Show transcript words on placeholders, on by default (`general.showPlaceholderWords`; help "When off, placeholders show the project title instead of its first words."; §5.4.2). Cache size limit 2 · 5 · 10 · 20 GB (`cache.limitGB`) + Clear cache, which keeps each video's waveform envelope and its saved transcription results, and Clear everything, which removes those too (architecture.md §8.2). The filler rule and the pause threshold are not settings in 0.1.0 (editing spec sections 5.0 and 12). |
| **Transcription** | Engine: On this {Mac/PC} · ElevenLabs Scribe · Apple on-device (macOS) · Ask each time (`transcription.engineMode`). Language: Auto or a list (`transcription.language`). ElevenLabs key row (SecureField / PasswordBox → Save · Test · Forget); footnote "Sends the audio track to ElevenLabs, which keeps it under its terms. You confirm before the first upload."; Advanced → Region (`transcription.elevenlabs.region`). Models list (row pattern below). Footer: "Models download on first use and never ship inside the app. Each runs entirely on this {Mac/PC}." Storage location and total size, Reveal in Finder/Explorer. |
| **AI** | Normative content in AI spec section 10.1: connector picker grouped as *Your API key* / *On this computer* / *Installed CLI (your own sign-in)*; model picker `{name} ({tier})` + **Custom…** + **Refresh models**; per kind: key row, local server URL and status line, Apple availability and supported languages, CLI status line ("Found claude 2.1.309 at ~/.local/bin/claude · Signed in") with **Choose…** and **Sign-in help**; **Test**. (The "Snap clip edges to sentence boundaries" toggle is gone: Find Clips replies in whole lines.) Footnote per group on what is sent. Layout follows this document (grouped form rows, no cards). Under the connector picker, one line: "The AI menu above the transcript changes this too." (§6.3.2) |
| **Export** | Defaults for new projects: aspect (`export.defaultAspect`), Quality: Standard · High (`export.quality`), Captions: Burn in · Burn in + .srt (`export.srt`). File name pattern (`export.fileNamePattern`). Default folder (`export.folder`). Open folder after export (`export.openFolderAfter`). Windows: Encoder (read-only, from the probe) + "Re-check encoders". |
| **Accounts** (M2) | VoxConvo: "Not connected" / "@handle" with **Connect** (device flow, publishing.md) / Disconnect. Footnote: "Posting is optional. VoxClip never posts without your click." |
| **Voice Lab** (M3, beta) | Management only; voices are made inside Rewrite (§6.3.7). **Show Voice Lab (beta)**, with its one-time notice (voice-lab.md §5). **Keys**: the ElevenLabs, fal.ai and sync.so rows. **My voices**, one record each: its name; "Made {date} · consent {date} · English"; the ElevenLabs voice ID (selectable); "Learned from {n} of your videos" (or "Not learned from your videos yet. VoxClip learns your voice from each video you transcribe."), with **Learn from my videos** and, once anything is learned, **Forget learned references**, both inline, free and on this Mac, the progress and result in a line below ("Learning from video 2 of 7… Nothing is sent."; ADR-R41); **Rebuild from my videos** on an attested voice (voice-lab.md §6.12, ADR-R44): free and on this Mac until the paid click, the row says what it found ("Rebuild with 1 min 52 s from 6 videos and your consent clip", ▶ for three pieces) or, with too little, how much and the next step. The three checkbox attestations are inline, then **Rebuild · {price}**. Afterwards **Use the new voice for Rewrite** and **Remove the old voice**, whose confirmation is an inline row ([Keep it] [Remove old voice]). **Each video** (voice-lab.md §6.13, ADR-R45), under the voices when an attested voice exists: a picker with **Make a matching voice** · **Use siim** · **Ask in Rewrite**, its line ("Each video gets a voice made from its own speech, so takes sound like that recording. The previous video's voice is removed; siim stays." / "Every video uses siim." / "Rewrite asks once, on the next video that needs your voice."), the current video's voice ("{name} · {amount} of {video}, background noise removed"), a removal still owed in one line ("Couldn't remove the voice for {video} yet. VoxClip retries in the background." with **Retry now**, or "The voice for {video} is removed once its unused takes are used or discarded."), and the diagnostic "How close takes sound to your speech beside them (1.00 is the same voice):" with one line per video ("{video}: its own voice 0.81 · siim 0.54") and, below them, the anchor's baseline from its takes already in your projects ("siim · 0.54 across 8 earlier takes"; voice-lab.md §6.13 item 9). It is measured in the background when the comparison first shows or after the first take with a video's own voice, with the quiet line "Measuring siim's earlier takes…" meanwhile, nothing to press, or "No earlier takes of siim on this Mac to compare with." ("on this PC" on Windows, where the baseline stays hidden until the speaker check is verified). The comparison shows once a video has its own voice or a take was measured. Every state's line names the next step; **Delete Voice…** and **Remove from VoxClip Only**. Unfinished operations keep their state line and **Retry** (voice-lab.md §6.8). Empty state: "No voice yet. You make it from a clip the first time a rewrite needs your voice." **Own-voice check**: the model row with its installed state, size and licence, and **Download…** or **Remove**, so it can be fetched ahead of time. **Spending**: "Warn me above $__ a month" per provider. **Exports**: the label position and Content Credentials. **Storage**. There is no **Create Your Voice…** and no voice-creation sheet. |
| **About** | Version, Check for updates, licences (the bundled `THIRD_PARTY_NOTICES.md`: models, fonts OFL, Unicode data, libraries), GitHub link, "What leaves this device", Reset onboarding, Reveal logs. Windows also shows "This software uses libraries from the FFmpeg project under the LGPL" with a link to the `VoxClip-win-ffmpeg-source.tar.xz` asset of the running version (release.md section 1.1). |

Every row's settings key, type and default are in `shared/schemas/settings.schema.json`.

Windows 0.1 import accepts the container list only with the codecs in `tools/ffmpeg-build/components.md`. ProRes, DNxHD/HR, MJPEG, MP3, AC-3/E-AC-3, ALAC and FLAC tracks can occur inside MP4/MOV/MKV but currently produce `decodeFailed` on Windows. The import error uses the normal recoverable media-error treatment; it does not imply the file was changed.

Key row (both platforms): label, secure field with placeholder = key hint or "Saved in the Keychain; paste to replace" / "Saved for your Windows account; paste to replace"; buttons **Save key** (disabled when empty), **Test** / **Testing…**, **Forget key** (only when a key exists); result line from the owning spec's Test (green "Works …" / orange "Failed: …"). Footnote: AI keys "The key stays in the macOS Keychain and is used only for AI features."; the ElevenLabs key "The key stays in the macOS Keychain and is used only for transcription." (Windows: "…encrypted for your Windows account…").

Model row: name; "languages · size · licence"; third-party note with a Source link; state `Installed ✓` + Remove | progress % + Cancel | Download. Third-party models show a confirmation before download: "Download {name} from {host}? This model is not published by VoxClip. It downloads from the publisher ({size}) and runs on this {Mac/PC}. Licence: {licence}." [Download] [Cancel] [Open source page].

---

## 11. Keyboard shortcuts

### 11.1 Scope rule

Single-letter keys (J K L I O P C [ ]) and bare Space, ⌫ and arrows act on the editor only when keyboard focus is in the transcript, the viewer or the timeline **and** no inline correction field is open **and** no IME composition is in progress (`NSTextInputClient.hasMarkedText()` false; WinUI: focus is not a `TextBox`, `PasswordBox`, `AutoSuggestBox`, `RichEditBox` or `NumberBox`). On Mac, when one editable source word is selected in the focused transcript, printable keys start a word edit; Space still controls playback. In any text field they type text. Single-letter keys do not act in the sidebar list either, except [ and ]. A button, switch, segmented control or pop-up that has keyboard focus (Full Keyboard Access) keeps Space and the other bare keys for itself; on macOS the editor's bare-key menu commands are disabled for that key press. macOS implements them in the `NSTextView` subclass's `keyDown` and in `.onKeyPress` on the viewer and timeline; Windows uses `KeyboardAccelerator`s scoped with `ScopeOwner` to the editor root plus a focus check.

On Windows avoid **Ctrl+Alt+letter** (AltGr on many layouts types characters). Use Ctrl+Shift.

**Mac command field (V11b).** The right title row and Home have “Search or run a command ⌘K”. It opens an in-window combo box and a scrollable list of enabled native menu commands with their menu paths and key hints. Filtering matches words in the title, path or shortcut. Validation never runs a command; Return revalidates and runs the selection after restoring the original responder, and Esc closes and restores focus. Palette choices validate and run as explicit menu choices even while Return or ⌘K is the current event; bare Explorer keys retain their focus rules outside the palette. Repeating ⌘K, clicking the launcher or choosing Help › Keyboard Shortcuts refocuses an open field and keeps its query. Moving focus or clicking outside closes it without restoring the old focus. VoiceOver hears a debounced results count and the selected command on arrow moves; the field links to the results table. Help › Keyboard Shortcuts opens this field; the former Shortcuts sheet is removed. The Welcome Tour remains a sheet for now. In a Versions window commands belong to that window. With the right column hidden, ⌘K remains available from the keyboard and View menu.

**Mac monthly spend and sign-in (V11b).** When Voice Lab is on, the status bar and harness picker show the ElevenLabs estimate from the local ledger for **this month**, including the count of unpriced actions. It refreshes when Voice Lab work finishes, the app becomes active, the date changes, or the picker opens. It is an estimate, not a provider invoice. Home uses the same harness picker before a project is open. For a signed-out Claude Code or Codex it contains instructions, **Sign In…**, **Check Sign-In**, and the result in place. Sign In opens Terminal with the catalogue's existing sign-in command (`claude` or `codex login`); it makes no model request. The Home sign-in alert is removed. Home shows the picker row only while the selected CLI is signed out or has a result to show; the first-run hero retains no callouts. Returning from Sign In checks once. A ready result hides the sign-in actions immediately, clears on the following activation, and triggers no further probe. Announcements occur only when the result changes.

**Mac timeline EXPORTS (V11b).** The bottom panel has TIMELINE and EXPORTS tabs. EXPORTS reuses the Explorer's `ExportsListModel`, 40 pt two-line rows, metadata and actions (Show in Finder, Open, Export again, Retry). Empty copy: “No exports yet. Export a clip or the full edit to see it here.” Selecting EXPORTS hides the timeline transport; Hide Timeline still works. It adds no sheet.

### 11.2 Map

Mac Chat shortcuts are in **View › Chat**. **⌘L** focuses the composer and attaches selected words; **⇧⌘M** opens the inline mode menu; **⌃⌘C** toggles the Chat column; **⌥J** and **⌥K** move to the previous or next proposal change.

On Mac, **⌥⌘0** chooses All Recordings in the transcript and **⌥⌘1–6** choose recordings in clock order. These keys are separate from **⌘1** and **⌘2**, which switch to Home and Full Take.

**Show Other Versions of This Line** follows the transcript caret, or the playhead when the timeline has focus. In the inline recording versions fold, ↑/↓ choose a row, Space plays it in place, Return uses it, and Esc closes the fold and restores the transcript caret. None of these fold keys fires in a text field. Recording versions don't use ⌥←/⌥→; Rewrite keeps those for change navigation.

| Action | macOS | Windows | Notes |
|---|---|---|---|
| Play / pause | Space | Space | |
| Play from caret | ⇧Space | Shift+Space | |
| Preview this cut | P | P | From 2.0 s before to 2.0 s after the selection, cuts applied |
| Shuttle back / stop / forward | J / K / L | J / K / L | L again: 1× → 1.5× → 2×. J jumps back 3 s per press. K stops and resets the rate |
| Back 3 seconds | J | J | J also shuttles back on repeat, as before |
| Forward 3 seconds | — | — | Viewer bar button only. L is shuttle |
| Previous / next word | ← / → | ← / → | Moves the caret; the playhead follows when paused. On the timeline ← → stay word steps; , and . step frames |
| Extend selection by word | ⇧← / ⇧→ | Shift+← / → | |
| Previous / next sentence | ⌥← / ⌥→ | Ctrl+← / → | |
| Go to start / end | ⌘↑ / ⌘↓ (Home / End) | Ctrl+Home / Ctrl+End | |
| Cut selection | ⌫ or ⌦ | Backspace or Delete | Restores if the whole selection is already cut |
| Select item at playhead; next / previous item | Return; Tab / ⇧Tab | — | Timeline focus; Tab cycles when an item is selected |
| Split item(s) / split all | B or ⌘B / ⇧⌘B | — | Split All includes speech |
| Volume ±1 dB | ⌃= / ⌃− | — | Selected sound or music item |
| Add volume keyframe | ⌥K | — | At the playhead in the selected sound or music item |
| Duplicate / delete item(s) | ⌘D / ⌫ or ⌦ | — | Timeline focus; does not edit words |
| Nudge by frame / by word | , or . / ⇧, or ⇧. | , or . / Shift+, or Shift+. | Earlier / later; one undo per press. With no item selected the playhead steps one frame, or with ⇧ to the previous or next word start or end; no undo step |
| Trim start / end to playhead | ⌥[ / ⌥] | — | One selected item |
| Snapping / fit / cancel | N / ⇧Z / Esc | — | Esc cancels a drag before clearing item selection |
| Restore selection | ⇧⌫ | Shift+Backspace | |
| Correct word | Return, C, or double-click | Enter, C, or double-click | Esc cancels; Tab saves and moves on |
| Undo / redo | ⌘Z / ⇧⌘Z | Ctrl+Z / Ctrl+Y (and Ctrl+Shift+Z) | One step per command |
| Show Other Versions of This Line | ⌥⌘Y | Ctrl+Shift+Y | Clip menu; transcript caret or timeline playhead; not in text fields |
| Select all / copy text | ⌘A / ⌘C | Ctrl+A / Ctrl+C | Copy takes the selection's transcript text |
| Cut fillers | ⌥⌘U | Ctrl+Shift+U | |
| Tighten pauses | ⌥⌘P | Ctrl+Shift+P | |
| Tighten Scope | ⇧⌘T | Ctrl+Shift+T | Cuts fillers and tightens pauses in one undo step. |
| Restore all cuts | ⌥⌘R | Ctrl+Shift+R | Keeps corrections |
| Show / hide cuts | ⌥⌘C | Ctrl+Shift+H | macOS: View › Show Cuts, the tab row's toggle, or the timeline's Edited / Source (one switch for both views); Windows: Show/Hide Cut Words |
| Find / next / previous | ⌘F / ⌘G / ⇧⌘G | Ctrl+F / F3 / Shift+F3 | "Cut all N" in the find bar |
| Search or run a command (Mac) | ⌘K | — | In-window field and menu results; Return runs, Esc closes |
| Make clip from selection | ⌥⌘K | Ctrl+K | Also the selection bar's default |
| Find clips | ⇧⌘K | Ctrl+Shift+K | Opens Find Clips inline |
| Rewrite the scope | ⇧⌘R | Ctrl+R | The selection, else the selected clip, else Full take (§6.3). Needs no Voice Lab |
| Stop a running Rewrite | ⌘. or Esc | Esc | Also the panel's **Stop** |
| Close the Rewrite panel | Esc, when nothing runs | Esc | Focus returns to the scope's first word |
| Rewrite panel's primary action | ⌘Return anywhere in the panel; plain Return only when focus is on a footer button or plain panel text, never on a change or phrase row, a checkbox or a text field | Ctrl+Enter in the panel | Return on a focused change row edits it (next row) |
| Edit a proposed change | Return on a focused change or change row | Enter or F2 | Click also opens it (§6.3.5). macOS (v2): F2 too, and Return on a selection inside a change or over several changes; Return on a selection outside every change still corrects spelling. The change and its popover scroll into view |
| Keep / undo the focused change | ⌘Return / ⌘⌫ in the transcript (macOS v2) | Ctrl+Enter / Ctrl+Backspace (proposed) | Undo leaves it out; it never changes the project (§6.3.5) |
| Next / previous change | ⌥↓ / ⌥↑ in the transcript (macOS v2) | Alt+Down / Alt+Up (proposed) | Reads "Proposed change {i} of {c}: …". A selection outside the change it moves to is let go, so Return edits the change |
| Include or exclude a change | Space on its row | Space | |
| Compare takes | Space plays the focused phrase; ← → switch its take | Space; ← → | |
| Write a Rewrite instruction | Click the field, or ⌃F6 to the scope bar, then Tab | Click, or F6, then Tab | |
| Keep / dismiss suggestion | Return / ⌫ on the focused suggestion row | Ctrl+Enter / Delete on the focused row | Plain Enter on Windows selects and previews |
| Rename clip | Return on a focused kept clip row | F2 | |
| Remove clip | ⌫ on a focused kept clip row | Delete | One undo step |
| Set clip start / end at caret | I / O | I / O | With timeline focus I and O set the exact range's In and Out at the playhead instead |
| Previous / next clip | [ / ] | [ / ] | Kept clips, transcript order |
| Back to Full take | Esc (transcript, nothing else open) | Esc | Replaces "Preview clip / back to full take" |
| Home / Full take | ⌘1 / ⌘2 | Ctrl+1 / Ctrl+2 (Alt+Left also selects Home) | Replaces "Inspector tabs" |
| Show / hide viewer | ⌥⌘I | Ctrl+Shift+I | Replaces "Toggle inspector" |
| Focus Chat | ⌘L | Ctrl+L | From anywhere in the editor; includes the current selection |
| Open Chat mode choices | ⇧⌘M | Ctrl+Shift+M | From anywhere in the editor |
| Send or queue; steer; newline | Return; ⌘Return; ⇧Return | Enter; Ctrl+Enter; Shift+Enter | In the Chat composer; Esc on an empty field requests Stop at the next safe point |
| Show / hide sidebar | ⌃⌘S | — (TitleBar pane toggle) | |
| Show / hide timeline | ⌘J | Ctrl+J (planned) | The v2 bottom panel. It stays while the right column is hidden, until the viewer has its hover transport |
| Selection bar focus | Tab or ⌃F6 | Shift+F10 or Menu key | |
| Move focus to the next pane | ⌃F6 | F6 (Shift+F6 goes back) | Order in §15 |
| Timeline zoom / transcript text size | ⌘= / ⌘− (⌘+ also increases) | Ctrl+= / Ctrl+− / Ctrl+0 | Both platforms: the two zoom shortcuts zoom the timeline when it has focus, and resize transcript text elsewhere. One visible View item per direction follows that focus. ⌘0 / Ctrl+0 resets transcript text in the key editor, including Versions windows. The timeline toolbar exposes the single adjustable “Timeline zoom” slider; the canvas exposes playhead and edge controls. |
| Export… | ⌘E | Ctrl+E | |
| Import / open | ⌘O | Ctrl+O | |
| New project | ⌘N (New Project from Video…, movie picker, main window) | Ctrl+N (new main window on Home) | Replaces "New window" |
| New recording (M2) | ⌥⌘N | Ctrl+Shift+N | |
| Settings | ⌘, | Ctrl+, | |
| Keyboard shortcuts overlay | ⌘/ | Ctrl+/ (also F1) | |
| Close project | ⌘W closes the project and shows Home; on Home ⌘W closes the window | Ctrl+W as before | |
| Full screen | ⌃⌘F | F11 | |

### 11.3 macOS menu map

- **VoxClip:** About VoxClip, Check for Updates…, Settings…, Hide, Quit.
- **File:** New Project from Video… (⌘N), New Recording (M2, ⌥⌘N), Open… (⌘O; projects and movies, opening in the main window), Open Recent, Close Project (⌘W), Save (⌘S), Save As… (⇧⌘S), Duplicate, Rename…, Move To…, Revert to Saved…, Export… (⌘E), Reveal Media in Finder.
- **Edit:** Undo, Redo, Cut, Copy, Paste, Select All, Cut Selection, Restore Selection, Correct Word, Rewrite {scope} (⇧⌘R; the title follows the scope: "Rewrite Selection", "Rewrite Clip {n}" or "Rewrite Full Take", and gains "…" when the send asks first; §6.3), Type New Words…, Copy Text, Find…, Find Next, Find Previous, Cut Fillers, Tighten Pauses, Restore All Cuts, Fix Cut Edges (always listed; disabled with its reason as help: "All cut edges are in the quiet", "Waveform still loading" or "Reconnect {recording} to fix its cut edges"; editing.md §5.10), Transcribe Again…; Insert Words… (Voice Lab on; hidden until Core can place an insertion, §6.3); M2: Tighten with AI…, Clean Audio…; M3: Change Voice….
- **View:** Show Cuts (⌥⌘C, a checkmark item; it works in a Versions window too), Show/Hide Pauses, Show/Hide Viewer (⌥⌘I), Home (⌘1), Full Take (⌘2), Show/Hide Sidebar (⌃⌘S), Show/Hide Timeline (⌘J), Frame (9:16 · 1:1 · 16:9 · Original, a checkmark on the project's frame), Bigger/Smaller/Actual Size, Enter Full Screen. Each Show/Hide title describes the current action.
- **Playback:** Play/Pause, Play from Selection, Preview Cut, Back 3 Seconds (J), Forward 3 Seconds, Shuttle Back/Stop/Forward, Go to Start/End.
- **Clip:** Make Clip from Selection (⌥⌘K), Find Clips… (⇧⌘K), Cancel Finding Clips (⌘., only while finding), Keep Suggestion, Dismiss Suggestion, Keep All Suggestions, Rename Clip…, Remove Clip, Set Start (I), Set End (O), Previous Clip ([), Next Clip (]), Show Other Versions of This Line (⌥⌘Y), Export Clip….
- **Window:** standard items, plus "VoxClip" (brings back the main window).
- **Help:** Keyboard Shortcuts opens the same command field; Welcome Tour, What Leaves This Mac, Reveal Logs, Copy Diagnostics.

---

## 12. Recording (M2)

The record view opens in the main window as a new project (the open project is saved first). Camera preview at its own aspect (radius 12, mirrored by default with a toggle), a top-left REC pill (`overlay.scrim`, SF Mono or Cascadia Mono 600 12, blinking `record.live` dot at 1.2 s steps), a 3 px progress line, a 3-second centre countdown and the hint "Recording starts after a 3-second countdown." Toolbar: Camera ▾, Microphone ▾ (with level meter), Mirror, **Record** (●). Space starts and stops; Esc cancels the countdown. On Stop the window becomes the editor with no extra click. No time limit; a soft notice at 60 minutes. Permission errors are inline with a deep link (`x-apple.systempreferences:com.apple.preference.security?Privacy_Camera` / `…Privacy_Microphone`; `ms-settings:privacy-webcam` / `ms-settings:privacy-microphone`).

---

## 13. States and exact copy

Voice: short, factual, calm, always reassuring about the media. No exclamation marks, no emoji. `{Mac/PC}` is "Mac" on macOS and "PC" on Windows. macOS shows these in inline callout rows; Windows uses `InfoBar` with the severity given.

| Situation | Where | Copy / UI |
|---|---|---|
| No project (empty library) | Home | Hero "Drop a talking-head video". Sub "VoxClip transcribes it so you can cut by words, make clips and add captions." Buttons "Import Video…", "Open Project…". Footnote "{types} · Media and edits stay on this {Mac/PC}." |
| Home search, no results | Home | "No projects match “{query}”." |
| AI callout | Home | four variants by readiness (§7) |
| Recent project missing | Home card; sidebar Recent row | Card: "Video not found." [Locate…]; row: "⚠ Video not found" on its second line |
| Recent project, corrupt file | Home card; sidebar Recent row | Card: "Can't read video." [Locate…]; row: "⚠ Can't read video" |
| Drag over | whole window | "Drop to transcribe" on `overlay.drop`, 2 dashed `overlay.dropBorder`, radius 14. Line: macOS "One video at a time · MOV, MP4, M4V"; Windows "{file} · VoxClip makes a new project next to the video". With a project open: "{project} is saved first." Not allowed (M2 while recording): "Finish or close the recording first" |
| Unsupported file (macOS WebM/MKV) | Home / drop | "VoxClip can't open {ext} files on Mac yet. Export the video as MP4 or MOV and try again." (Informational) |
| Not transcribed | Editor (transcript page) | "This video isn't transcribed yet." [Transcribe…] (shown while `transcript == null`; section 7.1) |
| Importing | Editor | The video is playable immediately. The transcript page shows 6 skeleton lines (static under Reduce Motion) and the stages "Reading video… → Extracting audio… → Transcribing on this {Mac/PC} · 42% → Aligning words…" (ElevenLabs: "Transcribing with ElevenLabs · 42%") with **Cancel**. Announcements every 10%. |
| Transcribing | Home card; Full take row; editor | Card: chip "Transcribing · {p}%" and progress line; meta "Transcribing on this {Mac/PC}" [Cancel]. Row: "Transcribing · {p}%" [Cancel]. Editor: unchanged (6 skeleton lines and stages) |
| Transcribed | Editor | "Transcribed on this {Mac/PC} · 1,842 words" (Success, auto-dismiss after 6 s). |
| Model missing | Editor | "Download the {model} model ({size}) to transcribe on this {Mac/PC}." [Download] [Use ElevenLabs instead] (Informational) |
| Model downloading | Editor / Settings | "Downloading {model} · 37% · {done} of {total}" [Cancel] |
| Model checksum failed | Settings | "{file} did not match its checksum. Try the download again." (Error) [Retry] |
| Key rejected | Editor | "{provider} rejected the key ({status}). Your video is still here." [Open Settings] [Transcribe on this {Mac/PC}] [Retry] (Error) |
| Offline | where a provider is used | "You're offline. On-device transcription and editing still work." Provider rows show "Offline". (Warning) |
| No speech | Editor | "We didn't hear any words. Check the audio track or choose the language." [Language ▾] [Retry] (Warning) |
| No audio track | Editor | "This video has no audio track, so there is nothing to transcribe." You can still export. (Informational) |
| No audio output device (Windows) | Editor, when preview plays | "No audio output device. Playing without sound." (Informational) Shown when the PC has no default output device, or the device is removed during playback and no other device can take over. Video, captions and the playing word keep moving, and pause and seek still work. Each later Play, or resuming after a seek or edit, tries again; the notice clears when sound plays. When headphones are unplugged and speakers remain, sound moves to the speakers and no notice appears. Export is unaffected. |
| Audio output in use (Windows) | Editor, when preview plays | "Another app is using the audio output. Playing without sound." (Informational) Shown when another app holds the output device in exclusive mode, at Play or during playback. Otherwise the same as "No audio output device": playback continues without sound, each later Play or resume tries again, and the notice clears when sound plays. |
| Can't save (macOS) | Editor, above the transcript | "Can't save: {reason}. Your unsaved edits are still open." One inline notice, announced once for the same reason and cleared when a project save succeeds. No save-error alert. |
| Media missing | Editor | "Can't find {file}. Edits are saved." [Locate…] (Warning) |
| Corrupt file | Editor | "Can't read {file}. Edits are saved." [Locate…] (Warning) |
| Media missing or corrupt, Export | Export tooltip | "Locate the video to export." |
| Demo project | Editor InfoBar or callout (Informational) | "Demo project with no video. Changes aren't saved to the fixture." |
| Demo project, Export | Export tooltip | "Demo projects have no video to export." |
| Stage, missing | stage (non-interactive) | "Video not found" and the file name |
| Stage, corrupt | stage (non-interactive) | "Can't read this video" and the file name |
| Stage, loading under Reduce Motion | stage | "Loading video…" |
| Stage, preview failed (§5.4.4 g) | stage, with [Reload Preview] | Captions (`caption-layout`, `caption-raster`, `resources`): "Captions couldn't be drawn, so the preview plays without them." Title (`title`): "The title couldn't be drawn, so the preview plays without it." Disclosure: "The AI voice label couldn't be drawn, so the preview stopped." Frames (`source-frame`, `lipsync-frame`, `demo-frame`, `frame-buffer`): "The preview couldn't draw the video." A load or item failure shows the safe error line for its code |
| Placeholder words | Settings → General | "Show transcript words on placeholders" (on); help "When off, placeholders show the project title instead of its first words." |
| Relinked file differs | Editor | "This file looks different. Use it anyway?" [Use it] [Choose another] |
| Clips: no connector | callout under the sidebar actions | "Choose how VoxClip finds clips: your API key, a model on this computer, or an installed CLI." [Set Up AI…], plus "You can also select words and press ⌥⌘K to make a clip yourself." (Windows: Ctrl+K) |
| Clips: CLI not found | callout under the sidebar actions | "{Claude Code/Codex} isn't installed. {installHint}" (hint from the catalogue) |
| Clips: CLI not signed in | callout under the sidebar actions | "{cli} isn't signed in. {signInHint}" [Sign-in help] |
| Clips: Apple model locale | callout under the sidebar actions | "Apple's on-device model doesn't support {language}. Use an API key, a CLI or a local model for this project." |
| Clips: local server down | callout under the sidebar actions | "Ollama isn't running at {url}. Start Ollama and try again." / "LM Studio's server isn't running at {url}. Start it from LM Studio's Developer tab." |
| Clips: finding | sidebar, under Suggested | "Finding clips…" [Cancel], with "{connector} · reading {m:ss} of transcript". Announce "Finding clips", then "Found 1 clip." or "Found {n} clips."; when none are found, announce the "Clips: none found" message |
| Clips: none found | sidebar, under Suggested | the prompt file's `messages` text (VoxConvo: "No clips matched. Try another style or describe what you want.") [Find Clips…] |
| Clips: any other AI failure | callout under the sidebar actions | the AI spec section 5 message for the error, followed by "Your edits are saved." [Retry] |
| Project with no clips | sidebar, under Full take | "No clips yet. Select words and press ⌥⌘K." (Windows: Ctrl+K), 11 `text.secondary` |
| Clip already exists | announcement, selection bar tooltip | "Clip {k} already covers these words." |
| Clip made / kept / dismissed / removed | announcement | "Clip {k} made." / "Clip {k} kept." / "Suggestion dismissed." / "Clip {k} removed." |
| Everything cut | Editor, Export | Export disabled; status "Keep at least one word before exporting." |
| Suggestion selected, Export pressed | Export tooltip | "Keep this clip to export it." |
| Edit summary | toolbar subtitle / command row | §3.5 grammar: "{edited} after cuts · {n} cuts", "Clip {k} · {edited} after cuts · {n} cuts", "Clip {k} · {edited} · No cuts yet" |
| Export progress | Mac Export job / Windows dialog; Explorer row | job/dialog: "Rendering {i} of {n} · {p}% · about {t} left" [Cancel]; row: "Exporting {p}%" with a ring. Announce "Exporting {n} video(s)", then "Rendering {i} of {n} · {p}%" at 25, 50 and 75% |
| Export done | Mac Export job / Windows dialog | Mac: "Exported" + file name, Show in Finder and Done; sharing is optional and collapsed by default. Windows: "Saved {n} video(s) to {folder}" + share buttons. Announce the saved result with the folder's name; Copy caption announces "Caption copied." |
| Export failure | Mac Export job / Windows dialog; Explorer row | job/dialog: "Export stopped: {reason}. Your edits are saved." [Try again]; row: "⚠ Export failed" [Retry]. Announce the inline error; a cancelled export is silent |
| Export destination conflict | Export failure reason | "A file named {name} appeared in the export folder. Export again to replace it, or choose another name." Never silently replace a file which appeared or changed after the export was approved. |
| Exported, then edited | sidebar row, second line | "⚠ Edited since export" in `status.warning` |
| No encoder (Windows) | Export | "No H.264 encoder is available on this PC. Install the Media Feature Pack or update your graphics driver." (Error) |
| HDR source (Windows) | Export | "This video is HDR. Colours are converted to standard range and may look flatter." (Informational) |
| Disk full | Export, download | "There isn't enough free space on {volume}. Free up {size} and try again." When the size needed is unknown: "There isn't enough free space on {volume}. Free up space and try again." |
| Caption copied | Export | "Caption copied." (transient, 2 s) |
| Update available (macOS) | Home callout, app menu | "VoxClip {version} is available." [Download] |
| Update ready (Windows) | InfoBar | "VoxClip {version} is ready. Restart to update." [Restart now]; during transcription, clip search or export the button is disabled with "Finish the current task first." |
| Up to date | manual check | "VoxClip {version} is the latest version." |
| Update check offline | manual check | "Couldn't check for updates. You're offline." |
| Post failure (M2) | Mac Export job / Windows dialog | "Saved to {folder}. Posting to VoxConvo failed: {reason}." [Try again] (render reused, never auto-retried) |
| Camera or mic denied (M2) | Record view | "Camera access is off. Turn it on in System Settings → Privacy & Security → Camera." [Open Settings] |
| Unsaved changes | — | Projects autosave. macOS: an untitled project (never saved under a name) gets the system keep/delete prompt on close; named projects close silently. Windows: projects always have a file (architecture.md §2.6), so closing never prompts. |
| Project can't be saved (Windows: leaving, closing or quitting) | Editor InfoBar (Error); navigation stays put | "Couldn't save this project. Your edits are still open. Check the folder or use Save project as…, then try again." (macOS shows the system save error) |
| Transcribe again | Mac v2 inline buffer; Windows confirmation until ported | "Transcribe again? This replaces the transcript and removes {n} cuts, {m} corrections, {k} clips and the AI suggestions." [Transcribe Again] [Cancel] |
| ElevenLabs first upload | Mac v2 inline buffer; Windows ContentDialog until ported | Mac: “Uploads this video's audio to ElevenLabs with your key.” Privacy detail and [Upload and Transcribe · ≈ $X] [Not now]; every run asks. Windows retains “Transcribe with ElevenLabs?” and [Continue] [Cancel] (transcription.md §8.5) |
| Project saved outside the video folder (Windows) | InfoBar (Informational) | "Saved in VoxClip's folder. Use Save project as… to keep it with the video." |
| Rewrite: scope bar | scope bar | Field placeholders: "What should change in clip {n}?" (a suggested clip the same), "What should change in this video?" (Full take), "What should change in these words?" (a selection). Suggestions: Fix mistakes · Make it clearer · Make it shorter · Fix grammar and punctuation only · Recent: "{text}" (instructions in §6.3.1). Verb **Rewrite**, or **Rewrite…** when the send asks first. Status instead of the verb: "Rewriting…", "Finding clips…", "Tightening…". With no connector the picker reads "Choose AI" |
| Rewrite: menu titles | Edit menu, ⋯, sidebar and selection menus | Edit > "Rewrite Selection", "Rewrite Clip {n}" or "Rewrite Full Take", with "…" when the send asks first; the kept clip's menu "Rewrite Clip {n}"; the transcript menu "Rewrite", "Type New Words…" and "Insert Words…". Windows: "Rewrite selection", "Rewrite clip {n}", "Rewrite full take", "Type new words…", "Insert words…" |
| Rewrite: send again over edits | Rewrite job footer, inline | "Discard these {c} changes?" [Keep Working] [Discard Changes] |
| Rewrite: a thread version over paid takes | Rewrite job footer, inline | Mac: "Discard {n} paid take(s) for change {i}?" ("Discard your paid takes for change {i}?" while the count isn't known) [Keep Working] [Discard Takes and Continue]. Windows: "Discard {n} paid take(s) for change {i}?" ("Discard your paid takes for change {i}?" while the count isn't known) [Keep working] [Discard takes and continue]; other review changes keep "Discard paid takes to change this review?" [Cancel] [Discard takes and continue] |
| Rewrite: AI picker | AI menu | Header "Used for Rewrite, Find Clips and Tighten with AI." Groups "Installed apps · your own sign-in", "On this {Mac/PC}", "Your API key". Trailing billing: "{model} · no extra cost", "{model} · billed to its API key", "Not signed in", "{model} · free", "on {host} · free", "Not running", "free · English", "asks before each send", "Add Key…". Then "Model" and "AI Settings…" |
| Rewrite: panel header and context line | Rewrite panel | Titles "Rewrite clip {n}", "Rewrite {w} words", "Rewrite full take"; in voice steps "Your voice" with "Step {i} of 3" ("Step {i} of 4" with a read-aloud), "Beta" and "Back to rewrite". Context line "{AI} · {model} · no extra cost", "{AI} · {model} · billed to your key" or "{AI} · {model} · answered in {t} s". Other scopes substitute their words (§6.3) |
| Rewrite: no AI chosen | Rewrite panel, R0 | "Who should rewrite clip {n}?" Rows: "Claude Code (installed CLI)" with "Signed in · Claude plan · no extra cost", "Signed in · billed to the API key Claude Code uses" or "Not signed in. Run `claude` in Terminal and sign in."; "Codex (installed CLI)" with "Signed in · ChatGPT plan · no extra cost" or "Not signed in. Run `codex login` in Terminal."; "Ollama" with "{model} on this {Mac/PC} · free" or, on macOS v2, "Ollama isn't answering at {url}. Start it, then choose Check Again."; "Apple on-device" with "free · English"; "Anthropic" with "your API key · asks before each send", and with no key the field "Paste your Anthropic API key" [Save Key]. Note "Change it any time from the menu above the transcript." [Check Again] [Use {name}] |
| Rewrite: no AI set up | Rewrite panel, R0 | "No AI is set up yet" / "Rewrite needs an AI: an installed Claude Code or Codex, a local model, Apple on-device, or an API key." [AI Settings…] [Check Again] |
| Rewrite: a send that asks first | inline approval row, R0b (Mac v2) | “Rewrite sends the {w} words of clip {n} to {provider} with your key.” “No audio or video. {model}. Asks before each send.” [Send] [Cancel]. First use: [Allow and Send], with the privacy detail. “VoxClip can't tell what this costs. Check {provider}'s pricing.” links to pricing. No invented price. |
| Rewrite: running | Rewrite panel, R1 | Quote "Asked: **Fix mistakes**, fix slips and repeats, keep my words, change as little as possible." or "Asked: “{instruction}”". Headline "Rewriting clip {n}…" with the elapsed time and [Stop]. Steps "Read clip {n}" · "{w} words · {m:ss}"; "Sent to {AI}" · "Text only. No audio or video." (a loopback server or Apple: "Running on this {Mac/PC}" · "Nothing leaves it."); "Waiting for {AI}…" · "Changes appear in the transcript when it answers."; "Check that each change fits". Announce "Rewriting clip {n}". Stop is silent |
| Rewrite: send line | Rewrite panel footer | A CLI on a plan: "Sends the {w} words of clip {n} to {CLI} with your sign-in. Counts toward your {Claude plan \| ChatGPT plan}." A CLI on an API key: "Sends the {w} words of clip {n} to {CLI}, billed to the API key it is signed in with." An API key: "Sends the {w} words of clip {n} to {provider} with your key." A loopback server or Apple: "Runs on this {Mac/PC}. Nothing leaves it." A remote local server: "Sends the {w} words of clip {n} to {host}." |
| Rewrite: couldn't rewrite | Rewrite panel, R1x | "Couldn't rewrite clip {n}", then the AI spec section 5 message and "Your edits are saved." [Try Again] ([Try Again…] when the send asks first). Signed out: "{CLI} isn't signed in. Run `claude` (or `codex login`) in Terminal and sign in, then choose Try Again." No key: the field "{provider} API key" [Save Key and Try Again]. Not running on macOS v2: "{server} isn't answering at {url}. Start it, then choose Try Again." Windows: "Ollama isn't running. Start it, then choose Try Again." Refused: "The model declined to rewrite this recording." [Ask for Something Else] |
| Rewrite: too large | Rewrite panel, R1x | "{Full take \| Clip {n}} is too long to rewrite at once" / over 3,000 words: "Rewrite works on up to 3,000 words at a time. This {video \| clip} has {n}. Choose a clip or select a passage."; over 20,000 bytes of text: "This {video \| clip} has more text than Rewrite can send at once. Choose a clip or select a passage." [Find Clips] on Full take |
| Rewrite: proposal | Rewrite panel, R2 | Context line "{AI} · {model} · answered in {t} s". Headline "{c} changes" ("1 change"), sub-line "{x} cuts · {y} fixes · {z} phrases in your voice". Announce "{c} changes proposed. {z} need your voice." |
| Rewrite: change rows | Rewrite panel, R2 | Voice: "“{new words}”" / "Your voice · replaces “{removed words}”", or "Your voice · new words". Fix: "{Commas \| Spelling \| Capitals \| Punctuation} in “{text}”" / "Fix · text only, free". Cut: "Cut “{removed words}”" / "Cut · free". `checkThis` (Warning): "Check this: it adds something you didn't say." Colliding, no checkbox: "Too close to the change before it to voice separately. Edit them together or leave one out." Voice Lab off, no checkbox (Warning): "Needs Voice Lab (beta)". Uncalibrated language, no checkbox (Warning): "Your voice works in English projects only for now." A row refused by placement shows its refusal copy below |
| Rewrite: meta, voice row and hint | Rewrite panel, R2 | "AI voice: {v} of {limit} words · about {s} s", with "Takes ≈ ${x}". "Your voice is ready" · "{name} · made {date}", plus " from clip {n}"; with several voices, the pop-up "Voice: {name}". Hint, once per app run: "Click a change in the transcript to edit it. Nothing is paid for yet." |
| Rewrite: proposal footers | Rewrite panel, R2 | No voice yet: "Next: make your voice from this clip. Once." [Apply free changes only] [Make Your Voice]. Before a price (voices not yet found, or no current quote): [Get Price], which finds the voices and prices the set and sends nothing. Voice ready: "Sends the {z} new phrases and a short audio check to ElevenLabs with your key. No video." [Apply free changes only] [Make Takes · ≈ ${x}] or [Make Takes…]. Voice Lab off: "{z} phrases need your voice. Voice Lab (beta) makes it from this clip." [Turn On Voice Lab…] [Apply {k} Free Changes]. Over the voice budget (advisory note): "These changes re-voice {v} words, a lot for a {n}-word {clip \| video}. Long stretches in your voice can sound stitched; Rewrite goes on." with the in-budget footer and [Choose yourself…] opening [Change fewer words] [✦ …] [Keep text fixes only]. Takes made: "Automatic fixes may spend up to ${X} more." under the price; [Keep fixing · ≈ ${y}] at the cap; [Apply {k} text fixes] once every phrase keeps its original audio. Cuts and fixes only: "No AI voice needed. Nothing is sent." [Apply {c} Changes]. Nothing included: "Check a change to apply it." No changes: "No changes needed" / "{AI} found nothing to change in clip {n}." [Ask for Something Else] |
| Rewrite: applied | announcement; Edit > Undo | "Applied {c} changes". The undo step is "Rewrite clip {n}" ("Rewrite {w} words", "Rewrite full take") |
| Rewrite: scope changed | Rewrite panel, R3 | "Clip {n} changed" / "You edited clip {n}, so these changes may no longer fit. Nothing was applied, and no takes were paid for." With paid work (Mac): "… Nothing was applied. {Your {n} paid takes (≈ ${x}) are kept \| Your paid whole-clip voice is kept} until you close this; Undo brings {them \| it} back." [Close] [Rewrite Again] |
| Rewrite: stale paid takes | Rewrite job footer, inline (Mac) | "{The words or cuts in clip {n}} changed after these takes were made, so they can't go in as they are. {Your {n} paid takes (≈ ${x}) are kept}: undo the edit to use them, or discard them for a fresh price." [Keep Working] [Discard Takes] (R2 "Stale paid takes") |
| Rewrite: closing over paid work | Rewrite job footer, inline (Mac) | "Close Rewrite and discard {summary}?" [Keep Working] [Discard and Close]; "Remove this clip and discard {summary}?" [Discard and Remove]; "Dismiss this suggestion and discard {summary}?" [Discard and Dismiss]; "Start a new Rewrite and discard {summary}?" [Discard and Rewrite]; "Close the project and discard {summary}?" [Discard and Close]; "Quit VoxClip and discard {summary}?" [Discard and Quit]; "Revert the project and discard {summary}?" [Discard and Revert], and while another question waits, in the status bar and announced: "The project changed on disk. Answer the question in Rewrite first; the project is read again after it." A Rewrite on no tab: status bar "Rewrite closed with its clip, discarding {summary}." An AI change: status bar "The AI changed. {kept}; Rewrite Again uses the new AI and asks first.", {kept} being "Your {n} paid takes (≈ ${x}) are kept", "Your paid take (≈ ${x}) is kept", "Your paid takes are kept" (the first still being made) or "Your paid whole-clip voice is kept" |
| Rewrite: takes made before an edit | Rewrite panel, under a phrase's take buttons (Mac) | "Take {n} made before your edit" / "Takes 1 and 3 made before your edit". VoiceOver: the take's label ends ", made before your edit". Tooltip: "… It was made before your edit: undo the edit to use it." (R2 "Stale paid takes") |
| Rewrite: closing over paid takes (Windows) | Rewrite panel footer, inline; editor notice (Warning); window notice (Warning) | "Close Rewrite and discard {n} paid takes?" ("1 paid take", "the takes being made") [Keep Working] [Discard and Close]. Another Rewrite: "Start a new Rewrite and discard {n} paid takes?" [Keep Working] [Discard and Rewrite], or, when a job that stays keeps the panel from coming forward, "Finish or close {job} to see Rewrite, then use or discard its paid takes before starting another. They are kept." ("Rewrite has paid takes you haven't used. Use or discard them in Rewrite before starting another. They are kept." with no job to name) A leave: "Rewrite has paid takes you haven't used. Use or discard them in Rewrite, then leave this project. They are kept." Restart now held so: "VoxClip didn't restart: Rewrite has paid takes you haven't used. Use or discard them in Rewrite, then restart. Your projects are still open with their edits." |
| Rewrite: after a relaunch | Rewrite panel, R2, under the changes (Mac) | "Your paid take from before VoxClip closed is kept: Make Takes uses it again and pays only for the word checks." / "Your {n} paid takes from before VoxClip closed are kept: …" / "{k} of your {n} paid takes from before VoxClip closed {is \| are} kept: …"; "“{instruction}” waits: Rewrite Again asks it, and asks first before your paid work goes." Announced: "Your Rewrite from before VoxClip closed is back." when no takes are named. Whole-clip card: "Your paid whole-clip voice {and lip sync} from before VoxClip closed {is \| are} kept." / "{k} of the {n} parts of your paid whole-clip voice from before VoxClip closed {is \| are} kept." / "Your paid whole-clip voice from before VoxClip closed can't be put back.", then "Spent so far: {spent}.", with "Try Again puts it back for its word checks (≈ $x), without voicing it again.", "Try Again puts back {k} of its {n} paid parts for their word checks, voices the other part (the other {m} parts) again and lip syncs the clip again (≈ $x).", "Its paid parts can't be put back, so Try Again voices it again and lip syncs it again (≈ $x)." or "The voice it was made with isn't chosen now, so it can't be put back. Nothing was sent. Start Over pays for a new voice."; "The price to put your paid voice back changed. Nothing new was sent. Review the new price before retrying." (R2 "After a relaunch") |
| Rewrite: edit popover | transcript, under a change | "New words for change {i}", the field, the fit meter line ("about {s} s for a {g} s gap: fits" or "about {s} s for a {g} s gap: will change length"), "Return saves · Esc cancels" [Reject Change] |
| Rewrite: no speech rate | edit popover; change row | "There isn't enough timed speech to estimate this change. Your edits are saved." The fit meter and the amount are hidden |
| Rewrite: too close to the take edge | Rewrite panel, change row (no checkbox) | "Too close to the {start/end} of the take to blend in. Re-record this sentence instead." |
| Rewrite: no room tone | Rewrite panel, change row (no checkbox) | "This take has no half-second pause to copy the room sound from. Clean audio removes background sound from the whole take, so new words can blend in. Clean audio is not available in this build. Re-record this sentence instead." [Clean Audio…] replaces the last two sentences once Clean audio (M2) ships |
| Rewrite: can't place | Rewrite panel, change row (no checkbox) | "This change can't be placed in this take. Your edits are saved." |
| Rewrite: video missing | Rewrite panel | "Find the original video before rewriting speech. Your edits are saved." [Locate…] |
| Rewrite: insertion not available | Rewrite panel | Insert Words… stays hidden while Core cannot place an insertion. Development builds that open it show "Inserting words isn't available yet. Your edits are saved." |
| Rewrite: Voice Lab off | Rewrite panel, R2 link | [Turn On Voice Lab…] opens the voice-lab.md §5 one-time sheet |
| Rewrite: disclosure | Rewrite footer, T3 | "Exports show AI MODIFIED on the video and in the post." |
| Your voice: no ElevenLabs key | Rewrite panel, V0 | "Add your ElevenLabs key" / "Your voice is made and spoken by ElevenLabs, with your own key. Create a key just for VoxClip with a monthly credit limit." Field "ElevenLabs API key". [Make a restricted key] [Save Key]. Note, macOS: "Saved in the macOS Keychain and used only by VoxClip for Voice Lab. Never passed to Claude Code, Codex or any other AI app. Saving makes no request." Windows: "Saved for your Windows account and used only by VoxClip for Voice Lab. Never passed to Claude Code, Codex or any other AI app. Saving makes no request." |
| Your voice: agree | Rewrite panel, V1 | "Make your voice from this clip" / "Your new words are spoken in your own voice. You do this once." Then the voice-lab.md §2.5 provider copy (first time only) and the §6.1 notice [Terms] [Use policy]. Checkboxes "This is my own voice." · "I am 18 or older." · "I will use it only on videos of myself." Field "Your name, as you'll say it", error "Use 1 to 60 characters, with no line breaks." Unticked: "Tick all three to continue." Note "Checks your ElevenLabs plan. Free; no audio is sent." [Continue] |
| Your voice: speech found | Rewrite panel, V1 | Running: "Finding your clear speech in this video…". Found: "{t} of your clear speech found" with "{c} from clip {n}, the rest from this video. Picked on this {Mac/PC}. English only for now.", "All from clip {n}.", "From the rest of this video; clip {n} has none clear enough." or "From this video." without `preferRange` (Full take, or a selection outside every clip). Clip {n} is the clip that set `preferRange` (§6.3.7) |
| Your voice: a read-aloud instead | Rewrite panel, V1 callout | "This video has only {n} s of your clear speech, so you'll read a short passage instead." With none: "This video has no clear speech to use, so you'll read a short passage instead." Unreadable: "VoxClip can't read this video's audio, so you'll read a short passage instead." Labelled: "This video is labelled AI modified, so it can't train your voice. You'll read a short passage instead." |
| Your voice: unmet requirements | Rewrite panel, V1 | "Download the own-voice check (27 MB)" · "Runs on this {Mac/PC}. Licence CC BY 4.0." [Download], then "Downloading… {p}%" [Cancel]. "Instant voice cloning needs an ElevenLabs Starter plan or higher." or "Your ElevenLabs account has no free voice slots." [Open ElevenLabs] |
| Your voice: Windows before speaker-check parity | Rewrite panel, V1 (Informational) | "Making a voice isn't available on Windows yet: the on-device check that it's your voice isn't ready. Your free changes still work." [Apply {k} Free Changes] |
| Your voice: read the statement | Rewrite panel, V2 | "You agreed: my own voice · 18 or older · only my videos" [Change]. "Read this aloud, in one take", the statement, [Record], then "Recording {m:ss}" [Stop]. Note "Stop after the last word (5 to 30 s). Nothing leaves this {Mac/PC} until you choose Create My Voice." With VoiceOver or Narrator running: "Using a screen reader? Wear headphones so it isn't recorded." Windows announces "Recording. Read the statement aloud." before capture starts, announces nothing during the take, and shows "Microphone: {device name}" (display only, never logged) |
| Your voice: statement length | Rewrite panel, V2 (Warning) | "That was under 5 seconds. Read the whole statement, then stop." / "Recording stopped at 30 seconds. Read a little faster and record again." |
| Your voice: microphone permission | Rewrite panel, V2 (Warning) | "VoxClip needs the microphone to record your statement." [Open Privacy Settings] (Windows: [Open Microphone Settings]) |
| Voice Lab: no microphone (Windows) | Rewrite panel, V2 (Warning) | "No microphone found. Connect one and try again." |
| Voice Lab: microphone unavailable | Rewrite panel, V2 (Warning) | "The microphone isn't available. Check your input device and try again." |
| Voice Lab: microphone lost | Rewrite panel, V2 (Warning) | "The microphone stopped sending audio. This take was discarded. Check your input device and record again." |
| Voice Lab: silent microphone | Rewrite panel, V2 (Warning) | macOS: "The microphone sent only silence. Check that it isn't muted, and that System Settings → Privacy & Security → Microphone allows VoxClip." Windows: "The microphone sent only silence. Check that it isn't muted, and that Settings → Privacy & security → Microphone lets desktop apps use it." [Open Settings] |
| Voice Lab: waiting for the microphone (Windows) | Rewrite panel, V2 | "Waiting for the microphone…" after 1 s, informational, with Cancel enabled and no timeout |
| Voice Lab: leaving while recording (Windows) | dialog | "Stop creating your voice? The recording is deleted from this PC." [Stop] [Keep going]; Keep going is the default and Esc keeps going |
| Your voice: checking it's you | Rewrite panel, V3 | "Checking it's you…" / "Comparing {k} stretches of this video with your statement. On this {Mac/PC}; nothing is sent." / "{i} of {k} · about {s} s left" |
| Your voice: speaker mismatch | Rewrite panel, V3 (Warning) | "Some of this video's audio doesn't sound like the voice in your consent statement. Record a read-aloud instead." Row "Statement recorded and kept" · "You won't need to read it again." [Record a Read-Aloud]. Note "Nothing was sent. The check ran on this {Mac/PC}." |
| Your voice: read-aloud | Rewrite panel, V3, Step 3 of 4 | "Read this aloud, about 90 s", the script and the recorder (60 to 120 s). Below the 10 s floor (Warning): "Some of these recordings don't sound like the voice in your consent statement." [Record a Read-Aloud] |
| Your voice: ready to create | Rewrite panel, V4 | "Ready to create your voice" / "It's you" · "{m} of this video matches your statement." (a read-aloud: "Your read-aloud matches your statement.") / "Checks your plan, then sends your statement and {m} of your speech to ElevenLabs to create your voice. No video is sent." [Create My Voice · < $0.01] |
| Your voice: creating | Rewrite panel, V5 | "Creating your voice…" Steps "Statement recorded" · "{m:ss} · kept on this {Mac/PC}"; "It's you" · "{m} matches your statement, checked on this {Mac/PC}. {d} short stretches didn't match and were left out."; "Statement read correctly" · "Checked by ElevenLabs"; "Creating “{name} (VoxClip)” in your ElevenLabs account"; "Back to clip {n}" · "{z} phrases to voice". Note "Sending your statement and {m} of your speech to ElevenLabs with your key. No video. < $0.01" |
| Your voice: statement doesn't match | Rewrite panel, V5, then V2 | "That didn't match the statement. Read it again, clearly, in one take." After three tries in 10 minutes: "That's three tries in 10 minutes. Try again at {time}." |
| Your voice: verification required | Rewrite panel, V5 | "ElevenLabs needs to verify this voice before it can be used. Finish verification on elevenlabs.io, then come back." [Open elevenlabs.io] [Check Again] |
| Your voice: ready | announcement, V6 | "Your voice is ready." |
| Takes: not the voice owner | Rewrite panel, T1 (Error) | "This doesn't sound like the voice owner. Voice Lab is only for your own videos." Note "Checked on this {Mac/PC} against 10 s of speech near each change. Nothing was sent or charged." [Apply {k} Free Changes] |
| Takes: generating | Rewrite panel, T2 | "Making takes… phrase {i} of {z}" [Stop]. Announce "Phrase {i} fits." |
| Takes: ready | Rewrite panel, T3 | "Voice: {name} · made {date}", plus " from clip {n}". "{z} phrases in your voice" / "Listen, pick a take, then use them." Rows "Take {k} · {d} s · fits" or "Take {k} · {d} s · pauses +{x} s", "Best match", [Try Another · {amount}] or [Try Another…] (§6.3.8). [Play Clip {n} with New Voice]. "Made {t} takes · ≈ ${x} on your ElevenLabs account." [Use Takes] |
| Takes: no take passed | Rewrite panel, T3 row | "These takes didn't sound right. Edit the words or try again." [Try Again · {amount}] or [Try Again…] (§6.3.8) [Edit Words]. The row says "Left out until a take fits.", and the primary reads "Use {z−1} Takes" |
| Takes: duration not chosen | Rewrite panel, T3 footer | Selected takes stay unusable until each passage has a video duration: "Choose the video duration for phrase {n}." ("phrases {a} and {b}", "phrases {a}, {b} and {c}"), only for a duration the take allows, with that choice as the primary ([Keep Source Duration for Phrase {n}]), then the spend line; a take no duration can carry keeps its phrase's audio instead (R2 "A take that can't fit its place"); "Preparing the matched video…" while a Match video choice is prepared, or that preparation's failure copy. "Left out until a take fits." is reserved for a phrase with no passing take. No choice is preselected (ADR-R36) |
| Takes: length changed | Rewrite panel, T3 row | "Take {k} runs {s} s longer than the words it replaces. Shorten the words or try another take." For a shorter take: "Take {k} runs {s} s shorter than the words it replaces. Edit the words or try another take." |
| Takes: lip sync | Rewrite panel, T3 row (Mac, inline) | "Uploads this phrase's {n} s of video and its new audio to fal.ai (sync-3) with your key. Exports say “Lip movement generated with AI.”" [Lip Sync · ≈ ${x}]. Running "Lip syncing on fal.ai · m:ss" [Cancel]; done "✓ Lip synced · {elapsed}" [▶ Play] [Undo]; "Lip sync needs your fal.ai key." [Open Settings → Voice Lab]; "Couldn't lip sync phrase {n}: {reason} fal.ai accepted the job (estimated cost: ≈ ${x})." [Try Again · ≈ ${x}], or with a kept result "… Try Again checks the same job for free." [Try Again · free]; a free row "Gets back the lip sync already paid for this phrase's takes. Nothing new is uploaded or charged."; a late result "Phrase {n}: Lip sync finished after the takes changed. It's kept: Try Again puts it in for free. fal.ai charged for the job (estimated cost: ≈ ${x})." [Try Again · free] [Keep Original Video]; the other stopped rows in §6.3.8. Footer [Lip Sync All {n} · ≈ ${x}] [Use Takes] |
| Takes: provider error | Rewrite panel (Error) | "ElevenLabs rejected the key (401). Your edits are saved." ({provider} and {status} vary), with a key field [Save Key] [Retry] |
| Takes: unused paid takes | Rewrite job footer, inline (Mac, 2026-11-21; replaces the planned sheet) | "Close Rewrite and discard {t} paid takes (≈ ${x})?" [Keep Working] [Discard and Close] (R2 "Closing Rewrite") |
| Takes: used | toast (6 s) and announcement | "Clip {n} rewritten: {z} phrases in your voice, {x} cuts, {y} fix." [Undo]. The sidebar meta then reads "AI modified", and Export's accessible name adds ", contains AI-modified speech" |
| Voice Lab: My voices | Settings → Voice Lab | "Made {date} · consent {date} · English" · "Learned from {n} of your videos" [Learn from my videos] [Forget learned references] · "Checks speech in your projects on this Mac against your consent recording. Free; nothing is sent." · while learning "Learning from video {i} of {n}… Nothing is sent." · after "Checked {n} videos: your voice is learned from {m}." (+ " {k} didn't sound like you; nothing was kept from them.") · after Forget "Forgot what VoxClip learned from your videos. Your consent statement still checks every phrase." [Delete Voice…] [Remove from VoxClip Only]. Empty: "No voice yet. You make it from a clip the first time a rewrite needs your voice." Windows shows no learned row, Learn or Forget yet (owed; its Core can learn and forget). |
| Rewrite: a matching voice for this video | R2, the top card, once | "Make a matching voice from this video? Your takes will sound like this recording. The previous video's voice is removed. Only your clearest speech from this video is sent to ElevenLabs; no video." [Match this video · {price}] [Use {anchor}] · "Finding your clearest speech in this video… Nothing is sent yet." · "Making a matching voice from {amount} of this video in your ElevenLabs account…" · too little: "This video has only {n} of your own clear speech, so takes use {anchor}. A matching voice needs 30 s." · failed: "Couldn't make this video's voice. {reason} Takes use {anchor}." [Try Again] |
| Voice Lab: Rebuild from my videos | Settings → Voice Lab, a voice's row | [Rebuild from my videos] "Makes a new copy of your voice from your clearest speech across your videos, checked against your consent recording. Finding it is free and stays on this Mac." · while finding "Finding your clearest speech in video {i} of {n}… Nothing is sent." · found "Rebuild with {amount} from {v} videos and your consent clip" [▶ {s} s] ×3 · "Tick the three boxes to rebuild. Only this speech is sent to ElevenLabs; no video." · the three attestations · "Preparing the price… Nothing is sent." · "Sends {amount} of your speech to ElevenLabs to make a new voice, with your checkbox consent. No video is sent. Your current voice stays until you remove it." [Rebuild · {price}] · "Making your new voice in your ElevenLabs account…" · "Your rebuilt voice is ready. It keeps what VoxClip learned from {n} of your videos. Next: use it for Rewrite, then remove the old voice." [Use the new voice for Rewrite] [Remove the old voice] → inline "Deletes {name}, made {date}, from your ElevenLabs account and VoxClip. Free. Existing takes stay playable and labelled." [Keep it] [Remove old voice] · "Removed the old voice. Rewrite uses your rebuilt voice. Existing takes stay playable and labelled." Too little: "Only {n} of clean speech that's clearly yours in {v} videos, and {k} stretches were too noisy to train a voice. A rebuild needs 30 s. Transcribe a video recorded somewhere quiet, then try again." No projects: "Open or export a video first. VoxClip rebuilds your voice from your projects on this Mac." |

---

## 14. Appearance and materials

- **Light and dark** follow the system. Dark is the hero look for screenshots. The video stage stays black in both and in High Contrast, and so do caption cards (§5.4).
- **macOS Liquid Glass is chrome only:** the sidebar, toolbar, sheets, menus and popovers (system), plus one custom glass element, the transcript selection bar (§4.3). Content surfaces are opaque tokens (`bg.surface` for the transcript, `stage` for video, `timeline.*` for the strip). Never glass on glass. Custom surfaces check `accessibilityReduceTransparency` and switch to opaque fills with `line.strong` borders; system glass handles Reduce Transparency and Increase Contrast itself. Tint glass only to convey meaning (only Export, and Import Video… on Home, are prominent).
- **Windows:** Mica on the main window and the Settings window, applied once. `LayerOnMicaBaseAltFillColorDefaultBrush` behind the CommandBar. Acrylic only for transient surfaces: menus, flyouts, the selection `CommandBarFlyout` and the Find Clips flyout. Cards and panes use theme `Layer*` / `Card*` brushes. `TitleBar` for chrome, `CommandBar` for grouped commands, `NavigationView` for the sidebar, `CommunityToolkit` `Segmented` for Frame and Edited/Source, `InfoBar` for status, `ContentDialog` for Export, `TeachingTip` for first-run hints.
- **Accent: Ink**, the icon tile's ink and paper. `accent.default` (`#2C2E35` light, `#6D6F73` dark) is the fill that carries text. Light is the icon tile's ink; dark is cool graphite because macOS draws white on the `AccentColor` asset and paper cannot carry white. `accent.text` (`#1A1B1F` light, `#ECEAE4` dark) is for marks, rings, links, clip badges and the playhead. In dark, everything the app paints for state (Export, playhead, brackets, focus and Windows accent fills) is paper, and the playing word is soft paper `#D2D1CC` with ink text. Links are underlined because `accent.text` equals `text.primary`.
  - **macOS:** the `AccentColor` asset (generated from `accent.default`, compiled into the bundle by `bundle.sh`) and `NSAccentColorName` make Ink the app accent, so standard controls draw the system's white on it. The dark switch, checkbox and sidebar selection are graphite, like the system Graphite accent. Users who chose a system accent colour see theirs on standard controls, which is correct. `DesignValues.accentText` uses `accent.text` only while the accent is the asset. A bare `swift run` has no asset, so DEBUG builds tint their SwiftUI roots with `accent.default`; AppKit focus rings and text selection stay system blue there, and accent evidence for those must come from a bundled app.
    - Every VoxClip accent mark is drawn from `DesignValues.accentText` or `Color.accentColor`, which is Ink when the system accent is Multicolor. Export and the playing word use their explicit token pairs below.
    - When the user picks another accent, `accentText` and `accentSoft` are derived at runtime: mix `NSColor.controlAccentColor` toward `text.primary` until it reaches 4.5:1 on `bg.surface`. For Blue in light mode that gives `accentText` #046CDD (4.76:1) and `accentSoft` #DCE7F7 (14% over the page).
    - Export is a painted capsule: light `accent.default` with `accent.on`, dark `accent.text` with `word.playingForeground` (15.19:1), matching the Windows `AccentButton` pair. One helper chooses the fill and label for both the button and `DebugToolbarPixels`. It does not use `.glassProminent` or follow a user-chosen system accent.
  - **Windows:** `App.xaml` overrides the accent ramp in its `Light` and `Default` theme dictionaries, so Ink replaces the user's accent. `SystemAccentColor` is cool graphite `#6D6F73` in both, so text selection and `SystemControlHighlightAccentBrush` never fall back to the user's accent. Light: `SystemAccentColorDark1/2/3` `#2C2E35` / `#1A1B1F` / `#0F1013`. Dark: `SystemAccentColorLight1/2/3` `#D2D1CC` / `#ECEAE4` / `#FAF9F6`. `TextOnAccentFillColorPrimary` is `#FAF9F6` / `#141517`, never pure black. High Contrast keeps the system colours. WinUI builds `TextOnAccentFillColorPrimaryBrush` from its own colour with `StaticResource`, so framework controls may keep `#FFFFFF` on Dark1 (13.55:1) / `#000000` on Light2 (17.46:1).
    - The transcript draws its own selection with `selection.transcript` (`text.primary` on it 9.55:1 light, 5.33:1 dark). Text boxes keep the system selection, which follows the graphite `SystemAccentColor` override. Every `HyperlinkButton` and inline link is underlined.
- **Accent budget:**
  - Ink solids per screen are at most four: Export, the playing word, the switch that is on, and the selected clip's badge. Home has one: Import Video….
  - System focus fills (the focused sidebar selection on macOS) do not count.
  - Clip identity uses neutral badges on `clip.badgeBackground` and `line.strong` rules. The gallery check is neutral. Toolbar glyphs are monochrome. Only the Home sidebar glyph keeps the system's accent tint.
  - Media stand-ins spend no Ink: their chips, progress lines, word rhythm and audiogram are neutral (§5.4). Near media, the only accent marks remain the selection ring and the playhead.
- **Colour rules:** one accent, Ink; red only for cuts and recording; amber only for warnings and suggestions; no pure black except the stage; no gradients on native surfaces.
- **Margin cards** use the opaque `margin.*` roles and leave `recording.*` alone. Warm paper in light and Night ink in dark: `margin.surface` and `margin.card` are the fills, `margin.ink` the words, `margin.action` with `margin.onAction` the Keep button, `margin.aim` on `margin.aimSurface` an attached aim, `margin.decision` on `margin.decisionSurface` a decision or a held reason, `margin.removal` a removed word and `margin.meta` the secondary line. `margin.edge` is the control edge (light 3.99:1 and dark 6.02:1 on `margin.surface`). Each role keeps a word, a check or a stroke beside the colour. The change card and the preview comparison are these opaque fills; material stays on chrome. Reduce Transparency keeps this appearance. Increase Contrast keeps the same pairs, which already clear 4.5:1 for text and 3:1 for edges. Windows High Contrast maps each role to a system colour.
- **High Contrast (Windows):** the `HighContrast` theme dictionary maps every token to its `windowsHighContrast` system colour (tokens.json). Strikethrough survives High Contrast, so cut state stays visible.

---

## 15. Accessibility

- **Connected timeline items (Mac).** Each visible item has a VoiceOver element in its lane with kind, title, times and selection state. Increment and decrement move it by one word; the separate start and end controls trim one word at a time. Actions include frame nudges, trim to playhead, split, duplicate, delete and opening the item's editor. Picture items with fades can lengthen or shorten them, and a hidden item can restore its cut words. VoiceOver announces the result or the inline refusal.
- **Timeline audio (Mac).** Sound and music items offer Fade in/out longer or shorter (by 0.1 seconds), Volume up/down 1 dB, and Add volume keyframe at the playhead. VoiceOver announces the new fade or volume, the added keyframe, or why the edit couldn't be made.

- **Screen readers.** The transcript is text (NSTextView / RichTextBlock), so VoiceOver and Narrator read it by word, line and paragraph. Each word's accessible description adds its state: "um, cut", "pause 1.4 seconds", "pause 1.6 seconds, cut", "cadence, playing", "it isn't a clip yet, AI modified". macOS: custom rotors (`accessibilityCustomRotors`) for Cuts, Pauses, Suggested fillers, Clips and AI words, plus Proposed changes while a Rewrite proposal is open (§6.3.5), and custom actions on the focused word (Cut, Restore, Correct, Play from here). Every command posts an announcement ("Cut 3 words", "Restored all cuts, corrections kept") via `NSAccessibility.post(element:notification: .announcementRequested, …)` or UIA `RaiseNotificationEvent`.
- **Timeline** is a slider: "Playhead, 42 seconds of 2 minutes 15 after cuts, 12 cuts" in Edited, or "Playhead, 42 seconds of 3 minutes 10 source, 12 cuts" in Source. Times are spoken whole seconds ("42 seconds", "1 minute 05", "2 minutes 15"), never `m:ss.d`. Arrow keys step by word.
- **Caption gallery** is a single-choice picker named "Caption style"; each option is named "{name}: {description}".
- **Keyboard.** The whole loop (import → cut → captions → clips → export → share) works without a pointer. Focus and F6 / ⌃F6 order: sidebar → toolbar or `CommandBar` → scope bar (§6.3.1) → transcript → viewer → Captions or Rewrite panel → timeline. On macOS the selection bar, while it shows, comes right after the transcript (§4.3). On Windows Shift+F6 goes back, from any focused descendant. On macOS, Full Keyboard Access reaches every control with Tab. Icon-only buttons have explicit names: Back 3 seconds, Play (Pause while playing; the Space shortcut goes in the tooltip, not the name), Forward 3 seconds, Close Rewrite, Stop rewriting, Back to rewrite, Play phrase 2, Keep suggested clip 5, Dismiss suggested clip 5, Hide Viewer. The Windows splitter is focusable: ← and → resize by 16 within 300–560, and Enter collapses or expands the column. It is named "Resize viewer". The macOS divider relies on View > Show/Hide Viewer and the `AXSplitter` increment and decrement actions. System focus rings / focus visuals; custom rings are 2 `focus.ring`, offset 2.
- **Sidebar and panel focus.** Choosing a sidebar row keeps focus on the row; Enter on Windows invokes it. F6 from the pane lands on the `CommandBar`. After Keep, Dismiss or Remove, focus moves to the next row, or to Full take. Starting a Rewrite keeps focus where it was and announces it. When the proposal arrives, focus moves to the first change row. Esc from the panel returns focus to the scope's first word, and after Apply or Use, focus moves to the first changed word (§6.3). Alt+Left from the editor selects Home. A recent project's accessible name is its visible title. A missing one adds ", video not found", and the other media states add theirs (§5.4.9).
- **Rewrite names** (VoiceOver label, or Narrator `AutomationProperties.Name`; §6.3):
  - **Scope bar:** the group "Clip 1 tools"; the label "Clip 1, 43 seconds"; the field "What should change in clip 1"; the button "Rewrite clip 1"; the picker "AI: Claude Code (installed CLI), Opus 5.5, ready", where "ready" becomes "asks before each send" or "not signed in".
  - **Sidebar:** the row button "Rewrite clip 1".
  - **Panel:** the heading "Rewrite clip 1", or "Your voice, step 2 of 3, beta"; "Close Rewrite", "Stop rewriting" and "Back to rewrite"; step rows "Done: Read clip 1, 118 words" and "In progress: Waiting for Claude Code", which update as they change (macOS `.updatesFrequently`, Windows `LiveSetting="Polite"`).
  - **Change rows:** a checkbox named "Change 1 of 6, your voice: ‘to, to the’ becomes ‘your source directory in the’. Included." Custom actions on macOS, or the context menu on Windows: "Edit words", "Show in transcript", "Play original".
  - **Transcript:** each proposed change's description, "Proposed change 1 of 6: removed to, to the; inserted your, in the". The focus mark is decorative.
  - **Voice steps:** "Statement to read: …"; "Record consent statement" and "Stop recording"; "Microphone level", with the value in dB; the strip, "Speech found: 1 minute 52 seconds, 38 seconds from clip 1", or "Speech found: 1 minute 52 seconds" without `preferRange`.
  - **Takes:** "Phrase 2 of 3, is an interesting way to. Take 2 of 3 selected, 1.4 seconds, best match"; each take has its own Play and selection controls, named by phrase and take number; "Try another take for phrase 2, about 2 cents", with that phrase's own estimate in words ("less than 1 cent" below $0.01; no amount when it confirms); "Play clip 1 with new voice"; "Use takes".
- **Rewrite announcements:** "Rewriting clip 1"; "6 changes proposed. 3 need your voice."; "Applied 3 changes"; "Clip 2 kept"; "Your voice is ready."; "Phrase 1 fits."; "Clip 1 rewritten: 3 phrases in your voice, 2 cuts, 1 fix."
- **Rewrite without a pointer** (macOS): ] selects clip 1 → ⇧⌘R → ↓ through the changes, Space to exclude, Return to edit → ⌘Return **Make Your Voice** → Tab through the three boxes, Space each → ⌘Return **Continue** → Space records, Space stops → ⌘Return **Create My Voice** → ⌘Return **Get Price** → ⌘Return **Make Takes · ≈ ${x}** → ↓ through the phrases, Space plays, ← → switch takes → ⌘Return **Use Takes**. On Windows the path is the same with Ctrl+R, Ctrl+Enter and F2.
- **Colour independence.** Cut = strike + dimming; timeline cuts = hatching; clips = brackets and numbers; fillers = dotted underline + tooltip. No state depends on red versus green. The selected clip is shown by an accent badge plus the row selection, and the selected Frame by a semibold label; suggestions by dashes and the Suggested header; AI words by the AI chip and a dashed underline; exported state by a glyph and a word. A proposed change's kind is a glyph plus a word, its inclusion a checkmark, and the focused change a shape, not only a tint (§6.3.5).
- **Contrast** (WCAG 2.x, Ink palette): every text pair is at least 4.5:1 and every UI boundary at least 3:1, in light and dark, on macOS and Windows, including on-accent text. `npm --prefix tools/design test` enforces this through `tools/design/contrast.mjs`, which prints the measured table and fails on any colour token that is neither checked nor exempted; see §16 for the values. Cut words stay at least 4.5:1 because they are still content, and pause-token text uses `text.muted`, struck through in `cut.stroke` when cut. Margin text is measured on `margin.surface` and `margin.card`, and `margin.edge` on those fills, in the default appearance and under Increase Contrast. Re-check when a surface token changes.
- **Motion.** Under Reduce Motion (macOS `accessibilityDisplayShouldReduceMotion`, Windows `UISettings.AnimationsEnabled`): sidebar selection jump-scrolls the transcript; the timeline zoom switches without animating; the selection bar and the Rewrite panel appear without slide or scale (a crossfade of 150 ms or less); indeterminate progress becomes the static text "Working…", and the scope bar's progress line is static; gallery tiles are static; the strike draw-in, the playing-word slide and the M2 countdown scaling are off. Media stand-ins drop their sheen, crossfade, moving dots and stage ring, and the word rhythm and audiogram page instead of scrolling (§5.4.9).
- **Reduced transparency.** Under Reduce Transparency or Increase Contrast (Windows: Transparency effects off or a contrast theme), the sidebar's custom parts and the selection bar become opaque `bg.elevated` with a 1 px `line.strong` edge. Media chips switch to their opaque tokens (§5.4.8).
- **Targets.** macOS controls are at least 24 pt in the sidebar, the selection bar and the scope bar, and 22 pt elsewhere; words get 2 pt vertical hit slop. Windows targets are at least 32×32 epx. The timeline track's whole 30 high band is the scrub target. Trim handles have 24 wide hit regions.
- **Text size.** Transcript zoom 13–28. Windows honours the system text-size setting through the Fluent type ramp.
- **Captions as accessibility.** `.srt` sidecar export; default styles are readable on any frame (the bold styles have a stroke).
- **Localization.** Strings in String Catalogs (`.xcstrings`) and `.resw`. Layouts tolerate 30% text growth and right-to-left languages. M1 ships English UI; Estonian UI may follow.

---

## 16. Design tokens

`shared/design/tokens.json` (format `voxclip-tokens/1`) is the only source of colours, type, spacing, radii, strokes, motion and fixed sizes. `tools/design` generates:

- `apps/macos/Sources/VoxClip/Design/Tokens.swift`: `extension Color { static let vcTextPrimary = Color(nsColor: NSColor(name: "vcTextPrimary") { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light }) }`, plus `CGFloat` constants and `Font` helpers. A colour with an `increaseContrast` extension also matches the `accessibilityHighContrast` appearances and draws that value under Increase Contrast (`DesignValues.nsColor` reads tokens.json the same way). Typography helpers use the system font (`SF Mono` means its monospaced design); `fontFiles` adds file-URL loaders for the bundled DM Sans and Geist Mono, which only rendered video uses. `system:` values map to the named `NSColor`.
- `apps/windows/src/VoxClip.WinUI/Themes/Tokens.xaml`: a `ResourceDictionary` with `ThemeDictionaries` keyed `Default` (dark), `Light` and `HighContrast` (from `windowsHighContrast`), `SolidColorBrush` per colour token named `Vc<Group><Name>Brush`, `x:Double` and `Thickness`/`CornerRadius` resources for dimensions. A dimension's `$value` is the macOS value; its `windows` extension replaces it here, for example the transcript gutter (80 on macOS, 76 on Windows).
- `apps/macos/Resources/Assets.xcassets/AccentColor.colorset`: `accent.default` (marked `macosAsset`), light for Any and dark for Dark, compiled by `bundle.sh`. The generator owns the catalog: `check` fails on any file there it does not produce.

Naming: token path `color.text.primary` → Swift `vcTextPrimary`, XAML `VcTextPrimaryBrush`. Generated files carry `GENERATED from shared/design/tokens.json - do not edit`. CI regenerates and fails on drift.

Contrast is a test, not a note: `npm --prefix tools/design test` computes WCAG 2.x contrast for every text-on-surface pair the apps draw (4.5:1), every text or glyph on the accent (4.5:1, including the macOS system white and the Windows `App.xaml` ramp, whose ten values are pinned) and every UI boundary and mark (3:1), in light and dark. It fails when a colour token is neither checked nor exempt with a reason, and when the text hierarchy stops falling from `text.primary` through `text.secondary` to `text.muted` and `text.tertiary` on any surface. System glass the apps never paint is approximated from the ADR-R29 mockups (`glass.sidebar` in `contrast.mjs`). A pair may name a token at an opacity (`ai.tint@0.16`). `npm --prefix tools/design run contrast` prints the table. Lowest pairs: text 4.51:1 (dark `text.secondary` on `clip.badgeBackground` over the sidebar glass), on-accent 4.65:1 (light `tint.on` on `tint.pressed`), boundaries 3.01:1 (light `tint.default` on `timeline.lane`); on Windows, on-accent 5.03:1 (white on `SystemAccentColor` `#6D6F73`).

Below a minimum on purpose (v2, impl-plan item 6). `gutter.text` (gutter timecodes in the open clip) is a recorded exception at 3:1 (dark 3.03:1 on `editor.band`), because the time repeats what VoiceOver reads from the paragraph. `line.edge` (v2 line2: input outlines, the timeline's top edge; dark 1.38:1 on `bg.surface`), `text.disabled` (t4: disabled labels, keyboard hints, leading zero groups), `gutter.textOut` and `fold.dot` are decorative or repeated and are not measured in the default appearance (`belowMinimum` in `contrast.mjs`, each with its reason). Each of these five carries an `increaseContrast` value, and under macOS Increase Contrast every one meets the full minimum of its kind: text 4.5:1, marks and boundaries 3:1. Windows uses its High Contrast theme instead. `line.strong` is never one of them: it is the 3:1 boundary in every appearance (dark 3.31:1 on `bg.surface`), because Reduce Transparency alone keeps the default appearance and the opaque edges it asks for are `line.strong`.

The palette is the Document direction from the October 2026 design study: paper and ink neutrals and one accent, Ink, the icon tile's ink. Each colour token's `source` extension names the study token its value comes from (for example `bg.elevated` is the study's raised), or the ADR-R29 mockup token. `line.subtle` was removed because the study has two separators. `text.disabled`, `record.*`, `overlay.scrim` and `overlay.transportOpaque` keep values the study does not define. `stage` stays `#000000` rather than the study's `#0B0B0C`, because letterboxed video wants true black (§14). It is also the caption card's backdrop (§5.4.3). Three values step away from their sources so every pair passes: `text.muted` sits between `text.secondary` and `text.tertiary` (the study's pause label was brighter than `text.secondary`), `word.cut` is one step past the study's cutText so cut words pass on `pause.background`, and the dark `clip.badgeBackground` is 9% rather than the ADR-R29 delta's 13% so badge numerals pass on the sidebar glass.

The v2 editor (October 2026, "a modern code editor, for video") re-values the dark neutrals and text to its palette and adds its own tokens; light values of the new tokens are provisional until the v2 light round. `bg.window` and `bg.sunken` are v2 chrome, `bg.surface` the editor, `bg.input` raised, `line.default` its hairline, the new `line.edge` its line2 (input outlines and the timeline's top edge) and `text.primary`, `.secondary`, `.tertiary` and `.disabled` its t1 to t4. Three greys are lifted to 4.5:1 where they are drawn: `text.tertiary` `#82858B` (v2 t3 `#717479`; 4.80:1 on chrome and 4.56:1 on the editor), `word.outside` `#878A90` (v2 out `#76797F`) and `word.gone` `#878A90` (v2 gone `#64676D`), both 4.54:1 on `editor.band`. The orange is `tint.*`, VoxClip's own tint: it marks the selection, the caret, the playhead and the one primary button per panel, always as an explicit tint. `accent.*` stays Ink, so the macOS `AccentColor` asset, the Windows accent ramp and every system control (switches, checkboxes, list selection, focus rings, default buttons) stay neutral. Exactly three hues carry meaning: `tint` (orange), `ai.tint` (blue, words spoken by your AI voice) and `change.add` (green, a proposed change not yet kept). No red.

ADR-R29 adds `clip.badgeBackground`, `timeline.keptBackground`, `timeline.scopeDim` and `selection.transcript`, and retunes `timeline.waveform`. `timeline.clipBracket` marks the selected clip only; unselected brackets use `line.strong`. `timeline.clipBand`, `size.inspector`, `size.welcomeWindow`, `size.transportPillHeight`, `size.footerStatusHeightWindows` and `size.breakpointThreeColumn` are deprecated and removed with the old layout. The generator already leaves them out of `Tokens.swift`; tokens.json and `Tokens.xaml` still carry them.

The media stand-ins (§5.4) add `chip.mediaBackground`, `chip.mediaStroke`, `chip.mediaBackgroundOpaque`, `chip.mediaForeground` and `chip.warningGlyph` (§5.4.8). They have one value in both themes because they sit on media. They join tokens.json, with their pairs in `tools/design/contrast.mjs`, when the first chip is built.

Margin (§14) adds `margin.surface`, `margin.card`, `margin.ink`, `margin.action`, `margin.onAction`, `margin.aim`, `margin.aimSurface`, `margin.decision`, `margin.decisionSurface`, `margin.removal`, `margin.meta` and `margin.edge`. They are the System plate's Warm paper and Night ink, scoped to the change card, the preview comparison and the composer's aim. They do not replace `recording.*`, `cut.*` or `tint.*`. Ink on the surface is 14.75:1 light and 14.72:1 dark; secondary text 6.48:1 and 8.94:1; teal aim on its wash 6.63:1 and 7.68:1; amber decision on its wash 6.93:1 and 8.58:1; coral removal on the surface 6.26:1 and 8.33:1; the control edge 3.99:1 and 6.02:1. The same pairs are measured under Increase Contrast. Windows High Contrast uses system colours for every one of them.

Summary (full values in tokens.json):

| Token | Dark | Light | Use |
|---|---|---|---|
| `bg.window` / `bg.surface` / `bg.sunken` | `#17181A` / `#1C1D20` / `#17181A` | `#F0EFEA` / `#FAF9F6` / `#F0EFEA` | v2 chrome, the editor (transcript page), dock and timeline bed |
| `bg.elevated` / `bg.muted` / `bg.input` / `bg.selectedRow` | `#25262A` / `#2A2B2F` / `#212225` / `#2B2C30` | `#FEFDFB` / `#ECEAE4` / `#FEFDFB` / `#E3E1DB` | tiles and cards, hover rows, custom inputs, custom-drawn selected rows |
| `line.default` / `.strong` / `.edge` | `#28292D` / `#6C6E75` / `#34353A` (Increase Contrast `#6C6E75`) | `#E3E1DB` / `#85878E` / `#85878E` | hairlines; 3:1 boundaries and unselected clip rules; input outlines and the timeline top edge (v2 line2) |
| `text.primary` / `.secondary` / `.muted` / `.tertiary` / `.disabled` | `#ECECEA` / `#A4A6AB` / `#9C9EA4` / `#82858B` / `#4E5056` | `#1A1B1F` / `#575A61` / `#5E6168` / `#66696F` / `#9396A4` | text, in falling contrast (v2 t1–t4) |
| `tint.default` / `.pressed` / `.on` / `.text` | `#F26B3A` / `#DC5F33` / `#1A0F0A` / `#F26B3A` | `#D35D32` / `#CF5B31` / `#1A0F0A` / `#B5502B` | VoxClip's orange: playhead, primary button and its label, caret |
| `tint.selection` / `.wash` | `#F26B3A29` (16%) / `#F26B3A12` (7%) | `#D35D3229` / `#D35D3212` | transcript selection, timeline selection wash |
| `editor.band` | `#222327` | `#F3F2EE` | band behind the open clip's lines |
| `word.text` / `.outside` / `.gone` | `#DCDCD9` / `#878A90` / `#878A90` | `#26272B` / `#66696F` / `#66686F` | transcript body in the clip, outside it, removed words under Show cuts |
| `gutter.text` / `.textOut` | `#6A6D73` / `#55585E` (Increase Contrast `#878A90`) | `#7E8187` / `#A3A5AA` | gutter timecodes in and outside the clip |
| `fold.dot` | `#5B5E64` (Increase Contrast `#707379`) | `#A7A9AE` | fold dot for a run of cuts |
| `clip.label` | `#C9CAC6` | `#3A3C41` | clip range bar, In/Out brackets, overview blocks |
| `ai.tint` / `ai.wave` | `#6AA6FF` / `#8FB3E8D9` | `#2F6FD6` / `#2A5DB0D9` | AI-voiced words and glyphs, AI patch waveform |
| `change.add` | `#4FC28B` | `#1E8A57` | a proposed change not yet kept |
| `timeline.lane` / `.rulerOut` / `.piece` / `.seam` | `#111214` / `#131416` / `#2E3035` / `#0B0C0D` | `#E4E2DC` / `#E9E7E1` / `#C9C7C0` / `#FAF9F6` | v2 track lanes, ruler outside In/Out, piece outlines, cut seams |
| `accent.default` / `.pressed` | `#6D6F73` / `#5C5E62` | `#2C2E35` / `#1A1B1F` | Ink fill that carries text (graphite in dark for the macOS asset), its pressed state |
| `accent.text` / `.on` / `.soft` | `#ECEAE4` / `#FAF9F6` / `#343537` | `#1A1B1F` / `#FAF9F6` / `#DFDEDC` | underlined links, marks, playhead; text on the fill; selection tint |
| `selection.transcript` | `#5F6061` | `#C0C1C3` | transcript selection (macOS-derived, both platforms) |
| `word.playingBackground` / `Foreground` | `#D2D1CC` / `#141517` | `#2C2E35` / `#FAF9F6` | playing word |
| `word.cut` / `.filler` / `.lowConfidence` / `.correctionDot` | `#93959C` / `#E0AE55` / `#7C7E85` / `#8F9198` | `#66686F` / `#9A5B00` / `#7E8087` / `#66696F` | cut text, suggested fillers, word marks |
| `cut.stroke` / `cut.fill` / `cut.pauseFill` | `#EE7F6E` / `#EE7F6E` / `#84878E` | `#C2402F` / `#C2402F` / `#6F7278` | strike, timeline hatches |
| `pause.background` | `#2A2B2F` | `#ECEAE4` | pause tokens (`text.muted` on it) |
| `clip.badgeBackground` | `#ECEAE417` (paper 9%) | `#1A1B1F17` (ink 9%) | neutral clip badges on the sidebar glass, page and sunken |
| `status.warning` / `.warningBackground` | `#E3B25C` / `#2D2616` | `#8A5200` / `#FAF0DC` | warnings |
| `status.dangerForeground` / `.dangerBackground` | `#F2A196` / `#33201D` | `#B3261E` / `#FBECE9` | errors |
| `status.success` / `.successBackground` / `.infoBackground` | `#7CCB93` / `#1B2A20` / `#232428` | `#1E6E3A` / `#E7F2E9` / `#F0EFEA` | success and info callouts |
| `timeline.track` / `.kept` / `.playhead` | `#26272B` / `#7A7D85` / `#ECEAE4` | `#E4E2DC` / `#74777E` / `#1A1B1F` | strip |
| `timeline.keptBackground` / `.waveform` / `.scopeDim` | `#ECEAE417` / `#ECEAE494` / `#1415179E` | `#1A1B1F12` / `#1A1B1F85` / `#F0EFEAA8` | kept-speech bed, waveform bars, dim outside the selected clip |
| `overlay.foreground` | `#F5F4F0` | `#F5F4F0` | text over video |
| `stage` | `#000000` | `#000000` | video surround and caption-card backdrop |

Typography uses the system font: the transcript at 19/32 (SF Pro; Segoe UI Variable Text on Windows; zoom 13–28 with the line height at 32/19) and SF Mono / Cascadia Mono for timecodes, status labels and pause tokens. DM Sans and Geist Mono appear only in rendered video. Spacing is a 4-point grid with pane padding 16 on both platforms, a transcript gutter of 80 / 76 and a paragraph gap of 14 / 20 (macOS / Windows); §16.1 gives the semantic scale. Radii are 4 for badges, chips and the playing word, the aliases `control` 6, `pane` 10 and `sheet` 14, and 8, 12, 16 and capsule. Motion is 120 / 150 / 240 ms, ease-out `cubic-bezier(.23,1,.32,1)`, spring 0.32 / 0.82, instant under Reduce Motion. Fixed sizes include the sidebar (220–320, ideal 252; Windows 264), the right column (300–560, ideal 360 / 388), the timeline (72, with a 30 track), the selection bar (36 / 40), the largest 9:16 stage (180 × 320) and caption tiles at 0.45 of their width high.

### 16.1 Spacing

One scale on the 4 pt grid: 4, 8, 12, 16, 20, 24 and 32 (`spacing.2` to `spacing.8`; 2 and 48 exist for hairline offsets and empty states). Views name the semantic tokens below rather than a number. Swift reads them as `VCTokens.spacing<Name>` and XAML as `{StaticResource VcSpacing<Name>}` (`…Thickness` for a uniform padding), with the same names on both platforms.

| Token | Value | Use |
|---|---|---|
| `labelGap` | 6 | a label, hint or status line to the control it describes; a field's helper line under it; an icon beside its text |
| `rowGap` | 8 | stacked rows and controls inside one group: a card's lines, a note above its buttons, buttons in a row |
| `groupGap` | 12 | groups inside a panel or card: a phrase card's take list, its Video block and its Lip sync block; panel cards |
| `sectionGap` | 20 | sections of a panel or form, and above a section header |
| `cardPadding` | 12 | inside cards and callouts (phrase cards, notices, the work log, the inline send confirm) |
| `fieldPaddingX` / `fieldPaddingY` | 10 / 8 | a custom text field's inner padding; a one-line field keeps the 28 pt large control height and pads only across |
| `dividerMargin` | 8 | at least this much on each side of a hairline divider |
| `rowPaddingY` | 6 | a list row's vertical padding, at least (chooser rows, work-log steps) |
| `chipGap` | 6 | between chips in a row and between wrapped chip rows (next-step chips, expression tags) |
| `footerPaddingY` | 12 | a pinned panel footer; it keeps the 16 pt pane padding across |

Rules:

- Forms, cards and panels get air: nothing that reads as its own line sits closer than `labelGap` to its neighbour, and two groups are never closer than `groupGap`. A section header has `sectionGap` above it and `rowGap` below.
- Tools stay dense. The transcript (19/32 lines, 14 / 20 paragraph gap), the timeline lanes and headers, the Captions gallery and property rows (notes.md §4, f1) keep their measured values. Where a dense header narrows, a label gives way rather than touch its neighbour: the timeline's 64 pt header keeps the take's length and drops the word "Take".
- Custom fields use `vcFieldChrome()` (macOS, `Design/FieldChrome.swift`): `bg.input`, the `line.edge` outline, `radius.control`. System controls (`NSSearchField`, grouped `Form` rows, segmented pickers) keep their native padding and the HIG control sizes.
- Spacing changes are reviewed as pictures: `-layoutAudit <dir> -spacingCaptures` (DEBUG, `DebugSpacing.swift`) draws Home, the editor at 1280 × 800 and 960 × 600, the Explorer at 224 and 220, the timeline, Captions and nine Rewrite states at 404 and 300 and each Settings pane offscreen, without reading the screen. The right-column layout audit (`MacUIIntegrationTests.rightColumnLayout`) must still pass at 300 wide and at the 960 × 600 minimum.


---

## 17. Control mapping

| Concept | macOS (SwiftUI / AppKit, macOS 26) | Windows (WinUI 3) |
|---|---|---|
| Window | one app-owned `NSWindow` hosting `NavigationSplitView`; `NSDocument` per project attached to its controller | `MicaBackdrop` + `TitleBar` (pane toggle, Settings) + `NavigationView` |
| Sidebar | `List(selection:)`, `.listStyle(.sidebar)`, `Section`; footer actions as borderless `Button`s; `backgroundProminence` for focused rows | `NavigationViewItem`, `NavigationViewItemHeader`, `NavigationViewItemSeparator`, custom item content; actions with `SelectsOnInvoked="False"` |
| Title and summary | `.navigationTitle`, `.navigationSubtitle` | heading `TextBlock`s in the command row |
| Commands | `ToolbarItemGroup`, `ToolbarSpacer(.fixed)`, `visibilityPriority` (macOS 26.1+) | `CommandBar` (`DefaultLabelPosition="Right"`, dynamic overflow) |
| Primary action | painted capsule: light `accent.default` + `accent.on`; dark `accent.text` + `word.playingForeground` | `AccentButtonStyle` |
| Transcript | `NSTextView` (TextKit 2) in `NSViewRepresentable`; `NSTextLayoutFragment` decorations | `ItemsRepeater` of paragraph `RichTextBlock`s; Composition overlay; `InlineUIContainer` badges |
| Selection bar | custom overlay with `.glassEffect(.regular, in: .rect(cornerRadius: 10))` | restyled `CommandBarFlyout` |
| Columns | `NSSplitViewController` via `NSViewControllerRepresentable` (right item collapsible) | `Grid` + a focusable splitter (`CommunityToolkit.WinUI.Controls.Sizers` `GridSplitter`) |
| Viewer | `AVPlayerLayer` in an `NSView` + composition | `Image` + `WriteableBitmap` from the FFmpeg engine |
| Frame, Edited/Source | `Picker(.segmented)` | `CommunityToolkit.WinUI.Controls.Segmented` |
| Captions switch | `Toggle(.switch)` | `ToggleSwitch` |
| Fine Tune | `DisclosureGroup` | `Expander` |
| Gallery | `LazyVGrid` with a `Picker` accessibility representation | `GridView` over a grouped `CollectionViewSource` |
| Timeline | `Canvas` + `Slider` accessibility representation | `Canvas` shapes or Composition visuals with a `RangeValue` peer |
| Find Clips | Inline Stage form | Inline right-column job |
| Notes mode | Raw Stage, a single read-only timeline with note dots, and timestamped notes in the Chat column | Same; clip edits and editing shortcuts stay off until Back or Esc. View → Show timeline stays visible and disabled: “Notes mode shows the recording's own timeline”. |
| Rewrite scope bar field | `TextField` with `textInputSuggestions` | `AutoSuggestBox` |
| AI picker | `Menu` | `DropDownButton` with a `MenuFlyout` of `RadioMenuFlyoutItem`s |
| Rewrite change list | rows with `Toggle(.checkbox)` | `ListView` with `CheckBox` templates |
| Rewrite takes per phrase | `Picker(.segmented)` | `Segmented` (CommunityToolkit) |
| Status / errors | inline callout row | `InfoBar` |
| Home | `.dropDestination(for: URL.self)`, `.searchable(placement: .toolbar)`, `LazyVGrid(.adaptive)` | `AllowDrop`, `AutoSuggestBox`, `GridView` |
| Export | right-panel `ExportJobView` | inline `InlineEditorJob` in `RightColumn`; the existing `ExportDialog` type name is a shell-call compatibility name, not a dialog |
| Settings | `Settings`-style window with `TabView`, `.formStyle(.grouped)` | Settings window + `NavigationView` + `SettingsCard` / `SettingsExpander` |
| Key field / storage | `SecureField` / Keychain | `PasswordBox` / DPAPI |
| Shortcuts | `.keyboardShortcut`, menus, `onKeyPress` | `KeyboardAccelerator` |
| Progress | `ProgressView` (fixed width) | fixed-width `ProgressBar` / `ProgressRing` |

Back and Esc restore the layout from before Notes, including the selected Transcript or Viewer tab in Two-Pane Focus. On Mac, opening Notes pauses the edit without changing its playback speed or range stop.

On Windows, pressing the Notes microphone requests access if needed. If access is still off, the composer shows **Open Microphone Settings** inline. The microphone announces **Record a spoken note** or **Stop recording the note**, matching its current action. Each timeline note dot has a named seek action in the keyboard tab order. A long recording name ends in an ellipsis so **Back to your edit** and its Esc hint stay visible at the minimum Notes pane width.

Custom drawing is budgeted and pixel-tested on both platforms: the transcript decorations, the timeline, the trim handles and the selection bar.

---

## 18. Design skills

Searched on 2026-10-25 with `npx --yes skills find "<query>"` (queries: swiftui macos, liquid glass, winui, fluent design windows, macos app design, windows app sdk, apple human interface guidelines, appkit textkit, video editor ui) and read with `npx --yes skills use <pkg>@<skill>` (nothing installed by `use`). Licences were checked on GitHub before vendoring.

### 18.1 Installed project-locally (vendored in this repo)

Installed from the repo root with `npx --yes skills add <repo> --skill <name> -y` (no `-g`). Files live in `.agents/skills/<name>/` (the canonical copy, read by Codex, Cursor, Gemini CLI, OpenCode and other agents) with symlinks in `.claude/skills/<name>` for Claude Code. `skills-lock.json` at the repo root records source, path and content hash; restore with `npx skills experimental_install`, update with `npx skills update -p`. Licence texts and copyright lines are in `.agents/THIRD_PARTY_NOTICES.md`.

| Skill | Source (path in repo) | Upstream commit | Licence | Use it for |
|---|---|---|---|---|
| `swiftui-expert-skill` | `avdlee/swiftui-agent-skill` (`skills/swiftui-expert-skill`) | `204dba7c6725` | MIT | SwiftUI on macOS 26/27: scenes, Settings, `.inspector`, toolbars (`ToolbarSpacer`, `visibilityPriority`, overflow), Liquid Glass rules, document apps, AppKit interop, performance and Instruments traces |
| `macos-design-guidelines` | `ehmo/platform-design-skills` (`skills/macos`) | `dc2be825d8b4` | MIT | HIG rules as checkable items: full menu bar, shortcuts, resizable windows, dark mode, Reduce Transparency, accessibility, anti-patterns |
| `winui-app` | `openai/skills` (`skills/.curated/winui-app`) | `49f948faa925` | Apache-2.0 (LICENSE.txt in the skill folder) | WinUI 3 app structure, Mica / Acrylic, `TitleBar`, `CommandBar`, theming incl. High Contrast, accessibility, launch verification |
| `winui-design` | `microsoft/winappcli` (`plugins/winui/agent-plugin/skills/winui-design`, needs `--full-depth`) | `6564e7adba6d` | MIT | Official Microsoft WinUI 3 XAML guidance: control choice, app-shape anchors (media/canvas app: no `NavigationView`), window sizing, `x:Bind` pitfalls, brushes and theme checks. Uses WinApp CLI 0.7+ (`winapp find-ui`, `winapp find-api`) when available |

### 18.2 Evaluated, not vendored

| Skill | Why not vendored | Install locally if wanted (do not commit) |
|---|---|---|
| `petekp/agent-skills@macos-app-design` | No licence file and the repository is archived, so it cannot be redistributed in a public MIT repo. Useful for planning reviews (command map, undo model, Liquid Glass do/don't) | `npx skills add petekp/agent-skills --skill macos-app-design -g` |
| `dimillian/skills@swiftui-liquid-glass` | MIT, but overlaps `swiftui-expert-skill` | `npx skills add dimillian/skills --skill swiftui-liquid-glass` |
| `microsoft/winappcli@winui-code-review` | MIT, review-time only; add when WinUI code exists | `npx skills add microsoft/winappcli --skill winui-code-review --full-depth` |
| `dpearson2699/swift-ios-skills@ios-accessibility` | Licence "Other" (not verified as redistributable); iOS-centred | `npx skills add dpearson2699/swift-ios-skills --skill ios-accessibility -g` |
| `getopenscreen/openscreen@openscreen-design`, `kunchenguid/rough-cut-axi@rough-cut-design` | Brand-specific references; their rules (choice rows, named levels, free rows not cards, manuscript prose) are already folded into this spec | `npx skills use getopenscreen/openscreen@openscreen-design` (read only) |
| `affaan-m/ecc@liquid-glass-design`, `yetone/native-feel-skill`, local `frontend-design`, `design-taste-frontend`, `web-design-guidelines`, `mobile-ios-design` | iOS/web focus, or they push against system chrome and "not a fancy interface" | — |

Agents working on UI should load `swiftui-expert-skill` + `macos-design-guidelines` for macOS work and `winui-design` + `winui-app` for Windows work, and treat this spec as overriding any skill advice that conflicts with it (for example, skills that put the editor in a hero surface without a navigation pane: ADR-R29 chose a `NavigationView` shell so clips stay visible).

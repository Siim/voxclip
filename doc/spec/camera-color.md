# Camera color and LUTs

## Camera Log

The recording row says **D-Log M → Rec.709** when the saved D-Log M default is active, and **LUT → Rec.709** when a LUT is assigned directly, even if it is the same file.

Recognize explicit Apple Log (including `com.apple.rec2020.apple-log`) and D-Log M tags. A maker profile naming Apple Log can identify it when the primaries are Rec.2020 or unspecified. Don't infer a profile from Rec.2020, a generic Log tag, DJI as the maker, or Rec.709 tags. Apple Log 2 is a separate, unsupported profile.

When FFmpeg does not expose a recognized tag, Windows reads the selected video track's QuickTime sample entry for Apple's native `logs` atom. Mac reads the same tag through Core Media.

Mac compositions with an active Log conversion accept 10-bit source buffers, whether the conversion was detected or chosen in **Shot in Log?**, including D-Log M with a saved default LUT. They normalize those samples before the existing 8-bit output. Compositions without an active conversion keep the original source formats. Windows currently normalizes decoded 8-bit BGRA.

For decoded 8-bit RGB on Windows, the inverse transfer and weighted matrix contributions are precomputed. The vector sum and shoulder feed a display lookup with extra resolution near black; the byte result stays within one output code of the reference curve.

For Apple Log, invert the piecewise transfer function in Apple's *Apple Log Profile White Paper*: `sqrt(max(0,P)/47.28711236) − 0.05641088` below `P = 0.2085553187`, otherwise `2^((P − 0.69336945)/0.08550479) − 0.00964052`. Convert the resulting linear Rec.2020 RGB to linear Rec.709. Above a peak channel of 0.75, scale all three channels together to a new peak of `1 − 0.25/(1 + 4(peak − 0.75))`. Clamp negative channels to zero and encode for a gamma 2.4 display. The shoulder is VoxClip's, not Apple's. The Core vectors in `shared/fixtures/looks/camera-log-cases.json` cover detection, the curve knee, a color patch and a neutral highlight.

On macOS, the format description, explicit container metadata, or a decoded frame's Log attachment identifies a profile. The shared `FrameCompositor` normalizes the source picture before framing and Looks in both preview and export. A caption-only preview refresh retains the recording profiles.

On Windows, the decoder forwards a recognized camera profile from the stream and container metadata. The shared `FrameComposer` normalizes a copy before resizing; it doesn't overwrite a decoded frame that preview or export could reuse.

On both platforms, each side of a transition uses its own recording's Log conversion before blending. The clip's Look and Amount apply to the blended frame, not separately to its sides.

The recording row's **Shot in Log?** control defaults to **Auto**. Untagged footage stays as filmed unless the creator chooses **Apple Log**, **D-Log M**, or **Use a LUT…**. **None** suppresses even a detected profile. Each project override is saved by recording content key in `extensions.recordingLog` and is one undo step. The row shows the active conversion or explains that D-Log M still needs a LUT.

VoxClip has no built-in D-Log M curve. Drop a creator-supplied conversion `.cube` onto the inline import target; it applies at full strength before the clip's Look and Amount. **Use for every D-Log M recording** stores that LUT's content ID in the creator's library as the D-Log M default. The default does not classify unidentified footage as D-Log M: choose that profile for an untagged take.

## Cube lookup tables

Read one line at a time without building a list of lines or tokens. Refuse an extra field or a row past the declared table size on its offending line.

Interpolate the declared output samples, including values below zero or above one, before the Look's normal display clamp and Amount mix.

When a render uses a saved D-Log M default and an imported Look, both tables come from the render's creator library. The shared `camera-lut-renders.json` vector checks preview and export with the Look at 50%.

Read plain-text `.cube` files with one `LUT_1D_SIZE` or `LUT_3D_SIZE` between 2 and 65, an optional quoted `TITLE`, and optional RGB `DOMAIN_MIN` and `DOMAIN_MAX` headers (default 0 and 1). Each channel's maximum must be greater than its minimum. Ignore blank lines and `#` comments outside a title. Require exactly the declared number of finite RGB rows; a refusal includes the first offending source line (or the next line at end of file).

A 1D table interpolates each channel independently. A 3D table stores red fastest and blue slowest and interpolates trilinearly. Clamp input coordinates to the table's domain when sampling. Amount runs from identity (0%) to the table output (100%), so a partially applied table blends with the *unclamped* input. The Swift and C# Cores replay the same synthetic samples in `shared/fixtures/looks/cube-cases.json`.

The creator's library keeps the validated original bytes under `<data dir>/luts/`, at most 32 MiB per file. The reference fits the existing grade preset field: `lut` followed by the first 37 lowercase hexadecimal digits of SHA-256. A library lookup checks that the bytes still match the reference. The label (the table's title, or the file name without its extension) stays in the library, not in the project. Moving or removing the original does not affect the saved reference. A full-strength imported Look is not an empty grade, even with no other adjustments.

In Picture, drop a `.cube` file onto the import row. A valid file adds a tile under Imported; dropping a file does not change the clip. Refusals stay inline. Selecting the tile is one undo step; changing Amount is another. The LUT occupies the base Look stage, after the Fix and before adjustments. Amount blends the result over the Fix, and the same grading path draws thumbnails, the viewer and exports.

# Background-music project wire fixtures

Synthetic metadata only: no audio, no downloaded music, no provider replies. `music-project.voxclip` is the context-demo
v4 fixture without its demo and motion fields, plus a CC BY library track under `clip-main` and a generated track under the
full video. `music-wire-cases.json` (`voxclip-music-wire-cases/1`) applies JSON-pointer replacements and removals to it.

Regenerate with `python3 tools/fixtures/music/generate_music.py` (check_drift.py runs it and the schema generator
`tools/schemas/generate_music_schema.py`). Do not hand-edit. Swift `MusicProjectWireTests` and C# `MusicProjectWireTests`
replay every case; `python3 tools/schemas/test_music_schema.py` checks the schema half. `schemaValid: true` on an invalid
case marks a rule only the Cores check: the asset folder is the project id, the clip exists, one track per clip, unique ids
and an offset inside the track. The rules are in doc/spec/music.md section 2.

`music-mix-cases.json` (`voxclip-music-mix-cases/1`) holds the music bed's levels and timing (doc/spec/music.md section 4):
10 ms levels, speech activity, ducking and its interpolation, bed gain, fades, trims and crossfaded loops, and two whole
beds. `python3 tools/fixtures/music/generate_music_mix.py` writes it from a port of Mac Core `MusicMix.swift` (check_drift.py
runs it). Floats are rounded to 9 decimals. C# `MusicMixVectorTests` (Core) and `MusicBedTests` (Media) replay every case,
as do Swift `MusicMixVectorTests` (Core) and `MusicBedVectorTests` (Media, the beds through the renderer's `MusicBedPlan`).
The `timeline` vector adds rendered placement at speed, slipped and looped pieces, overlap weights, envelope and fade factors, and custom duck depth.

## Music facts vectors

`music-facts/` holds what a second implementation of the music facts (doc/spec/music.md section 9) is checked against:
`stage-a.json` (two short synthetic signals, mono 44.1 kHz and stereo 48 kHz, and the 10 ms frames they give, split across
a buffer boundary), `stage-b.json` (frames to facts for the drop track and two constant runs, with the summary text) and
`sounds.json` (each of the six built-in sounds at one setting, sampled, and one bed). Synthetic signals only, nothing
recorded. Write them with Swift `VectorTests.vectorsAreWrittenWhenAsked`: run it with `VOXCLIP_MUSIC_FACTS_VECTORS` set
to this folder; check_drift.py does not run it. Do not hand-edit. Swift `VectorTests` replays every case and keeps the
three files under 200 kB. Sound digests are compared only on the same build kind (`build`: debug or release), since the
optimiser changes the last bits of the synthesis.

## Openverse sound search replay

`openverse-whoosh.json` keeps the category, duration, type and licence of two rows from the anonymous November 27,
2026 Freesound response, with private or irrelevant fields omitted and URLs and credit text replaced. The remaining
rows exercise the category, duration, licence, attribution, HTTPS and audio-type boundaries without a live call.

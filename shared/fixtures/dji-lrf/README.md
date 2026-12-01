# DJI sidecar fixtures

These synthetic H.264/MP4 color bars and generated chirps are covered by the repository's MIT license. No camera footage or third-party assets are used.

| File | Video | Duration | Audio |
| --- | --- | --- | --- |
| `DJI_0001.MP4` | 640 × 360 | 2 s | 48 kHz stereo AAC |
| `matching/DJI_0001.LRF` | 160 × 90 | 2 s | Same as the original |
| `mismatched/DJI_0001.LRF` | 160 × 90 | 1 s | 48 kHz stereo AAC |
| `silent/DJI_0001.LRF` | 160 × 90 | 2 s | No audio track |

For each test, put the original and exactly one of the `.LRF` files in the same temporary directory. An `.LRF` is an ordinary MP4 with a different extension. Use the original's filename and bytes for identity, copying and project media; only the matching proxy should be chosen for early analysis.

Regenerate on macOS from the repository root with `swift tools/fixtures/media/generate.swift --dji-lrf shared/fixtures/dji-lrf`. The existing generator uses VideoToolbox and AudioToolbox, then compares the matching pair's decoded audio with `afconvert`.

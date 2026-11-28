#!/usr/bin/env python3
"""Contact sheets and face measurements for tuning the looks (looks spec 2026-11-28, ticket T9).

Renders every visible look in shared/looks/clip-looks.json on each portrait given, at the planner's starting amount and at
100%, through the reference chain of tools/fixtures/clip-render/generate_clip_grade.py (the bytes both Cores replay):

    python3 tools/looks/contact_sheet.py --out DIR PORTRAIT --box x0,y0,x1,y1 [PORTRAIT --box ...]

`--box` is the face patch in the portrait's pixels (cheeks and nose, no eyes, mouth or hair); give one per portrait, in
order. `--name` names a portrait's files (default: the file name). For each portrait the tool writes into DIR:

- `sheet-NAME.png`: the whole picture per look, planner amount left, 100% right;
- `faces-NAME.png`: the face rendered at full resolution and shown at 1/`--face-scale` (default 2), the patch outlined
  on the source;
- `measurements.json` and `measurements.md`: per look, amount and portrait, the face patch's mean change in CIE L*, in
  chroma C* and in hue angle (of the patch's mean a*, b*), and the share of patch pixels with a channel at 255 (blown) or
  at 0 (crushed), next to the source's shares, with rough flags for the eye (`flags`).

`--only id,id` renders some looks. A tile on screen is a downscaled picture, so judge skin on the faces sheet.

The colour stages (P, L, A, T and the Amount mix) call the reference `chain()` once per distinct input colour, so every
byte is the reference's. Vignette and grain (stage F) run per pixel; `finish()` would take minutes per frame in Python, so
`finish_bytes` repeats it with numpy, and `check_finish()` asserts on every run that it gives the reference's bytes on a
sample of pixels, frame sizes, frame numbers and strengths. Whole-picture tiles are the portrait scaled down first and
finished at the tile's size; the faces are finished at their place in the full frame. Generated example portraits are
fictional and stay out of the repository; DIR should be outside it too. Needs numpy and Pillow.
"""
import argparse
import json
import math
import random
import sys
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFont

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools/fixtures/clip-render'))
import generate_clip_grade as reference  # noqa: E402

LOOKS = ROOT / 'shared/looks/clip-looks.json'
M32 = np.uint64(0xFFFFFFFF)
TILE_WIDTH = 384
FACE_SCALE = 2
GAP = 8
CAPTION = 24


# ---------------- the reference chain, once per distinct colour ----------------
def visible_looks():
    return [look for look in json.loads(LOOKS.read_text(encoding='utf-8'))['looks'] if not look.get('hidden')]


def controls(look, amount):
    """The clip's stored colour state for a look at an amount, as the apps store it (reference.look_controls)."""
    entry = reference.look_controls(look, amount)
    return entry['look'], entry.get('colorAdjustments'), entry.get('colorGrade')


def grade_bytes(rgb8, look, amount):
    """Stages P to T and the Amount mix on an (..., 3) uint8 array: reference.chain per distinct colour, then byte()."""
    base, adjustments, grade = controls(look, amount)
    flat = rgb8.reshape(-1, 3)
    colours, inverse = np.unique(flat, axis=0, return_inverse=True)
    graded = np.array([[reference.byte(v) for v in reference.chain(colour, base, adjustments, grade)]
                       for colour in colours.tolist()], dtype=np.uint8)
    return graded[inverse.reshape(-1)].reshape(rgb8.shape)


# ---------------- stage F with numpy, checked against reference.finish ----------------
def pcg(v):
    state = (v * np.uint64(747796405) + np.uint64(2891336453)) & M32
    word = (((state >> ((state >> np.uint64(28)) + np.uint64(4))) ^ state) * np.uint64(277803737)) & M32
    return ((word >> np.uint64(22)) ^ word) & M32


def grain_total(xs, ys, width, height, hashed):
    s = reference.cell_size(width, height)
    qx, qy = 2 * xs + 1 - s, 2 * ys + 1 - s
    i0, j0 = qx // (2 * s), qy // (2 * s)
    fx, fy = 4 * (qx - 2 * s * i0) // (2 * s), 4 * (qy - 2 * s * j0) // (2 * s)
    a, b = i0 + 1, j0 + 1

    def value(i, j):
        inner = pcg(((j + hashed) & 0xFFFFFFFF).astype(np.uint64))
        return (pcg((i.astype(np.uint64) + inner) & M32) >> np.uint64(16)).astype(np.int64) - 32768

    return ((4 - fx) * value(a, b) + fx * value(a + 1, b)) * (4 - fy) + ((4 - fx) * value(a, b + 1) + fx * value(a + 1, b + 1)) * fy


def finish_units(rgb8, x0, y0, width, height, n, vignette=0, grain=0, amount=100):
    """reference.finish on an (h, w, 3) uint8 block whose top-left pixel is (x0, y0) in a width x height frame: floats."""
    a = amount / 100
    v = rgb8.astype(np.float64) / 255
    if a == 0 or (vignette == 0 and grain == 0):
        return v
    vignette_strength = 0.006 * vignette * a
    grain_strength = 0.0012 * grain * a
    ys, xs = np.mgrid[y0:y0 + rgb8.shape[0], x0:x0 + rgb8.shape[1]].astype(np.int64)
    if vignette_strength > 0:
        nx = (2 * xs + 1 - width) / width
        ny = (2 * ys + 1 - height) / height
        q = (nx * nx * width + ny * ny * height) / (width + height)
        t = np.clip((q - 0.16) / 0.84, 0.0, 1.0)
        factor = 1 - vignette_strength * (t * t * (3 - 2 * t))
        v = v * factor[..., None]
    if grain_strength > 0:
        w = reference.W
        l = w[0] * v[..., 0] + w[1] * v[..., 1] + w[2] * v[..., 2]
        m = 0.25 + 3 * l * (1 - l)
        g = grain_total(xs, ys, width, height, reference.frame_hash(n)) / 2 ** 20
        v = v + (grain_strength * m * g)[..., None]
    return v


def to_bytes(v):
    return np.floor(255 * np.clip(v, 0.0, 1.0) + 0.5).astype(np.uint8)


def finish_bytes(rgb8, x0, y0, width, height, n, vignette=0, grain=0, amount=100):
    return to_bytes(finish_units(rgb8, x0, y0, width, height, n, vignette, grain, amount))


def check_finish(samples=400):
    """finish_bytes must give reference.finish's floats and bytes exactly; raises otherwise. Returns the pixels compared."""
    rng = random.Random(9)
    compared = 0
    for width, height in ((1920, 1080), (1080, 1920), (384, 256), (719, 1280)):
        for n in (0, 1, 29, 89, 12345):
            for vignette, grain, amount in ((40, 45, 60), (15, 30, 75), (0, 20, 85), (20, 0, 80), (40, 45, 100), (15, 30, 1)):
                x0, y0 = rng.randrange(width - 20), rng.randrange(height - 20)
                block = np.array([[[rng.randrange(256) for _ in range(3)] for _ in range(20)] for _ in range(20)], dtype=np.uint8)
                ours = finish_units(block, x0, y0, width, height, n, vignette, grain, amount)
                for _ in range(samples // 20):
                    x, y = rng.randrange(20), rng.randrange(20)
                    theirs = reference.finish(block[y, x].tolist(), x0 + x, y0 + y, width, height, n, vignette, grain, amount)
                    assert ours[y, x].tolist() == theirs, (width, height, n, vignette, grain, amount, x0 + x, y0 + y)
                    assert to_bytes(ours[y, x]).tolist() == [reference.byte(c) for c in theirs]
                    compared += 1
    # Whole rows and columns at the frame's edges and centre, where the vignette and the grain cells turn.
    for width, height in ((1920, 1080), (384, 256)):
        for x0, y0, w, h in ((0, 0, width, 1), (0, height - 1, width, 1), (0, 0, 1, height), (width // 2 - 2, 0, 4, height)):
            block = np.full((h, w, 3), 128, dtype=np.uint8)
            ours = finish_units(block, x0, y0, width, height, 7, 40, 45, 60)
            for y in range(h):
                for x in range(w):
                    assert ours[y, x].tolist() == reference.finish([128] * 3, x0 + x, y0 + y, width, height, 7, 40, 45, 60)
                    compared += 1
    return compared


def look_finish(rgb8, look, amount, x0, y0, width, height, n=0):
    grade = look['grade']
    return finish_bytes(rgb8, x0, y0, width, height, n, grade.get('vignette', 0), grade.get('grain', 0), amount)


# ---------------- measurements ----------------
def lab(rgb8):
    """CIE L*a*b* (D65) of sRGB bytes."""
    c = rgb8.reshape(-1, 3).astype(np.float64) / 255
    linear = np.where(c <= 0.04045, c / 12.92, ((c + 0.055) / 1.055) ** 2.4)
    xyz = linear @ np.array([[0.4124564, 0.2126729, 0.0193339], [0.3575761, 0.7151522, 0.1191920], [0.1804375, 0.0721750, 0.9503041]])
    xyz = xyz / np.array([0.95047, 1.0, 1.08883])
    f = np.where(xyz > (6 / 29) ** 3, np.cbrt(xyz), xyz / (3 * (6 / 29) ** 2) + 4 / 29)
    return np.stack([116 * f[:, 1] - 16, 500 * (f[:, 0] - f[:, 1]), 200 * (f[:, 1] - f[:, 2])], axis=1)


def patch_stats(rgb8):
    values = lab(rgb8)
    a, b = values[:, 1].mean(), values[:, 2].mean()
    flat = rgb8.reshape(-1, 3)
    return {'L': float(values[:, 0].mean()), 'C': float(np.hypot(values[:, 1], values[:, 2]).mean()),
            'hue': math.degrees(math.atan2(b, a)) % 360, 'blown': float((flat == 255).any(axis=1).mean()),
            'crushed': float((flat == 0).any(axis=1).mean()), 'mean': [round(float(v), 1) for v in flat.mean(axis=0)]}


def change(source, graded):
    hue = (graded['hue'] - source['hue'] + 180) % 360 - 180
    return {'dL': round(graded['L'] - source['L'], 2), 'dC': round(graded['C'] - source['C'], 2), 'dHue': round(hue, 2),
            'blown': round(100 * graded['blown'], 2), 'crushed': round(100 * graded['crushed'], 2), 'rgb': graded['mean']}


def flags(source, result, mono=False):
    """Rough pointers for the eye, never a verdict: a hue turn, a grey face, a darker face, new blown or crushed pixels.
    A black-and-white look is grey by design and its hue means nothing, so it gets neither of those."""
    found = []
    if not mono and abs(result['dHue']) >= 6:
        found.append('hue')
    if not mono and result['dC'] <= -0.35 * source['C']:
        found.append('grey')
    if result['dL'] <= -5:
        found.append('dark')
    if result['blown'] - 100 * source['blown'] >= 2:
        found.append('blown')
    if result['crushed'] - 100 * source['crushed'] >= 2:
        found.append('crushed')
    return found


# ---------------- sheets ----------------
def font(size):
    try:
        return ImageFont.load_default(size=size)
    except TypeError:
        return ImageFont.load_default()


def caption(image, text, x, y, width):
    draw = ImageDraw.Draw(image)
    draw.rectangle([x, y, x + width - 1, y + CAPTION - 1], fill=(255, 255, 255))
    draw.text((x + 4, y + 4), text, fill=(20, 20, 20), font=font(15))


def grid(tiles, columns, title):
    """tiles: [(image, text)] in reading order; pairs sit side by side, so `columns` is even."""
    width, height = tiles[0][0].size
    rows = (len(tiles) + columns - 1) // columns
    head = 36
    sheet = Image.new('RGB', (columns * width + (columns + 1) * GAP + (columns // 2 - 1) * GAP,
                              head + rows * (height + CAPTION + GAP) + GAP), (235, 235, 235))
    ImageDraw.Draw(sheet).text((GAP, 8), title, fill=(20, 20, 20), font=font(18))
    for index, (tile, text) in enumerate(tiles):
        row, column = divmod(index, columns)
        x = GAP + column * (width + GAP) + (column // 2) * GAP
        y = head + row * (height + CAPTION + GAP)
        sheet.paste(tile, (x, y))
        caption(sheet, text, x, y + height, width)
    return sheet


def face_crop(box, size):
    """The full-resolution region shown for the face: the patch widened to twice its width, 5:6, inside the frame."""
    x0, y0, x1, y1 = box
    width = min(size[0], 2 * (x1 - x0))
    height = min(size[1], width * 6 // 5)
    cx, cy = (x0 + x1) // 2, (y0 + y1) // 2 - height // 10
    left = max(0, min(size[0] - width, cx - width // 2))
    top = max(0, min(size[1] - height, cy - height // 2))
    return left, top, left + width, top + height


def portrait(path, box, name, looks, out, face_scale=FACE_SCALE):
    source = Image.open(path).convert('RGB')
    full = np.asarray(source)
    height, width = full.shape[:2]
    tile_size = (TILE_WIDTH, round(TILE_WIDTH * height / width))
    small = np.asarray(source.resize(tile_size, Image.BOX))
    crop = face_crop(box, (width, height))
    region = full[crop[1]:crop[3], crop[0]:crop[2]]
    face_size = ((crop[2] - crop[0]) // face_scale, (crop[3] - crop[1]) // face_scale)
    patch = (box[0] - crop[0], box[1] - crop[1], box[2] - crop[0], box[3] - crop[1])
    source_stats = patch_stats(region[patch[1]:patch[3], patch[0]:patch[2]])
    both = np.concatenate([small.reshape(-1, 3), region.reshape(-1, 3)])
    sheet_tiles, face_tiles, rows = [], [], []
    for look in looks:
        planner = look['planner']['amount']
        for amount in (planner, 100):
            graded = grade_bytes(both, look, amount)
            tile = look_finish(graded[:small.size // 3].reshape(small.shape), look, amount, 0, 0, *tile_size)
            face = look_finish(graded[small.size // 3:].reshape(region.shape), look, amount, crop[0], crop[1], width, height)
            stats = patch_stats(face[patch[1]:patch[3], patch[0]:patch[2]])
            result = change(source_stats, stats)
            result.update({'look': look['id'], 'label': look['label'], 'amount': amount, 'planner': amount == planner})
            result['flags'] = flags(source_stats, result, mono=look['base'] == 'bw')
            rows.append(result)
            text = f"{look['label']}  {amount}%" + ('' if amount == 100 or amount != planner else '  (planner)')
            sheet_tiles.append((Image.fromarray(tile), text))
            face_tiles.append((Image.fromarray(face).resize(face_size, Image.BOX), text))
    marked = Image.fromarray(region).resize(face_size, Image.BOX)
    ImageDraw.Draw(marked).rectangle([v // face_scale for v in patch], outline=(0, 255, 0), width=2)
    face_tiles = [(marked, 'Source, patch outlined'), (Image.fromarray(region).resize(face_size, Image.BOX), 'Source')] + face_tiles
    grid(sheet_tiles, 6, f'{name}: every look, planner amount left, 100% right').save(out / f'sheet-{name}.png', optimize=True)
    grid(face_tiles, 8, f'{name}: face at full resolution (shown at 1/{face_scale}), planner amount left, 100% right').save(
        out / f'faces-{name}.png', optimize=True)
    return {'portrait': name, 'file': Path(path).name, 'size': [width, height], 'box': list(box), 'faceRegion': list(crop),
            'source': {k: (round(v, 3) if isinstance(v, float) else v) for k, v in source_stats.items()}, 'looks': rows}


def markdown(results, looks):
    lines = ['# Face patch measurements', '',
             'Mean change of the face patch against the source: dL* and dC* in CIE L*a*b* (D65), dHue in degrees of the '
             "patch's mean a*, b* (positive turns toward yellow, negative toward red and pink). Blown and crushed are the "
             'shares of patch pixels with a channel at 255 or 0, in percent. Flags point the eye at a tile; they are not '
             'verdicts.', '']
    for result in results:
        s = result['source']
        lines += [f"## {result['portrait']} ({result['file']}, patch {result['box']})", '',
                  f"Source: L* {s['L']:.1f}, C* {s['C']:.1f}, hue {s['hue']:.1f} deg, RGB {s['mean']}, "
                  f"blown {100 * s['blown']:.2f}%, crushed {100 * s['crushed']:.2f}%.", '',
                  '| Look | Amount | dL* | dC* | dHue | Blown % | Crushed % | Mean RGB | Flags |', '|---|---|---|---|---|---|---|---|---|']
        for row in result['looks']:
            lines.append(f"| {row['label']} | {row['amount']}{' (planner)' if row['planner'] and row['amount'] != 100 else ''} | "
                         f"{row['dL']:+.1f} | {row['dC']:+.1f} | {row['dHue']:+.1f} | {row['blown']:.2f} | {row['crushed']:.2f} | "
                         f"{','.join(str(round(v)) for v in row['rgb'])} | {' '.join(row['flags'])} |")
        lines.append('')
    for title, planner in (('the planner amount', True), ('100% (a hand pick)', False)):
        lines += [f'## Summary at {title}', '', 'dL* / dC* / dHue per portrait.', '',
                  '| Look | Amount | ' + ' | '.join(r['portrait'] for r in results) + ' |', '|---|---|' + '---|' * len(results)]
        for look in looks:
            cells = []
            for result in results:
                row = next(r for r in result['looks'] if r['look'] == look['id'] and (r['planner'] if planner else r['amount'] == 100))
                cells.append(f"{row['dL']:+.1f} / {row['dC']:+.1f} / {row['dHue']:+.1f}" + (f" ({' '.join(row['flags'])})" if row['flags'] else ''))
            lines.append(f"| {look['label']} | {look['planner']['amount'] if planner else 100} | " + ' | '.join(cells) + ' |')
        lines.append('')
    return '\n'.join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    parser.add_argument('--out', required=True, type=Path)
    parser.add_argument('portraits', nargs='+', type=Path)
    parser.add_argument('--box', action='append', required=True, help='x0,y0,x1,y1 face patch, one per portrait in order')
    parser.add_argument('--name', action='append', help='file name stem per portrait, in order')
    parser.add_argument('--only', help='comma-separated look IDs (default: every visible look)')
    parser.add_argument('--face-scale', type=int, default=FACE_SCALE, help='faces sheet shows the face at 1/N (default 2)')
    args = parser.parse_intermixed_args()
    if len(args.box) != len(args.portraits) or (args.name and len(args.name) != len(args.portraits)):
        parser.error('give one --box (and --name, if any) per portrait')
    if ROOT in args.out.resolve().parents or args.out.resolve() == ROOT:
        parser.error('write outside the repository: the portraits are not repository material')
    compared = check_finish()
    print(f'finish: numpy equals reference.finish on {compared} pixels')
    looks = visible_looks()
    if args.only:
        wanted = args.only.split(',')
        looks = [look for look in looks if look['id'] in wanted]
    args.out.mkdir(parents=True, exist_ok=True)
    results = []
    for index, path in enumerate(args.portraits):
        box = tuple(int(v) for v in args.box[index].split(','))
        name = args.name[index] if args.name else path.stem
        results.append(portrait(path, box, name, looks, args.out, args.face_scale))
        print(f'{name}: {len(looks)} looks rendered')
    (args.out / 'measurements.json').write_text(json.dumps({'format': 'voxclip-look-face-measurements/1', 'portraits': results},
                                                           indent=1) + '\n', encoding='utf-8')
    (args.out / 'measurements.md').write_text(markdown(results, looks), encoding='utf-8')


if __name__ == '__main__':
    main()

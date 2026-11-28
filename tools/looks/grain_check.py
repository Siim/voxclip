#!/usr/bin/env python3
"""Does a look's grain survive an 8 Mbps H.264 export? (looks spec 2026-11-28, section 4.3 and ticket T9.)

    python3 tools/looks/grain_check.py --out DIR VIDEO [--seconds 3] [--bitrate 8M] [--crop NAME=x,y,w,h ...]

For every visible look with grain in shared/looks/clip-looks.json, at the planner's starting amount and at 100%, the tool
grades the first seconds of VIDEO through the reference chain (contact_sheet.grade_bytes, one reference.chain call per
distinct colour) and the finish (contact_sheet.finish_bytes, checked against reference.finish), twice: with the look's grain
and with grain 0 (vignette kept). It encodes both with ffmpeg's h264_videotoolbox at the bitrate (BT.709, 4:2:0, as a
1080p export), decodes them, and compares on every sixth frame:

- PSNR of each decode against its uncompressed frames (RGB);
- the grain itself, R = luma(with grain) - luma(without): its RMS before and after the encode, the correlation of the two
  (1 is the same grain, 0 is none left), and the share of R's energy below about 1/8 cycle a pixel (an 8 x 8 box mean);
  grain the encoder smears into blotches moves energy there;
- the high-frequency energy (a pixel minus its 3 x 3 mean) the grain adds, after the encode as a share of before.

Each number is given for the whole frame and for each crop. `DIR/grain-checks.json` and `.md` hold them, and
`DIR/crop-LOOK-AMOUNT-NAME-fN.png` shows a crop of frame N (`--crop-frames`, default 0 and 42) at 2x: on top the uncompressed frame with grain, its decode and
the decode without grain; below, 16x around mid grey, the grain before the encode, the grain after it, and the plain
decode's own error. VIDEO stays where it is and DIR should be outside the repository. Needs numpy, Pillow and ffmpeg.
"""
import argparse
import json
import subprocess
import sys
from pathlib import Path

import numpy as np
from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parent))
import contact_sheet as sheet  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
STEP = 6
BT709 = (0.2126, 0.7152, 0.0722)
# swscale truncates by default, which moves a round trip about 2 levels darker; accurate_rnd keeps it unbiased.
FLAGS = ':flags=accurate_rnd+full_chroma_int+full_chroma_inp'
ENCODE = ['-c:v', 'h264_videotoolbox', '-profile:v', 'high', '-vf', f'scale=out_color_matrix=bt709:out_range=tv{FLAGS},format=yuv420p',
          '-color_primaries', 'bt709', '-color_trc', 'bt709', '-colorspace', 'bt709', '-color_range', 'tv']
DECODE = ['-vf', f'scale=in_color_matrix=bt709:in_range=tv{FLAGS},format=rgb24']


def probe(video):
    out = subprocess.run(['ffprobe', '-v', 'error', '-select_streams', 'v:0', '-show_entries', 'stream=width,height,r_frame_rate',
                          '-of', 'csv=p=0', str(video)], capture_output=True, text=True, check=True).stdout.strip().split(',')
    num, den = out[2].split('/')
    return int(out[0]), int(out[1]), int(num) / int(den)


def frames(video, width, height, seconds=None, convert=DECODE):
    command = ['ffmpeg', '-v', 'error', '-i', str(video)] + (['-t', str(seconds)] if seconds else []) + convert + \
              ['-f', 'rawvideo', '-pix_fmt', 'rgb24', '-']
    process = subprocess.Popen(command, stdout=subprocess.PIPE)
    size = width * height * 3
    while True:
        data = process.stdout.read(size)
        if len(data) < size:
            break
        yield np.frombuffer(data, np.uint8).reshape(height, width, 3)
    process.wait()


def encoder(path, width, height, fps, bitrate):
    return subprocess.Popen(['ffmpeg', '-v', 'error', '-y', '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-s', f'{width}x{height}',
                             '-r', str(fps), '-i', '-'] + ENCODE + ['-b:v', bitrate, '-an', str(path)], stdin=subprocess.PIPE)


class Grader:
    """Stages P to T for one look and amount over many frames: reference.chain once per colour ever seen."""

    def __init__(self, look, amount):
        self.look, self.amount = look, amount
        self.table = np.zeros((1 << 24, 3), np.uint8)
        self.known = np.zeros(1 << 24, bool)

    def __call__(self, rgb8):
        packed = (rgb8[..., 0].astype(np.uint32) << 16) | (rgb8[..., 1].astype(np.uint32) << 8) | rgb8[..., 2]
        colours = np.unique(packed)
        missing = colours[~self.known[colours]]
        if len(missing):
            rgb = np.stack([(missing >> 16) & 255, (missing >> 8) & 255, missing & 255], axis=1).astype(np.uint8)
            self.table[missing] = sheet.grade_bytes(rgb, self.look, self.amount)
            self.known[missing] = True
        return self.table[packed]


def luma(rgb8):
    v = rgb8.astype(np.float64)
    return BT709[0] * v[..., 0] + BT709[1] * v[..., 1] + BT709[2] * v[..., 2]


def box(v, size):
    """Mean over a size x size box, edges clamped, via a summed-area table."""
    pad = np.pad(v, ((size // 2 + 1, size - size // 2), (size // 2 + 1, size - size // 2)), mode='edge')
    s = pad.cumsum(0).cumsum(1)
    h, w = v.shape
    return (s[size:size + h, size:size + w] - s[:h, size:size + w] - s[size:size + h, :w] + s[:h, :w]) / (size * size)


def psnr(a, b):
    mse = np.mean((a.astype(np.float64) - b.astype(np.float64)) ** 2)
    return float('inf') if mse == 0 else 10 * np.log10(255 ** 2 / mse)


def region_numbers(u_g, u_n, d_g, d_n):
    yu_g, yu_n, yd_g, yd_n = (luma(f) for f in (u_g, u_n, d_g, d_n))
    r_u, r_d = yu_g - yu_n, yd_g - yd_n
    hf = lambda y: float(np.mean((y - box(y, 3)) ** 2))  # noqa: E731
    low = lambda r: float(np.var(box(r, 8)) / max(np.var(r), 1e-12))  # noqa: E731
    added_before = hf(yu_g) - hf(yu_n)
    return {'psnrGrain': psnr(d_g, u_g), 'psnrPlain': psnr(d_n, u_n), 'grainRmsBefore': float(r_u.std()),
            'grainRmsAfter': float(r_d.std()), 'correlation': float(np.corrcoef(r_u.ravel(), r_d.ravel())[0, 1]),
            'lowBefore': low(r_u), 'lowAfter': low(r_d), 'lowRmsBefore': float(box(r_u, 8).std()),
            'lowRmsAfter': float(box(r_d, 8).std()), 'hfKept': (hf(yd_g) - hf(yd_n)) / added_before if added_before > 0 else 0.0}


def crop_picture(path, u_g, u_n, d_g, d_n):
    """Top: uncompressed with grain, its decode, the decode without grain. Bottom: the grain (with minus without) before
    and after the encode, 16x around mid grey, and the decode's own error without grain, 16x."""
    def amplified(a, b):
        v = 128 + 16 * (luma(a) - luma(b))
        return np.repeat(np.clip(np.floor(v + 0.5), 0, 255).astype(np.uint8)[..., None], 3, axis=2)

    top = np.concatenate([u_g, d_g, d_n], axis=1)
    bottom = np.concatenate([amplified(u_g, u_n), amplified(d_g, d_n), amplified(d_n, u_n)], axis=1)
    strip = np.concatenate([top, bottom], axis=0)
    Image.fromarray(strip).resize((strip.shape[1] * 2, strip.shape[0] * 2), Image.NEAREST).save(path)


def mean_numbers(rows):
    return {key: round(float(np.mean([row[key] for row in rows])), 3) for key in rows[0]}


def run(video, out, seconds, bitrate, crops, crop_frames=(0,), only=None):
    width, height, fps = probe(video)
    looks = [look for look in sheet.visible_looks() if look['grade'].get('grain', 0) > 0 and (not only or look['id'] in only)]
    results = []
    for look in looks:
        planner = look['planner']['amount']
        for amount in sorted({planner, 100}):
            grade = look['grade']
            stem = f"{look['id']}-{amount}"
            paths = {kind: out / f'{stem}-{kind}.mp4' for kind in ('grain', 'plain')}
            encoders = {kind: encoder(path, width, height, fps, bitrate) for kind, path in paths.items()}
            grader = Grader(look, amount)
            kept = {}
            for n, frame in enumerate(frames(video, width, height, seconds)):
                graded = grader(frame)
                with_grain = sheet.finish_bytes(graded, 0, 0, width, height, n, grade.get('vignette', 0), grade['grain'], amount)
                plain = sheet.finish_bytes(graded, 0, 0, width, height, n, grade.get('vignette', 0), 0, amount)
                encoders['grain'].stdin.write(with_grain.tobytes())
                encoders['plain'].stdin.write(plain.tobytes())
                if n % STEP == 0:
                    kept[n] = (with_grain, plain)
            for process in encoders.values():
                process.stdin.close()
                process.wait()
            decoded = {kind: {n: f for n, f in enumerate(frames(path, width, height)) if n in kept} for kind, path in paths.items()}
            rows = {'frame': []}
            rows.update({name: [] for name in crops})
            for n, (u_g, u_n) in kept.items():
                d_g, d_n = decoded['grain'][n], decoded['plain'][n]
                rows['frame'].append(region_numbers(u_g, u_n, d_g, d_n))
                for name, (x, y, w, h) in crops.items():
                    cut = lambda f: f[y:y + h, x:x + w]  # noqa: E731
                    rows[name].append(region_numbers(cut(u_g), cut(u_n), cut(d_g), cut(d_n)))
                if n in crop_frames:
                    for name, (x, y, w, h) in crops.items():
                        crop_picture(out / f'crop-{stem}-{name}-f{n}.png', *(f[y:y + h, x:x + w] for f in (u_g, u_n, d_g, d_n)))
            rates = {kind: round(path.stat().st_size * 8 / seconds / 1e6, 2) for kind, path in paths.items()}
            results.append({'look': look['id'], 'label': look['label'], 'grain': grade['grain'], 'amount': amount,
                            'planner': amount == planner, 'mbps': rates, 'frames': len(kept) * STEP,
                            'numbers': {name: mean_numbers(values) for name, values in rows.items()}})
            for path in paths.values():
                path.unlink()
            print(f"{look['id']} {amount}%: {results[-1]['numbers']['frame']}")
    return {'format': 'voxclip-grain-checks/1', 'video': Path(video).name, 'size': [width, height], 'fps': fps,
            'seconds': seconds, 'bitrate': bitrate, 'encoder': 'h264_videotoolbox', 'crops': crops, 'results': results}


def markdown(document):
    lines = [f"# Grain at {document['bitrate']}bps H.264", '',
             f"{document['video']}, {document['size'][0]} x {document['size'][1]} at {document['fps']:g} fps, first "
             f"{document['seconds']} s, {document['encoder']}. Means over every {STEP}th frame. Grain RMS is in 8-bit luma "
             'levels; Corr is the correlation of the grain before and after the encode; Low is the share of the grain\'s '
             'energy in 8 x 8 means and Low RMS its size in levels (more after the encode means blotches); HF kept is the '
             'high-frequency energy the grain '
             'adds, after the encode over before.', '',
             '| Look | Grain | Amount | Region | Mbps (grain / plain) | PSNR grain / plain | Grain RMS before / after | Corr | Low share before / after | Low RMS before / after | HF kept |',
             '|---|---|---|---|---|---|---|---|---|---|---|']
    for result in document['results']:
        for region, n in result['numbers'].items():
            lines.append(f"| {result['label']} | {result['grain']} | {result['amount']}{' (planner)' if result['planner'] and result['amount'] != 100 else ''} | "
                         f"{region} | {result['mbps']['grain']} / {result['mbps']['plain']} | {n['psnrGrain']:.1f} / {n['psnrPlain']:.1f} | "
                         f"{n['grainRmsBefore']:.2f} / {n['grainRmsAfter']:.2f} | {n['correlation']:.2f} | "
                         f"{n['lowBefore']:.3f} / {n['lowAfter']:.3f} | {n['lowRmsBefore']:.2f} / {n['lowRmsAfter']:.2f} | {n['hfKept']:.2f} |")
    return '\n'.join(lines) + '\n'


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    parser.add_argument('--out', required=True, type=Path)
    parser.add_argument('video', type=Path)
    parser.add_argument('--seconds', type=float, default=3)
    parser.add_argument('--bitrate', default='8M')
    parser.add_argument('--crop', action='append', default=[], help='NAME=x,y,w,h in the video\'s pixels')
    parser.add_argument('--crop-frames', default='0,42', help=f'frames to crop, multiples of {STEP} (default 0,42)')
    parser.add_argument('--only', help='comma-separated look IDs (default: every visible look with grain)')
    args = parser.parse_intermixed_args()
    if ROOT in args.out.resolve().parents or args.out.resolve() == ROOT:
        parser.error('write outside the repository')
    crops = {}
    for item in args.crop:
        name, values = item.split('=')
        crops[name] = tuple(int(v) for v in values.split(','))
    print(f'finish: numpy equals reference.finish on {sheet.check_finish()} pixels')
    args.out.mkdir(parents=True, exist_ok=True)
    crop_frames = {int(v) for v in args.crop_frames.split(',')}
    if any(n % STEP for n in crop_frames):
        parser.error(f'crop frames must be multiples of {STEP}')
    document = run(args.video, args.out, args.seconds, args.bitrate, crops, crop_frames, args.only and args.only.split(','))
    (args.out / 'grain-checks.json').write_text(json.dumps(document, indent=1) + '\n', encoding='utf-8')
    (args.out / 'grain-checks.md').write_text(markdown(document), encoding='utf-8')


if __name__ == '__main__':
    main()

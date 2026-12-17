"""Compare neutral previews at identical sky tiles and star positions.

Requires numpy, scipy, tifffile and astropy. The two binaries run on copies
in memory only. This script never writes into the source directory.
"""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile
from time import perf_counter

import numpy as np
from astropy.io import fits
from scipy.ndimage import maximum_filter
import tifffile


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def positions(data):
    green = data[1]
    valid = np.isfinite(green)
    if len(data) == 4:
        valid &= data[3] > .98
    samples = green[::5, ::5][valid[::5, ::5]]
    center = np.median(samples)
    noise = max(np.median(abs(samples - center))*1.4826, 1e-10)
    peaks = (green > center + 10*noise) & valid & (maximum_filter(green, 15) == green)
    y, x = np.where(peaks)
    h, w = green.shape
    keep = (x >= 9) & (x < w-9) & (y >= 9) & (y < h-9)
    x, y = x[keep], y[keep]
    # A fixed, uniformly distributed set avoids selecting different stars
    # after changing display contrast. Reject blends and edge truncation.
    subset = np.linspace(0, len(x)-1, min(len(x), 6000), dtype=int)
    x, y = x[subset], y[subset]
    j, i = np.mgrid[-8:9, -8:9]
    r = np.hypot(i, j)
    patch = green[y[:, None, None]+j, x[:, None, None]+i]
    bg = np.median(patch[:, r > 7], axis=1)
    height = green[y, x]-bg
    keep = ((height > 8*noise) & (patch[:, r > 5].max(1)-bg < .35*height)
            & valid[y[:, None, None]+j, x[:, None, None]+i].all((1, 2)))
    return x[keep], y[keep]


def metrics(rgb, x, y):
    h, w, _ = rgb.shape
    tiles = []
    for row in np.array_split(rgb[::4, ::4], 18):
        for tile in np.array_split(row, 18, axis=1):
            values = tile.reshape(-1, tile.shape[-1])
            if tile.shape[-1] == 4:
                values = values[values[:, 3] > 216]
            if len(values) >= 16:
                tiles.append(np.median(values[:, :3], axis=0))
    result = {}
    if tiles:
        tiles = np.array(tiles)
        brightness = tiles @ [.2126, .7152, .0722]
        low, high = np.percentile(brightness, [5, 65])
        sky = tiles[(brightness >= low) & (brightness <= high)]
        result['skyRGB'] = np.median(sky, axis=0).tolist()
        result['skySpreadP90'] = float(np.percentile(np.ptp(sky, axis=1), 90))
    core = rgb[h//2-30:h//2+30, w//2-30:w//2+30, :3]
    result['centralClippingRGB'] = (core == 255).mean((0, 1)).tolist()
    if not len(x):
        return result
    j, i = np.mgrid[-8:9, -8:9]
    r = np.hypot(i, j)
    q = rgb[y[:, None, None]+j, x[:, None, None]+i, :3].astype(float)
    q -= np.median(q[:, r > 7], axis=1)[:, None, None, :]
    flux = q[:, r < 4].sum(1)
    keep = flux.min(1) > 0
    result['validStars'] = int(keep.sum())
    if keep.any():
        signal = np.maximum(q[keep], 0)*(r < 4)[None, :, :, None]
        mass = signal.sum((1, 2))
        cx = (signal*i[:, :, None]).sum((1, 2))/mass
        cy = (signal*j[:, :, None]).sum((1, 2))/mass
        for c, key in [(0, 'red'), (2, 'blue')]:
            result[key+'MedianShift'] = float(np.median(np.hypot(cx[:, c]-cx[:, 1], cy[:, c]-cy[:, 1])))
            result[key+'OverGreen'] = np.percentile(flux[keep, c]/flux[keep, 1], [10, 50, 90]).tolist()
    return result


def compare(path, binaries, repeats=1):
    original = digest(path)
    data = fits.getdata(path)
    if data.ndim != 3 or len(data) not in (3, 4) or min(data.shape[1:]) < 64:
        raise ValueError('Expected a linear RGB or RGBA FITS master at least 64x64')
    x, y = positions(data)
    result = {'source': str(path), 'sha256': original, 'stars': len(x)}
    with tempfile.TemporaryDirectory() as folder:
        runs = {name: [] for name in binaries}
        identifiers = {}
        # Alternate order to avoid consistently charging the same binary for
        # the first decode. Exclude one warm-up per binary for repeated runs.
        for run in range(-int(repeats > 1), repeats):
            for name in (reversed(binaries) if run % 2 else binaries):
                destination = Path(folder)/(name+'.tiff')
                start = perf_counter()
                output = subprocess.check_output([binaries[name], 'review-preview', '--fits-preview', 'neutral',
                                                  '--input', path, '--output', destination])
                elapsed = (perf_counter() - start)*1000
                info = json.loads(output)
                info.pop('output')
                image = tifffile.imread(destination)
                destination.unlink()
                if image.shape[:2] != data.shape[1:] or image.dtype != np.uint8:
                    raise ValueError('Expected a native-resolution 8-bit display')
                pixels = hashlib.sha256(image.tobytes()).hexdigest()
                if pixels != identifiers.setdefault(name, pixels):
                    raise ValueError(f'Non-deterministic review pixels for {name} on {path}')
                if run < 0:
                    continue
                if run == 0:
                    result[name] = dict(info, **metrics(image, x, y))
                runs[name].append(elapsed)
        for name, samples in runs.items():
            result[name]['wallMilliseconds'] = samples
            result[name]['medianWallMilliseconds'] = float(np.median(samples))
            result[name]['pixelSHA256'] = identifiers[name]
    if digest(path) != original:
        raise RuntimeError(f'Source changed during validation: {path}')
    return result


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--before', type=Path, required=True)
    parser.add_argument('--after', type=Path, required=True)
    parser.add_argument('--repeats', type=int, default=1, help='Measured iterations per CLI (warm up if > 1)')
    parser.add_argument('inputs', type=Path, nargs='+')
    args = parser.parse_args()
    if args.repeats < 1:
        parser.error('--repeats must be at least one')
    print(json.dumps([compare(path, {'before': args.before.resolve(), 'after': args.after.resolve()}, args.repeats)
                      for path in args.inputs], indent=2, allow_nan=False))

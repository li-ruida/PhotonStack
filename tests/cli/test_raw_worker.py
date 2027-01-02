"""Exercise the installed RAW decoder with a deterministic Bayer DNG."""
import hashlib
import json
import math
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

WIDTH, HEIGHT = 640, 480


def dng_header(width, height):
    fields = {}

    def field(tag, kind, *args):
        if kind == 2:
            data = args[0].encode() + b"\0"
        elif kind == 1:
            data = bytes(args)
        else:
            code = {3: "H", 4: "I", 5: "I", 10: "i"}[kind]
            data = struct.pack("<" + code * len(args), *args)
        fields[tag] = (kind, len(data) // {1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 10: 8}[kind], data)

    for tag, kind, value in [
        (254, 4, 0), (256, 4, width), (257, 4, height), (258, 3, 16), (259, 3, 1),
        (262, 3, 32803), (271, 2, "PhotonStack"), (272, 2, "Synthetic"), (273, 4, 0),
        (274, 3, 1), (277, 3, 1), (278, 4, height), (279, 4, width * height * 2),
        (284, 3, 1), (50708, 2, "PhotonStack Test Camera"), (50711, 3, 1),
        (50714, 3, 0), (50717, 4, 65535), (50778, 3, 21),
    ]:
        field(tag, kind, value)
    field(33421, 3, 2, 2)
    field(33422, 1, 0, 1, 1, 2)
    field(50706, 1, 1, 4, 0, 0)
    field(50707, 1, 1, 1, 0, 0)
    field(50710, 1, 0, 1, 2)
    matrix = (32404, -15372, -4986, -9693, 18760, 415, 556, -2040, 10572)
    field(50721, 10, *(item for value in matrix for item in (value, 10000)))
    field(50728, 5, 1, 2, 1, 1, 3, 5)
    start = 14 + 12 * len(fields)
    field(273, 4, start + sum(len(data) + len(data) % 2 for _, _, data in fields.values() if len(data) > 4))
    header = b"II" + struct.pack("<HIH", 42, 8, len(fields))
    extra = b""
    for tag, (kind, count, data) in sorted(fields.items()):
        header += struct.pack("<HHI", tag, kind, count)
        if len(data) <= 4:
            header += data.ljust(4, b"\0")
        else:
            header += struct.pack("<I", start + len(extra))
            extra += data + b"\0" * (len(data) % 2)
    return header + bytes(4) + extra


def dng(width=WIDTH, height=HEIGHT):
    pixels = bytearray()
    for y in range(height):
        for x in range(width):
            value = 2000 + 30*x + 15*y + 18000 * math.exp(-((x-300)**2 + (y-200)**2) / 3000)
            pixels += struct.pack("<H", int(value * (.5, 1, 1, .6)[2*(y % 2) + x % 2]))
    return dng_header(width, height) + pixels


def check_stack(cli, root, apple_bands=True):
    # Two full Core Image bands and a short tail. Neither the band nor
    # the complete frame ends on a random-access block boundary.
    width, height = 1030, 1050
    data = bytearray(dng(width, height))
    lights = []
    for i in range(4):
        struct.pack_into("<H", data, len(data) - 2 * width * (height - 511), 8000 + i * 3000)
        source = root / f"band-{i}.dng"
        source.write_bytes(data)
        lights.append(source)
    original = [hashlib.sha256(p.read_bytes()).digest() for p in lights]
    images = []
    # Full-frame memory, banded spill and in-place pressure paths.
    for budget in (1 << 30, 480 << 20, 0):
        output = root / f"stack-{budget}.fits"
        env = dict(os.environ, TMPDIR=str(root), PHOTONSTACK_OPTIONAL_MEMORY_BYTES=str(budget))
        report = json.loads(subprocess.check_output(
            [cli, "stack", "--method", "median", "--output", output, *lights], cwd=root, env=env))
        assert report["frames"] == len(lights) and report["align"] == "none"
        assert not list(root.rglob("*.f32"))
        images.append(hashlib.sha256(output.read_bytes()).digest())
    assert len(set(images)) == 1
    assert [hashlib.sha256(p.read_bytes()).digest() for p in lights] == original
    if not apple_bands:
        return
    check_registration(cli, root, width, height)
    bands = root / "bands"
    bands.mkdir()
    check_registration(cli, bands, width, height, banded=True)
    regional = root / "regions"
    regional.mkdir()
    check_registration(cli, regional, 1538, 1546, banded=True, regional=True)


def check_registration(cli, root, width, height, banded=False, regional=False):
    # The first frame wins the coverage-only reference tie. Stars disappear
    # in the last exposure, which must be rejected without decoding it again.
    header = dng_header(width, height)
    sources = []
    # Retain enough successful exposures for both cold and replayed bands.
    count = 18 if banded else 10
    for i in range(count):
        pixels = bytearray(struct.pack("<2H", 500, 1000) * (width // 2))
        pixels = (pixels + struct.pack("<2H", 1000, 600) * (width // 2)) * (height // 2)
        if i < count - 1:
            for k in range(64):
                cx = 54 + (k % 8)*122 + k*7 % 37 + i*2
                cy = 54 + (k // 8)*122 + k*13 % 43
                for y in range(cy-6, cy+7):
                    for x in range(cx-6, cx+7):
                        value = 1000+(24000+k*490)*math.exp(-((x-cx)**2+(y-cy)**2)/6)
                        struct.pack_into("<H", pixels, 2*(y*width+x), int(value*(.5, 1, 1, .6)[2*(y%2)+x%2]))
        path = root / f"catalog-{i}.dng"
        path.write_bytes(header + pixels)
        sources.append(path)
    original = [hashlib.sha256(p.read_bytes()).digest() for p in sources]

    def process(name, budget, reference=-1, *args):
        out = root / name
        payload = ('PHOTONSTACK_DEEP_SKY_RECIPE 1\nregistration.mode "similarity"\n'
                   'registration.minimum-matches "10"\nselection.apply "off"\nselection.measure-stars "off"\n'
                   'selection.sample-side "32"\ndevelop.stellar-balance "off"\n'
                   f'registration.reference "{reference}"\n')
        if banded:
            payload += 'stack.method "winsorized"\nstack.normalize-background "on"\n'
        recipe = root / f"{name}.txt"
        recipe.write_text(payload + ''.join(f'input {json.dumps(str(p))}\n' for p in sources))
        proc = subprocess.run([cli, "deep-sky", "--recipe", recipe, "--compute-backend", "cpu",
                               "--output-dir", out, *args], cwd=root, capture_output=True, text=True,
                              env=dict(os.environ, PHOTONSTACK_OPTIONAL_MEMORY_BYTES=str(budget)))
        assert proc.returncode == 0, (proc.stdout[-1300:], proc.stderr)
        report = json.loads((out / "report.json").read_text())
        performance = json.loads((out / "performance.json").read_text())
        io = performance["io"]
        resources = performance["resources"]
        assert all(0 <= resources[key] <= budget for key in
                   ("analysisBudget", "registrationBudget", "stackBudget")), (budget, resources)
        if regional:
            print(name, "requested", budget, "resources", resources, flush=True)
        assert not (out / ".aligned-work").exists()
        hashes = {p.name: hashlib.sha256(p.read_bytes()).digest()
                  for p in out.iterdir() if p.suffix in (".tiff", ".fits")}
        return report, io, hashes, resources

    budget = 192 << 20
    cold, plain, images, _ = process("plain", 0)
    if regional:
        # The requested ceiling never overrides live memory pressure. Catalogs
        # are captured during analysis, but regions need a second admission at
        # registration. Exercise the boundary even on a large machine.
        threshold = 2 << 30
        for name, ceiling in (("below", threshold - 1), ("cached", threshold)):
            cached, hits, cached_images, memory = process(name, ceiling)
            catalogs = memory["analysisBudget"] - memory["analysisReserved"] >= threshold
            regions = catalogs and memory["registrationBudget"] >= threshold
            assert bool(hits["cacheRegionFrames"]) == regions and not hits["cacheRegionFallbacks"], hits
            if catalogs:
                assert hits["catalogRejects"], hits
            assert hits["decodedHits"] and hits["repeatReads"] <= plain["repeatReads"], hits
            assert hits["bandedFrames"] == cached["selectedCount"] - 1, hits
            assert cached_images == images and all(cached[k] == cold[k] for k in ("frames", "crop", "referenceIndex"))
        # Replay has no decoded handoff. Each selected source must be
        # decoded once even when there is no room for consumable regions.
        review, _, _, _ = process("review", threshold, -1, "--analyze-only")
        replay, reads, outputs, memory = process("replay", threshold, -1, "--analysis-cache", review["analysisCache"])
        assert replay["analysisReused"] and reads["lightReads"] == replay["selectedCount"]
        regions = memory["registrationBudget"] >= threshold
        assert reads["rawRegionFrames"] == (replay["selectedCount"] if regions else 0), reads
        assert not reads["regionFallbacks"] and reads["bandedFrames"] == replay["selectedCount"] - 1, reads
        if regions:
            assert reads["releasedRegionBytes"] and reads["releasedRegionBytes"] == reads["packedResidentBytes"]
        else:
            assert not reads["releasedRegionBytes"], reads
        assert images and images == outputs and not plain["rawRegionFrames"]
        assert all(replay[k] == cold[k] for k in ("frames", "crop", "referenceIndex"))
        assert [hashlib.sha256(p.read_bytes()).digest() for p in sources] == original
        return
    cached, hits, cached_images, _ = process("cached", budget)
    # Force a partial fit to exercise the star-only rejection path too.
    limited, partial, limited_images, _ = process("limited", 80 << 20)
    fixed, fused, fixed_images, _ = process("fixed", budget, cold["referenceIndex"])
    review, _, _, _ = process("review", budget, -1, "--analyze-only")
    replay, reads, replay_images, _ = process("replay", budget, -1, "--analysis-cache", review["analysisCache"])
    assert images and images == cached_images == limited_images == fixed_images == replay_images
    for r in [cached, limited, fixed, replay]:
        assert all(r[k] == cold[k] for k in ("frames", "crop", "referenceIndex"))
    assert cold["frames"][-1]["errorCode"] == "RegistrationRejected"
    assert partial["catalogHits"] > 0 and partial["catalogRejects"] > 0
    assert hits["decodedHits"] and partial["decodedHits"]
    assert hits["repeatReads"] <= partial["repeatReads"] < plain["repeatReads"]
    assert hits["spillBytes"] <= partial["spillBytes"]
    assert fused["fusedRawFrames"] == len(sources) and fused["repeatReads"] == 0
    assert replay["analysisReused"] and reads["lightReads"] == replay["selectedCount"]
    if banded:
        assert not plain["bandedFrames"]
        for io in (hits, partial, fused, reads):
            assert io["bandedFrames"] == cold["selectedCount"] - 1 and io["directBlocks"] > 0, io
            # With no spare decoded windows a split boundary can be read twice.
            if io is partial:
                assert io["spillBytes"] <= io["readBytes"] <= 2 * io["spillBytes"]
            else:
                assert io["readBytes"] == io["spillBytes"]
    assert [hashlib.sha256(p.read_bytes()).digest() for p in sources] == original


def check(cli, root):
    def run(*args):
        return json.loads(subprocess.check_output([cli, *args], cwd=root))

    source = root / "星野 1.dng"
    source.write_bytes(dng())
    original = hashlib.sha256(source.read_bytes()).digest()
    info = run("inspect", source)
    assert info["path"] == str(source)
    assert (info["format"], info["width"], info["height"]) == ("RAW", WIDTH, HEIGHT)
    assert info["metadata"]["cameraModel"] == "Synthetic"
    backend = "apple-raw" if sys.platform == "darwin" and "--libraw" not in sys.argv[2:] else "libraw"
    assert info["metadata"]["rawDecoder"] == ("Apple RAW / ImageIO" if backend == "apple-raw" else "LibRaw")
    preview = root / "preview.png"
    report = run("preview", "--input", source, "--width", "113", "--output", preview)
    assert report["decodeBackend"] == backend and not report["decodeFallback"]
    assert (report["width"], report["height"]) == (113, 85)
    if backend == "libraw":
        # A readable raster carrying a RAW suffix must not fall back to ImageIO.
        disguised = root / "not-a-camera.dng"
        disguised.write_bytes(preview.read_bytes())
        for args in (("inspect", disguised), ("preview", "--input", disguised, "--output", root / "invalid.png")):
            assert subprocess.run([cli, *args], cwd=root, capture_output=True).returncode != 0
        assert not (root / "invalid.png").exists()
    for linear in ("on", "off"):
        output = root / f"{linear}.tiff"
        report = run("raw", "convert", "--input", source, "--output", output,
                     "--raw-linear", linear, "--bit-depth", "16")
        assert report["decodeBackend"] == backend and not report["decodeFallback"]
        assert report["rawLinear"] == (linear == "on")
        meta = run("inspect", output)
        assert (meta["width"], meta["height"], meta["bitsPerChannel"]) == (WIDTH, HEIGHT, 16)
    samples = []
    for bias in (0, -1):
        output = root / f"{bias}.fits"
        run("raw", "convert", "--input", source, "--output", output,
            "--raw-linear", "on", "--raw-exposure-bias", str(bias))
        data = output.read_bytes()
        assert b"BITPIX  =                  -32" in data[:2880]
        samples.append(struct.unpack_from(">f", data, 2880 + 4 * (200 * WIDTH + 300))[0])
    # Core Image adjusts exposure during camera rendering. The CPU worker
    # applies an exact gain to the decoded linear samples.
    tolerance = .02 if backend == "apple-raw" else 1e-5
    assert samples[0] > 0 and math.isclose(samples[1], samples[0] / 2, rel_tol=tolerance), samples
    lights = [source, root / "2.dng", root / "3.dng"]
    for copy in lights[1:]:
        copy.write_bytes(source.read_bytes())
    recipe, out = root / "profile.txt", root / "analysis"
    recipe.write_text('PHOTONSTACK_DEEP_SKY_RECIPE 1\nregistration.mode "none"\n'
                      'selection.apply "off"\nselection.measure-stars "off"\n' +
                      ''.join(f'input {json.dumps(str(p), ensure_ascii=False)}\n' for p in lights), encoding="utf-8")
    subprocess.check_output([cli, "deep-sky", "--recipe", recipe, "--compute-backend", "cpu",
                             "--output-dir", out, "--analyze-only"], cwd=root)
    stages = json.loads((out / "performance.json").read_bytes())["stages"]
    raw = next(s for s in stages if s["name"] == "raw-decode")
    assert raw["executed"] and raw["wallSeconds"] > 0 and raw["backend"] == "cpu" and raw["gpuSeconds"] == 0, raw
    assert hashlib.sha256(source.read_bytes()).digest() == original
    if sys.platform == "darwin":
        check_stack(cli, root, apple_bands=backend == "apple-raw")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        check(Path(sys.argv[1]).resolve(), Path(directory))

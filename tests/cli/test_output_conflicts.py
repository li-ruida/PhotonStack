"""An image writer may replace an unrelated result, never a source or its alias."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

from test_channels import CLI, write


with tempfile.TemporaryDirectory(prefix="PhotonStack 原片 ") as directory:
    root = Path(directory)
    first, second, third = (root / f"亮场 {i}.fits" for i in range(3))
    for index, path in enumerate((first, second, third)):
        write(path, [index + i / 256 for i in range(64 * 64)], 64, 64)
    originals = {p: p.read_bytes() for p in (first, second, third)}

    def reject(*args):
        result = subprocess.run([CLI, *args], cwd=root, capture_output=True, encoding="utf-8", timeout=20)
        assert all(p.read_bytes() == data for p, data in originals.items()), args
        assert result.returncode == 1 and json.loads(result.stderr)["code"] == "OutputConflictsWithInput", (
            args, result.returncode, result.stderr)

    hard = root / "hard.fits"
    os.link(first, hard)
    aliases = [first.name, hard]
    link = root / "link.fits"
    try:
        link.symlink_to(first.name)
    except OSError as error:
        if getattr(error, "winerror", None) != 1314:
            raise
    else:
        aliases.append(link)
    for output in aliases:
        for name in ("preview", "crop --width 16 --height 16", "raw adjust", "develop", "stretch",
                     "curves", "denoise", "sharpen", "deconvolve", "local-contrast", "stars mask",
                     "stars reduce", "stars coma", "artifacts remove", "clouds remove", "meteors extract",
                     "background", "normalize", "color remove-green", "psf-match --cov-xx 1 --cov-yy 1 --cov-xy 0"):
            reject(*name.split(), "--input", first, "--output", output)
        reject("calibrate", "--light", first, "--output", output)
        for option in ("--dark", "--bias", "--flat"):
            reject("calibrate", "--light", second, option, first, "--output", output)
        reject("master", second, first, "--output", output)
        reject("normalize", "--input", second, "--reference", first, "--output", output)
        reject("protect-reconstruction", "--input", third, "--reference", second, "--mask", first, "--output", output)
        reject("meteors", "compose", "--base", second, "--layer", first, "--output", output)
        reject("meteors", "restore", "--base", first, "--source", second, "--output", output)
        reject("clouds", "temporal-remove", "--input", third, "--reference", second,
               "--reference", first, "--output", output)
        assert Path(output if isinstance(output, Path) else root / output).samefile(first)

    # Reject a late conflict before publishing the first frame of the batch.
    late = root / f"out-{second.stem}.tiff"
    os.link(first, late)
    reject("artifacts", "clean-sequence", "--prefix", "out-", "--output-format", "tiff",
           "--output-dir", root, first, second)
    assert not (root / f"out-{first.stem}.tiff").exists()
    assert late.samefile(first)

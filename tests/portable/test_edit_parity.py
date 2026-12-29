"""Print one digest of a shared FITS input and every desktop edit result."""
from hashlib import sha256
from pathlib import Path
import random
import struct
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "apps/PhotonStackDesktop"), str(ROOT / "tests/cli")]
from test_channels import CLI, write
from test_spectral_calibration import tiff16
from worker import Worker
import edit_jobs as jobs


def payload(path):
    if path.suffix == ".fits":
        return path.read_bytes()
    # TIFF writers use different strip layouts and ICC tags. Compare all
    # four channels in a fixed byte order, without reducing to 8 bits.
    assert path.suffix == ".tiff"
    width, height, channels, values = tiff16(path)
    assert (width, height, channels) == (128, 96, 4)
    assert len(values) == width * height * channels and min(values[3::4]) == 65535
    return struct.pack(f">{len(values)}H", *values)


def compare(worker, root):
    # Exact binary fractions with a few highlights and a broad green range.
    randomizer = random.Random(88)
    values = []
    for _ in range(128 * 96 * 3):
        sample = randomizer.randrange(6, 2048) if randomizer.randrange(100) > 5 else randomizer.randrange(3000, 4095)
        values.append(sample / 4096)
    source = root / "source.fits"
    write(source, values, 128, 96, {"NAXIS": 3, "NAXIS3": 3})
    original = source.read_bytes()
    digest = sha256(original)
    options = {
        "crop": {"x": "4", "y": "7", "width": "91", "height": "63"},
        "curves": {"points": "0:0,0.5:0.6,1:1"},
        "develop": {"stellar-balance": "off"},
        "stretch": {"mid": "0.31"},
    }
    for operation in sorted(jobs.OPERATIONS):
        path = root / (operation + jobs.extensions(operation, source, worker)[0])
        jobs.submit(worker, source, path, operation, options.get(operation, {}))
        part = sha256(payload(path))
        print(path.name, part.hexdigest(), file=sys.stderr)
        digest.update(path.name.encode("ascii"))
        digest.update(part.digest())
    assert source.read_bytes() == original
    return digest.hexdigest()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="PhotonStack 星图 ") as folder:
        print("edits=" + compare(Worker(CLI), Path(folder)))

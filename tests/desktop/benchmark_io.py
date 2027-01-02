"""Compare desktop overhead against another checkout using the same worker and fixtures."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
from pathlib import Path
from statistics import median
import sys
import tempfile
from threading import Barrier
from time import perf_counter
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]


def measure(label, operation):
    elapsed = []
    for i in range(8):
        start = perf_counter()
        operation()
        elapsed.append(1000 * (perf_counter() - start))
    print(f"{label}: {median(elapsed[1:]):.3f} ms")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("worker", type=Path)
    parser.add_argument("--desktop", type=Path, default=ROOT / "apps/PhotonStackDesktop")
    args = parser.parse_args()
    sys.path[:0] = [str(args.desktop), str(ROOT / "tests/cli")]
    with patch.object(sys, "argv", [__file__, str(args.worker)]):
        from test_channels import write
    import edit_replay
    from project import Project
    from worker import Worker

    worker = Worker(args.worker)
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp).resolve()
        frames = [root / f"亮场 {i}.fits" for i in range(1024)]
        for frame in frames:
            frame.touch()
        source = frames[0]
        values = [((i * 67 + 97) % 4033) / 4096 for i in range(256 * 192 * 3)]
        write(source, values, 256, 192, {"NAXIS": 3, "NAXIS3": 3})
        digest = hashlib.sha256(source.read_bytes()).hexdigest()
        package = root / "多帧.photonstack"
        project = Project(frames)
        project.save(package, worker.defaults)
        measure("settings", lambda: project.settings(worker.defaults))
        measure("open + settings", lambda: Project.open(package).settings(worker.defaults))
        measure("save revision", lambda: project.save(package, worker.defaults))
        assert Project.open(package).inputs == list(map(str, frames))

        recipe = edit_replay.Recipe(str(source), digest, (edit_replay.Step("crop-aspect", {}, native=True),))
        output = root / "重放.fits"
        reference = set()

        def replay():
            result = edit_replay.render(worker, recipe, source, output)
            reference.add(result["editOutputSHA256"])
            output.unlink()

        def previews():
            worker.thumbnails.clear()
            barrier = Barrier(6, timeout=10)

            def get(_):
                barrier.wait()
                return worker.thumbnail(source, 180, 120, with_version=True)

            assert len(set(pool.map(get, range(6)))) == 1

        with patch.object(worker, "query", wraps=worker.query) as query:
            measure("replay", replay)
            print("replay CLI calls", query.call_count / 8)
            query.reset_mock()
            with ThreadPoolExecutor(max_workers=6) as pool:
                measure("six concurrent previews", previews)
            print("preview CLI calls", query.call_count / 8)
        assert len(reference) == 1 and hashlib.sha256(source.read_bytes()).hexdigest() == digest
        print("replay SHA-256", reference.pop())


if __name__ == "__main__":
    main()

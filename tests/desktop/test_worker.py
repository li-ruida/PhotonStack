"""Drive the desktop client against the production worker, without a window server."""
from concurrent.futures import Future, ThreadPoolExecutor
import hashlib
import os
from pathlib import Path
import random
import struct
import sys
import tempfile
from threading import Event
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "apps/PhotonStackDesktop"))
from worker import Worker, quoted, recipe_text
from project_files import source_version, stamp


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).digest()


def light(path, seed):
    cards = ["SIMPLE  = T", "BITPIX  = 16", "NAXIS   = 2", "NAXIS1  = 96", "NAXIS2  = 64",
             "BZERO   = 32768", "BAYERPAT= 'GRBG'", "END"]
    header = "".join(x.ljust(80) for x in cards).encode().ljust(2880, b" ")
    rng = random.Random(seed)
    samples = b"".join(struct.pack(">h", rng.randrange(-31000, -30500)) for _ in range(96 * 64))
    path.write_bytes(header + samples + bytes(-len(samples) % 2880))


def previews(client, folder):
    path = folder / "预览 1.fit"
    light(path, 42)
    assert client.capabilities["previewFitHeight"] is True
    for width, height, expected in [(42, 64, 42), (500, 360, 96), (200, 11, 16), (96, 1, 1)]:
        target = folder / f"preview-{width}.png"
        client.query("preview", "--input", path, "--width", str(expected), "--output", target)
        with patch.object(client, "query", wraps=client.query) as query:
            for _ in range(2):
                assert client.thumbnail(path, width, height) == target.read_bytes()
            assert query.call_count == 1 and query.call_args[0][0] == "preview"
    before = client.thumbnail(path, 42, 64)
    other = folder / "替换.fit"
    light(other, 123)
    other.replace(path)
    assert client.thumbnail(path, 42, 64) != before
    with patch.dict(client.capabilities, {"previewFitHeight": False}):
        legacy = client.thumbnail(path, 42, 65)
    assert legacy == client.thumbnail(path, 42, 64)
    info = path.stat()
    light(path, 7)
    os.utime(path, ns=(info.st_atime_ns, info.st_mtime_ns))
    assert path.stat().st_size == info.st_size
    assert client.thumbnail(path, 42, 64) != legacy
    for width in range(5, 15):
        client.thumbnail(path, width, 64)
    assert len(client.thumbnails) == 8
    try:
        client.thumbnail(path, 0, 10)
        raise AssertionError("Invalid dimensions accepted")
    except ValueError:
        pass
    assert len(client.thumbnails) == 8


def coarse_clock(client, folder):
    # Both offsets were observed on the same Linux ARM64 guest.
    for offset, always_hash in ((0, False), (1, True)):
        path = folder / f"同一时钟刻度-{offset}.fit"
        light(path, 21)
        clock = SimpleNamespace(st_ctime_ns=1_798_889_701_632_000_000 + offset)
        generation = stamp(path.stat())
        with patch("project_files.stamp", return_value=generation), \
                patch("project_files.HASH_SOURCE_VERSIONS", always_hash), \
                patch("worker.source_version", lambda path, info=None: source_version(path, clock)):
            before, old = client.thumbnail(path, 32, 32, with_version=True)
            assert old == (digest(path).hex(), generation[1])
            light(path, 22)
            after, new = client.thumbnail(path, 32, 32, with_version=True)
            assert new == (digest(path).hex(), generation[1])
            assert old != new and before != after


def large_previews(client, folder):
    path = folder / "大图.fit"
    light(path, 77)
    with path.open("ab") as stream:
        stream.truncate((4 << 20) + 1)

    def render(command, *args):
        assert command == "preview"
        Path(args[-1]).write_bytes(b"preview")

    with patch("worker.HASH_SOURCE_VERSIONS", True), patch("project_files.HASH_SOURCE_VERSIONS", True), \
            patch.object(client, "query", side_effect=render) as calls:
        with patch("worker.source_version", side_effect=AssertionError("unnecessary browsing hash")):
            for _ in range(2):
                assert client.thumbnail(path, 32, 32) == b"preview"
        assert calls.call_count == 2
        for _ in range(2):
            _, version = client.thumbnail(path, 32, 32, with_version=True)
            assert version[0] == digest(path).hex()
        assert calls.call_count == 3


def shared_previews(client, folder):
    """Join identical work, including failure, but never join a different generation."""
    path = folder / "并发.fit"
    light(path, 5)
    query = client.query

    def launch(pool, width, fail):
        waiting = Event()

        class Tracked(Future):
            def result(self, timeout=None):
                waiting.set()
                return super().result(timeout=10)

        def preview(*args):
            assert waiting.wait(10), "duplicate preview was not coalesced"
            if fail:
                raise ValueError("synthetic failure")
            return query(*args)

        with patch("worker.Future", Tracked), patch.object(client, "query", side_effect=preview) as calls:
            a = pool.submit(client.thumbnail, path, width, 64)
            b = pool.submit(client.thumbnail, path, width, 64, with_version=True)
            if fail:
                for task in (a, b):
                    assert str(task.exception(timeout=15)) == "synthetic failure"
            else:
                assert a.result(timeout=15) == b.result(timeout=15)[0]
            assert calls.call_count == 1 and not client.pending_thumbnails

    with ThreadPoolExecutor(max_workers=2) as pool:
        launch(pool, 33, True)
        launch(pool, 33, False)  # Failed attempts cannot poison the retry.
        ready, resume = Event(), Event()

        def delay_first(*args):
            result = query(*args)
            if not ready.is_set():
                ready.set()
                assert resume.wait(10)
            return result

        with patch.object(client, "query", side_effect=delay_first):
            first = pool.submit(client.thumbnail, path, 40, 64)
            assert ready.wait(10)
            try:
                other = folder / "替换并发.fit"
                light(other, 6)
                other.replace(path)
                second = pool.submit(client.thumbnail, path, 40, 64).result(timeout=10)
            finally:
                resume.set()
            assert "更改" in str(first.exception(timeout=10))
        assert client.thumbnail(path, 40, 64) == second and not client.pending_thumbnails


def main():
    client = Worker(sys.argv[1])
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp) / "中文 目录"
        root.mkdir()
        previews(client, root)
        shared_previews(client, root)
        coarse_clock(client, root)
        large_previews(client, root)
        frames = [root / f"亮场 {i}.fit" for i in range(6)]
        for i, path in enumerate(frames):
            light(path, i)
        before = list(map(digest, frames))
        values = dict(client.defaults, **{"registration.mode": "none", "selection.measure-stars": "off",
                      "selection.apply": "off", "selection.sample-side": "32", "develop.stellar-balance": "off"})
        path = root / "配方.txt"
        client.export(path, values, frames)
        data = client.inspect(path)
        assert data["values"] == values and list(map(Path, data["inputs"])) == frames
        assert b"\r" not in path.read_bytes()
        windows = root / "Windows.txt"
        windows.write_bytes(path.read_bytes().replace(b"\n", b"\r\n"))
        assert client.inspect(windows) == data
        assert quoted('a"b\\c') == '"a\\"b\\\\c"'
        try:
            client.export(path, values, frames)
            raise AssertionError("replaced an existing recipe")
        except FileExistsError:
            assert path.read_text(encoding="utf-8") == recipe_text(client.schema, values, frames)
        try:
            client.export(root / "bad.txt", {**values, "registration.mode": "invalid"}, frames)
            raise AssertionError("exported an invalid recipe")
        except ValueError:
            assert not (root / "bad.txt").exists()
        events = []

        def run(mode, dest, **params):
            return client.run(mode, values, frames, root / dest, "cpu", events.append, **params)

        assert run("preflight", "预检")["lightCount"] == len(frames)
        assert not (root / "预检").exists()
        analysis = run("analyze", "筛选")
        assert analysis["analysisOnly"] and events
        values["selection.overrides"] = "keep,keep,reject,keep,auto,keep"
        reused = run("stack", "复用", cache=analysis["analysisCache"])
        fresh = run("stack", "全新")
        assert reused["analysisReused"] and reused["frames"] == fresh["frames"]
        assert reused["selectedCount"] == 5 and digest(reused["master"]) == digest(fresh["master"])
        assert before == list(map(digest, frames))
        assert not client.control(True)


if __name__ == "__main__":
    main()

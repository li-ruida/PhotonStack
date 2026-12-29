"""Exercise real CLI analyze -> changed decisions -> stack, without external data."""
import hashlib
import json
import math
import os
from pathlib import Path
import random
import struct
import subprocess
import sys
import tempfile
import time

cli = str(Path(sys.argv[1]).resolve())


def fits(path, frame, size=48):
    cards = ["SIMPLE  =                    T", "BITPIX  =                  -32", "NAXIS   =                    2",
             f"NAXIS1  = {size:20}", f"NAXIS2  = {size:20}", "END"]
    header = "".join(x.ljust(80) for x in cards).encode().ljust(2880, b" ")
    rng = random.Random(10 + frame)
    pixels = b"".join(struct.pack(">f", 100 + frame + rng.random()) for _ in range(size * size))
    path.write_bytes(header + pixels + bytes((-len(pixels)) % 2880))


def invoke(recipe, output, *extra, backend="cpu", allowance=None, storage=None):
    environment = os.environ.copy()
    if storage:
        environment["PHOTONSTACK_SOURCE_STORAGE"], environment["PHOTONSTACK_WORK_STORAGE"] = storage
    if allowance is not None:
        environment["PHOTONSTACK_OPTIONAL_MEMORY_BYTES"] = str(allowance)
    process = subprocess.run([cli, "deep-sky", "--recipe", str(recipe), "--output-dir", str(output),
                              "--compute-backend", backend, *map(str, extra)], capture_output=True, text=True,
                             env=environment)
    assert process.returncode == 0, process.stdout + process.stderr
    events = [json.loads(line) for line in process.stdout.splitlines()]
    report = json.loads((output / "report.json").read_text())
    assert report == events[-1] and report["success"]
    return report, events


def control_run(recipe, output, action):
    # Queue pause before launch, so even this tiny fixture cannot pass the first
    # checkpoint. Keep the pipe open on resume to verify idle reads never block.
    env = dict(os.environ, PHOTONSTACK_WORKER_CONTROL="stdin-v1", PHOTONSTACK_PROGRESS="1")
    env.pop("PHOTONSTACK_RAW_REVIEW", None)
    if action == "disabled":
        del env["PHOTONSTACK_WORKER_CONTROL"]
    read_fd, write_fd = os.pipe()
    with os.fdopen(read_fd, "rb") as reader, os.fdopen(write_fd, "wb", buffering=0) as writer:
        writer.write(b"P")
        with tempfile.TemporaryFile() as log:
            process = subprocess.Popen([cli, "deep-sky", "--recipe", recipe, "--output-dir", output,
                                        "--compute-backend", "cpu", "--analyze-only"],
                                       env=env, stdin=reader, stdout=log, stderr=subprocess.PIPE)
            try:
                if action != "disabled":
                    deadline = time.monotonic() + 10
                    while not os.fstat(log.fileno()).st_size and process.poll() is None:
                        assert time.monotonic() < deadline, "Missing worker start event"
                        time.sleep(0.01)
                    time.sleep(0.1)
                    assert process.poll() is None and not output.exists(), "Worker bypassed pause"
                    if action == "disconnect":
                        writer.close()
                    else:
                        writer.write(b"P" * 70 + b"R")
                _, errors = process.communicate(timeout=15)
                assert process.returncode == 0, errors
            finally:
                if process.poll() is None:
                    process.kill()
                    process.communicate()
    return json.loads((output / "report.json").read_text())


def plan(output):
    return json.loads((output / "performance.json").read_text())["executionPlan"]


with tempfile.TemporaryDirectory(prefix="PhotonStack 缓存契约 空格 ") as temporary:
    root = Path(temporary)
    inputs = [root / f"原片 {i}.fits" for i in range(6)]
    for i, path in enumerate(inputs):
        fits(path, i)
    # Include bytes after the data unit. Cold decode and standalone cache
    # validation must compute the same digest over the complete file.
    with inputs[0].open("ab") as stream:
        stream.write(bytes(2880))
    before = [hashlib.sha256(p.read_bytes()).hexdigest() for p in inputs]
    recipe = root / "配方.txt"
    settings = ('PHOTONSTACK_DEEP_SKY_RECIPE 1\nregistration.mode "none"\nselection.measure-stars "off"\n'
                'selection.apply "off"\nselection.sample-side "32"\ndevelop.stellar-balance "off"\n')
    recipe.write_text(settings + ''.join(f'input {json.dumps(str(p), ensure_ascii=False)}\n' for p in inputs))
    analysis, _ = invoke(recipe, root / "分析", "--analyze-only")
    for action in ("resume", "disconnect", "disabled"):
        controlled = control_run(recipe, root / action, action)
        assert controlled["success"] and controlled["frames"] == analysis["frames"]
    preview = root / "中文 预览.png"
    result = json.loads(subprocess.check_output(
        [cli, "preview", "--input", inputs[0], "--output", preview, "--width", "24"]))
    assert result["decodeBackend"] == "fits" and Path(result["output"]) == preview and preview.is_file()
    io = json.loads((root / "分析" / "performance.json").read_text())["io"]
    assert io["hashedBytes"] == io["fusedHashBytes"] == sum(path.stat().st_size for path in inputs)
    assert plan(root / "分析")["task"] == "analyze" and plan(root / "分析")["combinePreference"] is None
    cache = Path(analysis["analysisCache"])
    assert analysis["analysisCacheStatus"] == "written" and cache.is_file()
    assert Path(str(cache) + ".sha256").is_file()
    recipe.write_text(recipe.read_text() + 'selection.overrides "reject,keep,auto,reject,keep,keep"\n')
    stacked, events = invoke(recipe, root / "复用堆栈", "--analysis-cache", cache)
    assert plan(root / "复用堆栈")["validateCandidate"]
    assert stacked["analysisReused"] and stacked["analysisCacheStatus"] == "hit"
    assert json.loads((root / "复用堆栈" / "performance.json").read_text())["io"]["fusedHashBytes"] == 0
    assert stacked["inputCount"] == 6 and stacked["selectedCount"] == 4
    stages = [x.get("stage") for x in events]
    assert "analysis-cache-reuse" in stages and "measure" not in stages and "align" not in stages
    cold, _ = invoke(recipe, root / "冷启动堆栈")
    for backend in ("auto", "cpu", "metal"):
        destination = root / "预检"
        estimate = json.loads(subprocess.check_output([cli, "deep-sky", "--recipe", recipe, "--preflight",
                                                      "--compute-backend", backend, "--output-dir", destination]))
        predicted = estimate["executionPlan"]
        assert not destination.exists() and predicted["requestedBackend"] == backend
        if backend == "cpu":
            assert predicted == plan(root / "冷启动堆栈")
            assert predicted["task"] == "stack" and predicted["analysisCache"] == "eligible"
            assert not predicted["validateCandidate"] and predicted["registrationBackend"] is None
        if predicted["deviceUnavailable"]:
            assert predicted["combinePreference"] == "cpu" and predicted["analysisCache"] == "eligible"
    assert not cold["analysisReused"] and cold["selectedCount"] == 4
    for name, options in (("serial", []), ("serial-reuse", ["--analysis-cache", cache])):
        directory = root / name
        limited, _ = invoke(recipe, directory, *options, allowance=0, storage=("network", "hdd"))
        assert limited["analysisReused"] == bool(options)
        profile = json.loads((directory / "performance.json").read_text())
        resources = profile["resources"]
        assert profile["io"]["sourceStorage"] == "network" and profile["io"]["workStorage"] == "hdd"
        assert resources["readers"] == 1
        assert profile["peakAnalysisFrames"] <= 1 and profile["io"]["peakRetainedBytes"] == 0
        assert profile["io"]["spillFrames"] >= 4 and profile["io"]["residentFrames"] == 0
        assert all(resources[k] == 0 for k in ("analysisBudget", "retainedLimit", "transientBytes",
                                              "stackBudget", "residentAtCombine", "readAheadLimit", "bufferedBytes"))
        assert not (directory / ".aligned-work").exists()
        for key in ("master", "backgroundMaster", "developed", "rejectionHigh", "rejectionLow"):
            assert Path(limited[key]).read_bytes() == Path(cold[key]).read_bytes(), key
        for key in ("frames", "referenceIndex", "crop"):
            assert limited[key] == cold[key], key
    for key in ("master", "backgroundMaster", "developed", "rejectionHigh", "rejectionLow"):
        assert Path(stacked[key]).read_bytes() == Path(cold[key]).read_bytes(), key
    for key in ("frames", "referenceIndex", "crop"):
        assert stacked[key] == cold[key], key
    finished, _ = invoke(recipe, root / "母片显影", "--from-master", stacked["master"])
    assert plan(root / "母片显影")["task"] == "finish-master"
    assert plan(root / "母片显影")["analysisCache"] == "not-applicable"
    assert finished["masterReused"] and finished["inputCount"] == len(finished["frames"]) == 0
    assert finished["selectedCount"] == 0 and finished["recipe"] == stacked["recipe"]
    assert json.loads((root / "母片显影" / "performance.json").read_text())["inputCount"] == 0
    stamp = inputs[0].stat()
    with inputs[0].open("r+b") as stream:
        stream.seek(-1, os.SEEK_END)
        stream.write(b"X")
    os.utime(inputs[0], ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
    changed, _ = invoke(recipe, root / "末尾变化", "--analyze-only", "--analysis-cache", cache)
    assert changed["analysisCacheStatus"] == "miss" and not changed["analysisReused"]
    with inputs[0].open("r+b") as stream:
        stream.seek(-1, os.SEEK_END)
        stream.write(b"\0")
    os.utime(inputs[0], ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
    Path(str(cache) + ".sha256").unlink()
    fallback, events = invoke(recipe, root / "丢失校验", "--analyze-only", "--analysis-cache", cache)
    assert not fallback["analysisReused"] and fallback["analysisCacheStatus"] == "miss"
    assert any(x.get("stage") == "measure" for x in events)
    assert [hashlib.sha256(p.read_bytes()).hexdigest() for p in inputs] == before
    for flags in (["--preflight"], ["--from-master", stacked["master"]]):
        rejected = subprocess.run([cli, "deep-sky", "--recipe", str(recipe), "--output-dir", str(root / "invalid"),
                                   "--analysis-cache", str(cache), *flags], capture_output=True, text=True)
        assert rejected.returncode != 0 and not (root / "invalid").exists()
print("CLI analysis-cache: Unicode paths, receipt, changed selection, exact master, missing receipt fallback and conflicts PASS")

with tempfile.TemporaryDirectory(prefix="PhotonStack-packed-") as temporary:
    root = Path(temporary)
    lights = [root / f"light-{i}.fits" for i in range(6)]
    for i, path in enumerate(lights):
        fits(path, i, size=288)
    recipe = root / "recipe"
    recipe.write_text(settings + "".join(f"input {json.dumps(str(p))}\n" for p in lights))
    mixed, _ = invoke(recipe, root / "mixed", allowance=12 << 20, storage=("ssd", "network"))
    spilled, _ = invoke(recipe, root / "disk", allowance=0)
    profile = json.loads((root / "mixed" / "performance.json").read_text())
    io, resources = profile["io"], profile["resources"]
    assert io["sourceStorage"] == "local" and io["workStorage"] == "network"
    assert io["spillFrames"] > 0 and io["spillFrames"] + io["residentFrames"] == len(lights)
    if resources["retainedLimit"] >= 288 * 288 * 16:
        assert io["packedResidentFrames"] == io["residentFrames"] > 0
        assert 0 < io["packedResidentBytes"] == resources["residentAtCombine"] <= resources["retainedLimit"]
    assert resources["bufferedBytes"] <= resources["readAheadLimit"]
    for key in ("master", "backgroundMaster", "developed", "rejectionHigh", "rejectionLow"):
        assert Path(mixed[key]).read_bytes() == Path(spilled[key]).read_bytes(), key
    assert mixed["frames"] == spilled["frames"]
    assert not (root / "mixed" / ".aligned-work").exists()


def star_field():
    """A small registered sequence at the first automatic Metal frame count."""
    size = 144
    cards = ["SIMPLE  =                    T", "BITPIX  =                  -32", "NAXIS   =                    2",
             f"NAXIS1  = {size:20}", f"NAXIS2  = {size:20}", "END"]
    header = "".join(x.ljust(80) for x in cards).encode().ljust(2880, b" ")
    rng = random.Random(51)
    samples = [100 + rng.random() * 0.01 for _ in range(size * size)]
    for star in range(48):
        cx, cy = rng.randrange(10, size - 10), rng.randrange(10, size - 10)
        for y in range(cy - 4, cy + 5):
            for x in range(cx - 4, cx + 5):
                samples[y * size + x] += (100 + star) * math.exp(-((x - cx)**2 + (y - cy)**2) / 3)
    pixels = struct.pack(f">{len(samples)}f", *samples)
    return header + pixels + bytes((-len(pixels)) % 2880)


with tempfile.TemporaryDirectory(prefix="PhotonStack-automatic-") as temporary:
    root = Path(temporary)
    image = star_field()
    lights = [root / f"light-{i}.fits" for i in range(64)]
    for path in lights:
        path.write_bytes(image)
    recipe = root / "recipe"
    recipe.write_text('PHOTONSTACK_DEEP_SKY_RECIPE 1\nregistration.mode "similarity"\n'
                      'registration.minimum-matches "4"\nregistration.interpolation "bicubic"\n'
                      'decode.demosaic "malvar-guarded"\nstack.method "winsorized"\n'
                      'selection.apply "off"\nselection.sample-side "32"\n' +
                      ''.join(f'input {json.dumps(str(p), ensure_ascii=False)}\n' for p in lights), encoding="utf-8")
    estimate = json.loads(subprocess.check_output([cli, "deep-sky", "--recipe", recipe, "--preflight",
                                                  "--output-dir", root, "--compute-backend", "auto"]))["executionPlan"]
    measured, _ = invoke(recipe, root / "measure", "--analyze-only", backend="auto")
    assert measured["analysisCacheStatus"] == "written"
    result, _ = invoke(recipe, root / "stack", "--analysis-cache", measured["analysisCache"], backend="auto")
    actual = plan(root / "stack")
    assert {**actual, "validateCandidate": False} == estimate
    compiled = json.loads(subprocess.check_output([cli, "capabilities", "--json"]))["compiledBackends"]
    if "metal" not in compiled or estimate["deviceUnavailable"]:
        assert estimate["registrationBackend"] == "cpu" and actual["validateCandidate"]
        assert result["analysisReused"] and result["analysisCacheStatus"] == "hit"
        cold, _ = invoke(recipe, root / "cpu")
        for key in ("master", "backgroundMaster", "developed", "rejectionHigh", "rejectionLow"):
            assert Path(result[key]).read_bytes() == Path(cold[key]).read_bytes(), key
    else:
        assert estimate["registrationBackend"] == "metal" and not actual["validateCandidate"]
        assert not result["analysisReused"] and result["analysisCacheStatus"] == "unsupported"
    recipe.write_text(recipe.read_text().replace('stack.method "winsorized"',
                                                  'stack.method "average"\nstack.rejection-maps "off"'))
    streamed, _ = invoke(recipe, root / "stream", storage=("hdd", "network"))
    profile = json.loads((root / "stream" / "performance.json").read_text())
    assert profile["peakAnalysisFrames"] <= 2 and profile["io"]["spillFrames"] == 0
    if profile["resources"]["retainedLimit"] >= 64 * 144 * 144 * 16 and not profile["resources"]["evictedBytes"]:
        assert profile["io"]["lightReads"] == len(lights)
    serial, _ = invoke(recipe, root / "stream-serial", allowance=0)
    for key in ("master", "backgroundMaster", "developed"):
        assert Path(streamed[key]).read_bytes() == Path(serial[key]).read_bytes(), key
    assert streamed["frames"] == serial["frames"]
print("CLI automatic 64-frame registration, preflight and cache policy PASS")

"""Exercise real CLI analyze -> changed decisions -> stack, without external data."""
import hashlib
import json
from pathlib import Path
import random
import struct
import subprocess
import sys
import tempfile

cli = str(Path(sys.argv[1]).resolve())


def fits(path, frame):
    cards = ["SIMPLE  =                    T", "BITPIX  =                  -32", "NAXIS   =                    2",
             "NAXIS1  =                   48", "NAXIS2  =                   48", "END"]
    header = "".join(x.ljust(80) for x in cards).encode().ljust(2880, b" ")
    rng = random.Random(10 + frame)
    pixels = b"".join(struct.pack(">f", 100 + frame + rng.random()) for _ in range(48 * 48))
    path.write_bytes(header + pixels + bytes((-len(pixels)) % 2880))


def invoke(recipe, output, *extra):
    process = subprocess.run([cli, "deep-sky", "--recipe", str(recipe), "--output-dir", str(output),
                              "--compute-backend", "cpu", *map(str, extra)], capture_output=True, text=True)
    assert process.returncode == 0, process.stdout + process.stderr
    events = [json.loads(line) for line in process.stdout.splitlines()]
    report = json.loads((output / "report.json").read_text())
    assert report == events[-1] and report["success"]
    return report, events


with tempfile.TemporaryDirectory(prefix="PhotonStack 缓存契约 空格 ") as temporary:
    root = Path(temporary)
    inputs = [root / f"原片 {i}.fits" for i in range(6)]
    for i, path in enumerate(inputs):
        fits(path, i)
    before = [hashlib.sha256(p.read_bytes()).hexdigest() for p in inputs]
    recipe = root / "配方.txt"
    settings = ('PHOTONSTACK_DEEP_SKY_RECIPE 1\nregistration.mode "none"\nselection.measure-stars "off"\n'
                'selection.apply "off"\nselection.sample-side "32"\ndevelop.stellar-balance "off"\n')
    recipe.write_text(settings + ''.join(f'input {json.dumps(str(p), ensure_ascii=False)}\n' for p in inputs))
    analysis, _ = invoke(recipe, root / "分析", "--analyze-only")
    cache = Path(analysis["analysisCache"])
    assert analysis["analysisCacheStatus"] == "written" and cache.is_file()
    assert Path(str(cache) + ".sha256").is_file()
    recipe.write_text(recipe.read_text() + 'selection.overrides "reject,keep,auto,reject,keep,keep"\n')
    stacked, events = invoke(recipe, root / "复用堆栈", "--analysis-cache", cache)
    assert stacked["analysisReused"] and stacked["analysisCacheStatus"] == "hit"
    assert stacked["inputCount"] == 6 and stacked["selectedCount"] == 4
    stages = [x.get("stage") for x in events]
    assert "analysis-cache-reuse" in stages and "measure" not in stages and "align" not in stages
    cold, _ = invoke(recipe, root / "冷启动堆栈")
    assert not cold["analysisReused"] and cold["selectedCount"] == 4
    assert Path(stacked["master"]).read_bytes() == Path(cold["master"]).read_bytes()
    finished, _ = invoke(recipe, root / "母片显影", "--from-master", stacked["master"])
    assert finished["masterReused"] and finished["inputCount"] == len(finished["frames"]) == 0
    assert finished["selectedCount"] == 0 and finished["recipe"] == stacked["recipe"]
    assert json.loads((root / "母片显影" / "performance.json").read_text())["inputCount"] == 0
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

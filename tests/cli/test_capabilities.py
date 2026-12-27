"""Capability discovery must work before a workspace or image exists."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

cli = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory() as cwd:
    def query(*args, progress="0", valid=True):
        p = subprocess.run([cli, *args], cwd=cwd, capture_output=True, text=True,
                           env={**os.environ, "PHOTONSTACK_PROGRESS": progress})
        assert (p.returncode == 0) == valid, (p.stdout, p.stderr)
        return p.stdout

    data = json.loads(query("capabilities", "--json"))
    assert data["version"] == data["taskVersion"] == 1 and data["command"] == "capabilities"
    assert data["engineVersion"] == (Path(__file__).resolve().parents[2] / "VERSION").read_text().strip()
    assert data["deepSkyRecipeVersion"] == json.loads(query("deep-sky", "schema"))["version"]
    assert "cpu" in data["compiledBackends"] and "zlib" in data["xisfDecompression"]
    assert "fits" in data["imageWrite"] and "fits" in data["imageRead"]
    assert "raw" not in data["imageWrite"]
    if sys.platform == "darwin":
        assert "metal" in data["compiledBackends"] and data["workerControl"] == "stdin-v1"
        assert "raw" in data["imageRead"] and "tiff" in data["imageWrite"]
    else:
        assert data["compiledBackends"] == ["cpu"]
        assert set(data["imageRead"]) == {"fits", "png", "tiff", "jpeg", "raw"}
        assert set(data["imageWrite"]) == {"fits", "png", "tiff", "jpeg"}
        assert data["workerControl"] == (None if sys.platform == "win32" else "stdin-v1")
    events = [json.loads(line) for line in query("capabilities", "--json", progress="1").splitlines()]
    assert [e for e in events if e["type"] == "complete"] == [data]
    query("capabilities", "--json", "--output", "unused", valid=False)
    assert not list(Path(cwd).iterdir())

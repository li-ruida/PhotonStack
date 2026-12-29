"""Exercise the image command registry, shared row writer and batch names."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

from test_channels import CLI, read, run, write


def messages(text):
    decoder = json.JSONDecoder()
    while text.strip():
        value, end = decoder.raw_decode(text.lstrip())
        yield value
        text = text.lstrip()[end:]


with tempfile.TemporaryDirectory(prefix="PhotonStack 命令 ") as folder:
    root = Path(folder)
    first, second = root / "light.fits", root / "light-2.fits"
    samples = [100 + i % 71 for i in range(64 * 64)]
    write(first, samples, 64, 64)
    write(second, [v + 8 for v in samples], 64, 64)
    originals = first.read_bytes(), second.read_bytes()

    def reject_overwrite(*args):
        result = subprocess.run([CLI, *args], cwd=root, capture_output=True, text=True)
        assert (first.read_bytes(), second.read_bytes()) == originals
        assert result.returncode == 1 and json.loads(result.stderr)["code"] == "OutputConflictsWithInput", result

    reject_overwrite("stack", "--output", second, first, second)
    reject_overwrite("stack", "--output", first.name, "--input", root)
    reject_overwrite("stack", "--output", second, "--align", "translation", "--alignment-reference", second, first)
    reject_overwrite("mosaic", "--output", first.name, first, second)
    reject_overwrite("drizzle", "--output", second, first, second)
    for target in (first, second):
        reject_overwrite("register", "--output", target, "--reference", first, "--moving", second)

    alias = root / "alias.fits"
    os.link(second, alias)
    reject_overwrite("stack", "--output", alias, first, second)
    assert alias.samefile(second)
    alias.unlink()
    try:
        alias.symlink_to(second.name)
    except OSError as error:
        if getattr(error, "winerror", None) != 1314:  # Windows may require symlink privileges.
            raise
    else:
        reject_overwrite("stack", "--output", alias, first, second)
        reject_overwrite("stack", "--output", second, first, alias)
        assert alias.is_symlink() and alias.samefile(second)
        alias.unlink()

    # A later output aliasing the reference must fail before the first write.
    batch = ("register-batch", "--reference", first, "--output-format", "fits", "--output-dir", root)
    ref_output = root / "aligned-light.fits"
    moving_output = root / "aligned-light-2.fits"
    os.link(first, moving_output)
    reject_overwrite(*batch, first, second)
    assert not ref_output.exists() and moving_output.samefile(first)
    moving_output.unlink()
    os.link(second, ref_output)
    reject_overwrite(*batch, second)
    assert ref_output.samefile(second)
    ref_output.unlink()
    result = run(*batch, first)
    assert result["frames"] == 1 and result["items"][0]["reference"] and ref_output.is_file()

    output = root / "master.fits"
    output.write_bytes(b"unrelated previous output")
    proc = subprocess.run([CLI, "stack", "--output", output, first, second],
                          env=dict(os.environ, PHOTONSTACK_PROGRESS="1"),
                          check=True, capture_output=True, text=True)
    events = list(messages(proc.stdout))
    assert events[0]["stage"] == "start" and events[-1]["stage"] == "complete"
    writes = [event for event in events if event.get("stage") == "write"]
    assert writes[0]["progress"] == 0.91 and writes[-1]["progress"] == 0.99
    assert writes[-1]["step"] == writes[-1]["total"] == 64
    assert events[-2]["command"] == "stack" and events[-2]["frames"] == 2
    _, planes = read(output)
    assert all(values == tuple(v + 4 for v in samples) for values in planes[:3])

    # A genuine suffixed name can preempt the second occurrence of "light".
    directory = root / "clean"
    report = run("artifacts", "clean-sequence", "--output-dir", directory,
                 first, second, first, second, first)
    names = ["light", "light-2", "light-3", "light-2-2", "light-4"]
    paths = [Path(entry["output"]) for entry in report["items"]]
    assert paths == [directory / f"clean-{name}.tiff" for name in names]
    assert all(path.is_file() for path in paths)
    assert (first.read_bytes(), second.read_bytes()) == originals

    # A bad number in one step must retain its diagnostic and stop replay.
    workflow = root / "workflow.txt"
    workflow.write_text('preview --width nan\nstack --output skipped.fits light.fits light-2.fits\n')
    failed = subprocess.run([CLI, "run", workflow], cwd=root, capture_output=True, text=True)
    assert failed.returncode == 1 and not (root / "skipped.fits").exists()
    assert [e["code"] for e in messages(failed.stderr)] == ["ArgumentInvalid", "WorkflowStepFailed"]

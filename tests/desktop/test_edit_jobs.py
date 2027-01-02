"""Run the desktop edit adapter against the production worker without a GUI."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from unittest.mock import patch

from test_worker import Worker, digest
import edit_jobs as jobs

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "cli"))
with patch.object(sys, "argv", [__file__, sys.argv[1]]):
    from test_channels import read, write
with patch.object(sys, "argv", [__file__, sys.argv[1]]):
    from test_fits_export import write_fixture


def rejected(*args, expected=ValueError, **kwargs):
    try:
        jobs.submit(*args, **kwargs)
    except expected as error:
        assert str(error)
        return error
    raise AssertionError("Expected failure")


def edits(worker, root):
    source = root / "线性原片.fit"
    samples = [i * .125 - 3.5 for i in range(96 * 64)]
    write(source, samples, 96, 64)
    positive = root / "非负原片.fits"
    write(positive, [v + 4 for v in samples], 96, 64)
    before = digest(source)
    cases = {
        "crop": {"x": "2", "y": "0", "width": "53", "height": "32"},
        "crop-aspect": {"aspect": "1:1"}, "curves": {"channel": "luminance"},
        "denoise": {"amount": "0", "chroma-amount": "0"},
        "sharpen": {"amount": "0"}, "local-contrast": {"amount": "0"},
        "deconvolve": {"iterations": "2"}, "remove-green": {"amount": "0"},
        "auto-stretch": {}, "stretch": {"white": "800"}, "develop": {"stellar-balance": "off"},
    }
    assert set(cases) | {"export", "fits-original"} == jobs.OPERATIONS.keys()
    for operation, options in cases.items():
        path = root / (operation + jobs.extensions(operation, source)[0])
        frame = positive if operation == "deconvolve" else source
        result = jobs.submit(worker, frame, path, operation, options)
        assert result.path == path and result.report["output"] == str(path)
        assert options.items() <= result.values.items()
        assert result.label == jobs.OPERATIONS[operation] and result.summary
        info = worker.query("inspect", path)
        if operation in ("stretch", "auto-stretch", "develop"):
            assert path.suffix == ".tiff" and info["bitsPerChannel"] == 16
        else:
            assert path.suffix == ".fits" and info["bitsPerChannel"] == 32
            header, planes = read(path)
            if operation == "crop":
                expected = tuple(samples[y * 96 + x] for y in range(32) for x in range(2, 55))
                assert planes[0] == expected and min(expected) < 0 and max(expected) > 1
            elif operation == "crop-aspect":
                assert header["NAXIS1"] == header["NAXIS2"] == "64"
            elif operation in ("curves", "remove-green"):
                assert result.report["valueDomain"] == "scientific-display-bridge"
            else:
                assert result.report["clampOutput"] is False
                if operation != "deconvolve":
                    assert planes[0] == tuple(samples)
    image = root / "develop.tiff"
    display = jobs.submit(worker, image, root / "去绿.tif", "remove-green",
                          {"green-method": "average-neutral", "green-threshold": "0", "preserve-lightness": "on"})
    assert display.report["valueDomain"] == "display" and worker.query("inspect", display.path)["bitsPerChannel"] == 16
    # ProcessingParameters and CLIProcessingService use these defaults in Swift.
    direct = root / "默认降噪参数.fits"
    worker.query("denoise", "--input", source, "--output", direct, "--amount", "0.4",
                 "--chroma-amount", "0.55", "--radius", "1")
    default = jobs.submit(worker, source, root / "默认降噪.fits", "denoise", {})
    assert digest(default.path) == digest(direct)
    assert digest(source) == before
    return source


def scientific_values(worker, root):
    source = root / "物理量.fit"
    write_fixture(source, [[-2, 0, 1, 4, 32767]], {"BSCALE": "0.25", "BZERO": "-0.5", "BUNIT": "'mJy'"},
                  integer=True)
    before = digest(source)
    for operation in ("crop", "curves", "remove-green"):
        product = jobs.submit(worker, source, root / f"保留数值-{operation}.fits", operation, {})
        header, planes = read(product.path)
        assert header["BITPIX"] == "-32" and planes[0] == (-1, -.5, -.25, .5, 8191.25)
        assert "BUNIT" not in header and "BUNIT" in product.summary
    assert digest(source) == before
    write_fixture(source, [[float("nan"), .125, -.5]])
    product = jobs.submit(worker, source, root / "无效像素.fits", "crop", {})
    _, planes = read(product.path)
    assert planes[0][1:] == (.125, -.5) and planes[3] == (0, 1, 1)

    # A crop of display FITS through the ordinary writer would turn 0.5 into ~0.214.
    for profile in ("SRGB-DISPLAY", "UNKNOWN"):
        write_fixture(source, [[.25, .5, .75]] * 3, {"PSCOLOR": f"'{profile}'"})
        before = digest(source)
        blocked = root / "拒绝隐式转换.fits"
        assert profile in str(rejected(worker, source, blocked, "crop", {})) and not blocked.exists()
        copied = jobs.submit(worker, source, root / f"{profile}.fits", "fits-original", {})
        assert digest(copied.path) == digest(source) == before


def rounding_boundaries(worker, root):
    # Exactly representable inputs. The original arm64 results change by
    # one or two binary32 steps if a multiply is rounded before the add.
    source = root / "rounding.fit"
    colors = [(464, 1082, 1101), (56, 427, 342), (1426, 1095, 146)] * 16
    write(source, [rgb[c] / 4096 for c in range(3) for rgb in colors], extra={"NAXIS": 3, "NAXIS3": 3})
    cases = [
        ("curves", {"points": "0:0,0.5:0.6,1:1"}, ["0x1.5214e6p-2"]),
        ("remove-green", {}, ["0x1.d02b42p-3", "0x1.16cccep-4", "0x1.ff2d3ap-3"]),
    ]
    for operation, values, expected in cases:
        result = jobs.submit(worker, source, root / f"rounding-{operation}.fits", operation, values)
        green = read(result.path)[1][1]
        assert green[:len(expected)] == tuple(map(float.fromhex, expected)), (operation, green[:3])
    # Cancellation in the inverse display mapping. Rounding the product
    # before subtracting the offset loses the entire second sample.
    tiny = root / "tiny.fits"
    write(tiny, [float.fromhex("-0x1.fffdfep-1"), float.fromhex("0x1.fffffep-17")], 2, 1)
    mapped = jobs.submit(worker, tiny, root / "tiny-result.fits", "curves",
                         {"points": "0:0,1:0.9999847412109375"})
    assert read(mapped.path)[1][0][1] == 2.0 ** -56


def exports(worker, root):
    source = root / "科学母片.FITS"
    extra = b"XTENSION= 'IMAGE   '".ljust(80) + b"BITPIX  = 8".ljust(80) + b"NAXIS   = 0".ljust(80)
    extra += b"PCOUNT  = 0".ljust(80) + b"GCOUNT  = 1".ljust(80) + b"END"
    write_fixture(source, [[-2, 0, .125, .875, 3]], {"BUNIT": "'mJy'"}, extra=extra.ljust(2880))
    original = source.read_bytes()
    with patch.dict(worker.capabilities, imageWrite=["fits", "png"]):
        assert jobs.extensions("export", source, worker) == (".png", *jobs.FITS)
        rejected(worker, source, root / "无编码器.heic", "export", {})
    with patch.dict(worker.capabilities, imageWrite=["heif"]):
        assert jobs.extensions("export", source, worker) == (".heic", ".heif", ".hif")
    with patch.object(jobs, "hash_file", wraps=jobs.hash_file) as hashed:
        copy = jobs.submit(worker, source, root / "完整副本.fts", "fits-original", {}, record=True)
        assert hashed.call_count == 1 and copy.input_digest == copy.output_digest == digest(source).hex()
    assert copy.path.read_bytes() == original and copy.report["sourceSHA"] == digest(source).hex()
    primary = jobs.submit(worker, source, root / "主图像.fits", "export", {})
    header, planes = read(primary.path)
    assert header["BITPIX"] == "-32" and header["BUNIT"].strip("' ") == "mJy"
    assert planes[0] == (-2, 0, .125, .875, 3) and primary.report["primaryOnly"]

    output = root / "需确认.tiff"
    params = (worker, source, output, "export", {})
    checked = worker.capabilities.get("fitsCheckedExport") is True
    with patch.object(worker, "query", wraps=worker.query) as query:
        approval = rejected(*params, expected=jobs.ApprovalRequired)
        assert query.call_count == 1
        assert ("--preflight-or-export" if checked else "--preflight") in query.call_args.args
    assert not output.exists() and approval.report["range"]["clipped"] == 2
    assert approval.source_sha == copy.report["sourceSHA"]
    write_fixture(source, [[0, .5, 1]])
    rejected(*params, approved_sha=approval.source_sha)
    assert not output.exists()
    source.write_bytes(original)
    with patch.object(worker, "query", wraps=worker.query) as query:
        result = jobs.submit(*params, approved_sha=approval.source_sha)
        assert query.call_count == (1 if checked else 2)
        assert "--allow-clipping" in query.call_args.args and approval.source_sha in query.call_args.args
    assert result.report["clippingApproved"] is True and result.values["bit-depth"] == "16"
    assert result.report["range"] == approval.report["range"]
    assert worker.query("inspect", output)["bitsPerChannel"] == 16
    assert source.read_bytes() == original

    normalized = root / "归一化.fits"
    write_fixture(normalized, [[.25, .5, .75]])
    with patch.object(worker, "query", wraps=worker.query) as query:
        direct = jobs.submit(worker, normalized, root / "安全.tiff", "export", {})
        assert query.call_count == (1 if checked else 2)
    with patch.dict(worker.capabilities, {"fitsCheckedExport": False}):
        with patch.object(worker, "query", wraps=worker.query) as query:
            fallback = jobs.submit(worker, normalized, root / "兼容.tiff", "export", {})
            assert query.call_count == 2 and "--preflight" in query.call_args_list[0].args
    assert direct.path.read_bytes() == fallback.path.read_bytes()
    assert direct.report == dict(fallback.report, output=str(direct.path))
    if checked:
        query = worker.query

        def wrong_range(*args, **kwargs):
            report = query(*args, **kwargs)
            report["range"]["covered"] += 1
            return report

        with patch.object(worker, "query", wrong_range):
            invalid = root / "错误报告.tiff"
            rejected(worker, normalized, invalid, "export", {})
            assert not invalid.exists()
    formats = [(".png", "16"), (".jpg", "8")]
    if sys.platform == "darwin" and "heif" in worker.capabilities["imageWrite"] and os.access("/usr/bin/sips", os.X_OK):
        supported = subprocess.run(["/usr/bin/sips", "--formats"], capture_output=True, text=True)
        if any(row.split() == ["public.heic", "heic", "Writable"] for row in supported.stdout.splitlines()):
            formats.append((".heic", "8"))
    for suffix, depth in formats:
        result = jobs.submit(worker, normalized, root / ("普通导出" + suffix), "export", {"bit-depth": depth})
        assert result.report["clippingApproved"] is False and result.report["bitDepth"] == depth
        assert worker.query("inspect", result.path)["bitsPerChannel"] == int(depth)
    display = jobs.submit(worker, source, root / "显示.png", "export", {"fits-values": "display"})
    assert display.report["fitsValues"] == "display" and display.values["bit-depth"] == "8"
    endpoint = root / "近黑.png"
    write_fixture(normalized, [[0] * 99 + [.5]])
    warning = rejected(worker, normalized, endpoint, "export", {}, expected=jobs.ApprovalRequired)
    assert warning.report["range"]["nearBlack"] == 99 and not endpoint.exists()
    write_fixture(normalized, [[float("nan")]])
    failure = rejected(worker, normalized, endpoint, "export", {})
    assert not isinstance(failure, jobs.ApprovalRequired) and not endpoint.exists()


def failures(worker, root, source):
    before = digest(source)
    for operation, suffix, options in [
        ("not-a-tool", ".fits", {}), ("crop", ".fits", {"width": "200"}),
        ("crop", ".png", {}), ("denoise", ".fits", {"amount": "nan"}),
        ("sharpen", ".fits", {"radius": "9"}), ("stretch", ".tiff", {"mid": "0"}),
        ("deconvolve", ".fits", {}),
        ("curves", ".fits", {"points": "0:0,\n1:1"}),
        ("curves", ".fits", {"points": "0:0,1:1,"}), ("export", ".jpg", {"bit-depth": "16"}),
        ("fits-original", ".fits", {"bit-depth": "8"}), ("export", ".tiff", {"allow-clipping": "1" * 64}),
        ("crop", ".fits", {"output": str(source)}),
        ("export", ".png", {"quality": "1.1"}), ("remove-green", ".fits", {"green-threshold": "-0.1"}),
    ]:
        output = root / ("无效" + suffix)
        rejected(worker, source, output, operation, options)
        assert not output.exists()
    rejected(worker, source, source, "fits-original", {})
    existing = root / "已有图像.fits"
    existing.write_bytes(b"existing")
    rejected(worker, source, existing, "crop", {})
    assert existing.read_bytes() == b"existing"

    # Simulate a different application claiming the selected name during rendering.
    late = root / "被抢占.fits"
    query = worker.query

    def compete(*args, **kwargs):
        report = query(*args, **kwargs)
        if args[0] == "crop":
            late.write_bytes(b"other app")
        return report

    with patch.object(worker, "query", compete):
        rejected(worker, source, late, "crop", {})
    assert late.read_bytes() == b"other app" and digest(source) == before
    assert not list(root.glob(".photonstack-edit-*"))
    changed = root / "内容已替换.fits"
    write(changed, [0.125] * 48)
    _, version = worker.thumbnail(changed, 8, 6, with_version=True)
    info = changed.stat()
    write(changed, [0.25] * 48)
    os.utime(changed, ns=(info.st_atime_ns, info.st_mtime_ns))
    stale = root / "旧预览.fits"
    rejected(worker, changed, stale, "fits-original", {}, expected_version=version)
    assert not stale.exists()


if __name__ == "__main__":
    client = Worker(sys.argv[1])
    with tempfile.TemporaryDirectory(prefix="PhotonStack 单图 ") as folder:
        directory = Path(folder)
        frame = edits(client, directory)
        scientific_values(client, directory)
        rounding_boundaries(client, directory)
        exports(client, directory)
        failures(client, directory, frame)

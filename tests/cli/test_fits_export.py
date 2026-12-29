"""End-to-end FITS conversions, with independent FITS cards and IEEE data."""
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest

CLI = Path(sys.argv.pop(1)).resolve()


def write_fixture(path, planes, cards=None, *, integer=False, extra=b""):
    width = len(planes[0])
    header = dict(SIMPLE="T", BITPIX=16 if integer else -32, NAXIS=2 if len(planes) == 1 else 3,
                  NAXIS1=width, NAXIS2=1)
    if len(planes) > 1:
        header["NAXIS3"] = len(planes)
    header.update(cards or {})
    text = "".join(f"{k:<8}= {v}".ljust(80) for k, v in header.items()) + "END"
    assert len(text) < 2880
    data = b"".join(struct.pack(f">{width}" + ("h" if integer else "f"), *p) for p in planes)
    path.write_bytes(text.ljust(2880).encode() + data.ljust(2880, b"\0") + extra)


def read_fixture(path):
    data = path.read_bytes()
    values = {}
    for pos in range(0, len(data), 80):
        key = data[pos:pos + 8].decode().strip()
        if key == "END":
            break
        values[key] = data[pos + 10:pos + 80].decode().strip()
    n = int(values["NAXIS1"]) * int(values.get("NAXIS3", "1"))
    return values, struct.unpack_from(f">{n}f", data, (pos // 2880 + 1) * 2880)


class Export(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.source = Path(directory.name) / "source.fit"
        self.output = self.source.with_name("export.fits")
        self.raster = self.source.with_name("direct.tiff")

    def convert(self, *args, fail=None):
        result = subprocess.run([CLI, "convert", "--input", self.source, *args], text=True, capture_output=True)
        if fail:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(fail, result.stderr)
        else:
            self.assertEqual(result.returncode, 0, result.stderr)
            return json.loads(result.stdout)

    def scientific(self, *args, fail=None):
        return self.convert("--fits-values", "scientific", *args, fail=fail)

    def test_primary_projection_and_units(self):
        for matrix in [dict(CD1_1=-0.001, CD2_2=0.001),
                       dict(CDELT1=-0.001, CDELT2=0.001, PC1_2=0.125, PC2_1=-0.125)]:
            cards = dict(CTYPE1="'RA---TAN-SIP'", CTYPE2="'DEC--TAN-SIP'", RADESYS="'ICRS'",
                         CRPIX1="1.6777498556810201", CRPIX2=1, CRVAL1=39.1, CRVAL2=-17.4,
                         A_ORDER=3, B_ORDER=3, A_2_0="-5.0000D-06", B_1_1="2.5E-05",
                         AP_ORDER=2, BP_ORDER=2, AP_2_0="5.0E-06", BP_1_1="-2.5E-05",
                         BUNIT="'e''s / sec' / measured", **matrix)
            write_fixture(self.source, [[1, 5, -3]], dict(cards, BSCALE=2, BZERO=0.25, DATASUM=1), integer=True)
            report = self.scientific("--output", self.output)
            self.assertEqual(report["wcs"], "TAN-SIP")
            self.assertEqual(report["unit"], "e's / sec")
            self.assertEqual(report["planes"], 1)
            output, samples = read_fixture(self.output)
            for k, v in cards.items():
                self.assertEqual(output[k], str(v))
            self.assertEqual(samples, (2.25, 10.25, -5.75))
            self.assertEqual(output["NAXIS"], "2")
            self.assertEqual(output["BITPIX"], "-32")
            self.assertNotIn("DATASUM", output)
            self.output.unlink()
            self.convert("--output", self.output, "--fits-values", "display")
            normalized, _ = read_fixture(self.output)
            self.assertNotIn("BUNIT", normalized)
            self.assertNotIn("CTYPE1", normalized)
            self.output.unlink()

    def test_no_channel_reinterpretation(self):
        for planes in ([[0.2, 1], [0.4, 0.6], [0.5, 0.8]], [[3, -2], [4, 0], [5, 1], [7, -8]]):
            write_fixture(self.source, planes)
            report = self.scientific("--output", self.output)
            self.assertEqual(report["planes"], len(planes))
            self.assertEqual(report["wcs"], "absent")
            values, samples = read_fixture(self.output)
            self.assertEqual(values["NAXIS3"], str(len(planes)))
            for a, b in zip(samples, sum(planes, [])):
                self.assertAlmostEqual(a, b)
            self.output.unlink()
        write_fixture(self.source, [[0.5]], dict(PSCOLOR="'SRGB-DISPLAY'"))
        self.assertEqual(self.scientific("--output", self.output)["colorSpace"], "srgb")
        values, samples = read_fixture(self.output)
        self.assertEqual(values["PSCOLOR"], "'SRGB-DISPLAY'")
        self.assertEqual(samples, (0.5,))

    def test_unsupported_wcs_fails_closed_but_original_includes_extensions(self):
        for metadata in (dict(CRPIX1=1), dict(CTYPE1="'RA---SIN'", CTYPE2="'DEC--SIN'"),
                         dict(CTYPE1A="'RA---TAN'"), dict(CROTA2=1)):
            write_fixture(self.source, [[1, 2, 3]], metadata, extra=b"XTENSION= 'IMAGE   '".ljust(2880))
            original = self.source.read_bytes()
            self.scientific("--output", self.output, fail="FitsMetadataUnsupported")
            self.assertFalse(self.output.exists())
            self.scientific("--output", self.output, "--fits-original", fail="ArgumentInvalid")
            report = self.convert("--output", self.output, "--fits-original")
            self.assertEqual(report["sourceSHA"], hashlib.sha256(original).hexdigest())
            self.assertEqual(self.output.read_bytes(), original)
            self.convert("--output", self.output, "--fits-original", fail="FitsCopyFailed")
            self.output.unlink()
            self.scientific("--output", self.source, fail="OutputPathInvalid")
            self.assertEqual(self.source.read_bytes(), original)

    def test_preflight_coverage_and_confirmation(self):
        write_fixture(self.source, [[-1, 2, 0.5, 1, 0, 9, float("nan")],
                                    [2, 2, 0.5, 1, 0, 9, 2], [0, 2, 0.5, 1, 0, 9, 2], [1, 1, 1, 0.5, 1, 0, 1]])
        report = self.scientific("--preflight", "tiff")
        self.assertTrue(report["preflight"])
        self.assertNotIn("output", report)
        r = report["range"]
        self.assertEqual((r["total"], r["covered"], r["partial"], r["visible"]), (7, 5, 1, 5))
        self.assertEqual((r["clipped"], r["clippedFraction"]), (2, 0.4))
        self.assertEqual((r["below"], r["above"]), ([1, 0, 0], [1, 2, 1]))
        self.assertEqual((r["nearWhite"], r["nearBlack"]), (2, 1))
        self.assertEqual(self.scientific("--preflight", "jpeg")["range"]["nearWhite"], 1)
        self.scientific("--output", self.raster, fail="FitsRangeUnsafe")
        self.scientific("--output", self.raster, "--allow-clipping", "0" * 64, fail="FitsSourceChanged")
        self.assertFalse(self.raster.exists())
        if sys.platform == "darwin":
            manual = self.scientific("--output", self.raster, "--allow-clipping", report["sourceSHA"])
            self.assertEqual(manual["range"], r)
            self.assertTrue(manual["clippingApproved"])
            self.assertTrue(self.raster.is_file())

    def test_quantized_endpoints_and_missing_coverage(self):
        for value, endpoint in [(0.0, "nearBlack"), (1.0, "nearWhite")]:
            write_fixture(self.source, [[value] * 99 + [0.5]])
            r = self.scientific("--preflight", "png")["range"]
            self.assertEqual((r[endpoint], r["clipped"], r["needsConfirmation"]), (99, 0, True))
            self.scientific("--output", self.raster, fail="FitsRangeUnsafe")
        write_fixture(self.source, [[0.0041]])
        linear = ["--color-space", "linear-srgb"]
        self.assertEqual(self.scientific("--preflight", "png", *linear)["range"]["nearBlack"], 1)
        self.assertEqual(self.scientific("--preflight", "tiff", *linear)["range"]["nearBlack"], 0)
        self.assertFalse(self.scientific("--preflight", "png")["range"]["needsConfirmation"])
        write_fixture(self.source, [[0.5], [1.0], [0.1], [0.001]])
        self.assertEqual(self.scientific("--preflight", "png")["range"]["visible"], 0)
        self.assertEqual(self.scientific("--preflight", "tiff")["range"]["visible"], 1)
        write_fixture(self.source, [[float("nan")]])
        report = self.scientific("--preflight", "png")
        self.assertEqual(report["range"]["covered"], 0)
        self.scientific("--allow-clipping", report["sourceSHA"], "--output", self.raster, fail="FitsRangeUnsafe")
        self.assertFalse(self.raster.exists())

    def test_checked_export_uses_the_measured_pixels(self):
        # Exercise a partial final measurement block and the SHA of data past
        # the image HDU. The original and checked conversions must agree.
        width, height = 513, 259
        pixel_count = width * height
        values = [.25, .5, .75] * (pixel_count // 3)
        extra = b"XTENSION= 'IMAGE   '".ljust(2880)
        write_fixture(self.source, [values], dict(NAXIS1=width, NAXIS2=height), extra=extra)
        before = self.source.read_bytes()
        checked = ("--preflight-or-export", "--output", self.raster)
        report = self.scientific(*checked)
        expected = self.scientific("--preflight", "tiff")
        self.assertEqual(report["sourceSHA"], hashlib.sha256(before).hexdigest())
        self.assertEqual(report["range"], expected["range"])
        self.assertEqual(report["range"]["visible"], pixel_count)
        self.assertNotIn("preflight", report)
        direct = self.raster.with_name("other.tiff")
        self.assertEqual(self.scientific("--output", direct), dict(report, output=str(direct)))
        self.assertEqual(self.raster.read_bytes(), direct.read_bytes())
        self.raster.write_bytes(b"already occupied")
        self.scientific(*checked, fail="FitsExportFailed")
        self.assertEqual(self.raster.read_bytes(), b"already occupied")
        self.assertEqual(self.source.read_bytes(), before)

    def test_checked_export_stops_before_clipping(self):
        checked = ("--preflight-or-export", "--output", self.raster)
        write_fixture(self.source, [[2., 0., .5]], extra=b"XTENSION= 'IMAGE   '".ljust(2880))
        pause = self.scientific(*checked)
        self.assertEqual(pause, self.scientific("--preflight", "tiff"))
        self.assertTrue(pause["range"]["needsConfirmation"])
        self.assertFalse(self.raster.exists())
        for extra in (("--preflight", "tiff"), ("--preflight-or-export",), ("--allow-clipping", pause["sourceSHA"])):
            self.scientific(*checked, *extra, fail="ArgumentInvalid")
        self.convert(*checked, fail="ArgumentInvalid")
        self.scientific("--preflight-or-export", "--output", self.output, fail="ArgumentInvalid")
        self.scientific("--preflight-or-export", fail="ArgumentMissing")
        # Changing only the extension HDU invalidates the approval.
        self.source.write_bytes(self.source.read_bytes()[:-1] + b"x")
        self.scientific("--output", self.raster, "--allow-clipping", pause["sourceSHA"], fail="FitsSourceChanged")
        write_fixture(self.source, [[float("nan")]])
        self.assertEqual(self.scientific(*checked), self.scientific("--preflight", "tiff"))
        self.assertFalse(self.raster.exists() or self.output.exists())


if __name__ == "__main__":
    unittest.main()

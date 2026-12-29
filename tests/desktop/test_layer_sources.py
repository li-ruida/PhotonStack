"""Resolve Swift model fixtures against the real worker and journal."""
from copy import deepcopy
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

from test_worker import Worker, digest
import edit_replay
import relink
from journal import new_id
from layer_sources import Resolver, file_source, native_source, resolve
from project import Project

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "cli"))
with patch.object(sys, "argv", [__file__, sys.argv[1]]):
    from test_channels import write
CLI = Path(sys.argv.pop(1)).resolve()


class Sources(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.worker = Worker(CLI)

    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="PhotonStack 图层 ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.stage = self.root / "临时"
        self.stage.mkdir()
        self.path = self.root / "原 片.fit"
        samples = [((i*47+19) % 4013)/4096 for i in range(96*64*3)]
        write(self.path, samples, 96, 64, {"NAXIS": 3, "NAXIS3": 3})
        self.before = digest(self.path)
        self.project = Project([self.path])
        self.package = self.root / "原工程.photonstack"
        self.ops = self.project.data["editGraph"]["operations"]
        self.layers = self.project.data["layers"]
        asset = self.project.lights[0]
        asset["recoverySHA256"] = self.before.hex()
        self.base = self.layer(self.path, "baseImage", source="asset", assetID=asset["id"].lower())

    def tearDown(self):
        self.assertEqual(self.before, digest(self.path))

    def layer(self, path, kind, **params):
        row = dict(id=new_id(), kind=kind, inputURL=path.as_uri(), name=path.name, parameters=params)
        self.layers.append(row)
        return row

    def branch(self):
        p = self.root / "缩小.jpg"
        q = self.root / "预览.png"
        self.worker.query("preview", "--input", self.path, "--width", "16", "--output", q)
        self.ops.extend([
            dict(id=new_id(), kind="stretch", parameters={"input": str(self.path), "output": str(p),
                                                           "targetBackground": ".2"}),
            dict(id=new_id(), kind="photoAdjust", parameters={"input": "/foreign/photo.tiff"}),
            dict(id=new_id(), kind="curves", parameters={"input": str(p), "output": str(q),
                                                          "points": "0:0,0.4:0.55,1:1", "channel": "rgb"})])
        prev = self.layer(p, "adjustment", source="operation", operationID=self.ops[0]["id"],
                          sourceLayerID=self.base["id"])
        prev["isVisible"] = False
        return self.layer(q, "adjustment", source="operation", operationID=self.ops[2]["id"],
                          sourceLayerID=prev["id"])

    def test_explicit_file_and_native_asset_defer_io(self):
        with patch("layer_sources.hash_file", side_effect=AssertionError):
            chosen = file_source(self.path)
            asset = native_source(self.project, self.base)
        self.assertIsNone(chosen.digest)
        self.assertEqual(asset.digest, self.before.hex())
        for source in (chosen, asset):
            self.assertEqual(source.logical_path, self.path.as_posix())
            self.assertEqual(resolve(source, self.worker, self.stage), (self.path, self.before.hex()))
        self.assertFalse(list(self.stage.iterdir()))
        for path in ("relative.png", self.root / "raw.nef", self.root / "manifest.json"):
            with self.assertRaises(ValueError):
                file_source(path)
        with self.assertRaises(ValueError):
            resolve(file_source(self.root / "missing.tiff"), self.worker, self.stage)

    def test_one_history_and_digest_table_per_batch(self):
        top = self.branch()
        expected = [native_source(self.project, row) for row in self.layers]
        with patch("layer_sources.edit_replay.History", wraps=edit_replay.History) as history, \
                patch("layer_sources.relink.evidence", wraps=relink.evidence) as evidence:
            resolver = Resolver(self.project)
            for _ in range(2):
                self.assertEqual([resolver.native_source(row) for row in self.layers], expected)
            self.assertEqual(resolver.native_source(dict(top, parameters={})), expected[-1])
            self.assertEqual(history.call_count, 1)
            evidence.assert_called_once_with(self.project.data)
        moved = self.root / "重连.fit"
        moved.write_bytes(self.path.read_bytes())
        self.project.relink(0, moved)
        row = self.project.data["layers"][-1]
        with self.assertRaisesRegex(ValueError, "重新载入"):
            resolver.native_source(row)
        self.assertEqual(Resolver(self.project).native_source(row).path, moved)

    def test_full_resolution_replay_ignores_proxy_and_unrelated_branch(self):
        top = self.branch()
        self.project.add_result([self.root / "预览.png"], "缓存预览")
        self.project.save(self.package, self.worker.defaults)
        project = Project.open(self.package)
        saved = deepcopy(project.data)
        source = native_source(project, project.data["layers"][-1])
        self.assertEqual(source.path, self.path)
        self.assertEqual([s.operation for s in source.recipe.steps], ["auto-stretch", "curves"])
        path, actual = resolve(source, self.worker, self.stage)
        self.assertEqual(path.parent, self.stage)
        info = self.worker.query("inspect", path)
        self.assertEqual((info["width"], info["height"], info["bitsPerChannel"]), (96, 64, 16))
        display = self.root / "display.tiff"
        expected = self.root / "expected.tiff"
        self.worker.query("stretch", "--auto", "--target-background", ".2", "--input", self.path, "--output", display)
        self.worker.query("curves", "--input", display, "--points", "0:0,0.4:0.55,1:1",
                          "--channel", "rgb", "--output", expected)
        self.assertEqual(digest(path), digest(expected))
        self.assertEqual(actual, digest(expected).hex())
        self.assertEqual(project.data, saved)
        self.assertEqual(native_source(project, dict(top, parameters={})).recipe, source.recipe)
        with self.assertRaises(ValueError):
            resolve(source, self.worker, self.stage)
        self.assertEqual(digest(path), digest(expected))

    def test_conflicting_dependencies_are_not_guessed(self):
        top = self.branch()
        for field, value in (("sourceLayerID", self.base["id"]), ("sourceLayerID", top["id"]),
                             ("operationID", self.ops[0]["id"]), ("operationID", new_id())):
            with patch.dict(top["parameters"], {field: value}), self.assertRaises(ValueError):
                native_source(self.project, top)
        with patch.dict(self.layers[1]["parameters"], sourceLayerID=new_id()), self.assertRaises(ValueError):
            native_source(self.project, top)
        with patch.dict(self.base["parameters"], assetID=new_id()), self.assertRaises(ValueError):
            native_source(self.project, top)
        with patch.dict(self.ops[2]["parameters"], input=""), self.assertRaises(ValueError):
            native_source(self.project, top)
        self.ops.append(dict(self.ops[2], id=new_id()))
        with self.assertRaisesRegex(ValueError, "多个"):
            native_source(self.project, top)

    def test_changed_original_refused_for_asset_and_replay(self):
        top = self.branch()
        self.project.lights[0]["recoverySHA256"] = "1"*64
        for row in (top, self.base):
            with self.assertRaisesRegex(ValueError, "摘要"):
                resolve(native_source(self.project, row), self.worker, self.stage)
        self.assertFalse(list(self.stage.iterdir()))

    def test_disabled_native_filter_bypasses_preview(self):
        self.branch()
        self.ops[0]["isEnabled"] = False
        source = native_source(self.project, self.layers[1])
        self.assertIsNone(source.recipe)
        self.assertEqual(resolve(source, self.worker, self.stage), (self.path, self.before.hex()))

    def test_unknown_origins_and_unsupported_steps(self):
        top = self.branch()
        self.ops[2]["kind"] = "photoAdjust"
        with self.assertRaises(ValueError):
            native_source(self.project, top)
        for row in (self.layer(self.root / "孤立.png", "adjustment"),
                    self.layer(self.path, "mask"), self.layer(self.path, "baseImage", source="asset")):
            with self.assertRaises(ValueError):
                native_source(self.project, row)
        other = self.root / "other.tif"
        with self.assertRaises(ValueError):
            native_source(self.project, dict(self.base, inputURL=other.as_uri()))

    def archive(self, kind):
        path = self.root / f"{kind}.fits"
        write(path, [i/48 for i in range(48)])
        self.project.add_result([path], "归档", kind)
        item = self.project.data["artifacts"][-1]
        if kind == "mask":
            self.base["maskArtifactID"] = item["id"]
        else:
            self.layer(path, "baseImage", source="artifact", artifactKind=kind)
            self.layers[-1]["sourceArtifactID"] = item["id"]
        with self.assertRaises(ValueError):
            native_source(self.project, self.layers[-1], mask=kind == "mask")
        self.project.save(self.package, self.worker.defaults)
        expected = digest(path)
        path.unlink()
        root = self.package.rename(self.root / "移动后.photonstack")
        self.project = Project.open(root)
        return path, expected, self.project.data["layers"][-1]

    def test_mask_uses_verified_product_after_move_and_detects_replacement(self):
        key, expected, layer = self.archive("mask")
        source = native_source(self.project, layer, mask=True)
        self.assertEqual(source.logical_path, key.as_posix())
        self.assertTrue(source.path.is_relative_to(self.project.snapshot.root))
        self.assertEqual(resolve(source, self.worker, self.stage), (source.path, expected.hex()))
        before = source.path.stat()
        source.path.write_bytes(source.path.read_bytes()[:-1]+b"x")
        os.utime(source.path, ns=(before.st_atime_ns, before.st_mtime_ns))
        with self.assertRaisesRegex(ValueError, "摘要"):
            resolve(source, self.worker, self.stage)

    def test_mask_kind_and_generation_are_checked(self):
        key, _, layer = self.archive("mask")
        item = self.project.data["artifacts"][0]
        for change in (dict(kind="editedImage"), dict(operationKind="starMask"), dict(operationKind="preview"),
                       dict(parameters={"brushStrokes": "[]"}), dict(outputURLs=[]),
                       dict(parameters={"previewPath": str(self.root / "proxy.png")})):
            with patch.dict(item, change), self.assertRaises(ValueError):
                native_source(self.project, layer, mask=True)
        self.project.data["editGraph"]["operations"].append(
            dict(id=new_id(), kind="starMask", parameters={"output": str(key)}))
        with self.assertRaises(ValueError):
            native_source(self.project, layer, mask=True)

    def test_stack_root_and_archive_verification(self):
        key, expected, layer = self.archive("stackMaster")
        direct = native_source(self.project, layer)
        self.assertEqual(resolve(direct, self.worker, self.stage), (direct.path, expected.hex()))
        self.project.data["editGraph"]["operations"].append(
            dict(id=new_id(), kind="stack", parameters={"output": str(key)}))
        self.assertEqual(native_source(self.project, layer), direct)
        with patch.dict(layer, sourceArtifactID=new_id()), self.assertRaises(ValueError):
            native_source(self.project, layer)
        self.project.data["workspaceState"] = {"editGraphNeedsReplay": True}
        with self.assertRaises(ValueError):
            native_source(self.project, layer)

    def test_reduced_preview_and_conflicting_digests_cannot_replace_original(self):
        _, _, layer = self.archive("editedImage")
        item = self.project.data["artifacts"][0]
        for params in ({"preview-width": "512"}, {"compositeOutputSHA256": "f"*64}):
            with patch.dict(item, parameters=params), self.assertRaises(ValueError):
                native_source(self.project, layer)


if __name__ == "__main__":
    unittest.main()

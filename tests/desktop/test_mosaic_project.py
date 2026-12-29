"""Swift panel membership, portable receipts and lossless project revisions."""
from copy import deepcopy
import json
from pathlib import Path
import sys
import tempfile
import unittest

from test_worker import Worker, digest, light
import journal
import mosaic_jobs
from project import Project

CLI = Path(sys.argv.pop(1)).resolve()


class MosaicProject(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.worker = Worker(CLI)

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        self.package = self.root / "天区.photonstack"
        self.files = [self.root / f"星云 {i}.fit" for i in range(5)]
        for i, path in enumerate(self.files):
            light(path, i)
        self.before = [digest(path) for path in self.files]
        self.project = Project(self.files)
        self.data = self.project.data
        self.assets = self.data["assets"]
        self.assets[1]["role"] = self.assets[3]["role"] = "mosaic"
        self.data.update(template="mosaic", mosaicPanelOrder=[
            self.assets[i]["id"].lower() for i in (3, 2, 3)])
        self.defaults = self.worker.defaults

    def tearDown(self):
        self.assertEqual([digest(path) for path in self.files], self.before)

    def test_mixed_roles_and_positional_controls_round_trip(self):
        p = self.project
        self.assertEqual(p.mosaic_inputs, [str(self.files[i]) for i in (3, 2, 1)])
        self.assertEqual(p.inputs, [str(self.files[i]) for i in (0, 4)])
        self.data["deepSkySettings"] = {
            "values": {"stack.weights": "1.2,0.567890123456789,3.0", "registration.reference": "2"},
            "overrides": {str(self.files[0]): "keep", str(self.files[2]): "reject", "/absent.fit": "reject"}}
        values = p.settings(self.defaults)
        self.assertEqual(values["stack.weights"], "1.2,3.0")
        self.assertEqual(values["registration.reference"], "1")
        self.assertEqual(values["selection.overrides"], "keep,auto")
        values.update({"selection.overrides": "", "registration.reference": "0", "stack.weights": "0.9,1.8"})
        self.worker.validate(values, p.inputs)
        p.save(self.package, values, selected=1)
        saved = Project.open(self.package)
        self.assertEqual(saved.mosaic_inputs, p.mosaic_inputs)
        self.assertEqual(saved.settings(self.defaults), values)
        self.assertEqual(saved.data["workspaceState"]["selectedAssetID"], self.assets[4]["id"])
        settings = saved.data["deepSkySettings"]
        self.assertEqual(settings["values"]["stack.weights"], "0.9,0.567890123456789,1.8")
        self.assertEqual(settings["overrides"], {str(self.files[2]): "reject"})
        self.assertEqual(saved.data["assets"], self.assets)
        saved.data["mosaicWorkflow"] = False
        self.assertEqual(saved.mosaic_inputs, [str(self.files[i]) for i in (3, 1)])
        self.assertEqual(saved.inputs, [str(self.files[i]) for i in (0, 2, 4)])
        self.assertEqual(saved.settings(self.defaults)["selection.overrides"], "auto,reject,auto")

    def test_all_lights_adopted_and_hidden_reference(self):
        self.data["mosaicPanelOrder"].extend([a["id"] for a in self.assets])
        self.data["deepSkySettings"] = {"values": {"registration.reference": "1", "stack.weights": "1,2,3"}}
        self.assertEqual(self.project.inputs, [])
        values = self.project.settings(self.defaults)
        self.assertEqual((values["registration.reference"], values["stack.weights"]), ("-1", ""))
        self.worker.validate(values, [])
        self.project.save(self.package, values)
        saved = Project.open(self.package)
        self.assertEqual(saved.inputs, [])
        self.assertEqual(len(saved.mosaic_inputs), 5)
        for key, value in self.data["deepSkySettings"]["values"].items():
            self.assertEqual(saved.data["deepSkySettings"]["values"][key], value)

    def test_native_visible_decision_keeps_its_spelling_until_relink(self):
        original = self.files[0]
        # Swift's identity for Darwin's temporary directory omits /private.
        # Windows also admits distinct native and portable separator spellings.
        if original.as_posix().startswith("/private/var/"):
            alias = Path(original.as_posix().removeprefix("/private"))
        elif str(original) != original.as_posix():
            alias = original
        else:
            alternate = self.root / "别名"
            alternate.symlink_to(self.root, target_is_directory=True)
            alias = alternate / original.name
        self.assets[0]["originalURL"] = alias.as_uri()
        self.data["deepSkySettings"] = dict(values={}, overrides={str(alias): "reject"})
        values = self.project.settings(self.defaults)
        self.assertEqual(values["selection.overrides"], "reject,auto")
        values["selection.overrides"] = "keep,auto"
        self.project.save(self.package, values)
        saved = Project.open(self.package)
        self.assertEqual(saved.data["deepSkySettings"]["overrides"], {str(alias): "keep"})
        moved = self.root / "新路径.fit"
        moved.write_bytes(original.read_bytes())
        saved.relink(0, moved)
        saved.save(self.package, saved.settings(self.defaults))
        self.assertEqual(Project.open(self.package).data["deepSkySettings"]["overrides"], {str(moved): "keep"})

    def test_conflicting_aliases_do_not_publish_a_version(self):
        path = self.files[0]
        self.data["deepSkySettings"] = dict(values={}, overrides={path.as_uri(): "reject", path.as_posix(): "keep"})
        with self.assertRaisesRegex(ValueError, "冲突"):
            self.project.settings(self.defaults)
        with self.assertRaisesRegex(ValueError, "冲突"):
            self.project.save(self.package, self.defaults)
        self.assertFalse(self.package.exists())

    def test_light_report_replacement_retains_latest_panel_evidence(self):
        for panel in self.project.mosaic_panels:
            panel["recoverySHA256"] = "0"*64
        self.data["deepSkySettings"] = dict(lastReport=dict(frames=[
            dict(input=str(self.files[3]), sha256=self.before[3].hex()), dict(input=str(self.files[2]))]))
        expected = [self.before[3].hex(), None, "0"*64]
        report = dict(inputCount=2, success=True, frames=[
            dict(index=i, input=path, selected=True, starCount=9, fwhm=1.2, reasons=[], warnings=[])
            for i, path in enumerate(self.project.inputs)])
        self.assertEqual(self.project.mosaic_digests(report), expected)
        self.project.save(self.package, self.project.settings(self.defaults), report)
        saved = Project.open(self.package)
        self.assertEqual(saved.data["deepSkySettings"]["lastReport"], report)
        self.assertEqual(saved.mosaic_digests(), expected)

    def test_same_path_relink_verifies_and_persists_explicit_confirmation(self):
        panel = self.assets[3]
        panel["recoverySHA256"] = "0"*64
        with self.assertRaisesRegex(ValueError, "摘要"):
            self.project.relink_panel(0, self.files[3])
        self.assertFalse(self.project.dirty)
        del panel["recoverySHA256"]
        self.project.relink_panel(0, self.files[3])
        self.assertTrue(self.project.dirty)
        self.project.save(self.package, self.project.settings(self.defaults))
        saved = Project.open(self.package)
        self.assertEqual(saved.mosaic_digests(), [self.before[3].hex(), None, None])
        saved.relink_panel(0, self.files[3])
        self.assertFalse(saved.dirty)
        with self.assertRaisesRegex(ValueError, "摘要"):
            saved.relink(0, self.files[0], {"frames": [dict(input=str(self.files[0]), sha256="0"*64)]})

    def test_unowned_folder_frame_never_updates_the_representative(self):
        lone = self.root / "另一帧.fit"
        light(lone, 77)
        self.assets[3].update(mosaicFolder=dict(directory=self.root.as_uri(), frames=[lone.as_uri()]),
                              recoverySHA256=self.before[3].hex())
        self.assertEqual(self.project.mosaic_inputs[0], str(lone))
        self.assertIsNone(self.project.mosaic_digests()[0])
        with self.assertRaisesRegex(ValueError, "对应的工程素材"):
            self.project.relink_panel(0, lone)
        self.assertEqual(self.assets[3]["recoverySHA256"], self.before[3].hex())

    def test_manual_mosaic_result_with_no_asset_membership(self):
        p = Project()
        output = self.root / "拼接预览.fits"
        _, params = mosaic_jobs.run(self.worker, self.files[:2], output, {"alignment": "manual", "preview-width": "96"})
        p.add_result([output], "拼接预览", parameters=params)
        p.save(self.package, self.defaults)
        restored = Project.open(self.package)
        self.assertFalse(restored.data["assets"])
        self.assertEqual(restored.data["artifacts"][0]["parameters"], params)
        with self.assertRaises(ValueError):
            restored.check_edit_target(self.files[1])

    def test_folder_members_and_frozen_history_are_originals(self):
        panel = self.assets[2]
        old = "file:///D:/Lights/Orion%202.fit"
        panel.update(originalURL=old, recoverySHA256=self.before[2].hex(),
                     mosaicFolder=dict(directory="file:///D:/Lights", frames=[old, self.assets[4]["originalURL"]]))
        historical = self.root / "以前的拼接输入.fit"
        light(historical, 911)
        folder = dict(directory="file:///D:/Past", frames=[historical.as_uri(), old])
        params = dict(panelSources=json.dumps({panel["id"]: folder}), panelSignature="immutable")
        self.data["editGraph"]["operations"] = [dict(id=journal.new_id(), kind="mosaic", parameters=params)]
        self.data["layers"] = [dict(id=journal.new_id(), name="旧层", inputURL=historical.as_uri())]
        (self.root / "project.json").write_text(json.dumps(self.data), encoding="utf-8")
        p = Project.open(self.root)
        self.assertFalse(p.products)
        self.assertEqual(p.inputs, [str(self.files[0])])
        with self.assertRaisesRegex(ValueError, "2 张"):
            _ = p.mosaic_inputs
        with self.assertRaises(ValueError):
            p.check_edit_target(historical)
        alias = self.root / "Orion 2.fit"
        alias.write_bytes(self.files[2].read_bytes())
        self.assertEqual(p.relink_folder(self.root), 1)
        self.assertEqual(p.data["assets"][2]["mosaicFolder"]["frames"], [alias.as_uri(), self.files[4].as_uri()])
        edited = p.data["editGraph"]["operations"][0]["parameters"]
        self.assertEqual(edited["panelSignature"], params["panelSignature"])
        self.assertEqual(json.loads(edited["panelSources"])[panel["id"]],
                         {**folder, "frames": [historical.as_uri(), alias.as_uri()]})
        historical.unlink()
        with self.assertRaises(ValueError):
            p.check_edit_target(historical)

    def test_mosaic_receipt_relink_by_verified_identity_and_archive(self):
        p = self.project
        output = self.root / "拼接.fits"
        original = p.mosaic_inputs
        self.assertEqual(p.mosaic_digests(), [None] * 3)
        _, params = mosaic_jobs.run(self.worker, original, output, {"alignment": "manual", "exposure-match": "off"})
        p.add_result([output], "拼接", parameters=params)
        sums = [self.before[i].hex() for i in (3, 2, 1)]
        self.assertEqual(p.mosaic_digests(), sums)
        p.save(self.package, self.defaults)
        output.unlink()
        with self.assertRaises(ValueError):
            p.check_edit_target(output)
        prior = deepcopy(p.data)
        with self.assertRaisesRegex(ValueError, "摘要"):
            p.relink_panel(0, self.files[2])
        self.assertEqual(p.data, prior)
        alias = self.root / "另一个位置.fit"
        alias.write_bytes(self.files[3].read_bytes())
        p.relink_panel(0, alias)
        p.save(self.package, p.settings(self.defaults))
        saved = Project.open(self.package)
        self.assertEqual(Project.open(self.package, 1).mosaic_inputs, original)
        self.assertEqual(saved.mosaic_inputs, [str(alias), *original[1:]])
        self.assertEqual(saved.mosaic_digests(), sums)
        record = saved.data["artifacts"][0]["parameters"]
        self.assertEqual(json.loads(record["mosaicInputsV1"]), [
            dict(path=path, sha256=sha) for path, sha in zip(saved.mosaic_inputs, sums)])
        self.assertEqual(digest(saved.products[output.as_posix()].checked()).hex(), params["mosaicOutputSHA256"])

    def test_changed_history_does_not_follow_a_newer_capture(self):
        old = self.assets[3]["originalURL"]
        original = self.files[3]
        self.assets[3].update(mosaicFolder={"directory": self.root.as_uri(), "frames": [old]},
                              recoverySHA256=self.before[3].hex())
        prior = json.dumps([dict(path=str(original), sha256="0"*64)])
        self.data["artifacts"] = [dict(id=journal.new_id(), kind="editedImage", parameters={"mosaicInputsV1": prior})]
        replacement = self.root / "另一处.fit"
        replacement.write_bytes(original.read_bytes())
        self.project.relink_panel(0, replacement)
        self.assertEqual(self.project.mosaic_inputs[0], str(replacement))
        self.assertEqual(self.project.data["artifacts"][0]["parameters"]["mosaicInputsV1"], prior)

    def test_mosaic_cannot_replace_an_asset_or_attach_a_changed_output(self):
        out = self.root / "结果.fits"
        out.write_bytes(self.files[0].read_bytes())
        params = dict(mosaicInputsV1=json.dumps([dict(path=str(self.files[0]), sha256=self.before[0].hex())]),
                      mosaicOutputSHA256=digest(out).hex())
        with self.assertRaises(ValueError):
            self.project.add_result([self.files[0]], "重复", parameters=params)
        offline = self.root / "离线.fit"
        params["mosaicInputsV1"] = json.dumps([dict(path=str(offline), sha256=self.before[0].hex())])
        self.project.add_result([out], "拼接", parameters=params)
        with self.assertRaises(ValueError):
            self.project.check_edit_target(offline)
        self.data["artifacts"][0]["parameters"]["mosaicOutputSHA256"] = "f"*64
        with self.assertRaisesRegex(ValueError, "已更改"):
            self.project.save(self.package, self.defaults)
        self.assertFalse((self.package / journal.DATABASE).exists())


if __name__ == "__main__":
    unittest.main()

"""Map the native project model to the portable workspace without rebuilding its edit graph."""
from copy import deepcopy
from datetime import datetime, timezone
import json
from pathlib import Path
from unicodedata import normalize

import journal
import relink
from journal import new_id, identifier
from project_files import Product, archive, asset_identity, hash_file, local_path, reference, restore, stamp
from worker import quoted

CALIBRATION = {"calibration.darks": "dark", "calibration.flats": "flat", "calibration.biases": "bias"}
PRODUCT_FIELDS = ("master", "backgroundMaster", "rejectionLow", "rejectionHigh", "monoMaster", "monoCoverage",
                  "noiseReference", "noiseReferenceManifest", "noiseReferenceInputs",
                  "drizzleWeights", "drizzleProvenance", "sensorPatternReport", "developed")
KINDS = {ext: kind for kind, extensions in {
    "raw": "arw cr2 cr3 dng nef nrw orf pef raf rw2 srw", "fits": "fit fits fts", "tiff": "tif tiff",
    "jpeg": "jpg jpeg", "heif": "heic heif hif", "png": "png"}.items() for ext in extensions.split()}


def now():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def paths_in_list(value):
    # The worker quotes each path separately inside the outer recipe string.
    parse = json.JSONDecoder(strict=False).raw_decode
    i = 0
    while i < len(value):
        if value[i].isspace():
            i += 1
            continue
        if value[i] != '"':
            raise ValueError("校准帧路径缺少双引号")
        path, i = parse(value, i)
        yield str(reference(path))


def asset(path, role):
    path = Path(path).resolve()
    return dict(id=new_id(), originalURL=path.as_uri(), kind=KINDS.get(path.suffix[1:].lower(), "unknown"),
                role=role, importedAt=now())


def records(project):
    for item in project["assets"]:
        yield "asset", item["id"], str(reference(item["originalURL"]))
    for item in project.get("editGraph", {}).get("operations", []):
        yield "edit", item["id"], item["kind"]
    for item in project.get("artifacts", []):
        yield "artifact", item["id"], item["kind"]
    for item in project.get("layers", []):
        yield "layer", item["id"], item["name"]


def matches_inputs(report, paths):
    """Only display or attach a report for precisely this ordered list of lights."""
    frames = report.get("frames") if isinstance(report, dict) else None
    return bool(paths) and isinstance(frames, list) and len(frames) == len(paths) and all(
        isinstance(f, dict) and f.get("index") == i and f.get("input") == path
        and isinstance(f.get("selected"), bool) and isinstance(f.get("starCount"), int)
        and isinstance(f.get("fwhm"), (int, float))
        and all(isinstance(f.get(k), list) and all(isinstance(s, str) for s in f[k])
                for k in ("reasons", "warnings"))
        for i, (f, path) in enumerate(zip(frames, paths)))


def validate(project):
    identifier(project["id"])
    if not isinstance(project.get("name"), str) or not isinstance(project.get("workspaceState", {}), dict):
        raise ValueError("工程名称或工作区状态无效")
    groups = [project["assets"], project.get("editGraph", {}).get("operations", []),
              *(project.get(key, []) for key in ("artifacts", "layers", "batchQueue"))]
    groups.extend(a.get("frames", []) for a in project.get("artifacts", []))
    for items in groups:
        if len({identifier(i["id"]) for i in items}) != len(items):
            raise ValueError("工程包含重复的标识")
    locations = [asset_identity(a["originalURL"]) for a in project["assets"]]
    if len(set(locations)) != len(locations):
        raise ValueError("同一文件不能重复添加到工程")
    return {normalize("NFC", location).casefold() for location in locations}


class Project:
    def __init__(self, inputs=(), snapshot=None):
        self.snapshot = snapshot
        self.data = snapshot.project if snapshot else dict(
            id=new_id(), name="未命名", template="deepSky", createdAt=now(), updatedAt=now(),
            assets=[asset(p, "light") for p in inputs], artifacts=[], layers=[], editGraph={"operations": []})
        self.asset_names = validate(self.data)
        self.legacy_warnings = []
        if snapshot and snapshot.latest is None:
            from legacy import collect
            self.products, self.legacy_warnings = collect(snapshot, CALIBRATION, PRODUCT_FIELDS, paths_in_list, KINDS)
        else:
            self.products = restore(snapshot) if snapshot else {}
        self.dirty = False

    @classmethod
    def open(cls, path, revision=None):
        return cls(snapshot=journal.read(path, revision))

    @property
    def lights(self):
        return [a for a in self.data["assets"] if a.get("role", "light") == "light"]

    @property
    def inputs(self):
        return [str(reference(a["originalURL"])) for a in self.lights]

    def settings(self, defaults):
        saved = self.data.get("deepSkySettings") or {}
        if saved.get("version", 1) != 1:
            raise ValueError("不支持的深空设置版本")
        values = dict(saved.get("values", {}))
        if not all(isinstance(v, str) for v in values.values()):
            raise ValueError("深空参数需保留原始文本精度")
        retired = {"selection.minimum-kept", "selection.minimum-kept-fraction"}
        unknown = values.keys() - defaults.keys() - retired
        if unknown:
            raise ValueError("当前引擎不支持工程参数   " + ", ".join(sorted(unknown)))
        if saved and saved.get("stackDefaultsVersion", 1) == 1:
            method = values.setdefault("stack.method", "sigma")
            values.setdefault("stack.median-mad", "on" if method == "sigma" else "off")
        if saved and "colorTransferDefaultsVersion" not in saved:
            values.setdefault("develop.color-transfer", "legacy-code")
        for key, role in CALIBRATION.items():
            if key not in values:
                values[key] = " ".join(quoted(str(reference(a["originalURL"])))
                                       for a in self.data["assets"] if a.get("role") == role)
        # Projects attach decisions to identities. Only recipes use a positional
        # vector, which can become stale after reordering or clearing decisions.
        overrides = {}
        for path, v in saved.get("overrides", {}).items():
            key = asset_identity(path)
            if v not in ("auto", "keep", "reject") or overrides.get(key, v) != v:
                raise ValueError("工程包含无效或冲突的筛选标记")
            overrides[key] = v
        decisions = [overrides.get(asset_identity(p), "auto") for p in self.inputs]
        values["selection.overrides"] = ",".join(decisions) if any(v != "auto" for v in decisions) else ""
        return {key: values.get(key, default) for key, default in defaults.items()}

    def relink(self, index, path, report=None):
        hashes = relink.evidence(self.data, report)
        old = relink.key(self.lights[index]["originalURL"])
        replacement = Path(path).resolve(strict=True)
        if replacement.as_posix() == old:
            return
        actual, _ = hash_file(replacement)
        if old in hashes and actual != hashes[old]:
            raise ValueError("新文件的内容与原片摘要不一致")
        hashes[old] = actual
        state = relink.relocate(self.data, {old: replacement}, hashes, KINDS)
        self.asset_names = validate(state)
        self.data = state
        self.dirty = True

    def relink_folder(self, folder, report=None):
        hashes = relink.evidence(self.data, report)
        matches = relink.folder_matches(self.lights, hashes, folder)
        if not matches:
            raise ValueError("未找到内容摘要一致且需要重连的亮场。没有摘要时请逐张确认。")
        state = relink.relocate(self.data, matches, hashes, KINDS)
        self.asset_names = validate(state)
        self.data = state
        self.dirty = True
        return len(matches)

    def check_edit_target(self, path):
        """Offline sources and relocated products still own their logical paths."""
        def name(value):
            return normalize("NFC", asset_identity(str(value))).casefold()

        target = name(path)
        if target in self.asset_names:
            raise ValueError("该位置属于工程原片，即使离线也不能用作输出。")
        if any(name(key) == target or name(product.path) == target for key, product in self.products.items()):
            raise ValueError("该位置已有工程产物记录，请另选文件名。")

    def add_result(self, files, label, kind="editedImage", recipe=None, *, parameters=None):
        paths = [Path(path).absolute() for path in files]
        if not paths:
            raise ValueError("缺少处理产物")
        incoming = {}
        for path in paths:
            if parameters and ("singleImageOperation" in parameters or "editStepsV1" in parameters):
                self.check_edit_target(path)
            key = path.as_posix()
            product = Product(path, stamp(journal.check_leaf(path))[1])
            if key in self.products:
                raise ValueError("该产物已在工程内")
            incoming[key] = product
        item = dict(id=new_id(), kind=kind, name=label, createdAt=now(), updatedAt=now(),
                    outputURLs=[p.as_uri() for p in paths])
        if recipe:
            item.update(operationKind="stack", parameters={"recipe": recipe})
        elif parameters is not None:
            item["parameters"] = dict(parameters)
            if "editInput" in parameters:
                # Journal keys survive package moves. The current Products
                # directory is a physical location, never a stable graph edge.
                source = local_path(parameters["editInput"])
                for key, product in self.products.items():
                    if source == product.path:
                        item["parameters"]["editInput"] = key
                        break
        elif paths[0].name in ("stars.fits", "combined.fits", "RGB.fits"):
            bundle = {"stars.fits": "star-layers", "combined.fits": "star-render",
                      "RGB.fits": "channel-compose"}[paths[0].name]
            item["parameters"] = {"productBundle": bundle}
            if bundle == "star-layers":
                item["kind"] = "starLayer"
        self.data.setdefault("artifacts", []).append(item)
        self.products.update(incoming)
        self.dirty = True

    def add_run(self, report, target):
        # From-master runs refer to the user's master outside the new output
        # directory. Never turn that external input into a managed product.
        files = [Path(report[k]) for k in PRODUCT_FIELDS if report.get(k)]
        files = [p for p in files if p.parent == target]
        self.add_result(files, "主片处理" if report.get("masterReused") else "深空堆栈",
                        "stackMaster", report.get("recipe"))
        if not report.get("masterReused") and report.get("developed"):
            output = Path(report["developed"])
            parameters = {"mode": "deepSkyRecipe", "recipe": report["recipe"], "output": str(output),
                          "calibrationLightIDs": ",".join(item["id"] for item in self.lights)}
            for frame in report["frames"]:
                parameters[f"inputPath.{frame['index']}"] = frame["input"]
            operation = dict(id=new_id(), kind="stack", parameters=parameters, isEnabled=True)
            self.data.setdefault("editGraph", {}).setdefault("operations", []).append(operation)
            state = self.data.setdefault("workspaceState", {})
            state.pop("lastResult", None)
            state.update(previewURL=output.as_uri(), previewOperationID=operation["id"],
                         canvasMode="sourcePreview", editGraphNeedsReplay=False)

    def save(self, root, values, report=None, selected=None):
        state = deepcopy(self.data)
        target = Path(root).absolute()
        same = self.snapshot and self.snapshot.latest and target.resolve() == self.snapshot.root
        if not same:
            if target.suffix.lower() != ".photonstack":
                raise ValueError("新工程需使用 .photonstack 后缀")
            state["name"] = target.stem
        paths = self.inputs
        decisions = values["selection.overrides"].split(",") if values["selection.overrides"] else []
        if decisions and (len(decisions) != len(paths) or set(decisions) - {"auto", "keep", "reject"}):
            raise ValueError("筛选标记与亮场不一致")
        saved = state["deepSkySettings"] = state.get("deepSkySettings") or {}
        saved.update(version=1, stackDefaultsVersion=2, colorTransferDefaultsVersion=2,
                     values={**saved.get("values", {}), **values},
                     overrides={asset_identity(p): v for p, v in zip(paths, decisions) if v != "auto"})
        saved["values"].pop("selection.overrides", None)
        if matches_inputs(report, paths) and report.get("success") and report.get("inputCount") == len(paths):
            saved["lastReport"] = report
        if selected is not None:
            state.setdefault("workspaceState", {})["selectedAssetID"] = self.lights[selected]["id"]
        known = {asset_identity(a["originalURL"]) for a in state["assets"]}
        for key, role in CALIBRATION.items():
            for source in paths_in_list(values[key]):
                identity = asset_identity(source)
                local = local_path(source)
                if local is not None and identity not in known:
                    state["assets"].append(asset(local, role))
                    known.add(identity)
        state["updatedAt"] = now()
        asset_names = validate(state)
        if not same:
            target.mkdir()
        target = target.resolve(strict=True)
        catalog, products = archive(target, self.products, same)
        # A product replaced between publication and its first save must
        # never be attached to the original chain, even with restored dates.
        for item in state.get("artifacts", []):
            digest = item.get("parameters", {}).get("editOutputSHA256")
            if digest is not None:
                url, = item["outputURLs"]
                key = reference(url).as_posix()
                if catalog.get(key, {}).get("digest") != digest:
                    raise ValueError("单图处理结果已更改，未保存工程版本。")
        snapshot = journal.append(target, self.snapshot.latest if same else None, state, catalog, records(state))
        self.snapshot, self.products, self.data = snapshot, products, state
        self.asset_names = asset_names
        self.dirty = False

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


def _protected_name(value):
    return normalize("NFC", asset_identity(str(value))).casefold()


def _saved_decisions(settings):
    """Match by file identity, retaining Swift's exact key for unambiguous records."""
    choices, keys = {}, {}
    for path, choice in settings.get("overrides", {}).items():
        identity = asset_identity(path)
        if choice not in ("auto", "keep", "reject") or choices.get(identity, choice) != choice:
            raise ValueError("工程包含无效或冲突的筛选标记")
        # Swift can name /var/... where Python resolves /private/var/....
        # Collapse equivalent duplicate keys rather than choosing by JSON order.
        keys[identity] = identity if identity in keys else path
        choices[identity] = choice
    return choices, keys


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
    protected = {normalize("NFC", location).casefold() for location in locations}
    protected.update(_protected_name(url) for url in set(relink.panel_frames(project)))
    for item in project.get("artifacts", []):
        protected.update(composite_sources(item.get("parameters", {})))
    return protected


def composite_sources(params):
    if "compositeInputsV1" not in params and "compositeOutputSHA256" not in params:
        return set()
    from composite_jobs import composite_rows
    return {_protected_name(row[key]["path"]) for row in composite_rows(params)
            for key in ("source", "mask") if row[key]}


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
    def uses_mosaic(self):
        enabled = self.data.get("mosaicWorkflow")
        if enabled is None:
            return self.data.get("template") == "mosaic"
        if type(enabled) is not bool:
            raise ValueError("工程的拼接模式无效。")
        return enabled

    @property
    def mosaic_panels(self):
        """Mirror WorkspaceLibraryStore.panels, including adopted lights and stable ties."""
        order = {}
        for value in self.data.get("mosaicPanelOrder") or []:
            order.setdefault(identifier(value), len(order))
        active = self.uses_mosaic
        panels = [a for a in self.data["assets"] if a.get("role") == "mosaic"
                  or (active and a.get("role", "light") == "light" and a["id"].upper() in order)]
        return sorted(panels, key=lambda a: order.get(a["id"].upper(), len(order)))

    @property
    def mosaic_inputs(self):
        result = []
        for i, panel in enumerate(self.mosaic_panels, 1):
            source = panel["originalURL"]
            folder = panel.get("mosaicFolder")
            if folder is not None:
                frames = folder["frames"]
                if len(frames) != 1:
                    raise ValueError(f"第 {i} 个天区（{reference(source).name}）记录了 {len(frames)} 张原片。"
                                     "请选择每个天区已堆栈的单张主片，不能用文件夹的代表图代替。")
                source = frames[0]
            result.append(str(reference(source)))
        return result

    def mosaic_digests(self, report=None):
        hashes = relink.evidence(self.data, report)
        return [hashes.get(asset_identity(path)) for path in self.mosaic_inputs]

    @property
    def lights(self):
        lights = [a for a in self.data["assets"] if a.get("role", "light") == "light"]
        if not self.uses_mosaic:
            return lights
        # Regrouped native projects keep the individual assets as lights so
        # older edits can still address them. Exclude the whole active panel.
        panels = self.mosaic_panels
        members = {a["id"] for a in panels}
        frames = {asset_identity(url) for a in panels for url in (a.get("mosaicFolder") or {}).get("frames", [])}
        return [a for a in lights if a["id"] not in members
                and (not frames or asset_identity(a["originalURL"]) not in frames)]

    @property
    def inputs(self):
        return [str(reference(a["originalURL"])) for a in self.lights]

    def _sequence_settings(self, values, previous=None):
        """Project positional controls into the displayed subset, or merge them back on save."""
        if not self.uses_mosaic:
            return
        all_lights = [a for a in self.data["assets"] if a.get("role", "light") == "light"]
        visible = {a["id"] for a in self.lights}
        indices = [i for i, a in enumerate(all_lights) if a["id"] in visible]
        if len(indices) == len(all_lights):
            return
        source = values if previous is None else previous
        prior = int(source.get("registration.reference", "-1"))
        if not -1 <= prior < len(all_lights):
            raise ValueError("原工程的参考帧序号超出完整亮场范围。")
        displayed = indices.index(prior) if prior in indices else -1
        text = source.get("stack.weights", "")
        weights = text.split(",") if text else []
        if weights and len(weights) != len(all_lights):
            raise ValueError("原工程的逐帧权重无法与拼接面板和亮场逐一对应。")
        if previous is None:
            values["registration.reference"] = str(displayed)
            values["stack.weights"] = ",".join(weights[i] for i in indices) if weights else ""
            return

        selected = int(values["registration.reference"])
        if not -1 <= selected < len(indices):
            raise ValueError("参考帧序号超出亮场范围。")
        if selected == displayed:
            values["registration.reference"] = source.get("registration.reference", "-1")
        else:
            values["registration.reference"] = str(indices[selected] if selected >= 0 else -1)
        edited = values["stack.weights"]
        if not indices:
            values["stack.weights"] = text
        elif edited:
            merged = weights or ["1"] * len(all_lights)
            entries = edited.split(",")
            if len(entries) != len(indices):
                raise ValueError("逐帧权重与普通亮场数量不一致。")
            for i, value in zip(indices, entries):
                merged[i] = value
            values["stack.weights"] = ",".join(merged)
        elif weights:
            raise ValueError("工程含有拼接面板的逐帧权重，不能在普通亮场中清空整组权重。")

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
        overrides, _ = _saved_decisions(saved)
        # With no marks there is no identity to match, even for offline lights.
        decisions = [overrides.get(asset_identity(p), "auto") for p in self.inputs] if overrides else []
        values["selection.overrides"] = ",".join(decisions) if any(v != "auto" for v in decisions) else ""
        self._sequence_settings(values)
        return {key: values.get(key, default) for key, default in defaults.items()}

    def relink(self, index, path, report=None):
        self._relink(self.lights[index]["originalURL"], path, report)

    def relink_panel(self, index, path, report=None):
        source = self.mosaic_inputs[index]
        identity = relink.key(source)
        if not any(relink.key(a["originalURL"]) == identity for a in self.data["assets"]):
            raise ValueError("文件夹中的单帧没有对应的工程素材，无法安全重连。请手动选择天区主片。")
        self._relink(source, path, report)

    def _relink(self, source, path, report):
        hashes = relink.evidence(self.data, report)
        old = relink.key(source)
        replacement = Path(path).resolve(strict=True)
        actual, _ = hash_file(replacement)
        if old in hashes and actual != hashes[old]:
            raise ValueError("新文件的内容与原片摘要不一致")
        same = replacement.as_posix() == old
        if same and old in hashes and (not report or relink.evidence(self.data).get(old) == actual):
            return
        hashes[old] = actual
        # Confirming a previously unverified file at its original location
        # records its digest without rewriting aliases or historical paths.
        state = relink.relocate(self.data, {} if same else {old: replacement}, hashes, KINDS)
        self.asset_names = validate(state)
        self.data = state
        self.dirty = True

    def relink_folder(self, folder, report=None):
        hashes = relink.evidence(self.data, report)
        sources = [a for a in self.data["assets"] if a.get("role", "light") in ("light", "mosaic")]
        sources.extend({"originalURL": url} for url in relink.panel_frames(self.data) if relink.key(url) in hashes)
        matches = relink.folder_matches(sources, hashes, folder)
        # Unrelated external masks may share no ancestor directory with
        # the light frames. Preserve the relative paths of each group.
        layers = [{"originalURL": path} for path in dict.fromkeys(
            item["path"] for item in relink.composite_inputs(self.data)) if relink.key(path) not in matches]
        matches.update(relink.folder_matches(layers, hashes, folder))
        if not matches:
            raise ValueError("未找到内容摘要一致且需要重连的亮场、面板或图层来源。")
        state = relink.relocate(self.data, matches, hashes, KINDS)
        self.asset_names = validate(state)
        self.data = state
        self.dirty = True
        return len(matches)

    def check_edit_target(self, path):
        """Offline sources and relocated products still own their logical paths."""
        target = _protected_name(path)
        if target in self.asset_names:
            raise ValueError("该位置属于工程原片，即使离线也不能用作输出。")
        if any(target in (_protected_name(key), _protected_name(product.path)) for key, product in self.products.items()):
            raise ValueError("该位置已有工程产物记录，请另选文件名。")

    def add_result(self, files, label, kind="editedImage", recipe=None, *, parameters=None):
        paths = [Path(path).absolute() for path in files]
        if not paths:
            raise ValueError("缺少处理产物")
        incoming = {}
        mosaic = parameters and ("mosaicOutputSHA256" in parameters or "mosaicInputsV1" in parameters)
        sources = composite_sources(parameters or {})
        if sources and (len(paths) != 1 or mosaic):
            raise ValueError("合成记录需要唯一的显示成片。")
        if mosaic:
            if len(paths) != 1 or "mosaicInputsV1" not in parameters or "mosaicOutputSHA256" not in parameters:
                raise ValueError("拼接结果缺少唯一主图或完整的来源记录。")
            sources = {_protected_name(row["path"]) for row in relink.mosaic_rows(parameters)}
        for path in paths:
            if sources or parameters and ("singleImageOperation" in parameters or "editStepsV1" in parameters):
                self.check_edit_target(path)
            if sources and _protected_name(path) in sources:
                raise ValueError("处理产物不能与原图或蒙版同名。")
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
        self.asset_names.update(sources)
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
        values = dict(values)
        self._sequence_settings(values, saved.get("values", {}))
        members = self.mosaic_panels
        panels = {asset_identity(a["originalURL"]) for a in members}
        if self.uses_mosaic:
            panels.update(asset_identity(p) for a in members
                          for p in (a.get("mosaicFolder") or {}).get("frames", []))
        prior, keys = _saved_decisions(saved)
        overrides = {keys[k]: v for k, v in prior.items() if k in panels}
        for path, choice in zip(paths, decisions):
            if choice != "auto":
                identity = asset_identity(path)
                overrides[keys.get(identity, identity)] = choice
        saved.update(version=1, stackDefaultsVersion=2, colorTransferDefaultsVersion=2,
                     values={**saved.get("values", {}), **values},
                     overrides=overrides)
        saved["values"].pop("selection.overrides", None)
        if matches_inputs(report, paths) and report.get("success") and report.get("inputCount") == len(paths):
            if panels:
                evidence = relink.evidence(state)
                for item in state["assets"]:
                    key = asset_identity(item["originalURL"])
                    if key in panels:
                        if key in evidence:
                            item["recoverySHA256"] = evidence[key]
                        else:
                            item.pop("recoverySHA256", None)
            saved["lastReport"] = report
        if selected is not None:
            state.setdefault("workspaceState", {})["selectedAssetID"] = self.lights[selected]["id"]
        known = None
        for key, role in CALIBRATION.items():
            for source in paths_in_list(values[key]):
                local = local_path(source)
                if local is None:
                    continue
                if known is None:
                    known = {asset_identity(a["originalURL"]) for a in state["assets"]}
                identity = asset_identity(source)
                if identity not in known:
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
            params = item.get("parameters", {})
            for field in ("editOutputSHA256", "mosaicOutputSHA256", "compositeOutputSHA256"):
                if field not in params:
                    continue
                url, = item["outputURLs"]
                key = reference(url).as_posix()
                if catalog.get(key, {}).get("digest") != params[field]:
                    raise ValueError("处理结果已更改，未保存工程版本。")
        snapshot = journal.append(target, self.snapshot.latest if same else None, state, catalog, records(state))
        self.snapshot, self.products, self.data = snapshot, products, state
        self.asset_names = asset_names
        self.dirty = False

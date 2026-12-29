"""Conservative import of explicitly named local products from project.json."""
from dataclasses import dataclass, field
import json
import os
from pathlib import Path
import stat
import sys
from unicodedata import normalize

from journal import check_leaf
from project_files import Product, asset_identity, hash_file, local_path, reference, stamp

ARTIFACTS = {"stackMaster", "editedImage", "mask", "meteorLayer", "starLayer"}
BUNDLES = {
    "star-layers": {"layers.txt": b"PhotonStack-StarLayers-", "provenance.txt": b'source "'},
    "star-render": {"recipe.json": b'{"version":'},
    "channel-compose": {"recipe.txt": b"PhotonStack-Channels-1"},
}
REPORT_FILES = {
    "noiseReferenceManifest": ("stack-noise-reference.txt", b"PHOTONSTACK_NOISE_REFERENCE 1"),
    "noiseReferenceInputs": ("stack-noise-inputs.txt", b"PHOTONSTACK_NOISE_INPUTS 1"),
    "drizzleProvenance": ("drizzle-inputs.txt", b"PHOTONSTACK_CFA_DRIZZLE 1"),
    "sensorPatternReport": ("sensor-pattern.txt", b"PHOTONSTACK_SENSOR_PATTERN 1"),
}


def originals(data, settings, report, calibration, paths_in_list):
    for item in data["assets"]:
        yield item["originalURL"]
        yield from (item.get("mosaicFolder") or {}).get("frames", [])
    for name in calibration:
        yield from paths_in_list(settings.get("values", {}).get(name, ""))
    for frame in report.get("frames", []):
        yield frame["input"]
    if report.get("masterReused") and report.get("master"):
        yield report["master"]
    operations = data.get("editGraph", {}).get("operations", [])
    for node in [*data.get("artifacts", []), *operations, report]:
        if node.get("kind") == "rawSequence":
            yield from node.get("outputURLs", [])
            for frame in node.get("frames", []):
                if frame.get("sourceURL"):
                    yield frame["sourceURL"]
        params = node.get("parameters", {})
        if params.get("mode") == "deepSkyRecipe":
            yield from (v for k, v in params.items() if k.startswith("inputPath."))
        recipe = params.get("recipe") or node.get("recipe", "")
        if recipe.startswith("PHOTONSTACK_DEEP_SKY_RECIPE 1"):
            for line in recipe.splitlines():
                field, _, value = line.partition(" ")
                if field == "input":
                    yield from paths_in_list(value)
                elif field in calibration:
                    yield from paths_in_list(json.loads(value))


def candidates(data, report, product_fields):
    """Pair each reference with its allowed companion type, never list directories."""
    for item in data.get("artifacts", []):
        if item["kind"] in ARTIFACTS:
            bundle = BUNDLES.get(item.get("parameters", {}).get("productBundle"), {})
            for url in item.get("outputURLs", []):
                yield url, bundle
    workspace = data.get("workspaceState", {})
    yield workspace.get("previewURL"), {}
    yield (workspace.get("lastResult") or {}).get("previewURL"), {}
    for layer in data.get("layers", []):
        yield layer.get("inputURL"), {}
    for operation in data.get("editGraph", {}).get("operations", []):
        params = operation.get("parameters", {})
        if operation["kind"] == "stack" and params.get("mode") == "deepSkyRecipe":
            yield params.get("output"), {}
    for key in product_fields:
        allowed = dict([REPORT_FILES[key]]) if key in REPORT_FILES else {}
        yield report.get(key), allowed


def image_header(path, header):
    extension = path.suffix.lower()
    if extension in (".fit", ".fits", ".fts"):
        return header.startswith(b"SIMPLE  =")
    if extension in (".tiff", ".tif"):
        return header[:4] in (b"II*\0", b"MM\0*", b"II+\0", b"MM\0+")
    if extension in (".heic", ".heif", ".hif"):
        return header[4:8] == b"ftyp" and header[8:12] in (b"heic", b"heix", b"hevc", b"hevx", b"mif1", b"msf1")
    if extension in (".jpeg", ".jpg"):
        return header.startswith(b"\xff\xd8\xff")
    return extension == ".png" and header.startswith(b"\x89PNG\r\n\x1a\n")


def local_product(path, root):
    if path is None:
        raise ValueError("位于其他平台")
    # The journal resolves its own directory; file URLs saved by macOS may
    # still have a system alias such as /var instead of /private/var.
    if sys.platform == "darwin" and path.parts[1:2] in (("var",), ("tmp",), ("etc",)):
        path = Path("/private", *path.parts[1:])
    if not path.is_relative_to(root) or root == root.parent:
        raise ValueError("位于旧工程目录外")
    return path


def checked_info(root, path):
    parent = root
    for part in ("", *path.relative_to(root).parts[:-1]):
        parent /= part
        info = parent.lstat()
        if not stat.S_ISDIR(info.st_mode) or getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT:
            raise ValueError("目录存在链接")
    info = check_leaf(path)
    if info.st_nlink != 1:
        raise ValueError("文件存在硬链接")
    return info


@dataclass(frozen=True)
class LegacyProduct(Product):
    entry: dict = field(default=None, init=False)
    root: Path

    def checked(self):
        # Repeat containment checks at preview/save time, even if a whole
        # directory was moved behind a link without changing the leaf inode.
        checked_info(self.root, self.path)
        return super().checked()


def folded(value):
    return normalize("NFC", value).casefold()


def collect(snapshot, calibration, product_fields, paths_in_list, kinds):
    data, root = snapshot.project, snapshot.root
    settings = data.get("deepSkySettings") or {}
    report = settings.get("lastReport") or {}
    products, warnings, companions, paths = {}, [], [], {}
    try:
        inputs = originals(data, settings, report, calibration, paths_in_list)
        protected = {folded(asset_identity(url)) for url in inputs}
    except (OSError, ValueError, TypeError, KeyError, RuntimeError):
        return {}, ["无法确认所有原片的路径，未自动归档旧版产物。"]
    digests = {}
    for name in ("master", "developed"):
        if report.get(name) and report.get(name + "SHA256"):
            try:
                path = local_product(local_path(report[name]), root)
                digests[path] = report[name + "SHA256"]
            except ValueError:
                pass  # The candidate will be reported below.
    for value, allowed in candidates(data, report, product_fields):
        if not value:
            continue
        try:
            key = reference(value).as_posix()
            if key in products or folded(key) in protected:
                continue
            path = local_product(local_path(value), root)
            if folded(path.as_posix()) in protected:
                continue
            if path in paths:
                if paths[path] != key:
                    warnings.append(f"{value}    同一文件已按另一条路径归档")
                continue
            if path.name not in allowed and kinds.get(path.suffix[1:].lower()) in (None, "raw"):
                raise ValueError("未识别的产物格式")
            info = checked_info(root, path)
            with path.open("rb") as stream:
                if not os.path.samestat(info, os.fstat(stream.fileno())):
                    raise ValueError("读取期间文件改变")
                header = stream.read(48)
            product = LegacyProduct(path, stamp(info)[1], root=root)
            if path.name in allowed and header.startswith(allowed[path.name]):
                companions.append((key, product))
            elif image_header(path, header):
                if path in digests and hash_file(path)[0] != digests[path]:
                    raise ValueError("与报告摘要不符")
                products[key] = product
            else:
                raise ValueError("未识别的产物格式")
            paths[path] = key
        except (OSError, ValueError, RuntimeError) as error:
            warnings.append(f"{value}    {error}")
    folders = {p.path.parent for p in products.values() if p.path.suffix.lower() in (".fits", ".fit", ".fts")}
    for key, product in companions:
        if product.path.parent in folders:
            products[key] = product
        else:
            warnings.append(f"{key}    缺少同目录的 FITS 产物")
    return products, list(dict.fromkeys(warnings))

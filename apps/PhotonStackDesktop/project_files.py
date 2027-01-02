"""Portable file references and immutable, verified package products."""
from __future__ import annotations
from collections import defaultdict
from dataclasses import dataclass
import hashlib
import os
from pathlib import Path, PurePosixPath, PureWindowsPath
import re
import sys
from urllib.parse import unquote, urlsplit

from journal import check_leaf, identifier, new_id

FITS = (".fits", ".fit", ".fts")
TIFF = (".tiff", ".tif")
JPEG = (".jpg", ".jpeg")
HEIF = (".heic", ".heif", ".hif")
DEVELOPED_IMAGES = FITS + TIFF + JPEG + HEIF + (".png",)

# Windows exposes creation time as st_ctime. Linux may advance ctime in
# 4 ms steps with a non-zero offset, even on a nanosecond-capable volume.
# In both cases a same-size rewrite with restored mtime can preserve the stamp.
HASH_SOURCE_VERSIONS = os.name == "nt" or sys.platform.startswith("linux")


def reference(value):
    """Interpret a foreign volume without asking the host to resolve it."""
    if not value or any(c in value for c in "\0\r\n"):
        raise ValueError("工程路径无效")
    if value.startswith("file:"):
        uri = urlsplit(value)
        if uri.query or uri.fragment or not uri.path.startswith("/"):
            raise ValueError("不支持的文件地址")
        value = unquote(uri.path, errors="strict")
        if uri.netloc and uri.netloc.lower() != "localhost":
            value = "//" + uri.netloc + value
    if re.match(r"^/[a-zA-Z]:[/\\]", value):
        value = value[1:]
    windows = value.startswith(("//", "\\\\")) or re.match(r"^[a-zA-Z]:[/\\]", value)
    path = PureWindowsPath(value) if windows else PurePosixPath(value)
    components = value.replace("\\", "/") if windows else value
    if (not path.is_absolute() or not path.name or "." in components.split("/") or ".." in path.parts or
            any(c in value for c in "\0\r\n")):
        raise ValueError(f"工程需要绝对路径   {value}")
    if windows:
        if path.drive.startswith("\\\\"):
            server, share = path.drive[2:].split("\\")
            if server in ("?", ".", "..") or share in (".", "..") or ":" in path.drive:
                raise ValueError("无效的网络卷")
            path = PureWindowsPath(f"//{server.lower()}/{share}/", *path.parts[1:])
        else:
            path = PureWindowsPath(path.drive.upper() + "/", *path.parts[1:])
        if any(":" in part for part in path.parts[1:]):
            raise ValueError("无效的 Windows 路径")
    return path


def local_path(value):
    path = reference(value)
    if isinstance(path, PureWindowsPath) != (os.name == "nt"):
        return None
    return Path(path)


def native(value):
    path = local_path(value)
    if path is None:
        raise ValueError(f"原片位于其他平台，请先重新链接   {value}")
    return path


def asset_identity(value):
    """Match Swift's assetIdentityPath without rebasing foreign volumes on this host."""
    path = local_path(value)
    if path is None or path.drive.startswith("\\\\"):
        return reference(value).as_posix()
    return path.resolve().as_posix()


def product_path(root, source, folder):
    name = reference(source).name
    if os.name == "nt" and (":" in name or "\\" in name or PureWindowsPath(name).is_reserved()
                            or name.rstrip(" .") != name):
        raise ValueError("归档文件名不受支持")
    path = root / "Products" / identifier(folder) / name
    if path.resolve() != path:
        raise ValueError("归档目录不能经由链接访问")
    return path


def stamp(info):
    change = divmod(info.st_ctime_ns, 10**9)
    modified = divmod(info.st_mtime_ns, 10**9)
    prefix = (info.st_dev, info.st_ino, info.st_size)
    return (":".join(map(str, (*prefix, *change))),
            "v2:" + ":".join(map(str, (*prefix, *modified, *change))))


def hash_file(path, destination=None):
    before = check_leaf(path)
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        if not os.path.samestat(os.fstat(stream.fileno()), before):
            raise ValueError("文件在打开时已更换")
        while block := stream.read(1 << 20):
            digest.update(block)
            if destination is not None:
                destination.write(block)
    if stamp(check_leaf(path)) != stamp(before):
        raise ValueError(f"读取期间文件发生变化   {path.name}")
    return digest.hexdigest(), stamp(before)[1]


def _needs_digest(info):
    return HASH_SOURCE_VERSIONS or info.st_ctime_ns % 1_000_000 == 0


def source_version(path, info=None):
    """In-memory comparison only. Preserve the journal's portable stamp format."""
    if info is None and not HASH_SOURCE_VERSIONS:
        info = path.stat()
    if _needs_digest(info):
        return hash_file(path.resolve(strict=True))
    return stamp(info)


def content_digest(path, version):
    if re.fullmatch("[a-f0-9]{64}", version[0]):
        return version[0]
    digest, generation = hash_file(path.resolve(strict=True))
    if generation != version[1]:
        raise ValueError(f"读取摘要前原图发生变化   {path.name}")
    return digest


def publish(staged, output):
    # Match the engine's platform::renameExclusive. POSIX os.rename would overwrite.
    try:
        if os.name == "nt":
            os.rename(staged, output)
        elif sys.platform == "darwin":
            import ctypes
            rename = ctypes.CDLL(None, use_errno=True).renamex_np
            rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
            rename_excl = 0x00000004  # Darwin sys/stdio.h
            if rename(os.fsencode(staged), os.fsencode(output), rename_excl):
                code = ctypes.get_errno()
                raise OSError(code, os.strerror(code), output)
        else:
            os.link(staged, output)
    except FileExistsError as error:
        raise ValueError("目标已存在，请另选新文件名。") from error


def publish_verified(staged, output, parent, original_parent, inspected, versions):
    """Check the inspected generation, sources and destination before claiming a new name."""
    output_digest, generation = hash_file(staged)
    for path, version in versions:
        if source_version(path) != version:
            raise ValueError(f"处理期间原图发生变化，请重新选择    {path}")
    final = check_leaf(staged)
    if final.st_nlink != 1 or inspected != generation or stamp(final)[1] != generation:
        raise ValueError("发布前处理结果已变化。")
    if not os.path.samestat(original_parent, output.parent.stat()):
        raise ValueError("处理期间目标文件夹已更换。")
    publish(staged, parent / output.name)
    return output_digest


@dataclass(frozen=True)
class Product:
    path: Path
    generation: str
    entry: dict | None = None

    def _checked_info(self):
        info = check_leaf(self.path)
        if stamp(info)[1] != self.generation:
            raise ValueError(f"处理产物已更改，请重新打开工程   {self.path.name}")
        return info

    def checked(self):
        self._checked_info()
        return self.path

    def verified_entry(self):
        # Reuse skips the copy that normally verifies bytes against the catalog.
        if _needs_digest(self._checked_info()) and hash_file(self.path) != (self.entry["digest"], self.generation):
            raise ValueError(f"归档副本已更改，未保存工程版本   {self.path.name}")
        return self.entry


def restore(snapshot):
    result = {}
    for source, entry in snapshot.products.items():
        key = reference(source).as_posix()
        if key in result:
            raise ValueError("工程包含重复的归档地址")
        path = product_path(snapshot.root, source, entry["folder"])
        digest, current = hash_file(path)
        if digest != entry["digest"]:
            raise ValueError(f"工程产物校验失败   {path.name}")
        result[key] = Product(path, current, entry)
    return result


def archive(root, products, reuse):
    """Create immutable siblings first. Only a committed revision publishes them."""
    groups = defaultdict(list)
    catalog, verified = {}, {}
    for source, product in products.items():
        if reuse and product.entry:
            catalog[source] = product.verified_entry()
            verified[source] = product
        else:
            product.checked()
            groups[product.path.parent].append((source, product))
    for members in groups.values():
        folder = new_id()
        for source, product in members:
            path = product_path(root, source, folder)
            path.parent.mkdir(parents=True, exist_ok=True)
            with path.open("xb") as out:
                digest, generation = hash_file(product.checked(), out)
                out.flush()
                os.fsync(out.fileno())
            if generation != product.generation or (product.entry and digest != product.entry["digest"]):
                raise ValueError("归档来源在保存时已更换")
            archived, current = hash_file(path)
            if archived != digest:
                raise ValueError("归档副本校验失败")
            entry = dict(folder=folder, digest=digest, generation=generation,
                         archiveGeneration=stamp(check_leaf(path))[0])
            catalog[source] = entry
            verified[source] = Product(path, current, entry)
    return catalog, verified

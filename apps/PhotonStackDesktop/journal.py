"""PhotonStorage v1 journal adapter. Keep SQLite transactions short and append-only."""
from contextlib import closing, contextmanager
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import stat
import time
from uuid import UUID, uuid4

DATABASE = "project.sqlite"
MAX_DOCUMENT = 256 << 20
APP_ID = 0x5053544B
# Match PhotonStorage.ProjectJournal, including the global ordinal across all kinds.
TABLES = (
    """CREATE TABLE revisions(
       id INTEGER PRIMARY KEY, project TEXT NOT NULL, created REAL NOT NULL,
       automatic INTEGER NOT NULL, digest BLOB NOT NULL, document BLOB NOT NULL
    ) STRICT""",
    """CREATE TABLE records(
       revision INTEGER NOT NULL REFERENCES revisions(id) ON DELETE CASCADE,
       kind TEXT NOT NULL, item TEXT NOT NULL, ordinal INTEGER NOT NULL, value TEXT NOT NULL,
       PRIMARY KEY(revision,kind,item)
    ) WITHOUT ROWID, STRICT""",
)


def identifier(value):
    canonical = str(UUID(value)).upper()
    if canonical != value.upper():
        raise ValueError("无效的工程标识")
    return canonical


def new_id():
    return str(uuid4()).upper()


def check_leaf(path):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT:
        raise ValueError(f"工程文件必须是普通文件   {path.name}")
    return info


@contextmanager
def connection(root, mode):
    path = root.resolve(strict=True) / DATABASE
    if mode == "create":
        path.touch(exist_ok=False)
    original = check_leaf(path)
    for suffix in ("-wal", "-shm", "-journal"):
        sibling = path.with_name(path.name + suffix)
        if os.path.lexists(sibling):
            check_leaf(sibling)
    uri = path.as_uri() + ("?mode=ro" if mode == "read" else "?mode=rw")
    with closing(sqlite3.connect(uri, timeout=3, uri=True, isolation_level=None)) as db:
        if not os.path.samestat(original, check_leaf(path)):
            raise ValueError("工程数据库在打开时已更换")
        db.execute("PRAGMA trusted_schema=OFF")
        db.execute("PRAGMA foreign_keys=ON")
        db.execute("PRAGMA synchronous=FULL")
        with db:
            db.execute("BEGIN" if mode == "read" else "BEGIN IMMEDIATE")
            if mode == "create":
                db.execute(f"PRAGMA application_id={APP_ID}")
                db.execute("PRAGMA user_version=1")
                for sql in TABLES:
                    db.execute(sql)
            elif (db.execute("PRAGMA application_id").fetchone()[0] != APP_ID or
                  db.execute("PRAGMA user_version").fetchone()[0] != 1):
                raise ValueError("不支持的工程数据库版本")
            # Refuse to write through views or custom triggers in a foreign schema.
            schema = db.execute("SELECT type, name FROM sqlite_schema WHERE name NOT GLOB 'sqlite_*'").fetchall()
            if sorted(schema) != [("table", "records"), ("table", "revisions")]:
                raise ValueError("工程数据库结构异常")
            yield db


def history(root):
    with connection(root, "read") as db:
        return db.execute("SELECT id,created,automatic,length(document) FROM revisions ORDER BY id DESC").fetchall()


def unique_keys(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("工程文档包含重复字段")
    return result


def decode(data):
    return json.loads(data.decode("utf-8"), object_pairs_hook=unique_keys)


def head(db):
    return db.execute("SELECT id,project,digest FROM revisions ORDER BY id DESC LIMIT 1").fetchone()


def verified_document(db, number, owner):
    row = db.execute("""
        SELECT project,digest,document FROM revisions
        WHERE id=? AND length(digest)=32 AND length(document) BETWEEN 1 AND ?
    """, (number, MAX_DOCUMENT)).fetchone()
    if not row or row[0] != owner or hashlib.sha256(row[2]).digest() != row[1]:
        raise ValueError("工程版本缺失或摘要校验失败")
    return row[2]


@dataclass(frozen=True)
class Snapshot:
    root: Path
    revision: int
    latest: tuple
    project: dict
    products: dict


def read(root, revision=None):
    root = Path(root).resolve(strict=True)
    if not os.path.lexists(root / DATABASE) and revision is None:
        legacy = root / "project.json"
        if check_leaf(legacy).st_size > MAX_DOCUMENT:
            raise ValueError("工程文档过大")
        with legacy.open("rb") as stream:
            data = stream.read(MAX_DOCUMENT + 1)
        if len(data) > MAX_DOCUMENT:
            raise ValueError("工程文档过大")
        return Snapshot(root, 0, None, decode(data), {})
    with connection(root, "read") as db:
        latest = head(db)
        if not latest:
            raise ValueError("工程没有已保存的版本")
        number = latest[0] if revision is None else revision
        document = verified_document(db, number, latest[1])
    data = decode(document)
    if identifier(data["project"]["id"]) != latest[1]:
        raise ValueError("工程版本与所属项目不一致")
    return Snapshot(root, number, latest, data["project"], data["products"])


def append(root, latest, project, products, records):
    owner = identifier(project["id"])
    data = json.dumps(dict(project=project, products=products), sort_keys=True, ensure_ascii=False,
                      separators=(",", ":"), allow_nan=False).encode()
    if len(data) > MAX_DOCUMENT:
        raise ValueError("工程文档过大")
    digest = hashlib.sha256(data).digest()
    with connection(root, "create" if latest is None else "write") as db:
        if head(db) != latest or (latest and latest[1] != owner):
            raise ValueError("工程已被其他窗口修改，请重新打开后再保存")
        if latest:
            verified_document(db, latest[0], owner)
        cursor = db.execute("""
            INSERT INTO revisions(project,created,automatic,digest,document) VALUES(?,?,0,?,?)
        """, (owner, time.time(), digest, data))
        number = cursor.lastrowid
        db.executemany("INSERT INTO records(revision,kind,item,ordinal,value) VALUES(?,?,?,?,?)",
                       ((number, kind, identifier(item), i, value)
                        for i, (kind, item, value) in enumerate(records)))
    return Snapshot(root, number, (number, owner, digest), project, products)

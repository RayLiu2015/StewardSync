#!/usr/bin/env python3
"""Import local exports and check explicitly configured backup metadata."""
import argparse
from contextlib import closing
import datetime as dt
import fcntl
import hashlib
import io
import json
import os
from pathlib import Path
import sqlite3
import stat
import sys
import tempfile

ARCHIVE = Path.home() / "Library/Application Support/StewardSyncOpen/Workspace/Archive"
sys.path.insert(0, str(Path(__file__).resolve().parent))

from backup import BACKUP, TZ, check_backup, compare_activity
from history import EXPORTS, LINK, find_history, inspect_export
from records import encoded, key, read_records, read_view, require

ROOT = ARCHIVE / "messages" / "wechat"
SCHEMA = """
BEGIN;
CREATE TABLE source (
    id TEXT PRIMARY KEY, digest TEXT NOT NULL, label TEXT NOT NULL,
    kind TEXT NOT NULL, received TEXT NOT NULL, rows INTEGER NOT NULL
);
CREATE TABLE record (
    uid TEXT NOT NULL, version TEXT NOT NULL, sent TEXT NOT NULL, chat TEXT NOT NULL,
    sender TEXT NOT NULL, direction TEXT NOT NULL, kind TEXT NOT NULL, body TEXT,
    incomplete INTEGER NOT NULL, media TEXT NOT NULL, PRIMARY KEY(uid,version)
);
CREATE INDEX by_time ON record(sent);
CREATE TABLE origin (
    source_id TEXT NOT NULL REFERENCES source(id), position INTEGER NOT NULL,
    uid TEXT NOT NULL, version TEXT NOT NULL, PRIMARY KEY(source_id,position),
    FOREIGN KEY(uid,version) REFERENCES record(uid,version)
);
CREATE TABLE attachment (
    uid TEXT NOT NULL, version TEXT NOT NULL, position INTEGER NOT NULL, digest TEXT NOT NULL,
    PRIMARY KEY(uid,version,position), FOREIGN KEY(uid,version) REFERENCES record(uid,version)
);
PRAGMA user_version=1;
COMMIT;
"""
FORMATS = {".txt", ".json", ".jsonl", ".clip", ".wxview"}
def private_dir(path):
    require(not path.is_symlink() and path.is_dir() and path.resolve() == path)
    info = path.stat()
    require(info.st_uid == os.getuid() and info.st_mode & 0o077 == 0)


def ordinary(path):
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and info.st_nlink == 1)
    return info.st_size, info.st_mtime_ns, info.st_ino


def checksum(path, target=None):
    before = ordinary(path)
    h = hashlib.sha256()
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW), "rb") as f:
        for block in iter(lambda: f.read(1024 * 1024), b""):
            h.update(block)
            if target is not None:
                target.write(block)
    require(before == ordinary(path))
    return h.hexdigest()


def put(path, data):
    fd, name = tempfile.mkstemp(dir=path.parent)
    temp = Path(name)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        require(temp.read_bytes() == data)
        os.replace(temp, path)
        require(path.read_bytes() == data)
    finally:
        temp.unlink(missing_ok=True)


def object_path(folder, digest):
    require(len(digest) == 64 and all(c in "0123456789abcdef" for c in digest))
    return folder / digest


def archive(folder, src, digest):
    target = object_path(folder, digest)
    if target.exists() or target.is_symlink():
        require(checksum(target) == digest)
        return target
    fd, name = tempfile.mkstemp(dir=folder)
    temp = Path(name)
    try:
        with os.fdopen(fd, "wb") as output:
            require(checksum(src, output) == digest)
            output.flush()
            os.fsync(output.fileno())
        require(checksum(temp) == digest)
        os.replace(temp, target)
        require(checksum(target) == digest)
        return target
    finally:
        temp.unlink(missing_ok=True)


def connect(database, create=False):
    mode = "rwc" if create else "rw"
    if not create:
        ordinary(database)
    db = sqlite3.connect(database.as_uri() + "?mode=" + mode, uri=True)
    try:
        db.execute("PRAGMA foreign_keys=ON")
        db.execute("PRAGMA trusted_schema=OFF")
        db.execute("PRAGMA temp_store=MEMORY")
        if create:
            db.executescript(SCHEMA)
        require(db.execute("PRAGMA user_version").fetchone() == (1,))
        require(db.execute("PRAGMA quick_check").fetchall() == [("ok",)])
        require(not db.execute("PRAGMA foreign_key_check").fetchone())
        return db
    except Exception:
        db.close()
        raise


def verify_records(db):
    """Check private archive contents, including valid SQL edits that quick_check cannot detect."""
    cursor = db.execute("SELECT uid,version,sent,chat,sender,direction,kind,body,media,incomplete FROM record")
    for uid, version, sent, chat, sender, direction, kind, body, media, missing in cursor:
        require(key([uid, sent, chat, sender, direction, kind, body, json.loads(media), bool(missing)]) == version)
    require(not db.execute("""SELECT 1 FROM source s WHERE s.rows<=0 OR
                              s.rows!=(SELECT count(*) FROM origin o WHERE o.source_id=s.id) LIMIT 1""").fetchone())


def ingest(db, root, src, now):
    kind = src.suffix.lower()
    digest = checksum(src)
    # Text has no embedded conversation name. Treat its basename as the user's label.
    label = src.stem if kind == ".txt" else ""
    identifier = key([digest, kind, label])
    if db.execute("SELECT 1 FROM source WHERE id=?", (identifier,)).fetchone():
        return
    with db:
        db.execute("INSERT INTO source VALUES(?,?,?,?,?,0)", (identifier, digest, label, kind, now.isoformat()))
        n = 0
        # Parse and hash the same immutable snapshot. A bad export cannot partly enter the index.
        with tempfile.TemporaryFile(dir=root) as sample:
            require(checksum(src, sample) == digest)
            sample.seek(0)
            with io.TextIOWrapper(sample, encoding="utf-8-sig", newline="") as stream:
                if kind == ".wxview":
                    observed, entries = read_view(stream, src.stem)
                    db.execute("UPDATE source SET received=? WHERE id=?", (observed, identifier))
                else:
                    entries = read_records(stream, kind, label)
                for n, entry in enumerate(entries, 1):
                    uid, sent, chat, sender, direction, msg_type, body, media, incomplete = entry
                    version = key(entry)
                    db.execute("""INSERT INTO record VALUES(?,?,?,?,?,?,?,?,?,?)
                                  ON CONFLICT(uid,version) DO NOTHING""",
                               (uid, version, sent, chat, sender, direction, msg_type, body,
                                int(incomplete), encoded(media).decode()))
                    db.execute("INSERT INTO origin VALUES(?,?,?,?)", (identifier, n, uid, version))
        require(n > 0)
        db.execute("UPDATE source SET rows=? WHERE id=?", (n, identifier))
        require(db.execute("SELECT count(*) FROM origin WHERE source_id=?", (identifier,)).fetchone()[0] == n)
        archive(root / "originals", src, digest)


def media_source(inbox, item):
    name = item["path"] if isinstance(item, dict) else item
    require(isinstance(name, str) and name and "\x00" not in name)
    relative = Path(name)
    require(not relative.is_absolute() and ".." not in relative.parts and relative.parts[:1] == ("media",))
    path = inbox / relative
    require(path.resolve() == path)
    return path


def retry_media(db, root, problems):
    for uid, version, media in db.execute("SELECT uid,version,media FROM record WHERE media!='[]'"):
        for i, item in enumerate(json.loads(media)):
            args = (uid, version, i)
            old = db.execute("SELECT digest FROM attachment WHERE uid=? AND version=? AND position=?", args).fetchone()
            try:
                if old:
                    require(checksum(object_path(root / "attachments", old[0])) == old[0])
                    continue
                path = media_source(root / "inbox", item)
                digest = checksum(path)
                require(path.stat().st_size > 0)
                if isinstance(item, dict):
                    require(item.get("sha256", digest) == digest)
                    require(item.get("size", path.stat().st_size) == path.stat().st_size)
                archive(root / "attachments", path, digest)
                with db:
                    db.execute("INSERT INTO attachment VALUES(?,?,?,?)", (*args, digest))
            except (OSError, ValueError, KeyError, TypeError, RuntimeError):
                problems.add(key(["media", args]))


def match_windows(db):
    """Prefer dated history over same-day overlapping windows, keeping every original."""
    db.execute("CREATE TEMP TABLE IF NOT EXISTS overlap(id INTEGER PRIMARY KEY)")
    db.execute("DELETE FROM overlap")
    pairs = set()
    # History rows run newest-first, chat rows oldest-first. A single matching
    # greeting is insufficient to consider two observations equivalent.
    for category in ("wx_history", "wx_window"):
        previous = None
        for source, pos, row, chat, day, body in db.execute("""
                SELECT o.source_id,o.position,r.rowid,r.chat,substr(s.received,1,10),r.body
                FROM origin o JOIN record r USING(uid,version) JOIN source s ON s.id=o.source_id
                WHERE s.kind='.wxview' AND r.kind=? ORDER BY o.source_id,o.position""", (category,)):
            if previous and previous[:2] == (source, pos-1) and previous[3] != body:
                if category == "wx_history":
                    pairs.add((chat, day, body, previous[3]))
                elif (chat, day, previous[3], body) in pairs:
                    db.executemany("INSERT OR IGNORE INTO overlap VALUES(?)", [(previous[2],), (row,)])
            previous = (source, pos, row, body)


def stats(db):
    match_windows(db)
    def count(sql):
        return db.execute(sql).fetchone()[0]
    return {"exports": count("SELECT count(*) FROM source"),
            "messages": count("""SELECT count(DISTINCT uid) FROM record WHERE kind NOT IN ('excerpt','wx_placeholder')
                                 AND rowid NOT IN (SELECT id FROM overlap)"""),
            "window_text": count("""SELECT count(*) FROM record WHERE kind IN ('wx_history','wx_window')
                                    AND rowid NOT IN (SELECT id FROM overlap)"""),
            "timed_text": count("SELECT count(*) FROM record WHERE kind='wx_history'"),
            "overlap": count("SELECT count(*) FROM overlap"),
            "placeholders": count("SELECT count(*) FROM record WHERE kind='wx_placeholder'"),
            "excerpts": count("SELECT count(DISTINCT uid) FROM record WHERE kind='excerpt'"),
            "variants": count("SELECT count(*)-count(DISTINCT uid) FROM record"),
            "attachments": count("SELECT count(*) FROM attachment")}


def import_all(root, now, problems):
    for name in ("inbox", "originals", "attachments"):
        private_dir(root / name)
    inbox = root / "inbox"
    sources = [p for p in inbox.iterdir() if not p.name.startswith(".") and p.name != "media"]
    dbpath = root / "archive.sqlite"
    new = not dbpath.exists()
    if new:
        require(not dbpath.is_symlink() and not (root / ".indexed").exists())
        require(not any((root / "originals").iterdir()) and not any((root / "attachments").iterdir()))
        if not sources:
            return {"status": "awaiting_export", "messages": 0, "excerpts": 0}
    # Stage first import privately. Never install an empty replacement archive.
    with tempfile.TemporaryDirectory(dir=root) as tmp:
        candidate = Path(tmp) / "index" if new else dbpath
        with closing(connect(candidate, new)) as db:
            verify_records(db)
            for (digest,) in db.execute("SELECT DISTINCT digest FROM source"):
                require(checksum(object_path(root / "originals", digest)) == digest)
            before = stats(db)
            failed = 0
            for src in sorted(sources):
                try:
                    require(src.suffix.lower() in FORMATS and not src.is_symlink())
                    ingest(db, root, src, now)
                except (OSError, ValueError, TypeError, KeyError, AttributeError, OverflowError, RecursionError):
                    problems.add(key(["input", src.name]))
                    failed += 1
            media_before = len(problems)
            retry_media(db, root, problems)
            media_pending = len(problems) - media_before
            incomplete = 0
            for (version,) in db.execute("SELECT version FROM record WHERE incomplete AND kind!='wx_placeholder'"):
                problems.add(key(["incomplete", version]))
                incomplete += 1
            for (uid,) in db.execute("SELECT uid FROM record GROUP BY uid HAVING count(*)>1"):
                problems.add(key(["variants", uid]))
            after = stats(db)
            require(db.execute("PRAGMA quick_check").fetchall() == [("ok",)])
        if after["exports"] and new:
            os.replace(candidate, dbpath)
            put(root / ".indexed", b"1\n")
        if after["exports"]:
            with closing(connect(dbpath)) as verify:
                require(stats(verify) == after)
                verify_records(verify)
    status = "imported" if sources else "awaiting_export"
    if failed or incomplete or media_pending or after["variants"]:
        status = "needs_review"
    return dict(after, status=status, invalid_inputs=failed, media_pending=media_pending,
                incomplete=incomplete, added={k: v - before[k] for k, v in after.items()})


def sync(root=ROOT, base=BACKUP, now=None):
    now = now or dt.datetime.now(TZ)
    private_dir(root)
    config = {}
    if (root / "settings.json").exists():
        ordinary(root / "settings.json")
        config = json.loads((root / "settings.json").read_bytes())
        require(config["version"] == 1)
    with os.fdopen(os.open(root / ".lock", os.O_NOFOLLOW | os.O_CREAT | os.O_RDWR, 0o600), "r+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        report = root / "last-run.json"
        previous = {}
        if report.exists():
            ordinary(report)
            previous = json.loads(report.read_bytes())
        backup = (check_backup(base, config["backup_folder_hash"], now, config.get("backup_set_hash"))
                  if config.get("backup_folder_hash") else {"status": "not_configured"})
        backup["activity"] = compare_activity(backup, previous.get("backup", {}))
        problems = set()
        if backup["activity"] == "fewer_files":
            problems.add("backup_fewer_files")
        if backup["status"] not in ("files_seen", "recent_writes", "not_configured"):
            problems.add("backup_" + backup["status"])
        observation = {"status": "not_requested"}
        try:
            readable = import_all(root, now, problems)
        except (OSError, ValueError, sqlite3.Error, KeyError, TypeError, RuntimeError):
            readable = {"status": "archive_error"}
            problems.add("archive_error")
        if readable["status"] == "awaiting_export":
            problems.add("awaiting_export")
        result = {"checked_at": now.isoformat(timespec="seconds"), "backup": backup, "capture": observation,
                  "readable": readable,
                  "new_issues": len(problems - set(previous.get("issues", [])))}
        put(report, encoded(dict(result, issues=sorted(problems))) + b"\n")
        return result


def search_records(root, query):
    private_dir(root)
    path = root / "archive.sqlite"
    if not path.exists() and not (root / ".indexed").exists():
        return []
    ordinary(path)
    with closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)) as db:
        db.execute("PRAGMA trusted_schema=OFF")
        db.execute("PRAGMA temp_store=MEMORY")
        match_windows(db)
        db.row_factory = sqlite3.Row
        rows = db.execute("""SELECT r.uid, r.sent, r.chat, r.sender, r.direction, r.kind, r.body,
                             min(s.received) AS received, o.position, s.digest AS original
                             FROM record r JOIN origin o USING(uid,version)
                             JOIN source s ON s.id=o.source_id
                             WHERE r.rowid NOT IN (SELECT id FROM overlap) AND
                             (instr(lower(r.chat),lower(?)) OR instr(lower(r.sender),lower(?))
                             OR instr(lower(r.body),lower(?)) OR instr(r.sent,?))
                             GROUP BY r.uid,r.version ORDER BY coalesce(nullif(r.sent,''),received) DESC,
                             CASE WHEN r.sent='' THEN -o.position ELSE o.position END LIMIT 100""",
                          (query,) * 4)
        return [dict(row) for row in rows]


def search_phone_notes(notes, query):
    """Look through explicitly labelled excerpts in the existing local Notes archive only."""
    if not query.strip():
        return []
    prefix = "微信摘录｜"
    manifest = notes / "manifest.json"
    if manifest.resolve() != manifest or not manifest.is_file():
        return []
    index = json.loads(manifest.read_bytes())["notes"]
    matches = []
    for note_id, entry in index.items():
        title = entry.get("title") or ""
        if entry.get("status") != "synced" or not title.startswith(prefix):
            continue
        chat = title[len(prefix):].strip()
        path = notes / entry["path"]
        if not chat or path.resolve() != path or notes not in path.parents or path.name != note_id:
            continue
        meta, raw = path / "metadata.json", path / "原文.txt"
        if any(f.is_symlink() or not f.is_file() for f in (meta, raw)):
            continue
        metadata = json.loads(meta.read_bytes())
        if metadata.get("id") != note_id or metadata.get("title") != title:
            continue
        first, _, body = raw.read_bytes().decode("utf-8").partition("\n")
        if first.rstrip("\r") != title or not body.strip():
            continue
        if query.casefold() not in chat.casefold() and query.casefold() not in body.casefold():
            continue
        matches.append(dict(uid=key(["apple_notes", note_id]), chat=chat, sent="", sender="",
                            direction="unknown", kind="note_excerpt", body=body,
                            received=metadata["modified"], note_id=note_id))
    return matches


def link_history(root, folder, base=EXPORTS):
    """Keep a receipt only. Never follow links or automatically choose a conversation."""
    private_dir(root)
    require(folder.parent == base and folder.resolve() == folder)
    receipt, _ = inspect_export(folder)
    dest = root / LINK
    if dest.exists() or dest.is_symlink():
        ordinary(dest)
        require(json.loads(dest.read_bytes()) == receipt)
    else:
        put(dest, encoded(receipt) + b"\n")
    return {k: receipt[k] for k in ("rows", "texts", "first", "last")}


def search(root, query, base=EXPORTS):
    hits = search_records(root, query)
    notes = root.parent.parent / "journals" / "备忘录"
    hits += search_phone_notes(notes, query)
    try:
        hits += find_history(root, query, base)
    except (OSError, ValueError, KeyError, TypeError, AttributeError, OverflowError):
        print("历史导出不可用或未通过校验，仅显示其他来源。", file=sys.stderr)
    return sorted(hits, key=lambda h: h["sent"] or h["received"], reverse=True)[:100]


def save_clip(root, clip):
    private_dir(root)
    private_dir(root / "inbox")
    require(isinstance(clip["chat"], str) and clip["chat"].strip())
    require(isinstance(clip["text"], str) and clip["text"].strip())
    path = root / "inbox" / (key(clip) + ".clip")
    data = encoded(clip)
    if path.exists() or path.is_symlink():
        ordinary(path)
        require(path.read_bytes() == data)
    else:
        put(path, data)
    return path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--search", action="store_true", help="Read query from stdin. Local private results.")
    mode.add_argument("--clip", action="store_true", help="Save an explicitly pasted passage from stdin.")
    mode.add_argument("--link-history", action="store_true", help="Verify and link an existing export folder from stdin.")
    args = parser.parse_args()
    if args.link_history:
        result = link_history(ROOT, Path(sys.stdin.read().rstrip("\n")))
    elif args.search:
        result = search(ROOT, sys.stdin.read().strip())
    else:
        if args.clip:
            save_clip(ROOT, json.load(sys.stdin))
        result = sync()
    print(json.dumps(result, ensure_ascii=False))
    return int(result.get("readable", {}).get("status") == "archive_error") if isinstance(result, dict) else 0


if __name__ == "__main__":
    os.umask(0o077)
    try:
        raise SystemExit(main())
    except Exception as error:
        print(json.dumps({"failure": type(error).__name__}))
        raise SystemExit(1)

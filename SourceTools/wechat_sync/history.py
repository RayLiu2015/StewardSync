"""Read a pinned, previously exported plaintext conversation. No client or network access."""
from collections import deque
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import stat

from backup import TZ, folder_key
from records import key, require

EXPORTS = Path.home() / "Documents" / "微信聊天导出"
LINK = "linked-history.json"
RAW = "原始记录.jsonl"
SUMMARY = "导出核对.json"


def checked_file(path):
    info = path.lstat()
    require(path.resolve() == path and stat.S_ISREG(info.st_mode) and info.st_nlink == 1)
    require(info.st_uid == os.getuid() and not info.st_mode & 0o077)
    return os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW), "rb")


def read_small(path):
    with checked_file(path) as stream:
        data = stream.read(8 * 1024 * 1024)
        require(not stream.read(1))
        return data


def inspect_export(folder, query="", expected=None):
    source = folder / "导出"
    manifest = read_small(source / "文件校验.json")
    receipt = dict(version=1, folder=folder_key(folder), manifest=hashlib.sha256(manifest).hexdigest())
    if expected is not None:
        require(all(expected[k] == v for k, v in receipt.items()))
    files = json.loads(manifest)
    info = read_small(source / SUMMARY)
    require(hashlib.sha256(info).hexdigest() == files[SUMMARY]["sha256"] and len(info) == files[SUMMARY]["bytes"])
    summary = json.loads(info)
    chat = summary["联系人"]
    require(isinstance(chat, str) and chat.strip() and summary["正文解码失败数"] == 0)
    needle = query.strip().casefold()
    matches = deque(maxlen=100)
    digest = hashlib.sha256()
    size = total = texts = 0
    first = previous = None
    # Verify the exact stream searched before returning any hits. The original
    # export is chronological. Keep only the latest matching rows in memory.
    with checked_file(source / RAW) as stream:
        for total, line in enumerate(stream, 1):
            size += len(line)
            digest.update(line)
            row = json.loads(line)
            stamp = dt.datetime.fromisoformat(row["datetime"])
            require(stamp.tzinfo and stamp.timestamp() == row["create_time"])
            require(previous is None or previous <= stamp)
            first = first or stamp
            previous = stamp
            text = row["local_type"] == 1
            texts += int(text)
            body = row["message_content"] if text else row["readable_content"]
            require(isinstance(body, str) and (not text or body))
            sender = "" if row["local_type"] == 10000 else row["sender"]
            if not needle or not any(needle in field.casefold() for field in (chat, sender, body, row["datetime"])):
                continue
            direction = "unknown"
            if sender == "我" and chat != "我":
                direction = "outgoing"
            elif sender == chat and chat != "我" and row["sender_username"] == row["chat_username"]:
                direction = "incoming"
            matches.append(dict(uid=key(["history", files[RAW]["sha256"], total]),
                                chat=chat, sender=sender, sent=row["datetime"], received="",
                                direction=direction, kind="history_text" if text else "history_display",
                                body=body, original=files[RAW]["sha256"], position=total))
    require(size == files[RAW]["bytes"] and digest.hexdigest() == files[RAW]["sha256"])
    require(total > 0 and total == summary["记录总数"] and texts == summary["类型统计"]["文字"])
    for instant, label in ((first, "最早记录"), (previous, "最新记录")):
        require(instant.astimezone(TZ).strftime("%Y-%m-%d %H:%M:%S") == summary[label])
    receipt.update(rows=total, texts=texts, first=first.isoformat(), last=previous.isoformat())
    require(expected is None or receipt == expected)
    return receipt, list(reversed(matches))


def find_history(root, query, base=EXPORTS):
    link = root / LINK
    if not query.strip() or not link.exists():
        return []
    expected = json.loads(read_small(link))
    folder = next((p for p in base.iterdir() if folder_key(p) == expected["folder"]), None)
    require(folder is not None)
    return inspect_export(folder, query, expected)[1]

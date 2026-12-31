"""Readers for local exports and passive snapshots. No network or UI access."""
from collections import Counter
import datetime as dt
import hashlib
import json
import re
from backup import TZ


def encoded(value):
    return json.dumps(value, ensure_ascii=False, allow_nan=False, sort_keys=True, separators=(",", ":")).encode()


def key(value):
    return hashlib.sha256(encoded(value)).hexdigest()


def require(condition):
    if not condition:
        raise ValueError("invalid export")


def string_id(value):
    require(isinstance(value, (str, int)) and not isinstance(value, bool) and str(value).strip())
    return str(value)


HISTORY_TIME = re.compile(r" (\d{4}年\d{1,2}月\d{1,2}日 \d{1,2}:\d{2})\Z")
PLACEHOLDER = re.compile(r"\[(?:图片|语音|视频|文件|表情|动画表情|小程序|链接|位置|视频号|聊天记录|名片|语音通话|视频通话)\]")


def read_view(stream, fingerprint):
    item = json.load(stream)
    screen = item["screen"]
    require(screen["version"] == 1 and key(screen) == fingerprint)
    view, chat, rows = screen["view"], screen["chat"], screen["rows"]
    require(view in ("conversation", "history") and isinstance(chat, str) and chat.strip())
    require(isinstance(rows, list) and rows)
    seen = dt.datetime.fromisoformat(item["observed"])
    require(seen.tzinfo is not None)
    seen = seen.astimezone(TZ)
    entries, repeats = [], Counter()
    for raw in rows:
        require(isinstance(raw, str) and raw)
        body, sent = raw, ""
        stamp = HISTORY_TIME.search(raw) if view == "history" else None
        if stamp and stamp.start():
            moment = dt.datetime.strptime(stamp[1], "%Y年%m月%d日 %H:%M")
            sent = moment.replace(tzinfo=TZ).isoformat(timespec="minutes")
            body = raw[:stamp.start()]
        placeholder = bool(PLACEHOLDER.fullmatch(body.strip()))
        kind = "wx_placeholder" if placeholder else ("wx_history" if sent else "wx_window")
        # No reliable message IDs, author or direction are exposed by these views.
        base = key(["wxview", chat, view, sent or seen.date().isoformat(), body])
        repeats[base] += 1
        uid = key([base, repeats[base]])
        entries.append((uid, sent, chat, "", "unknown", kind, body, [], placeholder))
    return seen.isoformat(), entries


def chatlab(stream, suffix):
    if suffix == ".json":
        data = json.load(stream)
        require(isinstance(data, dict) and isinstance(data.get("messages"), list))
        return data, iter(data["messages"])
    lines = (json.loads(line) for line in stream if line.strip() and not line.lstrip().startswith("#"))
    header = next(lines, None)
    require(isinstance(header, dict) and header.get("_type") == "header")

    def records():
        for item in lines:
            require(isinstance(item, dict) and item.get("_type") in ("member", "message"))
            if item["_type"] == "message":
                item.pop("_type")
                yield item
            else:
                header.setdefault("members", []).append(item)

    return header, records()


def read_records(source, suffix, label):
    # A copied passage is a single excerpt, even when it looks like many messages.
    if suffix in {".txt", ".clip"}:
        if suffix == ".clip":
            clip = json.load(source)
            label = clip["chat"]
            text = clip["text"]
            require(isinstance(label, str) and label.strip())
        else:
            text = source.read()
        require(isinstance(text, str) and text.strip())
        yield (key(["excerpt", label, text]), "", label, "", "unknown", "excerpt", text, [], False)
        return

    header, items = chatlab(source, suffix)
    require(header["chatlab"]["version"] in ("0.0.1", "0.0.2"))
    meta = header["meta"]
    require(meta["platform"].lower() in {"wechat", "weixin", "wx", "微信"})
    require(meta["type"] in ("group", "private") and isinstance(meta["name"], str) and meta["name"].strip())
    chat = meta["name"]
    chat_id = meta.get("groupId") or meta.get("peerId") or meta.get("conversationId")
    owner = meta.get("ownerId") or header["chatlab"].get("ownerId")
    def scope():
        members = header.get("members", [])
        ids = sorted(str(m["platformId"]) for m in members) if meta["type"] == "private" else []
        return [str(owner or ""), meta["type"], str(chat_id) if chat_id else [chat, ids]]
    repeats = Counter()
    names = None
    for item in items:
        require(isinstance(item, dict))
        ts = item["timestamp"]
        require(type(ts) is int and 0 < ts < 10**11)
        date = dt.datetime.fromtimestamp(ts, TZ).isoformat()
        sender = string_id(item["sender"])
        if names is None:
            names = {str(m["platformId"]): m.get("groupNickname") or m.get("accountName")
                     for m in header.get("members", [])}
            session = scope()
        name = item.get("groupNickname") or item.get("accountName") or names.get(sender) or sender
        require(isinstance(name, str))
        direction = "unknown"
        if owner is not None:
            direction = "outgoing" if str(owner) == sender else "incoming"
        elif type(item.get("isSelf")) is bool:
            direction = "outgoing" if item["isSelf"] else "incoming"
        kind, body = item["type"], item["content"]
        require(type(kind) is int and (body is None or isinstance(body, str)))
        attachments = item.get("attachments", [])
        require(isinstance(attachments, list))
        message_id = item.get("platformMessageId")
        if message_id not in (None, "", 0, "0"):
            uid = key([session, "id", string_id(message_id)])
        else:
            # Preserve repeats even when sender, second and content are identical.
            base = key([session, "content", sender, ts, kind, body, attachments])
            repeats[base] += 1
            uid = key([base, repeats[base]])
        incomplete = (kind == 0 and not body) or (kind in (1, 2, 3, 4, 5) and not attachments)
        yield (uid, date, chat, name, direction, str(kind), body, attachments, incomplete)

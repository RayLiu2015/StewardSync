import datetime as dt
import hashlib
import json
import os
from contextlib import closing
from pathlib import Path
import sqlite3
import tempfile
import unittest
import io
from contextlib import redirect_stderr
from unittest.mock import patch

import backup
from history import LINK, RAW, SUMMARY, find_history
from sync_wechat import encoded, key, link_history, save_clip, search, search_phone_notes, sync


def source(*messages):
    return {"chatlab": {"version": "0.0.2", "exportedAt": 1797100800},
            "meta": {"type": "group", "name": "合成会话", "platform": "wechat",
                     "groupId": "test-group", "ownerId": "self"},
            "members": [{"platformId": "self", "accountName": "测试一"},
                        {"platformId": "other", "accountName": "测试二"}],
            "messages": list(messages)}


def message(**attrs):
    return dict({"platformMessageId": "m1", "timestamp": 1797091199, "sender": "self",
                 "type": 0, "content": "合成句子\n保留原文 ✨"}, **attrs)


class WeChatTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name).resolve()
        self.root = root / "destination"
        self.inbox = self.root / "inbox"
        self.backups = root / "backup"
        self.account = self.backups / "account"
        for d in (self.backups, self.account, self.root, self.inbox, self.inbox / "media",
                  self.root / "originals", self.root / "attachments"):
            d.mkdir(mode=0o700)
        self.now = dt.datetime.now(backup.TZ)
        self.db = self.root / "archive.sqlite"
        (self.root / "settings.json").write_bytes(encoded({"version": 1, "backup_folder_hash": backup.folder_key(self.account)}))

    def run_once(self):
        return sync(self.root, self.backups, self.now)

    def old_export(self):
        base = self.root.parent / "exports"
        folder = base / "synthetic"
        source = folder / "导出"
        source.mkdir(parents=True)
        moment = dt.datetime.fromtimestamp(1700000000, backup.TZ)
        when = moment.strftime("%Y-%m-%d %H:%M:%S")
        row = dict(local_type=1, datetime=moment.isoformat(), create_time=int(moment.timestamp()),
                   sender="我", chat_username="other", sender_username="self",
                   message_content="原文\n保留  ", readable_content="展示")
        other = dict(row, sender="样例", sender_username="other", local_type=3, readable_content="[图片]")
        summary = {"联系人": "样例", "最早记录": when, "最新记录": when, "正文解码失败数": 0,
                   "记录总数": 2, "类型统计": {"文字": 1}}
        raw = encoded(row) + b"\n" + encoded(other) + b"\n"
        files = {RAW: raw, SUMMARY: encoded(summary)}
        manifest = {k: {"bytes": len(v), "sha256": hashlib.sha256(v).hexdigest()} for k, v in files.items()}
        for name, data in {**files, "文件校验.json": encoded(manifest)}.items():
            (source / name).write_bytes(data)
            (source / name).chmod(0o600)
        return base, folder, source / RAW

    def test_history_only_reads_the_pinned_conversation(self):
        base, folder, raw = self.old_export()
        before = raw.read_bytes()
        self.assertEqual(search(self.root, "原文", base), [])
        receipt = link_history(self.root, folder, base)
        self.assertEqual((receipt["rows"], receipt["texts"]), (2, 1))
        self.assertEqual(link_history(self.root, folder, base), receipt)
        self.assertEqual(search(self.root, "", base), [])
        hits = search(self.root, "样例", base)
        self.assertEqual([h["direction"] for h in hits], ["incoming", "outgoing"])
        self.assertEqual(hits[0]["kind"], "history_display")
        self.assertEqual(hits[1]["body"], "原文\n保留  ")
        self.assertEqual(hits[1]["position"], 1)
        self.assertNotIn("样例", (self.root / LINK).read_text())
        self.assertEqual(raw.read_bytes(), before)
        self.assertFalse(self.db.exists())

    def test_history_corruption_isolated(self):
        base, folder, raw = self.old_export()
        link_history(self.root, folder, base)
        save_clip(self.root, {"chat": "片段", "text": "原文"})
        self.run_once()
        raw.write_bytes(raw.read_bytes().replace("原文".encode(), "改写".encode()))
        with self.assertRaises(ValueError):
            find_history(self.root, "原文", base)
        with redirect_stderr(io.StringIO()) as err:
            hits = search(self.root, "原文", base)
        self.assertEqual([h["kind"] for h in hits], ["excerpt"])
        self.assertIn("未通过校验", err.getvalue())
        self.assertNotIn("样例", err.getvalue())

    def test_bad_history_not_linked(self):
        base, folder, raw = self.old_export()
        raw.rename(raw.parent / "elsewhere")
        raw.symlink_to(raw.parent / "elsewhere")
        with self.assertRaises(ValueError):
            link_history(self.root, folder, base)
        self.assertFalse((self.root / LINK).exists())

    def screen(self, view, rows, chat="合成会话"):
        screen = dict(version=1, view=view, chat=chat, rows=rows)
        path = self.inbox / (key(screen) + ".wxview")
        path.write_bytes(encoded(dict(screen=screen, observed="2026-12-11T11:12:13+08:00")))
        return path

    def test_visible_overlap_and_original(self):
        bodies = ["第一条", "  第二条\n保留换行  ", "第三条"]
        self.screen("conversation", bodies[1:])
        self.assertEqual(self.run_once()["readable"]["window_text"], 2)
        first = search(self.root, "第二")[0]
        self.assertEqual(first["sent"], "")
        self.assertEqual(first["received"], "2026-12-11T11:12:13+08:00")
        self.screen("history", [s + " 2026年12月10日 08:35" for s in reversed(bodies)])
        result = self.run_once()["readable"]
        self.assertEqual((result["overlap"], result["window_text"], result["timed_text"]), (2, 3, 3))
        self.assertEqual(result["added"]["messages"], 1)
        self.assertEqual(self.run_once()["readable"]["added"]["messages"], 0)
        hits = search(self.root, "合成")
        self.assertEqual([h["body"] for h in hits], bodies[::-1])
        self.assertEqual(hits[1]["sent"], "2026-12-10T08:35+08:00")
        self.assertEqual((hits[1]["sender"], hits[1]["direction"]), ("", "unknown"))
        raw = json.loads((self.root / "originals" / hits[1]["original"]).read_bytes())
        self.assertTrue(raw["screen"]["rows"][hits[1]["position"]-1].startswith(bodies[1]))
        self.assertNotIn("第二条", (self.root / "last-run.json").read_text())

    def test_window_placeholders_and_repeats(self):
        self.screen("conversation", ["一", "一", "[图片]", "像时间 2026年12月11日 10:20"])
        self.screen("history", ["一 2026年12月11日 10:20"])
        self.screen("history", ["一 2026年12月11日 10:20"], chat="其他会话")
        report = self.run_once()["readable"]
        self.assertEqual((report["messages"], report["placeholders"], report["overlap"]), (5, 1, 0))
        self.assertEqual(search(self.root, "像时间")[0]["sent"], "")
        self.assertEqual(len(search(self.root, "一")), 4)

    def test_bad_window_digest(self):
        path = self.screen("conversation", ["本机"])
        path.rename(self.inbox / "invalid.wxview")
        self.assertEqual(self.run_once()["readable"]["invalid_inputs"], 1)
        self.assertFalse(self.db.exists())

    def test_phone_note_search_is_opt_in_and_read_only(self):
        notes = self.root / "notes"
        entries = {}
        for i, (title, status) in enumerate([("微信摘录｜合成", "synced"), ("其他笔记", "synced"),
                                              ("微信摘录｜已锁定", "locked"), ("微信摘录｜冲突", "conflict")]):
            k = str(i)
            note = notes / k
            note.mkdir(parents=True)
            (note / "metadata.json").write_bytes(encoded(dict(id=k, title=title, modified=self.now.isoformat())))
            (note / "原文.txt").write_bytes((title + "\n手机片段\r\n换行").encode())
            entries[k] = dict(title=title, path=k, status=status)
        (notes / "manifest.json").write_bytes(encoded(dict(notes=entries)))
        before = {p: p.read_bytes() for p in notes.rglob("*") if p.is_file()}
        hits = search_phone_notes(notes, "手机片段")
        self.assertEqual(len(hits), 1)
        self.assertEqual((hits[0]["chat"], hits[0]["body"], hits[0]["sent"]), ("合成", "手机片段\r\n换行", ""))
        self.assertEqual(search_phone_notes(notes, "合成"), hits)
        self.assertEqual(search_phone_notes(notes, ""), [])
        self.assertEqual(before, {p: p.read_bytes() for p in notes.rglob("*") if p.is_file()})
        self.assertFalse(self.db.exists())
        (notes / "0/原文.txt").unlink()
        (notes / "0/原文.txt").symlink_to(notes / "1/原文.txt")
        self.assertEqual(search_phone_notes(notes, "手机片段"), [])


    def test_unconfigured_is_not_a_backup(self):
        (self.account / "roam_device_info.dat").write_bytes(b"x"*235)
        (self.backups / "other").mkdir()
        (self.backups / "other/file").write_bytes(b"not this account")
        a = self.run_once()
        self.assertEqual(a["backup"]["status"], "no_backup_seen")
        self.assertEqual(a["readable"]["status"], "awaiting_export")
        self.assertEqual(a["new_issues"], 2)
        self.assertEqual(self.run_once()["new_issues"], 0)
        self.assertFalse(self.db.exists())
        self.assertNotIn("account", (self.root / "last-run.json").read_text())

    def test_backup_age_and_link(self):
        (self.account / "ChatPackage").mkdir()
        f = self.account / "ChatPackage/file"
        f.write_bytes(b"test")
        self.assertEqual(self.run_once()["backup"]["status"], "recent_writes")
        self.assertEqual(self.run_once()["new_issues"], 0)
        self.now += dt.timedelta(hours=1)
        self.assertEqual(self.run_once()["backup"]["status"], "files_seen")
        marker = self.account / "un_fin_id.dat"
        marker.touch()
        self.assertEqual(self.run_once()["backup"]["status"], "check_transfer")
        marker.unlink()
        self.now += dt.timedelta(hours=48)
        self.assertEqual(self.run_once()["backup"]["status"], "stale")
        self.assertEqual(self.run_once()["new_issues"], 0)
        (self.account / "foreign").symlink_to(self.root)
        self.assertEqual(self.run_once()["backup"]["status"], "unsafe_path")

    def test_ignore_metadata_writes_and_unrelated_sets(self):
        selected = self.account / "chosen"
        (selected / "ChatPackage").mkdir(parents=True)
        (self.account / "other/ChatPackage").mkdir(parents=True)
        settings = self.root / "settings.json"
        settings.write_bytes(encoded(dict(json.loads(settings.read_text()), backup_set_hash=backup.folder_key(selected))))
        (self.account / "other/ChatPackage/1").write_bytes(b"other")
        (selected / "backup.attr").write_bytes(b"metadata")
        self.assertEqual(self.run_once()["backup"]["status"], "no_chat_packages")
        (selected / "ChatPackage/1").write_bytes(b"data")
        self.assertEqual(self.run_once()["backup"]["chat_files"], 1)
        self.now += dt.timedelta(days=3)
        os.utime(selected / "backup.attr", (self.now.timestamp(),)*2)
        self.assertEqual(self.run_once()["backup"]["status"], "stale")

    def test_phone_chat_activity_is_independent_of_media(self):
        folder = self.account / "ChatPackage"
        folder.mkdir()
        (folder / "first").write_bytes(b"one")
        self.assertEqual(self.run_once()["backup"]["activity"], "no_comparison")
        self.assertEqual(self.run_once()["backup"]["activity"], "unchanged")
        (folder / "second").write_bytes(b"two")
        report = self.run_once()
        self.assertEqual(report["backup"]["activity"], "chat_activity")
        self.assertEqual(report["readable"]["messages"], 0)
        self.now += dt.timedelta(hours=49)
        media = self.account / "Media"
        media.mkdir()
        (media / "file").write_bytes(b"image")
        os.utime(media / "file", (self.now.timestamp(),)*2)
        status = self.run_once()["backup"]
        self.assertEqual((status["activity"], status["status"]), ("media_activity", "stale"))
        self.assertLess(status["latest_chat_change"], status["latest_media_change"])
        (folder / "second").unlink()
        report = self.run_once()
        self.assertEqual(report["backup"]["activity"], "fewer_files")
        self.assertEqual(report["new_issues"], 1)
        self.assertEqual(self.run_once()["new_issues"], 0)

    def test_structured_export_and_late_record(self):
        p = self.inbox / "test.json"
        original = encoded(source(message()))
        p.write_bytes(original)
        result = self.run_once()
        self.assertEqual(result["readable"]["added"]["messages"], 1)
        self.assertEqual(self.run_once()["readable"]["added"]["messages"], 0)
        self.assertEqual(search(self.root, "句子")[0]["body"], message()["content"])
        self.assertEqual(search(self.root, "测试一")[0]["direction"], "outgoing")
        self.assertNotIn("合成", (self.root / "last-run.json").read_text())
        p.write_bytes(encoded(source(message(), message(platformMessageId="m2", sender="other", timestamp=1703001600))))
        self.assertEqual(self.run_once()["readable"]["messages"], 2)
        self.assertEqual(search(self.root, "2023-12")[0]["direction"], "incoming")
        self.assertEqual((self.root / "originals" / hashlib.sha256(original).hexdigest()).read_bytes(), original)
        p.unlink()
        self.assertEqual(self.run_once()["readable"]["messages"], 2)

    def test_jsonl_and_variants(self):
        first = source()
        del first["messages"]
        entries = [dict(first, _type="header"), dict(message(), _type="message")]
        (self.inbox / "two.jsonl").write_bytes(b"\n".join(map(encoded, entries)))
        self.assertEqual(self.run_once()["readable"]["messages"], 1)
        (self.inbox / "one.json").write_bytes(encoded(source(message(content="不同原文"))))
        result = self.run_once()["readable"]
        self.assertEqual(result["variants"], 1)
        self.assertEqual(len(search(self.root, "原文")), 2)
        self.assertEqual(self.run_once()["new_issues"], 0)

    def test_repeat_preservation_and_unknown(self):
        x = message(platformMessageId=None)
        data = source(x, x)
        del data["meta"]["ownerId"]
        (self.inbox / "test.json").write_bytes(encoded(data))
        self.assertEqual(self.run_once()["readable"]["messages"], 2)
        self.assertEqual(search(self.root, "句子")[0]["direction"], "unknown")

    def test_corrupt_input_and_symlink_rejected(self):
        f = self.inbox / "test.json"
        f.write_bytes(encoded(source(message(), {"sender": "broken"})))
        self.assertEqual(self.run_once()["readable"]["invalid_inputs"], 1)
        self.assertFalse(self.db.exists())
        f.unlink()
        f.symlink_to(self.root / "settings.json")
        self.assertEqual(self.run_once()["readable"]["invalid_inputs"], 1)
        self.assertFalse(self.db.exists())

    def test_media_retries_and_traversal(self):
        files = ["media/test.bin", "../settings.json", "/etc/hosts", "media/link"]
        (self.inbox / "media/link").symlink_to(self.root / "settings.json")
        (self.inbox / "test.json").write_bytes(encoded(source(message(type=4, content=None, attachments=files))))
        self.assertEqual(self.run_once()["readable"]["media_pending"], 4)
        (self.inbox / "media/test.bin").write_bytes(b"x"*27)
        result = self.run_once()["readable"]
        self.assertEqual(result["attachments"], 1)
        self.assertEqual(result["media_pending"], 3)
        self.assertEqual(next((self.root / "attachments").iterdir()).read_bytes(), b"x"*27)

    def test_excerpt_and_source_integrity(self):
        clip = {"chat": "测试", "text": "A\r\nB"}
        save_clip(self.root, clip)
        save_clip(self.root, clip)
        (self.inbox / "示例.txt").write_text("C")
        result = self.run_once()["readable"]
        self.assertEqual((result["excerpts"], result["messages"]), (2, 0))
        self.assertEqual(search(self.root, "测试")[0]["body"], clip["text"])
        raw = next((self.root / "originals").iterdir())
        raw.write_bytes(b"modified")
        self.assertEqual(self.run_once()["readable"]["status"], "archive_error")
        self.assertEqual(raw.read_bytes(), b"modified")

    def test_missing_index_does_not_create_blank(self):
        save_clip(self.root, {"chat": "测试", "text": "片段"})
        self.run_once()
        self.db.rename(self.root / "preserved")
        result = self.run_once()
        self.assertEqual(result["readable"]["status"], "archive_error")
        self.assertEqual(result["backup"]["status"], "no_backup_seen")
        self.assertFalse(self.db.exists())

    def test_index_content_mismatch_retains_local_changes(self):
        save_clip(self.root, {"chat": "测试", "text": "片段"})
        self.run_once()
        with closing(sqlite3.connect(self.db)) as db, db:
            db.execute("UPDATE record SET body='手动修改'")
        self.assertEqual(self.run_once()["readable"]["status"], "archive_error")
        self.assertEqual(search(self.root, "测试")[0]["body"], "手动修改")

    def test_missing_backup_does_not_block_import(self):
        self.account.rename(self.backups / "moved")
        (self.inbox / "sample.json").write_bytes(encoded(source(message(type=2, content=None))))
        report = self.run_once()
        self.assertEqual(report["backup"]["status"], "folder_missing")
        self.assertEqual(report["readable"]["messages"], 1)
        self.assertEqual(report["readable"]["incomplete"], 1)
        self.assertEqual(report["readable"]["attachments"], 0)


if __name__ == "__main__":
    unittest.main()

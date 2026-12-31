"""Observe one WeChat-managed backup folder. Never open or change its contents."""
import datetime as dt
import hashlib
import os
import stat
from pathlib import Path
from zoneinfo import ZoneInfo

TZ = ZoneInfo("Asia/Taipei")
BACKUP = Path.home() / "Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files/Backup"


def folder_key(path):
    return hashlib.sha256(os.fsencode(path.name)).hexdigest()


def check_backup(base, expected, now, backup_set=None):
    try:
        if base.is_symlink():
            return {"status": "unsafe_path"}
        folders = [p for p in base.iterdir() if folder_key(p) == expected]
        if not folders:
            return {"status": "folder_missing"}
        folder = folders[0]
        if folder.is_symlink() or not folder.is_dir():
            return {"status": "unsafe_path"}
        if backup_set:
            selected = [p for p in folder.iterdir() if folder_key(p) == backup_set]
            if not selected:
                return {"status": "folder_missing"}
            folder = selected[0]
            if folder.is_symlink() or not folder.is_dir():
                return {"status": "unsafe_path"}
        total = files = chat_files = media_files = 0
        last_chat = last_media = 0
        pending_marker = False
        stack = [folder]
        while stack:
            current = Path(stack.pop())
            with os.scandir(current) as entries:
                for entry in entries:
                    if entry.name in {".DS_Store", "roam_device_info.dat"} or entry.name.startswith("._"):
                        continue
                    info = entry.stat(follow_symlinks=False)
                    if entry.name == "un_fin_id.dat":
                        pending_marker = True
                    if stat.S_ISDIR(info.st_mode):
                        stack.append(entry.path)
                    elif not stat.S_ISREG(info.st_mode):
                        return {"status": "unsafe_path"}
                    elif info.st_size:
                        files += 1
                        total += info.st_size
                        # WeChat 4.2.0 also updates settings and device metadata on a connection.
                        # Only payload writes should reset the age of the last observed transfer.
                        if current.name in ("ChatPackage", "Media"):
                            if current.name == "ChatPackage":
                                chat_files += 1
                                last_chat = max(last_chat, info.st_mtime)
                            else:
                                media_files += 1
                                last_media = max(last_media, info.st_mtime)
        result = {"files": files, "bytes": total, "chat_files": chat_files, "media_files": media_files}
        if not files:
            return dict(result, status="no_backup_seen")
        if not chat_files:
            return dict(result, status="no_chat_packages")
        newest = max(last_chat, last_media)
        for name, stamp in (("latest_change", newest), ("latest_chat_change", last_chat),
                            ("latest_media_change", last_media)):
            if stamp:
                result[name] = dt.datetime.fromtimestamp(stamp, TZ).isoformat(timespec="seconds")
        age = now.timestamp() - newest
        if age < -60:
            status = "clock_error"
        elif now.timestamp() - last_chat > 48 * 3600:
            status = "stale"
        elif pending_marker and age >= 1800:
            # Observed during the first transfer, absent after the client confirmed completion.
            # A leftover marker warrants a client check, never a conclusion about recoverability.
            status = "check_transfer"
        elif age < 600:
            status = "recent_writes"
        else:
            status = "files_seen"
        return dict(result, status=status)
    except FileNotFoundError:
        return {"status": "folder_missing"}
    except OSError:
        return {"status": "unreadable"}


def compare_activity(current, previous):
    """Compare WeChat-managed files only. This is not a receipt from WeChat."""
    if not all("latest_change" in item for item in (current, previous)):
        return "no_comparison"
    if any(current[k] < previous[k] for k in ("chat_files", "media_files")):
        return "fewer_files"
    for category in ("chat", "media"):
        field = "latest_" + category + "_change"
        count = category + "_files"
        if current[count] > previous[count] or (field in previous and current.get(field, "") > previous[field]):
            return category + "_activity"
    return "unchanged"

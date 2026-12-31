"""Inspect exactly the staged Git blobs, including changes hidden by the worktree."""
from pathlib import Path, PurePosixPath
import re
import struct
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
SOURCES = {
    "Brand", "Dial", "HealthShared", "Mac", "Phone", "Scripts", "Share",
    "Shared", "SourceTools", "Tests", "UITests", "Watch", "Widget", "WristNote",
}
FILES = {
    ".gitignore", "LICENSE", "README.md", "PRIVACY.md", "project.yml", "project.models.yml",
    "Config/Defaults.xcconfig", "Config/Cloud.example.xcconfig", "Models/voice-sha256.json",
}
PRIVATE = {
    "Workspace", "private-data", "private-backups", "VoiceModels", "AgentFeed", "DemoFeed",
    "收件箱", "健康档案", "recordings", "locations", "sessions", "Inbox", "Outbox",
    "EmbeddedProofreadingKey.swift", "PersonalModelCredential.swift", "LocalSecrets.swift",
}
SIGNS = [
    ("本机用户目录", re.compile(r"/(?:Users|home)/[^/\s]+/")),
    ("密钥材料", re.compile(r"-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----")),
    ("令牌", re.compile(r"\b(?:github_pat_|gh[pousr]_|sk-(?:proj-)?|xox[baprs]-)[a-zA-Z0-9_-]{20,}")),
    ("签名团队", re.compile(r"(?m)^\s*DEVELOPMENT_TEAM\s*=\s*[A-Z0-9]{10}\b")),
    ("固定接收地址", re.compile(r"(?m)^\s*STEWARD_PUBLIC_KEY\s*=[ \t]*[A-Za-z0-9+_/-]{40,}")),
]


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT)


def allowed(path):
    if str(path) in FILES:
        return True
    if any(part.startswith(".") or part in PRIVATE for part in path.parts):
        return False
    root = path.parts[0]
    if root == "Brand" and (path.suffix == ".png" or path.name in {"Contents.json", "icon.json"}):
        return True
    if root == "Config":
        return path.suffix in {".entitlements", ".plist"}
    if root in {"docs", "Models"}:
        return path.suffix == ".md"
    return root in SOURCES and path.suffix in {".swift", ".sh", ".py", ".mjs"}


def clean_icon(data):
    if not data.startswith(b"\x89PNG\r\n\x1a\n"):
        return False
    offset = 8
    while offset + 12 <= len(data):
        length, name = struct.unpack_from(">I4s", data, offset)
        offset += length + 12
        if name == b"IEND":
            return length == 0 and offset == len(data)
        if name not in {b"IHDR", b"IDAT", b"sRGB", b"cHRM", b"gAMA"}:
            return False
    return False


def main():
    if Path(git("rev-parse", "--show-toplevel").decode().strip()).resolve() != ROOT:
        raise SystemExit("请在独立的 StewardSync Git 仓库中运行检查")
    issues = []
    entries = git("ls-files", "--stage", "-z").split(b"\0")
    for entry in filter(None, entries):
        info, name = entry.decode().split("\t", 1)
        mode, oid, stage = info.split()
        path = PurePosixPath(name)
        if mode not in {"100644", "100755"} or stage != "0" or not allowed(path):
            issues.append((name, "文件类型、路径或暂存状态不在发布范围内"))
            continue
        data = git("cat-file", "blob", oid)
        if path.suffix == ".png":
            if not clean_icon(data):
                issues.append((name, "图标含额外元数据或结构异常"))
            continue
        try:
            body = data.decode("utf-8")
        except UnicodeDecodeError:
            issues.append((name, "含非文本内容"))
            continue
        for reason, sign in SIGNS:
            if sign.search(body):
                issues.append((name, reason))
        if "\0" in body:
            issues.append((name, "含二进制数据"))
    for name, reason in issues:
        print(f"{reason}  {name}", file=sys.stderr)
    if issues or len(entries) <= 1:
        raise SystemExit(1)
    print(f"已检查 Git 索引中的 {len(entries) - 1} 个文件。仍需人工复核变更并扫描提交历史。")


if __name__ == "__main__":
    main()

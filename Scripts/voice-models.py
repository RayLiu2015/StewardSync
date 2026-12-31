"""Fetch only on explicit request. The app itself performs no model downloads."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
COMMIT = "7eab74f3463c736418d0eb10296261ae581146c9"
URL = f"https://huggingface.co/FluidInference/speaker-diarization-coreml/resolve/{COMMIT}/"
PINNED = json.loads((ROOT / "Models/voice-sha256.json").read_text())
LOCAL = ROOT / "Models/VoiceModels"


def check(folder: Path):
    if not folder.is_dir() or folder.is_symlink():
        raise SystemExit("缺少声音模型，请先在工程根目录运行 python3 -B Scripts/voice-models.py --fetch")
    actual = {}
    for path in folder.rglob("*"):
        if path.is_symlink():
            raise SystemExit("声音模型目录不应含符号链接")
        if path.is_file() and path.name != ".DS_Store":
            actual[path.relative_to(folder).as_posix()] = hashlib.sha256(path.read_bytes()).hexdigest()
    if actual != PINNED:
        raise SystemExit("声音模型与校验清单不符，已停止打包")
    print("已核对三份本机声音模型与随附许可文件。")


def fetch():
    if LOCAL.exists() or LOCAL.is_symlink():
        return check(LOCAL)
    with tempfile.TemporaryDirectory(dir=LOCAL.parent) as tmp:
        temp = Path(tmp) / "VoiceModels"
        for name, sha in PINNED.items():
            if ".." in Path(name).parts or Path(name).is_absolute():
                raise SystemExit("模型清单包含无效路径")
            path = temp / name
            path.parent.mkdir(exist_ok=True, parents=True)
            for attempt in range(4):
                if attempt:
                    time.sleep(2 ** attempt)
                with path.open("wb") as output:
                    result = subprocess.run(
                        ["curl", "-q", "--proto", "=https", "--proto-redir", "=https",
                         "-fsSL", "--connect-timeout", "15", "--max-time", "180", URL + name],
                        stdout=output,
                    )
                if result.returncode == 0 and path.stat().st_size:
                    break
            else:
                raise SystemExit(f"未能下载 {name}，请检查网络后重试")
            if hashlib.sha256(path.read_bytes()).hexdigest() != sha:
                raise SystemExit("文件内容和固定版本校验值不一致")
        check(temp)
        temp.rename(LOCAL)


if __name__ == "__main__":
    arguments = argparse.ArgumentParser()
    options = arguments.add_mutually_exclusive_group()
    options.add_argument("--fetch", action="store_true")
    options.add_argument("--check", type=Path, default=LOCAL)
    args = arguments.parse_args()
    if args.fetch:
        fetch()
    else:
        check(args.check)

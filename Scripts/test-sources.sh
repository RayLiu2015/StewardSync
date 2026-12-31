#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
temporary="$(mktemp -d "${TMPDIR:-/tmp}/stewardsync-tests.XXXXXXXX")"
trap 'rm -rf "$temporary"' EXIT
HOME="$(cd "$temporary" && pwd -P)"
export HOME
for folder in notes_sync calendar_sync messages_sync wechat_sync; do
    PYTHONPATH="$PWD/SourceTools/$folder" python3 -B -m unittest discover -s "Tests/Sources/$folder"
done
node --test Tests/Sources/health.test.mjs
# Exercise the same command-line entry points as the app with isolated, empty inputs.
archive="$HOME/Library/Application Support/StewardSyncOpen/Workspace"
wx="$archive/Archive/messages/wechat"
mkdir -p "$archive/Vita/private-data" "$HOME/inbox" "$wx"/{inbox/media,originals,attachments}
python3 -I -B -c 'import pathlib, sys; assert pathlib.Path.home() == pathlib.Path(sys.argv[1])' "$HOME"
/usr/bin/python3 -I -B SourceTools/wechat_sync/sync_wechat.py >/dev/null
node SourceTools/health/sync.mjs "$archive/Vita" "$HOME/inbox"
python3 -I -B - "$archive" <<'PY'
import json
from pathlib import Path
import sys

archive = Path(sys.argv[1])
chat = json.loads((archive / "Archive/messages/wechat/last-run.json").read_bytes())
assert chat["backup"]["status"] == "not_configured"
assert chat["capture"]["status"] == "not_requested"
assert chat["readable"]["messages"] == 0
health = json.loads((archive / "Vita/private-data/apple-health-sync-state.json").read_bytes())
assert health["status"] == "current" and health["imported_event_count"] == 0
PY
echo "空白工作区的健康与微信导出入口检查通过。"

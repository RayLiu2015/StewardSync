#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
spec=project.yml
case "${1:-}" in
    "") ;;
    --voice-models)
        python3 -B Scripts/voice-models.py
        spec=project.models.yml
        ;;
    *) echo '用法  bash Scripts/build.sh [--voice-models]' >&2; exit 2 ;;
esac
xcodegen generate --spec "$spec"
build_scheme() {
    echo "构建 $1 · $2"
    xcodebuild -quiet -project StewardSync.xcodeproj -scheme "$1" \
        -configuration Debug -destination "$2" -derivedDataPath .build/App \
        CODE_SIGNING_ALLOWED=NO build
}
build_scheme StewardMac "platform=macOS,arch=$(uname -m)"
build_scheme StewardPhone "generic/platform=iOS Simulator"
build_scheme WristWatch "generic/platform=watchOS Simulator"
python3 -B Scripts/check-build.py "${1:-}"

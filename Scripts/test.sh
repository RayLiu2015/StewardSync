#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
mkdir -p .build
swift Scripts/receiver.swift --test
swiftc -swift-version 5 Shared/*.swift Mac/Receiver.swift Mac/AreaArchive.swift Mac/Sources.swift \
    Mac/Reading/{Library,Proofreading}.swift Tests/Verification.swift Tests/AreaVerification.swift -o .build/verify
.build/verify
swift test --package-path WristNote
bash Scripts/test-sources.sh

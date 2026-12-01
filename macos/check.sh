#!/bin/bash
# Compiles and runs Tests/main.swift against the app's non-GUI sources.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
WHISPER_FLAGS=$(./whisper.sh)
# shellcheck disable=SC2086  # the flags are meant to split
swiftc -swift-version 5 -target "$(uname -m)-apple-macos14" $WHISPER_FLAGS \
    Sources/Config.swift Sources/Hotkeys.swift Sources/Audio.swift Sources/Transcript.swift \
    Sources/Indicator.swift Sources/LocalWhisper.swift Sources/Groq.swift Tests/main.swift -o build/check
build/check "$@"

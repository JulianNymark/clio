#!/bin/bash
# Build Clio.app from the command line (no Xcode UI needed).
#
# Usage:
#   ./scripts/build-app.sh                 # Debug build (default)
#   CONFIG=Release ./scripts/build-app.sh  # optimised build
#
# Output: .build/derived/Build/Products/<CONFIG>/Clio.app
#
# Requires Xcode.app installed (xcodebuild), the whisper.xcframework, the
# bundled GGML models and the anonymizer CoreML model — see README.md
# ("Bygg og kjør lokalt") and docs/MODEL_SETUP.md.
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="${CONFIG:-Debug}"
DERIVED="${DERIVED_DATA:-$PROJECT_ROOT/.build/derived}"
cd "$PROJECT_ROOT"

fail() { echo "error: $*" >&2; exit 1; }

command -v xcodebuild >/dev/null 2>&1 \
    || fail "xcodebuild not found. Install Xcode (and select it with xcode-select)."

# MLX (used by the VibeVoice diarization engine) compiles Metal kernels.
# Recent Xcode versions ship that toolchain as a separate component.
if ! xcrun metal --version >/dev/null 2>&1; then
    fail "Metal Toolchain is missing (required by MLX/VibeVoice). Run: xcodebuild -downloadComponent MetalToolchain"
fi

[[ -d Frameworks/whisper.xcframework ]] \
    || fail "Frameworks/whisper.xcframework is missing — run ./scripts/build-whisper-framework.sh"

[[ -d Resources/NBBertNER.mlmodelc ]] \
    || fail "Resources/NBBertNER.mlmodelc is missing — see docs/MODEL_SETUP.md §2"

compgen -G "Resources/WhisperCppModels/*.bin" >/dev/null \
    || fail "Resources/WhisperCppModels is empty — see docs/MODEL_SETUP.md §1c"

echo "→ building Clio ($CONFIG)"
LOG="$PROJECT_ROOT/.build/logs/build-app-$(date +%Y%m%d-%H%M%S).log"
mkdir -p "$PROJECT_ROOT/.build/logs"

# Ad-hoc signing is enough for a locally run app and avoids requiring a
# development team/provisioning profile on a fresh machine.
xcodebuild -project Clio.xcodeproj -scheme Clio -configuration "$CONFIG" \
    -derivedDataPath "$DERIVED" \
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= \
    PROVISIONING_PROFILE_SPECIFIER= \
    build >"$LOG" 2>&1 || status=$?
status=${status:-0}

if [[ $status -ne 0 ]] && grep -qE "No signing certificate|requires a development team|Provisioning profile" "$LOG"; then
    echo "→ signing unavailable, retrying unsigned"
    xcodebuild -project Clio.xcodeproj -scheme Clio -configuration "$CONFIG" \
        -derivedDataPath "$DERIVED" CODE_SIGNING_ALLOWED=NO build >"$LOG" 2>&1 || status=$?
    status=${status:-0}
fi

if [[ $status -ne 0 ]]; then
    echo "build FAILED — errors:" >&2
    grep -E "error:" "$LOG" | head -n 30 >&2
    echo "full log: ${LOG#$PROJECT_ROOT/}" >&2
    exit 1
fi

APP="$DERIVED/Build/Products/$CONFIG/Clio.app"
[[ -d "$APP" ]] || fail "build succeeded but $APP does not exist"

echo "build OK"
echo "$APP"

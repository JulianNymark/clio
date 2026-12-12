#!/bin/bash
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REVISION=eacbd8234c6654cdbf2c377f72b2106875479bdc
WORK_DIR="$PROJECT_ROOT/.build/whisper-cpp"
SOURCE_DIR="$WORK_DIR/source"
BUILD_DIR="$WORK_DIR/build-macos"
OUTPUT="$PROJECT_ROOT/Frameworks/whisper.xcframework"

if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
    echo "error: This build requires macOS on Apple Silicon." >&2
    exit 1
fi

for tool in cmake git xcodebuild xcrun codesign; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "error: Missing $tool. Install Xcode and CMake (brew install cmake)." >&2
        exit 1
    fi
done

if [[ -e "$OUTPUT" || -L "$OUTPUT" ]]; then
    echo "error: $OUTPUT already exists. Move it aside before rebuilding." >&2
    exit 1
fi

mkdir -p "$WORK_DIR"
if [[ ! -d "$SOURCE_DIR" ]]; then
    git clone --no-checkout https://github.com/ggml-org/whisper.cpp.git "$SOURCE_DIR"
fi
# The dirty check only applies once a worktree has actually been checked out.
# A fresh `--no-checkout` clone has an empty worktree but a fully populated
# index, which `git status` reports as thousands of staged deletions.
if [[ -f "$SOURCE_DIR/CMakeLists.txt" && -n "$(git -C "$SOURCE_DIR" status --porcelain)" ]]; then
    echo "error: $SOURCE_DIR has local changes; refusing to overwrite them." >&2
    exit 1
fi
git -C "$SOURCE_DIR" checkout --detach "$REVISION"

cmake -S "$SOURCE_DIR" -B "$BUILD_DIR" -G Xcode \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
    -DBUILD_SHARED_LIBS=OFF \
    -DGGML_METAL=ON \
    -DGGML_METAL_EMBED_LIBRARY=ON \
    -DGGML_BLAS=ON \
    -DWHISPER_BUILD_EXAMPLES=OFF \
    -DWHISPER_BUILD_TESTS=OFF \
    -DWHISPER_BUILD_SERVER=OFF
cmake --build "$BUILD_DIR" --config RelWithDebInfo --target whisper \
    --parallel "$(sysctl -n hw.ncpu)"

PACKAGE_DIR="$(mktemp -d "$WORK_DIR/package.XXXXXX")"
trap 'rm -rf "$PACKAGE_DIR"' EXIT
FRAMEWORK="$PACKAGE_DIR/whisper.framework"
VERSION_DIR="$FRAMEWORK/Versions/A"
mkdir -p "$VERSION_DIR/Headers" "$VERSION_DIR/Modules" "$VERSION_DIR/Resources"

xcrun clang++ -dynamiclib -arch arm64 -mmacosx-version-min=14.0 \
    -install_name @rpath/whisper.framework/Versions/Current/whisper \
    -o "$VERSION_DIR/whisper" \
    -Wl,-force_load,"$BUILD_DIR/src/RelWithDebInfo/libwhisper.a" \
    -Wl,-force_load,"$BUILD_DIR/ggml/src/RelWithDebInfo/libggml.a" \
    -Wl,-force_load,"$BUILD_DIR/ggml/src/RelWithDebInfo/libggml-base.a" \
    -Wl,-force_load,"$BUILD_DIR/ggml/src/RelWithDebInfo/libggml-cpu.a" \
    -Wl,-force_load,"$BUILD_DIR/ggml/src/ggml-metal/RelWithDebInfo/libggml-metal.a" \
    -Wl,-force_load,"$BUILD_DIR/ggml/src/ggml-blas/RelWithDebInfo/libggml-blas.a" \
    -framework Foundation -framework Metal -framework MetalKit \
    -framework Accelerate -framework CoreFoundation -lc++ -lobjc

xcrun dsymutil "$VERSION_DIR/whisper" -o "$PACKAGE_DIR/whisper.dSYM"
cp "$SOURCE_DIR/include/whisper.h" "$SOURCE_DIR/include/parakeet.h" \
    "$SOURCE_DIR"/ggml/include/*.h "$VERSION_DIR/Headers/"

cat > "$VERSION_DIR/Modules/module.modulemap" <<'EOF'
framework module whisper {
    header "whisper.h"
    header "parakeet.h"
    header "ggml.h"
    header "ggml-alloc.h"
    header "ggml-backend.h"
    header "ggml-metal.h"
    header "ggml-cpu.h"
    header "ggml-blas.h"
    header "gguf.h"
    link "c++"
    link framework "Accelerate"
    link framework "Metal"
    link framework "Foundation"
    export *
}
EOF

cat > "$VERSION_DIR/Resources/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>whisper</string>
    <key>CFBundleIdentifier</key>
    <string>org.ggml.whisper</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>whisper</string>
    <key>CFBundlePackageType</key>
    <string>FMWK</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>CFBundleSupportedPlatforms</key>
    <array><string>MacOSX</string></array>
</dict>
</plist>
EOF

ln -s A "$FRAMEWORK/Versions/Current"
for entry in Headers Modules Resources whisper; do
    ln -s "Versions/Current/$entry" "$FRAMEWORK/$entry"
done
codesign --force --sign - "$FRAMEWORK"
xcodebuild -create-xcframework \
    -framework "$FRAMEWORK" \
    -debug-symbols "$PACKAGE_DIR/whisper.dSYM" \
    -output "$PACKAGE_DIR/whisper.xcframework"

mkdir -p "$PROJECT_ROOT/Frameworks"
mv "$PACKAGE_DIR/whisper.xcframework" "$OUTPUT"
echo "Built $OUTPUT"

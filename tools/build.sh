#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/build}"
ARCH="${ARCH:-x86_64}"
MIN_MACOS="${MIN_MACOS:-10.13}"

CLANG="${CLANG:-/Library/Developer/CommandLineTools/usr/bin/clang}"
if [[ ! -x "$CLANG" ]]; then
    CLANG="$(command -v clang)"
fi

SDK="${SDK:-/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk}"
if [[ ! -d "$SDK" ]]; then
    SDK="$(xcrun --show-sdk-path)"
fi

ARCH_FLAGS=()
for a in $ARCH; do
    ARCH_FLAGS+=(-arch "$a")
done

COMMON_FLAGS=(
    -isysroot "$SDK"
    "${ARCH_FLAGS[@]}"
    "-mmacosx-version-min=$MIN_MACOS"
    -O2
    -fobjc-arc
    -Wall
    -Wextra
    -Werror
    -Wunguarded-availability-new
)

mkdir -p "$OUT_DIR"

echo "==> Building $OUT_DIR/LeadMac.dylib (arch: $ARCH, min macOS: $MIN_MACOS)"
"$CLANG" \
    "${COMMON_FLAGS[@]}" \
    -dynamiclib \
    -fvisibility=hidden \
    -install_name "@rpath/LeadMac.dylib" \
    -framework Foundation \
    -framework AppKit \
    "$ROOT_DIR/Sources/LeadMacGhostLogic.m" \
    "$ROOT_DIR/Sources/LeadMacDisplayLinkFix.m" \
    "$ROOT_DIR/Sources/LeadMacHooks.m" \
    "$ROOT_DIR/Sources/LeadMacUI.m" \
    -o "$OUT_DIR/LeadMac.dylib"

if [[ "${SKIP_TESTS:-0}" != "1" ]]; then
    TEST_BIN="$OUT_DIR/test_ghost_logic"
    echo "==> Building & running unit tests ($TEST_BIN)"
    "$CLANG" \
        "${COMMON_FLAGS[@]}" \
        -framework Foundation \
        "$ROOT_DIR/Sources/LeadMacGhostLogic.m" \
        "$ROOT_DIR/tools/test_ghost_logic.m" \
        -o "$TEST_BIN"
    "$TEST_BIN"
fi

echo "==> Build complete: $OUT_DIR/LeadMac.dylib"

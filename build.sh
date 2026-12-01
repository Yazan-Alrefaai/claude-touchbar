#!/bin/bash
# Builds build/ClaudeTouchBar.app: universal (arm64 + x86_64), ad-hoc signed unless SIGN_IDENTITY is set.
set -euo pipefail
cd "$(dirname "$0")"

APP="build/ClaudeTouchBar.app"
MIN_MACOS="13.0"
ARCHS="${ARCHS:-arm64 x86_64}"
CACHE="${TMPDIR:-/tmp}/claude-touchbar-modcache"

rm -rf "$APP" build/obj
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/obj

# compile <module> <output-binary> <sources...>
compile() {
  local module="$1" output="$2"; shift 2
  local slices=()
  for arch in $ARCHS; do
    swiftc -O -swift-version 5 -target "$arch-apple-macos$MIN_MACOS" -module-cache-path "$CACHE" \
      -module-name "$module" -o "build/obj/$output-$arch" "$@"
    slices+=("build/obj/$output-$arch")
  done
  lipo -create -output "$APP/Contents/MacOS/$output" "${slices[@]}"
}

compile ClaudeTouchBar ClaudeTouchBar Sources/Shared/*.swift Sources/App/*.swift
compile CTBHook ctb-hook Sources/Shared/*.swift Sources/Hook/*.swift
cp Resources/Info.plist "$APP/Contents/Info.plist"

codesign --force --sign "${SIGN_IDENTITY:--}" "$APP/Contents/MacOS/ctb-hook"
codesign --force --sign "${SIGN_IDENTITY:--}" "$APP"
echo "Built $APP ($(lipo -archs "$APP/Contents/MacOS/ClaudeTouchBar"))"

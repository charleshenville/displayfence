#!/usr/bin/env bash
# Builds build/DisplayFence.app with swiftc (works with just the Command Line Tools).
#   scripts/build-app.sh            build
#   scripts/build-app.sh --install  build, copy to /Applications and launch
# Signing: uses $SIGN_IDENTITY (e.g. an "Apple Development" certificate) if set, else
# ad-hoc. With ad-hoc signing macOS may forget the Accessibility / Screen Recording
# grants after a rebuild; remove and re-add DisplayFence in System Settings if so.
set -euo pipefail
cd "$(dirname "$0")/.."

APP=build/DisplayFence.app
BIN="$APP/Contents/MacOS/DisplayFence"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -whole-module-optimization \
  -target arm64-apple-macos14.0 \
  -import-objc-header Sources/CGVirtualDisplayPrivate/include/CGVirtualDisplayPrivate.h \
  -framework ScreenCaptureKit -framework Carbon -framework ServiceManagement \
  Sources/DisplayFence/*.swift -o "$BIN"

cp Resources/Info.plist "$APP/Contents/Info.plist"

IDENTITY="${SIGN_IDENTITY:-}"
codesign --force --sign "${IDENTITY:--}" --identifier com.displayfence.app "$APP"
echo "Built $APP (signed: ${IDENTITY:-ad-hoc})"

if [[ "${1:-}" == "--install" ]]; then
  pkill -x DisplayFence 2>/dev/null && sleep 1 || true
  rm -rf /Applications/DisplayFence.app
  cp -R "$APP" /Applications/
  open /Applications/DisplayFence.app
  echo "Installed to /Applications and launched."
fi

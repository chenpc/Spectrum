#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT="$SCRIPT_DIR/Spectrum.xcodeproj"
BUILD_DIR="$SCRIPT_DIR/build"
APP_NAME="Spectrum"
LOG="$BUILD_DIR/build.log"
DESTINATION="${INSTALL_DIR:-/Applications}/$APP_NAME.app"

mkdir -p "$BUILD_DIR"
WORK=$(mktemp -d "$BUILD_DIR/install.XXXXXXXX")
trap 'rm -rf -- "${WORK:?}"' EXIT

echo "==> Building Release for local use (ad hoc signing)..."
if ! xcodebuild -project "$PROJECT" \
    -scheme "$APP_NAME" \
    -configuration Release \
    -destination 'platform=macOS' \
    -derivedDataPath "$WORK" \
    CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= CODE_SIGN_STYLE=Manual \
    SWIFT_COMPILATION_MODE=incremental \
    2>&1 | tee "$LOG" | awk '/^(error:|warning: |\*\* BUILD)/ { print; fflush() }'; then
    echo "ERROR: Build failed. Full log: $LOG" >&2
    grep -m 20 "error:" "$LOG" >&2 || true
    exit 1
fi

APP_PATH="$WORK/Build/Products/Release/$APP_NAME.app"
codesign --verify --deep --strict "$APP_PATH"

echo "==> Installing to $DESTINATION..."
mkdir -p "$(dirname "$DESTINATION")"
STAGE=$(mktemp -d "$(dirname "$DESTINATION")/.Spectrum-install.XXXXXXXX")
cleanup() {
    if [[ -e "$STAGE/previous.app" ]]; then
        if [[ ! -e "$DESTINATION" ]]; then
            mv "$STAGE/previous.app" "$DESTINATION" || echo "Previous app preserved in $STAGE" >&2
        fi
    fi
    if [[ ! -e "$STAGE/previous.app" ]]; then rm -rf -- "${STAGE:?}"; fi
    rm -rf -- "${WORK:?}"
}
trap cleanup EXIT
ditto "$APP_PATH" "$STAGE/new.app"
codesign --verify --deep --strict "$STAGE/new.app"
if [[ -e "$DESTINATION" ]]; then
    mv "$DESTINATION" "$STAGE/previous.app"
fi
mv "$STAGE/new.app" "$DESTINATION"
rm -rf -- "$STAGE/previous.app"
echo "Done! Installed: $DESTINATION"

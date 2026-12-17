#!/bin/bash
# Builds with the Xcode Command Line Tools only. No package manager, no downloads.
#   ./build.sh test    run unit tests (pure logic, no audio hardware touched)
#   ./build.sh app     build $BUILD_DIR/ScarlettVolume.app (ad-hoc signed, not installed anywhere)
#   ./build.sh probe   build, then run the read-only hardware probe
# Output goes to $BUILD_DIR (default: build). Use e.g. BUILD_DIR=build-next to build
# alongside a copy that is currently running without replacing it.
set -euo pipefail
cd "$(dirname "$0")"
BUILD_DIR="${BUILD_DIR:-build}"

TARGET="arm64-apple-macos15.0"
FLAGS=(-swift-version 5 -target "$TARGET" -O)
APP="$BUILD_DIR/ScarlettVolume.app"
mkdir -p "$BUILD_DIR"

build_app() {
    # Never replace a bundle that is currently running.
    if pgrep -f "$PWD/$APP/Contents/MacOS/ScarlettVolume" >/dev/null; then
        echo "Refusing to overwrite $APP: it is running. Quit it first or set BUILD_DIR." >&2
        exit 1
    fi
    rm -rf "$APP"
    mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
    swiftc "${FLAGS[@]}" Sources/Core/*.swift Sources/App/*.swift \
        -o "$APP/Contents/MacOS/ScarlettVolume"
    cp Resources/Info.plist "$APP/Contents/Info.plist"
    # Ad-hoc signature so macOS privacy (TCC) prompts can identify the app.
    # Note: every rebuild changes the signature, so macOS may ask for permissions again.
    codesign --force --sign - --timestamp=none "$APP"
    echo "Built $APP"
}

case "${1:-app}" in
    test)
        swiftc "${FLAGS[@]}" Sources/Core/*.swift Tests/main.swift -o "$BUILD_DIR/tests"
        "./$BUILD_DIR/tests"
        ;;
    app)
        build_app
        ;;
    probe)
        build_app
        "$APP/Contents/MacOS/ScarlettVolume" --probe
        ;;
    *)
        echo "usage: $0 [test|app|probe]"; exit 2 ;;
esac

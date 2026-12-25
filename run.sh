#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

# Wait for the old instance to actually exit (not a fixed sleep) — the new
# instance refuses to start while another Ampere process is still running.
pkill -x Ampere 2>/dev/null || true
for _ in $(seq 1 80); do
    pgrep -x Ampere >/dev/null 2>&1 || break
    sleep 0.1
done

# Give the linker the SDK explicitly. SwiftPM's Swift Build engine (the
# default since Xcode 27) runs swiftc without SDKROOT in its environment,
# and the Swift driver hands clang the sysroot only for the linker search
# path; clang derives the SDK version it records in the binary
# (LC_BUILD_VERSION) from -isysroot or SDKROOT, and with neither it falls
# back to the deployment target. The result is a binary stamped as built
# against the SDK of the oldest macOS it runs on, which AppKit and SwiftUI
# then run in that release's compatibility mode on every later macOS (with
# the macOS 14 target of the time, macOS 27 opened an empty "Ampere
# Settings" window at launch). Passing -isysroot restores the real SDK
# version, verified with otool -l | grep -A4 LC_BUILD_VERSION.
SDK_FLAGS=(-Xswiftc -Xclang-linker -Xswiftc -isysroot -Xswiftc -Xclang-linker -Xswiftc "$(xcrun --show-sdk-path)")

# The build's progress lines are shown while it runs and cleared when it
# ends (see build-progress.sh): the last one the engine prints is a
# snapshot that can stop short of its own total ("[108 / 109]").
source ./build-progress.sh

# The program gets the app's icon (see program-icon.sh). What this script
# builds is a bare program with no icon of its own, and once the panel is
# dragged off the menu bar the Dock showed a tile that says "exec" for it.
# The icon comes off before the build, which must not meet it, and goes on
# again after.
source ./program-icon.sh
program_icon_off .build/debug/Ampere
swift build -c debug "${SDK_FLAGS[@]}" 2>&1 | build_progress
program_icon .build/debug/Ampere Ampere.icns
.build/debug/Ampere

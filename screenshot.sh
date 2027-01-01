#!/bin/bash
# Draws the picture of the panel that the project shows people: ampere.png
# at the top of the README and, given the website's folder, the picture at
# the top of its home page, in the two sizes the page offers.
#
#   ./screenshot.sh                  ampere.png
#   ./screenshot.sh <site folder>    ampere.png, and in <site folder>/assets:
#                                    screenshot.png and screenshot-2x.png
#
# The site folder is sites/ampere in the azcode repo. Run this after a
# release: the panel's title shows its version, which is taken from the
# newest release tag of this checkout, and the website's tests compare the
# version in the pictures with the one the page names.
#
# The app is not started and nothing touches the battery. A test draws the
# real panel offscreen from made-up readings; what the picture shows is
# written down there (Tests/AmpereTests/ScreenshotTests.swift). The hidden
# panel it is drawn in holds keyboard focus for a second or two, and the
# time in the picture is written the way this Mac's region writes it.
set -euo pipefail

SITE=""
if [ "$#" -gt 0 ]; then
    # Before the cd below: the folder may be given relative to where the
    # script was called from.
    if [ ! -d "$1/assets" ]; then
        echo "screenshot.sh: no assets folder in $1 (give the website's folder: sites/ampere in the azcode repo)" >&2
        exit 1
    fi
    SITE=$(cd "$1" && pwd)
fi
cd "$(dirname "$0")"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/ampere-screenshot.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

# Same SDK stamping as run.sh / release.sh (see the comment in run.sh).
SDK_FLAGS=(-Xswiftc -Xclang-linker -Xswiftc -isysroot -Xswiftc -Xclang-linker -Xswiftc "$(xcrun --show-sdk-path)")

echo "Drawing the panel (the first run builds the tests, which takes a minute)"
# The build and the test say a good deal; it is kept and shown only when
# the pictures did not come out.
DRAWN=0
AMPERE_SCREENSHOT_DIR="$WORK" swift test "${SDK_FLAGS[@]}" --filter ScreenshotTests/testExportPictures > "$WORK/test.log" 2>&1 || DRAWN=$?
if [ "$DRAWN" -ne 0 ] || [ ! -s "$WORK/screenshot.png" ] || [ ! -s "$WORK/screenshot-2x.png" ]; then
    grep -E "error|failed" "$WORK/test.log" >&2 || tail -n 20 "$WORK/test.log" >&2
    echo "screenshot.sh: the pictures were not drawn (see above)" >&2
    exit 1
fi

cp "$WORK/screenshot.png" ampere.png
echo "Wrote ampere.png"
if [ -n "$SITE" ]; then
    cp "$WORK/screenshot.png" "$WORK/screenshot-2x.png" "$SITE/assets/"
    echo "Wrote $SITE/assets/screenshot.png and screenshot-2x.png"
fi

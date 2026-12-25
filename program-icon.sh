#!/bin/bash
# Sourced by run.sh:
#
#     program_icon_off .build/debug/Ampere        (before the build)
#     program_icon .build/debug/Ampere Ampere.icns (after it)
#
# Gives the program that run.sh builds the app's icon.
#
# `swift build` makes a bare program, not an app bundle, and a program with
# no bundle has no icon. Ampere is a menu bar app until its panel is dragged
# off the menu bar; from then on it is in the Dock, and for the copy run.sh
# starts the Dock drew its stand-in for a program there: a dark tile that
# says "exec" (the owner's screenshot, 2026-12-25). The release is a bundle
# with its icon (release.sh) and never showed it.
#
# The icon goes on the file itself, the way Finder keeps an icon pasted
# into Get Info: an 'icns' resource in the file's resource fork, and the
# "has a custom icon" flag in its Finder information. Both are kept beside
# the file's contents, which stay as they are, byte for byte, so the
# program's signature still verifies. The Dock reads the icon from there.
# Measured that day with a stand-in program that turns from a menu bar app
# into a Dock app the way Ampere does: "exec" without the icon, the app's
# icon with it.
#
# The app could set the icon itself (NSApp.applicationIconImage), and that
# was measured on the same stand-in and dropped: set before the app is in
# the Dock it does nothing, and set once the app is there it is gone the
# next time the app enters the Dock. It would also be code in the release
# for something only this script's copy lacks.
#
# The build must never meet the icon: signing refuses a file that carries
# one ("resource fork, Finder information, or similar detritus not
# allowed", measured). Today's linker writes a new file on every relink,
# which the build then signs, and a build with nothing to do signs nothing,
# so the icon would do no harm where it is; run.sh takes it off before
# every build all the same, so that nothing rests on how the linker writes
# its file, and puts it on again after. Putting it on a file that has it is
# the same as putting it on once.
#
# Rez and SetFile do the work. They come with Xcode. Should either fail,
# nothing is left on the file, a line says so, and the run goes on: the
# program works the same with the Dock's stand-in.

# program_icon_off <program>: takes the icon off the file, if it has one.
program_icon_off() {
    [ -f "$1" ] || return 0
    xattr -d com.apple.ResourceFork "$1" 2>/dev/null || true
    xattr -d com.apple.FinderInfo "$1" 2>/dev/null || true
}

# program_icon <program> <icon file>: puts the icon on the file.
program_icon() {
    local program icon=$2 work
    # Rez makes the file it is told to write to: a program that is not
    # there must stay that way.
    [ -f "$1" ] || return 0
    program=$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")
    work=$(mktemp -d "${TMPDIR:-/tmp}/ampere-program-icon.XXXXXX") || work=''
    # Rez reads its rule from a file (from a pipe it fails, measured). The
    # rule names the icon by a plain name beside it, so no path has to be
    # quoted inside the rule; -16455 is the number a file's own icon has.
    if [ -n "$work" ] \
        && cp "$icon" "$work/icon.icns" 2>/dev/null \
        && printf "read 'icns' (-16455) \"icon.icns\";\n" > "$work/rule" \
        && (cd "$work" && xcrun Rez rule -o "$program") >/dev/null 2>&1 \
        && xcrun SetFile -a C "$program" >/dev/null 2>&1; then
        :
    else
        program_icon_off "$program"
        echo "program-icon.sh: the app's icon could not be put on $1 (Rez and SetFile do it; they come with Xcode). In the Dock this copy will show as a plain program." >&2
    fi
    [ -z "$work" ] || rm -rf "$work"
    return 0
}

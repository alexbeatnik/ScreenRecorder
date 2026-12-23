#!/bin/bash
# Builds ScreenRecorder.app with ffmpeg inside, so it runs on Macs without Homebrew.
# Needs Homebrew's ffmpeg on the building Mac only: brew install ffmpeg
set -euo pipefail
cd "$(dirname "$0")"

app="ScreenRecorder.app"
helpers="$app/Contents/Helpers"
libs="$app/Contents/Frameworks"
licenses="$app/Contents/Resources/Licenses"
brew_bin="$(brew --prefix ffmpeg)/bin"

swift build -c release

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$helpers" "$libs" "$licenses"
cp Info.plist "$app/Contents/Info.plist"
cp AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cp .build/release/ScreenRecorder "$app/Contents/MacOS/"

# Non-system libraries a binary links to, one path per line.
linked() {
    otool -L "$1" | tail -n +2 | awk '{print $1}' | grep -vE '^(/usr/lib|/System)/' || true
}

copy_license() {
    # /opt/homebrew/Cellar/<name>/<version>/...
    local keg name file
    keg="$(echo "$1" | sed -E 's#(.*/Cellar/[^/]+/[^/]+)/.*#\1#')"
    name="$(basename "$(dirname "$keg")")"
    for file in "$keg"/COPYING* "$keg"/LICENSE*; do
        if [ -f "$file" ]; then cp -f "$file" "$licenses/$name-$(basename "$file")"; fi
    done
}

# Copies a binary and, recursively, its libraries, pointing them at the app's own copies.
bundle() {
    local source target dep dep_source name
    source="$(realpath "$1")"
    target="$2"
    cp "$source" "$target"
    chmod 755 "$target"
    copy_license "$source"

    while read -r dep; do
        [ -n "$dep" ] || continue
        name="$(basename "$dep")"
        # The first entry of a library is its own name.
        [ "$name" != "$(basename "$target")" ] || continue
        case "$dep" in
            @*) dep_source="$(dirname "$source")/$name" ;;
            *) dep_source="$dep" ;;
        esac
        [ -e "$libs/$name" ] || bundle "$dep_source" "$libs/$name"
        install_name_tool -change "$dep" "@executable_path/../Frameworks/$name" "$target" 2>/dev/null
    done < <(linked "$source")

    case "$target" in
        *.dylib) install_name_tool -id "@executable_path/../Frameworks/$(basename "$target")" "$target" 2>/dev/null ;;
    esac
}

bundle "$brew_bin/ffmpeg" "$helpers/ffmpeg"
bundle "$brew_bin/ffprobe" "$helpers/ffprobe"

if otool -L "$helpers"/* "$libs"/* | grep -E '^\s+.*(/opt/homebrew|/usr/local)/'; then
    echo "error: the libraries above still point outside the app" >&2
    exit 1
fi

# Homebrew's binaries need at least the macOS version they were built for.
min_macos="$(for f in "$app/Contents/MacOS"/* "$helpers"/* "$libs"/*; do vtool -show-build "$f"; done \
    | awk '/minos/ {print $2}' | sort -V | tail -1)"
plutil -replace LSMinimumSystemVersion -string "$min_macos" "$app/Contents/Info.plist"

# Editing load commands breaks signatures; sign from the inside out.
codesign --force -s - "$libs"/* "$helpers"/* 2>/dev/null
codesign --force -s - "$app" 2>/dev/null
codesign --verify --deep --strict "$app"

echo "Built $app ($(du -sh "$app" | cut -f1), macOS $min_macos or later, $(uname -m))"

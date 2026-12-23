#!/bin/bash
# Packs ScreenRecorder.app into an installer that puts it in /Applications.
# Run ./build-app.sh first.
set -euo pipefail
cd "$(dirname "$0")"

app="ScreenRecorder.app"
value() { plutil -extract "$1" raw "$app/Contents/Info.plist"; }
id="$(value CFBundleIdentifier)"
version="$(value CFBundleShortVersionString)"
min_macos="$(value LSMinimumSystemVersion)"
arch="$(lipo -archs "$app/Contents/MacOS/ScreenRecorder")"
installer="ScreenRecorder-$version-$arch.pkg"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/root"
ditto "$app" "$work/root/$app"

# By default macOS updates any copy of the app it finds, such as one in a build folder,
# instead of installing to /Applications.
pkgbuild --analyze --root "$work/root" "$work/components.plist" >/dev/null
plutil -replace 0.BundleIsRelocatable -bool NO "$work/components.plist"
pkgbuild --root "$work/root" --component-plist "$work/components.plist" --install-location /Applications \
    --identifier "$id" --version "$version" "$work/app.pkg" >/dev/null

cat > "$work/distribution.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>Screen Recorder</title>
    <options customize="never" require-scripts="false" hostArchitectures="$arch"/>
    <domains enable_localSystem="true"/>
    <allowed-os-versions><os-version min="$min_macos"/></allowed-os-versions>
    <choices-outline><line choice="app"/></choices-outline>
    <choice id="app" title="Screen Recorder"><pkg-ref id="$id"/></choice>
    <pkg-ref id="$id" version="$version">app.pkg</pkg-ref>
</installer-gui-script>
XML
productbuild --distribution "$work/distribution.xml" --package-path "$work" "$installer" >/dev/null

echo "Built $installer ($(du -h "$installer" | cut -f1 | tr -d ' '), macOS $min_macos or later, $arch)"

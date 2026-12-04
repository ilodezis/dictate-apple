#!/bin/sh
# Builds Dictate.app and signs it with the Apple Development certificate; locally also installs it into ~/Applications.
# A stable signature keeps the macOS permissions (microphone, accessibility) across rebuilds.
# In CI (CI=true) it only builds, signing ad-hoc if no certificate was imported. VERSION sets the bundle version.
set -eu
cd "$(dirname "$0")"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

identity=$(security find-identity -v -p codesigning | awk '/Apple Development/ { print $2; exit }')
if [ -z "$identity" ]; then
  if [ -z "${CI:-}" ]; then
    echo "No Apple Development certificate: Xcode → Settings → Accounts → Manage Certificates → + → Apple Development" >&2
    exit 1
  fi
  identity=-  # ad-hoc: macOS asks for the permissions again after every update
fi

swift build -c release --product Dictate
app=build/Dictate.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .build/release/Dictate "$app/Contents/MacOS/"
cp Info.plist "$app/Contents/"
# UI strings (SwiftPM resource bundle), the localized Info.plist texts and the icon
cp -R .build/release/Dictate_DictateCore.bundle AppResources/*.lproj AppIcon.icns "$app/Contents/Resources/"
if [ -n "${VERSION:-}" ]; then
  plutil -replace CFBundleShortVersionString -string "$VERSION" "$app/Contents/Info.plist"
  plutil -replace CFBundleVersion -string "$VERSION" "$app/Contents/Info.plist"
fi
codesign --force --sign "$identity" "$app"
[ -z "${CI:-}" ] || exit 0

pkill -x Dictate 2>/dev/null || true
mkdir -p ~/Applications
rm -rf ~/Applications/Dictate.app
# move, not copy: a second Dictate.app in build/ shows up in Spotlight
mv "$app" ~/Applications/
open ~/Applications/Dictate.app
echo "installed: ~/Applications/Dictate.app"

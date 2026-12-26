#!/bin/bash
# Builds the app and signs it. With a certificate of your own, macOS keeps the app's permissions between builds:
# put its name in AUTOBOTS_SIGN, or in a file called .signing next to this script. Without one it still works,
# but macOS asks for the permissions again after each build.
set -e -o pipefail
cd "$(dirname "$0")"
if [ -z "$DEVELOPER_DIR" ] && [ -d /Applications/Xcode.app ]; then export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer; fi
sign="${AUTOBOTS_SIGN:-$(cat .signing 2>/dev/null || true)}"
[ -n "$sign" ] && security find-identity -p codesigning | grep -qF "\"$sign\"" || sign="-"
args=(-project Autobots.xcodeproj -scheme Autobots -configuration Debug -destination 'platform=macOS')
xcodebuild "${args[@]}" build 2>&1 | { grep -E "error:|BUILD" || true; }
dir=$(xcodebuild "${args[@]}" -showBuildSettings 2>/dev/null | awk -F' = ' '$1 ~ /^ *BUILT_PRODUCTS_DIR$/ {print $2; exit}')
app="$dir/Autobots.app"
codesign --force --deep --preserve-metadata=entitlements,flags --sign "$sign" "$app"
codesign --verify --deep --strict "$app"
echo "$app"

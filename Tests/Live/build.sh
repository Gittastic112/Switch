#!/bin/bash
set -eu
cd "$(dirname "$0")"
out="../../build/live/live-fixtures"
mkdir -p "$out"
stage=$(/usr/bin/mktemp -d "$out/.fixture-build.XXXXXXXX")
trap '/bin/rm -rf "$stage"' EXIT
trap 'exit 1' HUP INT TERM
/usr/bin/xcrun clang -fobjc-arc -Wall -Werror -mmacosx-version-min=14.0 -framework AppKit Fixture.m -o "$stage/Fixture"
for group in A B; do
    bundle="$out/SwitchFixture$group.app"
    mkdir -p "$bundle/Contents/MacOS"
    /usr/bin/install -m 755 "$stage/Fixture" "$bundle/Contents/MacOS/Fixture"
    cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Fixture</string>
<key>CFBundleIdentifier</key><string>local.macproductivity.SwitchFixture$group</string>
<key>CFBundleName</key><string>Switch Fixture $group</string>
<key>NSPrincipalClass</key><string>FixtureApplication</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST
    /usr/bin/plutil -lint "$bundle/Contents/Info.plist"
    /usr/bin/codesign --force --sign - --options runtime --timestamp=none "$bundle"
    /usr/bin/codesign --verify --strict "$bundle"
done

#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
build="$PWD/build"
if [[ "$#" == 1 && "$1" == "--live-tests" ]]; then
    build="$build/live"
elif [[ "$#" != 0 ]]; then
    echo "Usage: build.sh [--live-tests]" >&2
    exit 64
fi
mkdir -p "$build"
stage=$(/usr/bin/mktemp -d "$build/.Switch-build.XXXXXXXX")
trap '/bin/rm -rf "$stage"' EXIT
trap 'exit 1' HUP INT TERM
app="$stage/Switch.app"
mkdir -p "$app/Contents/MacOS"

target="$(/usr/bin/uname -m)-apple-macosx14.0"
sdk=$(/usr/bin/xcrun --sdk macosx --show-sdk-path)
compiler=(/usr/bin/xcrun swiftc -swift-version 5 -whole-module-optimization -sdk "$sdk" -target "$target" -module-cache-path "$stage/module-cache" -warnings-as-errors)
"${compiler[@]}" Sources/SwitcherSession.swift Tests/SwitcherSessionTests.swift -o "$stage/SwitcherSessionTests"
"$stage/SwitcherSessionTests"
"${compiler[@]}" Sources/SwitcherSession.swift Sources/ChromeWindowOrder.swift Sources/ChromeWindowHistory.swift Sources/WindowPreviewConsent.swift Sources/WindowTitleConsent.swift Sources/WindowAccess.swift Tests/WindowIdentityTests.swift \
    -framework AppKit -framework ApplicationServices -o "$stage/WindowIdentityTests"
"$stage/WindowIdentityTests"
"${compiler[@]}" Sources/CommandTabOverride.swift Sources/GlobalShortcut.swift Tests/CommandTabTests.swift \
    -framework AppKit -framework ApplicationServices -framework Carbon -o "$stage/CommandTabTests"
"$stage/CommandTabTests"
"${compiler[@]}" -D SWITCH_SCRIPT_TESTS Sources/WindowPreviewConsent.swift Sources/WindowTitleConsent.swift Sources/ChromeScriptWindows.swift Tests/ChromeScriptWindowsTests.swift -o "$stage/ChromeScriptWindowsTests"
"$stage/ChromeScriptWindowsTests"
"${compiler[@]}" Sources/WindowPreviewMatch.swift Sources/WindowPreviewPresenter.swift Tests/WindowPreviewTests.swift -o "$stage/WindowPreviewTests"
"$stage/WindowPreviewTests"
"${compiler[@]}" Sources/WindowTitleLoader.swift Tests/WindowTitleTests.swift -o "$stage/WindowTitleTests"
"$stage/WindowTitleTests"

/usr/bin/plutil -lint Info.plist
sources=(Sources/*.swift)
if [[ "$#" == 1 ]]; then
    compiler+=(-D SWITCH_LIVE_TESTS)
    sources+=(Tests/Live/*.swift)
fi
"${compiler[@]}" -O "${sources[@]}" -framework AppKit -framework ApplicationServices -framework Carbon -o "$app/Contents/MacOS/Switch"
/usr/bin/install -m 644 Info.plist "$app/Contents/Info.plist"
if [[ "$#" == 1 ]]; then
    /usr/bin/plutil -replace CFBundleIdentifier -string local.macproductivity.Switch.LiveTests "$app/Contents/Info.plist"
    /usr/bin/plutil -replace CFBundleName -string "Switch Live Tests" "$app/Contents/Info.plist"
    /usr/bin/plutil -insert CFBundleDisplayName -string "Switch Live Tests" "$app/Contents/Info.plist"
fi
/usr/bin/codesign --force --sign - --options runtime --entitlements Switch.entitlements --timestamp=none "$app"
/usr/bin/codesign --verify --strict --verbose=2 "$app"
if [[ "$#" == 0 ]]; then
    /usr/bin/python3 -B Tests/verify_release.py "$app"
fi
/usr/bin/xcrun clang -Wall -Wextra -Werror Tools/publish_bundle.c -o "$stage/publish_bundle"
if [[ -d "$build/Switch.app" ]]; then
    staged_id=$(/usr/bin/plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")
    prior_id=$(/usr/bin/plutil -extract CFBundleIdentifier raw "$build/Switch.app/Contents/Info.plist")
    [[ "$staged_id" == "$prior_id" ]] || { echo "Existing app has a different identifier." >&2; exit 1; }
fi
"$stage/publish_bundle" "$app" "$build/Switch.app"
echo "$build/Switch.app"

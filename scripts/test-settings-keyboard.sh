#!/bin/bash
# SwiftPM's command-line runner can't reliably become the active app. Launch the
# same runner through Launch Services so AppKit can give Settings a key window.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ ${1:-} != --skip-build ]]; then
    swift build --build-tests
fi
build=$(swift build --show-bin-path)
bundle="$build/MouthtypeSettingsUITests.xctest/Contents/MacOS/MouthtypeSettingsUITests"
developer="$(xcrun --sdk macosx --show-sdk-platform-path)/Developer"
helper="$(dirname "$(xcrun -f swift)")/../libexec/swift/pm/swiftpm-testing-helper"
work=$(mktemp -d -t mouthtype-keyboard)
trap 'rm -rf "$work"' EXIT
app="$work/Keyboard.app"
mkdir -p "$app/Contents/MacOS"
cp "$helper" "$app/Contents/MacOS/Keyboard"
cat > "$app/Contents/Info.plist" <<'PLIST'
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.codeswhat.mouthtype.keyboardtests</string>
<key>CFBundleExecutable</key><string>Keyboard</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
codesign --force --sign - "$app"
open -n -W --stdout "$work/out" --stderr "$work/err" \
    --env "DYLD_FRAMEWORK_PATH=$developer/Library/Frameworks:$build/PackageFrameworks" \
    --env "DYLD_LIBRARY_PATH=$developer/usr/lib" \
    "$app" --args --test-bundle-path "$bundle" --no-parallel --filter SettingsKeyboardAccessTests \
    "$bundle" --testing-library swift-testing
# open reports launch success even if the test process crashes or finds no tests.
cat "$work/out" "$work/err" | tee "$work/results"
grep -Fq 'Suite SettingsKeyboardAccessTests passed' "$work/results"
grep -Eq 'Test run with [1-9][0-9]* tests in 1 suite passed' "$work/results"

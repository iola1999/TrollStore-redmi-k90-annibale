#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
bundle="$work/IPAFileTest.app/Contents"
mkdir -p "$bundle/MacOS" "$work/tmp"
cat > "$bundle/Info.plist" <<'PLIST'
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>org.example.IPAFileTest</string>
<key>CFBundleExecutable</key><string>IPAFileTest</string>
</dict></plist>
PLIST
xcrun --sdk macosx clang -fobjc-arc -Wall -Werror -DNSTemporaryDirectory=TestTemporaryDirectory -framework Foundation -ITrollStore \
    TrollStore/TSIPAFile.m tests/test-ipa-file.m -o "$bundle/MacOS/IPAFileTest"
TMPDIR="$work/tmp" "$bundle/MacOS/IPAFileTest" "$@"

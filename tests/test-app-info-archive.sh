#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -fsanitize=address,undefined \
    -IPrivateSDK/include -ITrollStore \
    -framework Foundation -larchive \
    tests/test-app-info-archive.m -o "$work/test-app-info-archive"
"$work/test-app-info-archive"

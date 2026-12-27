#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/inc"
: > "$work/inc/CoreServices.h"
: > "$work/inc/TSUtil.h"
: > "$work/inc/version.h"
: > "$work/inc/sign.h"
xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror \
    -Wno-unused-function -Wno-unused-variable -Wno-unused-parameter -Wno-deprecated-declarations \
    -fsanitize=address,undefined \
    -framework Foundation -I "$work/inc" \
    tests/test-uicache-install.m -o "$work/test-uicache-install"
"$work/test-uicache-install"

#!/usr/bin/env bash
# Swift Testing in Apple's Command Line Tools is outside the default framework path.
set -eu
cd "$(dirname "$0")/.."
D="$(xcode-select -p)/Library/Developer"
if [[ ! -d "$D/Frameworks/Testing.framework" ]]; then
    exec swift test -c release
fi
swift test -c release \
    -Xswiftc -F -Xswiftc "$D/Frameworks" \
    -Xswiftc -I -Xswiftc "$D/usr/lib" \
    -Xlinker -F"$D/Frameworks" -Xlinker -rpath -Xlinker "$D/Frameworks" \
    -Xlinker -L"$D/usr/lib" -Xlinker -rpath -Xlinker "$D/usr/lib"

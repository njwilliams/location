#!/bin/bash
set -e
cd "$(dirname "$0")"

swift build "$@"

mkdir -p Location.app/Contents/MacOS
cp .build/debug/location Location.app/Contents/MacOS/location
codesign -s - -f Location.app 2>/dev/null

echo "Built: Location.app/Contents/MacOS/location"

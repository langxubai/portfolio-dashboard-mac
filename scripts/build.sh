#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
xcodebuild -quiet -project FinanceBoard.xcodeproj -scheme FinanceBoard \
    -configuration Release -destination "platform=macOS,arch=$(uname -m)" \
    -derivedDataPath "$PWD/build" build
app="$PWD/build/Build/Products/Release/FinanceBoard.app"
test -x "$app/Contents/Library/LoginItems/FinanceBoardMonitor.app/Contents/MacOS/FinanceBoardMonitor"
codesign --verify --deep --strict "$app"
echo "$app"

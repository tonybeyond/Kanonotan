#!/bin/bash
# Tests, builds (Release) and installs Kanonotan in ~/Applications, then opens it.
# Built outside iCloud Drive: its extended attributes break code signing.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK="$HOME/Library/Caches/Kanonotan"
APP="$HOME/Applications/Kanonotan.app"
swift test --quiet --package-path Packages/KanonotanKit --scratch-path "$WORK/spm"
SPEC=project.yml
[ ! -f Private/project.yml ] || SPEC=Private/project.yml
xcodegen generate --quiet --spec "$SPEC"
xcodebuild build -quiet -project "$(dirname "$SPEC")/Kanonotan.xcodeproj" -scheme Kanonotan -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$WORK/dd"
pkill -x Kanonotan || true
rm -rf "$APP"
ditto "$WORK/dd/Build/Products/Release/Kanonotan.app" "$APP"
codesign --verify --strict "$APP"
open "$APP"

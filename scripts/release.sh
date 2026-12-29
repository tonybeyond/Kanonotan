#!/bin/bash
# Builds an installable Kanonotan: archive → Developer ID signature → notarization → stapling → DMG in dist/.
# Nothing is published.
#
# One-time setup:
#   1. Xcode > Settings > Accounts > Manage Certificates > + > Developer ID Application
#   2. xcrun notarytool store-credentials <profile> --team-id <team>, then give the profile in NOTARY_PROFILE
#
# The identity is read from Private/project.yml where it exists (not published), else from project.yml.
#
# Updates are optional. With a file Private/updates.local that sets UPDATE_FEED_URL, UPDATE_PUBLIC_KEY and
# UPDATE_KEY_ACCOUNT (Sparkle's generate_keys --account <account>), the app looks for its updates there, and dist/updates/
# gets the signed feed and the disk image to put online in the folder of the feed.
#
# For each release: raise MARKETING_VERSION and CURRENT_PROJECT_VERSION in project.yml, write
# Private/releases/<version>.md if there is a feed (shown in the update window), and commit.
set -euo pipefail
cd "$(dirname "$0")/.."

APP=Kanonotan
PROFILE=${NOTARY_PROFILE:?set NOTARY_PROFILE to the name of a notarytool keychain profile}
SPEC=project.yml
[ ! -f Private/project.yml ] || SPEC=Private/project.yml
TEAM=$(awk '$1 == "DEVELOPMENT_TEAM:" {gsub(/"/, "", $2); print $2}' "$SPEC")
UPDATES=dist/updates
UPDATE_FEED_URL="" UPDATE_PUBLIC_KEY="" UPDATE_KEY_ACCOUNT=""
[ ! -f Private/updates.local ] || . ./Private/updates.local
say() { printf '\n== %s\n' "$*"; }
die() { echo "error: $*" >&2; exit 1; }

say "Checks"
[ -z "$(git status --porcelain)" ] || die "uncommitted changes: a release must match a commit"
[ -n "$TEAM" ] || die "set DEVELOPMENT_TEAM in $SPEC"
IDENTITY=$(security find-identity -v -p codesigning | awk -v t="($TEAM)" '/Developer ID Application/ && index($0, t) && !n++ {print $2}')
[ -n "$IDENTITY" ] || die "no Developer ID Application certificate for team $TEAM"
xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null 2>&1 || die "notary profile '$PROFILE' is missing or refused"

if [ -n "$UPDATE_FEED_URL" ]; then
    setting() { awk -v k="$1:" '$1 == k {gsub(/"/, "", $2); print $2}' project.yml; }
    [ -n "$UPDATE_PUBLIC_KEY" ] && [ -n "$UPDATE_KEY_ACCOUNT" ] || die "Private/updates.local is incomplete"
    [ -s "Private/releases/$(setting MARKETING_VERSION).md" ] || die "Private/releases/$(setting MARKETING_VERSION).md is missing"
    if [ -f "$UPDATES/appcast.xml" ]; then
        LAST=$(sed -n 's/.*<sparkle:version>\([0-9]*\)<.*/\1/p' "$UPDATES/appcast.xml" | sort -n | tail -1)
        [ "$(setting CURRENT_PROJECT_VERSION)" -gt "${LAST:-0}" ] || die "CURRENT_PROJECT_VERSION must be above the last release ($LAST)"
    fi
fi

# Built outside iCloud Drive: its extended attributes break code signing.
WORK=$(mktemp -d "${TMPDIR:-/tmp}/kanonotan-release.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

say "Tests"
swift test --quiet --package-path Packages/KanonotanKit --scratch-path "$WORK/spm"

say "Archive"
xcodegen generate --quiet --spec "$SPEC"
xcodebuild archive -quiet -project "$(dirname "$SPEC")/$APP.xcodeproj" -scheme "$APP" -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$WORK/dd" -archivePath "$WORK/$APP.xcarchive" \
    UPDATE_FEED_URL="$UPDATE_FEED_URL" UPDATE_PUBLIC_KEY="$UPDATE_PUBLIC_KEY"
cat > "$WORK/export.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>method</key><string>developer-id</string>
    <key>teamID</key><string>$TEAM</string>
    <key>signingStyle</key><string>manual</string>
    <key>signingCertificate</key><string>Developer ID Application</string>
</dict></plist>
PLIST
xcodebuild -exportArchive -quiet -archivePath "$WORK/$APP.xcarchive" -exportOptionsPlist "$WORK/export.plist" -exportPath "$WORK/export"

BUNDLE="$WORK/export/$APP.app"
VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$BUNDLE/Contents/Info.plist")
BUILD=$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$BUNDLE/Contents/Info.plist")
[ "$(/usr/libexec/PlistBuddy -c 'Print SUFeedURL' "$BUNDLE/Contents/Info.plist")" = "$UPDATE_FEED_URL" ] || die "the app does not have the right update feed"
say "Signature of $APP $VERSION ($BUILD)"
codesign --verify --deep --strict "$BUNDLE"
SIGNATURE=$(codesign -dv --verbose=2 "$BUNDLE" 2>&1)
grep -q 'flags=.*runtime' <<<"$SIGNATURE" || die "the hardened runtime is off"
grep -q "Authority=Developer ID Application" <<<"$SIGNATURE" || die "not signed with Developer ID"
grep -q "^Timestamp=" <<<"$SIGNATURE" || die "no secure timestamp"
ENTITLEMENTS=$(codesign -d --entitlements - "$BUNDLE" 2>/dev/null)
! grep -q get-task-allow <<<"$ENTITLEMENTS" || die "debugging entitlement left in"
lipo -archs "$BUNDLE/Contents/MacOS/$APP"

notarize() {
    xcrun notarytool submit "$1" --keychain-profile "$PROFILE" --wait --timeout 30m | tee "$WORK/notary.txt"
    grep -q "status: Accepted" "$WORK/notary.txt" || die "refused: xcrun notarytool log <id> --keychain-profile $PROFILE"
}

# The app gets its own ticket, so that it also opens offline once copied out of the DMG.
say "Notarization of the app"
ditto -c -k --keepParent "$BUNDLE" "$WORK/$APP.zip"
notarize "$WORK/$APP.zip"
xcrun stapler staple "$BUNDLE"

say "Disk image"
DMG="$WORK/$APP-$VERSION.dmg"
mkdir -p "$WORK/dmg" dist
ditto "$BUNDLE" "$WORK/dmg/$APP.app"
ln -s /Applications "$WORK/dmg/Applications"
hdiutil create -quiet -volname "$APP" -srcfolder "$WORK/dmg" -fs HFS+ -format UDZO "$DMG"
codesign --sign "$IDENTITY" --timestamp "$DMG"
say "Notarization of the disk image"
notarize "$DMG"
xcrun stapler staple "$DMG"

say "Gatekeeper"
spctl --assess --type execute --verbose=2 "$BUNDLE"
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"

if [ -n "$UPDATE_FEED_URL" ]; then
    say "Update feed"
    # Full updates only: binary deltas are where most of Sparkle's security fixes have been.
    mkdir -p "$UPDATES"
    cp "$DMG" "$UPDATES/"
    cp "Private/releases/$VERSION.md" "$UPDATES/$APP-$VERSION.md"
    "$WORK/dd/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_appcast" --account "$UPDATE_KEY_ACCOUNT" \
        --maximum-deltas 0 --maximum-versions 1 --embed-release-notes --download-url-prefix "${UPDATE_FEED_URL%/*}/" "$UPDATES"
    grep -q "<sparkle:version>$BUILD<" "$UPDATES/appcast.xml" || die "the feed does not offer build $BUILD"
    grep -q "edSignature=" "$UPDATES/appcast.xml" || die "the update is not signed"
fi
mv -f "$DMG" dist/
say "Done"
(cd dist && shasum -a 256 "$APP-$VERSION.dmg")

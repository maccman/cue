#!/bin/bash
# Run only on the clean signing runner. Never run code from the input archive.
set -euo pipefail
[[ "$TAG" =~ ^v(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$ ]] || exit 2
build=$((BASH_REMATCH[1]*1000000 + BASH_REMATCH[2]*1000 + BASH_REMATCH[3] + 1))
[[ "$REVISION" =~ ^[a-f0-9]{40}$ ]] || exit 2
app=payload/Daybreak.app
info="$app/Contents/Info.plist"
framework="$app/Contents/Frameworks/Sparkle.framework"
nested="$framework/Versions/B"
stem="Daybreak-${TAG#v}-macOS"

if [[ "$1" == validate ]]; then
  # Allow only Sparkle's standard in-bundle links. Check before extraction.
  /usr/bin/python3 -I - <<'PY'
from pathlib import PurePosixPath
from stat import S_ISLNK
from zipfile import ZipFile
base = "Daybreak.app/Contents/Frameworks/Sparkle.framework/"
links = {base + n: "Versions/Current/" + n for n in (
    "Autoupdate", "Headers", "Modules", "PrivateHeaders", "Resources",
    "Sparkle", "Updater.app", "XPCServices")}
links[base + "Versions/Current"] = "B"
with ZipFile("incoming/input.zip") as archive:
    for item in archive.infolist():
        path = PurePosixPath(item.filename)
        if (not item.filename.startswith("Daybreak.app/") or ".." in path.parts
                or "\\" in item.filename or any(str(p) in links for p in path.parents)):
            raise SystemExit("Unexpected archive path")
        if S_ISLNK(item.external_attr >> 16):
            if archive.read(item).decode() != links.get(item.filename):
                raise SystemExit("Unexpected symbolic link")
PY
  mkdir payload
  ditto -x -k incoming/input.zip payload
  codesign --verify --strict --deep "$app"
  check() { test "$(plutil -extract "$1" raw "$info")" = "$2" || { echo "Unexpected $1" >&2; exit 1; }; }
  check CFBundleIdentifier org.daybreak.inbox
  check CFBundleExecutable Daybreak
  check CFBundleShortVersionString "${TAG#v}"
  check CFBundleVersion "$build"
  check SUFeedURL "https://github.com/$GITHUB_REPOSITORY_OWNER/daybreak/releases/latest/download/appcast.xml"
  check SUPublicEDKey 'BbgmcVSHLw8xuJFlwGDiijduWklGfuYDsxYfZTUS+II='
  for setting in SURequireSignedFeed SURequireFeedBundleIdentifier SUVerifyUpdateBeforeExtraction; do
    check "$setting" true
  done
  plutil -insert DaybreakSourceRevision -string "$REVISION" "$info"
  exit 0
fi

[[ "$1" == sign && "$GITHUB_ACTIONS" == true && "$RUNNER_ENVIRONMENT" == github-hosted ]] || exit 2
test "$(plutil -extract DaybreakSourceRevision raw "$info")" = "$REVISION"
: "${APPLE_CERTIFICATE_P12_BASE64:?}" "${APPLE_CERTIFICATE_PASSWORD:?}" "${APPLE_SIGNING_IDENTITY:?}"
: "${ASC_KEY_ID:?}" "${ASC_ISSUER_ID:?}" "${ASC_PRIVATE_KEY_BASE64:?}"
[[ "$APPLE_SIGNING_IDENTITY" == "Developer ID Application:"* ]] || exit 2
umask 077
private=$(mktemp -d "$RUNNER_TEMP/daybreak.XXXXXXXX")
keychain="$private/signing.keychain-db"
cleanup() {
  security delete-keychain "$keychain" >/dev/null 2>&1 || true
  rm -f "$private/cert.p12" "$private/AuthKey.p8"
}
trap cleanup EXIT
printf '%s' "$APPLE_CERTIFICATE_P12_BASE64" | base64 -D > "$private/cert.p12"
printf '%s' "$ASC_PRIVATE_KEY_BASE64" | base64 -D > "$private/AuthKey.p8"
password=$(openssl rand -hex 32)
security create-keychain -p "$password" "$keychain"
security set-keychain-settings -lut 3600 "$keychain"
security unlock-keychain -p "$password" "$keychain"
security import "$private/cert.p12" -k "$keychain" -P "$APPLE_CERTIFICATE_PASSWORD" -T /usr/bin/codesign
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null
security list-keychains -d user -s "$keychain" login.keychain-db
rm -f "$private/cert.p12"
unset password APPLE_CERTIFICATE_P12_BASE64 APPLE_CERTIFICATE_PASSWORD ASC_PRIVATE_KEY_BASE64
umask 022

notarize() {
  xcrun notarytool submit "$1" --key "$private/AuthKey.p8" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID" --wait
  xcrun stapler staple "$2"
  xcrun stapler validate "$2"
}
for component in "$nested"/XPCServices/{Downloader,Installer}.xpc "$nested/Autoupdate" "$nested/Updater.app" "$framework"; do
  codesign --force --timestamp --options runtime --preserve-metadata=entitlements --sign "$APPLE_SIGNING_IDENTITY" "$component"
done
codesign --force --timestamp --options runtime --sign "$APPLE_SIGNING_IDENTITY" "$app"
codesign --verify --strict --deep "$app"
ditto -c -k --keepParent "$app" submit.zip
notarize submit.zip "$app"

mkdir distribution
ditto -c -k --sequesterRsrc --keepParent "$app" "distribution/$stem.zip"
ln -s /Applications payload/Applications
image="distribution/$stem.dmg"
hdiutil create -format UDZO -fs HFS+ -volname Daybreak -srcfolder payload "$image"
codesign --force --timestamp --identifier org.daybreak.inbox.dmg --sign "$APPLE_SIGNING_IDENTITY" "$image"
notarize "$image" "$image"
codesign --verify --strict "$image"

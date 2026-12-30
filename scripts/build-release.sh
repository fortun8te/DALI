#!/bin/bash
# Builds a separate product. Never installs, launches, or changes saved settings.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
# Every distributable build must pass app, setup, and browser compatibility checks.
./scripts/check.sh
OUT="${DALI_RELEASE_DIR:-$ROOT/build/distribution}"
# 26 Dec 2026: an ad-hoc copy loses its macOS permissions at every install, so the local certificate is the
# default on a Mac that has it. DALI_SIGN_IDENTITY=- still makes an ad-hoc build.
LOCAL_IDENTITY='Superapp Local Signing'
if [ -z "${DALI_SIGN_IDENTITY:-}" ] && security find-identity -p codesigning | grep "\"$LOCAL_IDENTITY\"" >/dev/null; then
  DALI_SIGN_IDENTITY="$LOCAL_IDENTITY"
fi
IDENTITY="${DALI_SIGN_IDENTITY:--}"
ARCH="${DALI_ARCH:-arm64}"
mkdir -p "$OUT"
# File Provider folders can reattach Finder metadata while code is signed.
# Build and sign in a temporary local directory, then export the archive.
BUILD_ROOT="$(mktemp -d /private/tmp/dali-release.XXXXXX)"
trap 'rm -rf "$BUILD_ROOT"' EXIT
command -v xcodegen >/dev/null || { echo 'Install XcodeGen: brew install xcodegen'; exit 1; }
[ -x vendor/owntone/owntone ] || { echo 'Build and vendor the engine first. See docs/building.md.'; exit 1; }
python3 scripts/tests/engine-packaging.py
for binary in vendor/owntone/owntone vendor/owntone/lib/*.dylib vendor/owntone/lib/*.so; do
  lipo "$binary" -verify_arch "$ARCH" || { echo "Missing $ARCH in $binary"; exit 1; }
done
# The app promises macOS 15. A library built for a newer macOS stops the engine from starting on 15.
APP_MINOS=$(sed -n 's/.*macOS: "\([0-9.]*\)".*/\1/p' project.yml | head -1)
[ -n "$APP_MINOS" ] || { echo 'No macOS deployment target in project.yml'; exit 1; }
TOO_NEW=''
for binary in vendor/owntone/owntone vendor/owntone/lib/*.dylib vendor/owntone/lib/*.so; do
  minos=$(vtool -arch "$ARCH" -show-build "$binary" | awk '!done && ($1 == "minos" || $1 == "version") { print $2; done = 1 }')
  [ "$(printf '%s\n%s\n' "$APP_MINOS" "$minos" | sort -V | tail -1)" = "$APP_MINOS" ] || TOO_NEW+="  $(basename "$binary") needs macOS $minos"$'\n'
done
if [ -n "$TOO_NEW" ]; then
  printf 'The app says macOS %s, but these bundled files need a newer one:\n%s' "$APP_MINOS" "$TOO_NEW"
  if [[ "$IDENTITY" == 'Developer ID Application:'* ]]; then exit 1; fi
  echo 'Fine for this Mac. Do not hand this build to anyone on an older macOS.'
fi
xcodegen generate
xcodebuild -project DALI.xcodeproj -scheme DALI -configuration Release \
  -destination 'platform=macOS' ARCHS="$ARCH" ONLY_ACTIVE_ARCH=YES \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  SYMROOT="$BUILD_ROOT/products" build
APP="$BUILD_ROOT/products/Release/DALI.app"
[ -x "$APP/Contents/MacOS/DALI" ] || exit 1
mkdir -p "$APP/Contents/Helpers"
rm -rf "$APP/Contents/Helpers/owntone"
cp -R vendor/owntone "$APP/Contents/Helpers/owntone"
# Static assets belong in Resources, not in the code-signing Helpers directory.
mkdir -p "$APP/Contents/Resources"
rm -rf "$APP/Contents/Resources/OwnTone"
mv "$APP/Contents/Helpers/owntone/htdocs" "$APP/Contents/Resources/OwnTone"
# Only executable extension assets are shipped, not tests and development notes.
rm -rf "$APP/Contents/Resources/chrome-extension" "$APP/Contents/Resources/ChromeExtension"
mkdir -p "$APP/Contents/Resources/ChromeExtension"
python3 scripts/package-extension.py "$APP/Contents/Resources/ChromeExtension"
if [ -d licenses ]; then cp -R licenses "$APP/Contents/Resources/ThirdPartyLicenses"; fi
/usr/bin/xattr -cr "$APP"
# Hardened runtime only with a real identity. An AD-HOC signed binary with
# --options runtime fails to map its own dylibs on recent macOS: dyld aborts
# with "mapping process and mapped file (non-platform) have different Team IDs"
# (verified 2026-12-06: the owntone helper crash-looped at launch until the
# runtime flag was dropped from the ad-hoc signature).
SIGN_ARGS=(--force --sign "$IDENTITY")
# A local certificate has no Team ID either, so it gets no hardened runtime for the same reason.
if [[ "$IDENTITY" == 'Developer ID Application:'* ]]; then SIGN_ARGS+=(--options runtime --timestamp); fi
for binary in "$APP/Contents/Helpers/owntone/lib/"*.dylib "$APP/Contents/Helpers/owntone/lib/"*.so "$APP/Contents/Helpers/owntone/owntone"; do
  codesign "${SIGN_ARGS[@]}" "$binary"
done
codesign "${SIGN_ARGS[@]}" "$APP"
codesign --verify --deep --strict "$APP"
ZIP="$OUT/DALI-$ARCH.zip"
ditto -c -k --keepParent "$APP" "$ZIP"
if [ -n "${DALI_NOTARY_PROFILE:-}" ]; then
  [[ "$IDENTITY" == 'Developer ID Application:'* ]] || { echo 'Notarization requires Developer ID Application signing.'; exit 1; }
  xcrun notarytool submit "$ZIP" --keychain-profile "$DALI_NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP"
  xcrun stapler validate "$APP"
  spctl --assess --type execute --verbose "$APP"
  ditto -c -k --keepParent "$APP" "$ZIP"
else
  echo 'Development build only. Not notarized; do not describe as a public signed release.'
fi
shasum -a 256 "$ZIP" > "$ZIP.sha256"
echo "Built $ZIP. Your installed DALI and settings were untouched."

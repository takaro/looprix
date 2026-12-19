#!/bin/zsh
# Build a signed installer for distribution: dist/Looprix-<version>-signed.pkg.
# Works on copies only, so a Looprix running from build/ is not touched. Run ./build.sh first.
# Usage: ./make_signed_pkg.sh [--notarize]   (needs: xcrun notarytool store-credentials looprix-notary)
set -e
cd "${0:A:h}"
TEAM=TM4JCBJ3P8
APP_ID=$(security find-identity -v | awk -v t="($TEAM)" '/Developer ID Application/ && index($0,t){print $2; exit}')
PKG_ID=$(security find-identity -v | awk -v t="($TEAM)" '/Developer ID Installer/ && index($0,t){print $2; exit}')
[ -n "$APP_ID" ] && [ -n "$PKG_ID" ] || { echo "Developer ID certificates not found"; exit 1; }
V=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" build/Looprix.app/Contents/Info.plist)
DRV=/Library/Audio/Plug-Ins/HAL/Looprix.driver
[ -d "$DRV" ] || { echo "driver not found: $DRV"; exit 1; }
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
A="$W/root/Applications/Looprix.app"; D="$W/root/Library/Audio/Plug-Ins/HAL/Looprix.driver"
mkdir -p "${A:h}" "${D:h}" dist
ditto build/Looprix.app "$A"; ditto "$DRV" "$D"
codesign --force --timestamp --options runtime --sign "$APP_ID" "$D"
codesign --force --timestamp --options runtime --entitlements pkg/Looprix.entitlements --sign "$APP_ID" "$A"
codesign --verify --strict --verbose=2 "$D" "$A"
pkgbuild --analyze --root "$W/root" "$W/comp.plist" >/dev/null
/usr/bin/python3 - "$W/comp.plist" <<'PY'
import plistlib, sys
p = sys.argv[1]; d = plistlib.load(open(p, 'rb'))
for e in d: e['BundleIsRelocatable'] = False   # Always install to /Applications, even if a copy exists elsewhere.
plistlib.dump(d, open(p, 'wb'))
PY
OUT="dist/Looprix-$V-signed.pkg"
pkgbuild --root "$W/root" --component-plist "$W/comp.plist" --scripts pkg/scripts \
  --identifier org.g-yu.looprix.pkg --version "$V" --install-location / \
  --sign "$PKG_ID" --timestamp "$OUT" >/dev/null
pkgutil --check-signature "$OUT"
if [ "$1" = "--notarize" ]; then
  xcrun notarytool submit "$OUT" --keychain-profile looprix-notary --wait
  xcrun stapler staple "$OUT"
  spctl --assess --type install --verbose=2 "$OUT"
fi
echo "built: $PWD/$OUT"

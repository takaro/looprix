#!/bin/zsh
# Build dist/Looprix-<version>.pkg: /Applications/Looprix.app + /Library/Audio/Plug-Ins/HAL/Looprix.driver.
# Unsigned for now (students open it with right-click › Open). Run ./build.sh and the driver build first.
set -e
cd "${0:A:h}"
V=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" build/Looprix.app/Contents/Info.plist)
DRV=/Library/Audio/Plug-Ins/HAL/Looprix.driver
[ -d "$DRV" ] || { echo "driver not found: $DRV"; exit 1; }
W=$(mktemp -d)
mkdir -p "$W/root/Applications" "$W/root/Library/Audio/Plug-Ins/HAL"
ditto build/Looprix.app "$W/root/Applications/Looprix.app"
ditto "$DRV" "$W/root/Library/Audio/Plug-Ins/HAL/Looprix.driver"
pkgbuild --analyze --root "$W/root" "$W/comp.plist" >/dev/null
/usr/bin/python3 - "$W/comp.plist" <<'PY'
import plistlib, sys
p = sys.argv[1]; d = plistlib.load(open(p, 'rb'))
for e in d: e['BundleIsRelocatable'] = False   # Always install to /Applications, even if a copy exists elsewhere.
plistlib.dump(d, open(p, 'wb'))
PY
mkdir -p dist
pkgbuild --root "$W/root" --component-plist "$W/comp.plist" --scripts pkg/scripts \
  --identifier org.g-yu.looprix.pkg --version "$V" --install-location / "dist/Looprix-$V.pkg" >/dev/null
rm -rf "$W"
echo "built: $PWD/dist/Looprix-$V.pkg"

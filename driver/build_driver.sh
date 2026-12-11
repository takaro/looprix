#!/bin/sh
# Build BlackHole (GPL-3.0) as 'Looprix'. Replace only name and identifiers without modifying core code.
# Output: driver/build/Looprix.driver (ad-hoc signed. Developer ID signing after certificate arrives).
set -eu
cd "$(dirname "$0")/BlackHole"
bundleID="org.g-yu.looprix.driver"
out="$(cd .. && pwd)/build"
rm -rf "$out"
xcodebuild -project BlackHole.xcodeproj -configuration Release -target BlackHole \
  CONFIGURATION_BUILD_DIR="$out" SYMROOT="$out/sym" OBJROOT="$out/obj" \
  PRODUCT_BUNDLE_IDENTIFIER=$bundleID PRODUCT_NAME=Looprix \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO DEVELOPMENT_TEAM= \
  GCC_PREPROCESSOR_DEFINITIONS='$GCC_PREPROCESSOR_DEFINITIONS
  kDriver_Name=\"Looprix\"
  kPlugIn_BundleID=\"'$bundleID'\"
  kHas_Driver_Name_Format=false
  kDevice_Name=\"Looprix\"
  kManufacturer_Name=\"g-yu.org\"
  kNumber_Of_Channels=2' >/dev/null
# Change factory number to a fixed Looprix-specific value to avoid conflicts with official BlackHole.
uuid="5c1f3a52-9d7e-4b8a-a1e0-6f3c2d4b9e17"
plist="$out/Looprix.driver/Contents/Info.plist"
sed -i '' "s/e395c745-4eea-4d94-bb92-46224221047c/$uuid/g" "$plist"
# BlackHole branding must not ship in modified builds (see BlackHole/LICENSE): drop its icon and README
rm -f "$out/Looprix.driver/Contents/Resources/BlackHole.icns" "$out/Looprix.driver/Contents/Resources/README.md"
codesign --force --deep --sign - "$out/Looprix.driver"
rm -rf "$out/sym" "$out/obj"
echo "$out/Looprix.driver"

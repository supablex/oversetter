#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"

VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Info.plist)
MIN_MACOS=$(/usr/libexec/PlistBuddy -c "Print LSMinimumSystemVersion" Info.plist)
APP="dist/Oversetter.app"

rm -rf dist build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/Oversetter.iconset

for arch in arm64 x86_64; do
	swiftc Oversetter.swift -O -target "$arch-apple-macos$MIN_MACOS" -o "build/Oversetter-$arch"
done
lipo -create build/Oversetter-arm64 build/Oversetter-x86_64 -output "$APP/Contents/MacOS/Oversetter"

swiftc IconGenerator.swift -o build/IconGenerator
build/IconGenerator build/Oversetter-1024.png
for size in 16 32 128 256 512; do
	sips -z "$size" "$size" build/Oversetter-1024.png --out "build/Oversetter.iconset/icon_${size}x${size}.png" >/dev/null
	double=$((size * 2))
	sips -z "$double" "$double" build/Oversetter-1024.png --out "build/Oversetter.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns build/Oversetter.iconset -o "$APP/Contents/Resources/Oversetter.icns"

cp Info.plist "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null
codesign --force --sign - --timestamp=none "$APP"

mkdir -p build/dmg
cp -R "$APP" build/dmg/
ln -s /Applications build/dmg/Applications
hdiutil create -volname "Oversetter" -srcfolder build/dmg -ov -format UDZO "dist/Oversetter-$VERSION.dmg" >/dev/null

echo "Hazır: $APP ve dist/Oversetter-$VERSION.dmg"

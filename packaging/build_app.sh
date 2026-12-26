#!/bin/sh
# Builds dist/Bloodshot.app. Set SIGN_IDENTITY to sign with a certificate instead of ad hoc.
set -eu
cd "$(dirname "$0")/.."
app=dist/Bloodshot.app
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$work/Bloodshot.iconset"
blood build bloodshot.main -o "$app/Contents/MacOS/bloodshot"
cp packaging/Info.plist "$app/Contents/Info.plist"

clang -fobjc-arc packaging/icon.m -framework AppKit -o "$work/icon"
"$work/icon" "$work/icon.png"
for size in 16 32 128 256 512; do
    double=$((size * 2))
    sips -z $size $size "$work/icon.png" --out "$work/Bloodshot.iconset/icon_${size}x${size}.png" >/dev/null
    sips -z $double $double "$work/icon.png" --out "$work/Bloodshot.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$work/Bloodshot.iconset" -o "$app/Contents/Resources/Bloodshot.icns"

codesign --force --options runtime --sign "${SIGN_IDENTITY:--}" "$app"
codesign --verify --strict "$app"
echo "built $app"

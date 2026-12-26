#!/bin/sh
# Builds dist/Anothershot.app. Set SIGN_IDENTITY to sign with a certificate instead of ad hoc.
set -eu
cd "$(dirname "$0")/.."
app=dist/Anothershot.app
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$work/Anothershot.iconset"
blood build anothershot.main --release --opt z --lto full -o "$app/Contents/MacOS/anothershot"
cp packaging/Info.plist "$app/Contents/Info.plist"

clang -fobjc-arc packaging/icon.m -framework AppKit -o "$work/icon"
"$work/icon" "$work/icon.png"
# No 1024 px version: it would be a third of the app, and only the Finder's largest preview uses it.
for size in 16 32 128 256; do
    double=$((size * 2))
    sips -z $size $size "$work/icon.png" --out "$work/Anothershot.iconset/icon_${size}x${size}.png" >/dev/null
    sips -z $double $double "$work/icon.png" --out "$work/Anothershot.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$work/Anothershot.iconset" -o "$app/Contents/Resources/Anothershot.icns"

codesign --force --options runtime --entitlements packaging/entitlements.plist --sign "${SIGN_IDENTITY:--}" "$app"
codesign --verify --strict "$app"
echo "built $app"

# The download: the app next to a link to Applications.
mkdir "$work/disk"
cp -R "$app" "$work/disk/"
ln -s /Applications "$work/disk/Applications"
rm -f dist/Anothershot.dmg
hdiutil create -quiet -volname Anothershot -srcfolder "$work/disk" -fs APFS -format ULMO dist/Anothershot.dmg
echo "built dist/Anothershot.dmg"

#!/bin/sh
set -eu

if [ "$#" -ne 1 ]; then
    echo "Usage: $0 OUTPUT.dmg" >&2
    exit 2
fi

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
destination_dir=$(CDPATH= cd -- "$(dirname -- "$1")" && pwd)
image="$destination_dir/$(basename -- "$1")"
case "$image" in *.dmg) ;; *) echo 'The output must end in .dmg.' >&2; exit 2 ;; esac
if [ -e "$image" ] || [ -L "$image" ]; then
    echo "The output already exists: $image" >&2
    exit 1
fi

staging=$(mktemp -d)
trap 'rm -rf "$staging"' EXIT
trap 'exit 1' HUP INT TERM
volume="$staging/volume"
app="$volume/M1520D 驱动安装器.app"
contents="$app/Contents"
payload="$contents/Resources/Driver"
mkdir -p "$payload/build" "$contents/MacOS"

for name in m1520d-printer m1520d-capture m1520d-scan-service m1520d-device-info; do
    install -m 755 "$root/build/$name" "$payload/build/$name"
    /usr/bin/codesign --verify --strict "$payload/build/$name"
done
for name in LICENSE README.md Makefile Scan.command docs licenses scripts src tests vendor; do
    /usr/bin/ditto "$root/$name" "$payload/$name"
done
/usr/bin/ditto "$root/build/M1520D-Settings.app" "$payload/M1520D-Settings.app"
cmp "$payload/scripts/setup.sh" "$payload/M1520D-Settings.app/Contents/Resources/setup.sh"
/usr/bin/codesign --verify --deep --strict "$payload/M1520D-Settings.app"

cat > "$contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
    <key>CFBundleDisplayName</key><string>M1520D 驱动安装器</string>
    <key>CFBundleName</key><string>M1520D 驱动安装器</string>
    <key>CFBundleExecutable</key><string>M1520DInstaller</string>
    <key>CFBundleIdentifier</key><string>io.github.m1520d.installer</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.4</string>
    <key>CFBundleVersion</key><string>5</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>LSMinimumSystemVersion</key><string>27.2</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
</dict>
</plist>
PLIST

xcrun swiftc -parse-as-library -swift-version 5 -target arm64-apple-macosx27.2 -O \
    -module-cache-path "$root/build/swift-module-cache" \
    "$root/src/installer/InstallerApp.swift" -o "$contents/MacOS/M1520DInstaller"
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --deep --strict "$app"
/usr/bin/hdiutil create -quiet -volname 'M1520D 驱动安装' -srcfolder "$volume" -format UDZO "$staging/installer.dmg"
/usr/bin/hdiutil verify -quiet "$staging/installer.dmg"
/bin/mv -n "$staging/installer.dmg" "$image"
test ! -e "$staging/installer.dmg"
printf '%s\n' "$image"

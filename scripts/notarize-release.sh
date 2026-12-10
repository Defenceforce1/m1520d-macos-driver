#!/bin/sh
set -eu

if [ "$#" -ne 4 ]; then
    echo "Usage: $0 RELEASE_DIRECTORY OUTPUT.dmg 'Developer ID Application: Name (TEAMID)' KEYCHAIN_PROFILE" >&2
    exit 2
fi

release=$(CDPATH= cd -P -- "$1" && pwd -P)
destination_dir=$(CDPATH= cd -P -- "$(dirname -- "$2")" && pwd -P)
destination="$destination_dir/$(basename -- "$2")"
identity=$3
profile=$4

case "$destination" in *.dmg) ;; *) echo 'The output must end with .dmg.' >&2; exit 2 ;; esac
case "$destination_dir/" in
    "$release/"*) echo 'Choose an output path outside the release directory.' >&2; exit 2 ;;
esac
case "$identity" in
    'Developer ID Application: '*) ;;
    *) echo 'Specify the full Developer ID Application certificate name.' >&2; exit 2 ;;
esac
if [ -e "$destination" ] || [ -L "$destination" ]; then
    echo 'The output already exists.' >&2
    exit 1
fi
if ! /usr/bin/security find-identity -v -p codesigning | /usr/bin/grep -Fq "\"$identity\""; then
    echo 'The specified Developer ID Application identity is unavailable in the keychain.' >&2
    exit 1
fi

app="$release/M1520D-Settings.app"
for name in m1520d-printer m1520d-capture m1520d-scan-service m1520d-device-info; do
    test -x "$release/build/$name"
done
test -x "$app/Contents/Helpers/m1520d-capture"
test -x "$app/Contents/Helpers/m1520d-device-info"
test -x "$app/Contents/MacOS/M1520DSettings"

staging=$(/usr/bin/mktemp -d "$destination_dir/.m1520d-notarize.XXXXXXXX")
trap 'rm -rf "$staging"' EXIT
trap 'exit 1' HUP INT TERM
/usr/bin/ditto "$release" "$staging/release"
signed="$staging/release"
app="$signed/M1520D-Settings.app"
for name in m1520d-printer m1520d-capture m1520d-scan-service m1520d-device-info; do
    /usr/bin/codesign --force --options runtime --timestamp --sign "$identity" "$signed/build/$name"
    /usr/bin/codesign --verify --strict "$signed/build/$name"
done
for name in m1520d-capture m1520d-device-info; do
    /usr/bin/codesign --force --options runtime --timestamp --sign "$identity" "$app/Contents/Helpers/$name"
done
/usr/bin/codesign --force --options runtime --timestamp --sign "$identity" "$app"
/usr/bin/codesign --verify --deep --strict "$app"

image="$staging/M1520D.dmg"
/usr/bin/hdiutil create -quiet -volname 'M1520D macOS Driver' -srcfolder "$signed" -format UDZO "$image"
/usr/bin/codesign --timestamp --sign "$identity" "$image"
if ! /usr/bin/xcrun notarytool submit "$image" --keychain-profile "$profile" --wait --output-format json > "$staging/notary.json"; then
    cat "$staging/notary.json" >&2
    exit 1
fi
cat "$staging/notary.json"
test "$(/usr/bin/plutil -extract status raw "$staging/notary.json")" = Accepted
/usr/bin/xcrun stapler staple "$image"
/usr/bin/xcrun stapler validate "$image"
/usr/bin/codesign --verify --strict "$image"
/bin/mv -n "$image" "$destination"
test ! -e "$image"
printf '%s\n' "$destination"

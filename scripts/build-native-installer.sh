#!/bin/sh
set -eu
export COPYFILE_DISABLE=1

profile=native
local_device_icon=false
application_identity=
installer_identity=
notary_profile=
while [ "$#" -gt 1 ]; do
    case "$1" in
        --notarize)
            [ "$#" -ge 5 ] || exit 2
            application_identity=$2
            installer_identity=$3
            notary_profile=$4
            case "$application_identity" in "Developer ID Application: "*) ;; *) exit 2 ;; esac
            case "$installer_identity" in "Developer ID Installer: "*) ;; *) exit 2 ;; esac
            [ -n "$notary_profile" ] || exit 2
            shift 3 ;;
        --test) profile=test ;;
        --local-device-icon) local_device_icon=true ;;
        *) break ;;
    esac
    shift
done
[ "$#" = 1 ] || { echo "Usage: $0 [--test] [--local-device-icon] [--notarize APP_ID INSTALLER_ID KEYCHAIN_PROFILE] OUTPUT.pkg" >&2; exit 2; }
source_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
output_dir=$(CDPATH= cd -- "$(dirname -- "$1")" && pwd -P)
output="$output_dir/$(basename -- "$1")"
case "$output" in *.pkg) ;; *) echo 'The output must end in .pkg.' >&2; exit 2 ;; esac
[ ! -e "$output" ] && [ ! -L "$output" ]

staging=$(mktemp -d)
trap 'rm -rf "$staging"' EXIT
trap 'exit 1' HUP INT TERM
root="$staging/root"
scripts="$staging/scripts"
bundle_id=io.github.m1520d.settings
app='/Applications/M1520D.app'
if [ "$profile" = test ]; then
    bundle_id=io.github.m1520d.settings.install-test
    app='/Applications/M1520D-Install-Test.app'
fi
mkdir -p "$root/Applications" "$root/Library/Image Capture/Devices" "$root/Library/Printers" "$scripts"
# Track the generated queue icon in the package receipt without distributing OEM artwork.
: > "$root/Library/Printers/$bundle_id.icns"
/usr/bin/ditto "$source_dir/build/native/M1520D.app" "$root$app"
info="$root$app/Contents/Info.plist"
/usr/bin/plutil -replace CFBundleIdentifier -string "$bundle_id" "$info"
if [ "$profile" = test ]; then
    rm -f "$root$app/Contents/Resources/zh-Hans.lproj/InfoPlist.strings"
    /usr/bin/plutil -replace CFBundleName -string "$(basename "$app" .app)" "$info"
    /usr/bin/plutil -replace CFBundleDisplayName -string 'M1520D 打印设置（测试）' "$info"
    module="$root$app/Contents/PlugIns/M1520D-Scanner.app"
    /usr/bin/plutil -replace CFBundleIdentifier -string "$bundle_id.ica" "$module/Contents/Info.plist"
    /usr/bin/codesign --force --sign - "$module"
fi
device_icon='/Library/Printers/Lenovo/Icons/Lenovo CMFP.icns'
icon_resource="$root$app/Contents/Resources/M1520D.icns"
if $local_device_icon; then
    install -m 644 "$device_icon" "$icon_resource"
else
    # Finder resolves the optional locally installed OEM artwork.
    ln -s "$device_icon" "$icon_resource"
fi
/usr/bin/plutil -insert CFBundleIconFile -string M1520D.icns "$info"
if [ -n "$notary_profile" ]; then
    module="$root$app/Contents/PlugIns/M1520D-Scanner.app"
    for executable in "$root$app"/Contents/Helpers/* "$module/Contents/MacOS/m1520d-capture"; do
        /usr/bin/codesign --force --options runtime --timestamp --sign "$application_identity" "$executable"
    done
    /usr/bin/codesign --force --options runtime --timestamp --sign "$application_identity" "$module"
    /usr/bin/codesign --force --options runtime --timestamp --sign "$application_identity" "$root$app"
else
    /usr/bin/codesign --force --sign - "$root$app"
fi
/usr/bin/codesign --verify --deep --strict "$root$app"
ln -s "$app/Contents/PlugIns/M1520D-Scanner.app" "$root/Library/Image Capture/Devices/$bundle_id.ica.app"

install -m 755 "$source_dir/scripts/native-package-install.sh" "$scripts/register"
for hook in preinstall postinstall; do
    cat > "$scripts/$hook" <<EOF
#!/bin/sh
exec /bin/sh "\$(dirname "\$0")/register" "$hook" "$profile" "\$3"
EOF
    chmod 755 "$scripts/$hook"
done
/usr/bin/pkgbuild --analyze --root "$root" "$staging/components.plist"
/usr/bin/plutil -replace 0.BundleIsRelocatable -bool NO "$staging/components.plist"
version=$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$info")
if [ "$profile" = test ]; then
    version="$version.$(/usr/bin/plutil -extract CFBundleVersion raw "$info")"
fi
/usr/bin/pkgbuild --root "$root" --component-plist "$staging/components.plist" --scripts "$scripts" \
    --install-location / --identifier "$bundle_id" --version "$version" "$staging/installer.pkg"
if [ -n "$notary_profile" ]; then
    productsign --sign "$installer_identity" --timestamp "$staging/installer.pkg" "$staging/signed.pkg"
    mv "$staging/signed.pkg" "$staging/installer.pkg"
    pkgutil --check-signature "$staging/installer.pkg"
    xcrun notarytool submit "$staging/installer.pkg" --keychain-profile "$notary_profile" --wait --output-format json > "$staging/result.json"
    cat "$staging/result.json"
    [ "$(plutil -extract status raw "$staging/result.json")" = Accepted ]
    xcrun stapler staple "$staging/installer.pkg"
    xcrun stapler validate "$staging/installer.pkg"
    spctl --assess --type install "$staging/installer.pkg"
fi
mv -n "$staging/installer.pkg" "$output"
[ ! -e "$staging/installer.pkg" ]
printf '%s\n' "$output"

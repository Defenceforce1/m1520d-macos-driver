#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
UID_NUMBER=$(id -u)
LABEL=io.github.m1520d.printer
QUEUE=Lenovo_M1520D_Native
PORT=18631
URI="ipp://127.0.0.1:$PORT/ipp/print"
DATA="$HOME/Library/Application Support/Lenovo M1520D Native"
if [ -f "$ROOT/Info.plist" ] && [ "$(plutil -extract CFBundleIdentifier raw "$ROOT/Info.plist")" = io.github.m1520d.settings.install-test ]; then
    QUEUE=Lenovo_M1520D_Install_Test
    DATA="$HOME/Library/Application Support/Lenovo M1520D Install Test"
fi
SPOOL="$DATA/spool"
TONE="$SPOOL/tone.conf"
PAGES="$SPOOL/pages.conf"
TONER_SAVE="$SPOOL/toner.conf"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
SERVICE="gui/$UID_NUMBER/$LABEL"
SCAN_LABEL=io.github.m1520d.scanner
SCAN_SERVICE="gui/$UID_NUMBER/$SCAN_LABEL"
SCAN_PLIST="$HOME/Library/LaunchAgents/$SCAN_LABEL.plist"
SCAN_DATA="$DATA/scanner"
SCAN_UUID=942ea7fe-284b-4c12-ad32-655e5a8924d1
SCAN_APP="/System/Library/Image Capture/Devices/AirScanScanner.app"
PDF_WORKFLOW="$HOME/Library/PDF Services/M1520D 本次打印.app"
SESSION_MODE="$DATA/session-mode"
PRINT_UUID="$DATA/printer-uuid"
SCAN_PORT=18632
AIRPRINT_PORT=18634
USB_AIRPRINT_LABEL=io.github.m1520d.cups.airprint
USB_AIRPRINT_SERVICE="system/$USB_AIRPRINT_LABEL"
USB_AIRPRINT_PLIST="/Library/LaunchDaemons/$USB_AIRPRINT_LABEL.plist"
LENOVO_DEVICE_ICON='/Library/Printers/Lenovo/Icons/Lenovo CMFP.icns'

stop_login_services() {
    for service in "$SERVICE" "$SCAN_SERVICE"; do
        if launchctl print "$service" >/dev/null 2>&1; then
            launchctl bootout "$service" || return 1
        fi
    done
    rm -f "$PLIST" "$SCAN_PLIST"
}

snapshot_login_service() (
    label=$1 path=$2 staging=$3
    if [ -f "$path" ]; then cp -p "$path" "$staging/$label.plist"; fi
    if launchctl print "gui/$UID_NUMBER/$label" >/dev/null 2>&1; then
        [ -f "$staging/$label.plist" ] || exit 1
        touch "$staging/$label.active"
    fi
)

restore_login_service() (
    label=$1 path=$2 staging=$3
    service="gui/$UID_NUMBER/$label"
    previous="$staging/$label.plist"
    if launchctl print "$service" >/dev/null 2>&1; then
        if [ -f "$staging/$label.active" ] && cmp -s "$previous" "$path"; then exit 0; fi
        launchctl bootout "$service" || exit 1
    fi
    if [ -f "$previous" ]; then
        cp -p "$previous" "$path"
        if [ -f "$staging/$label.active" ]; then launchctl bootstrap "gui/$UID_NUMBER" "$path"; fi
    else
        rm -f "$path"
    fi
)

write_socket() {
    plutil -insert "$2" -dictionary "$1"
    plutil -insert "$2.SockNodeName" -string "$3" "$1"
    plutil -insert "$2.SockServiceName" -string "$4" "$1"
    plutil -insert "$2.SockFamily" -string IPv4 "$1"
    plutil -insert "$2.SockType" -string stream "$1"
    plutil -insert "$2.SockProtocol" -string TCP "$1"
}

bonjour_txt() {
    for entry; do
        printf "\\$(printf '%03o' "${#entry}")"
        printf '%s' "$entry"
    done | /usr/bin/base64 | tr -d '\n'
}

write_bonjour_event() (
    plist=$1
    kind=$2
    case "$kind" in
        scan)
            name='Lenovo M1520D Native Scanner'
            type='_uscan._tcp.'
            endpoint_port=$SCAN_PORT
            interface=4294967295
            host='<key>Host</key><string>localhost.</string>'
            txt=$(bonjour_txt 'txtvers=1' 'vers=2.63' 'rs=eSCL' "ty=$name" "UUID=$SCAN_UUID" \
                'pdl=image/jpeg,image/png' 'cs=color,grayscale,binary' 'is=platen' 'duplex=F')
            ;;
        airprint)
            name='Lenovo M1520D (AirPrint)'
            type='_ipp._tcp,_universal,_print'
            endpoint_port=$AIRPRINT_PORT
            interface=0
            host=
            uuid=$(cat "$PRINT_UUID")
            txt=$(bonjour_txt 'txtvers=1' 'qtotal=1' 'rp=ipp/print' 'ty=Lenovo M1520D' \
                'product=(Lenovo M1520D)' "UUID=$uuid" 'pdl=image/urf,image/pwg-raster' \
                'URF=V1.5,W8,PQ3-4-5,DM1,FN3,IS0-1,MT1,OB10,RS600-1200' \
                'Color=F' 'Duplex=T' 'Fax=F' 'Scan=F' 'kind=document')
            ;;
        cups-airprint)
            name='Lenovo M1520D (AirPrint)'
            type='_ipp._tcp,_universal,_print'
            endpoint_port=631
            interface=0
            host=
            uuid=$3
            txt=$(bonjour_txt 'txtvers=1' 'qtotal=1' "rp=printers/$QUEUE" 'ty=Lenovo M1520D' \
                'product=(Lenovo M1520D)' "UUID=$uuid" 'pdl=application/pdf,image/urf,image/pwg-raster' \
                'URF=V1.5,W8,PQ3-4-5,DM1,FN3,IS0-1,MT1,OB10,RS600-1200' \
                'Color=F' 'Duplex=T' 'Copies=T' 'Scan=F' 'kind=document')
            ;;
    esac
    plutil -insert LaunchEvents -xml "<dict><key>com.apple.bonjour.registration</key><dict>
<key>m1520d-$kind</key><dict>
<key>Name</key><string>$name</string>
<key>RegistrationType</key><string>$type</string>
<key>Domain</key><string>local.</string>
$host
<key>Port</key><integer>$endpoint_port</integer>
<key>InterfaceIndex</key><integer>$interface</integer>
<key>TXTRecord</key><data>$txt</data>
</dict></dict></dict>" "$plist"
)

usb_queue_sharing() {
    /usr/bin/lpoptions -p "$QUEUE" | tr ' ' '\n' | sed -n 's/^printer-is-shared=//p'
}

set_usb_airprint() (
    uses_usb_queue
    bundle=$(dirname "$ROOT")
    [ "$bundle" = /Applications/M1520D.app ]
    if [ "$UID_NUMBER" -ne 0 ]; then
        /usr/bin/osascript - "$0" "$1" <<'APPLESCRIPT'
on run argv
    do shell script ("/bin/sh " & quoted form of (item 1 of argv) & " session-mode " & quoted form of (item 2 of argv)) with administrator privileges
end run
APPLESCRIPT
        exit $?
    fi
    PATH=/usr/bin:/bin:/usr/sbin:/sbin
    export PATH LC_ALL=C
    unset CUPS_SERVER IPP_PORT
    exec 9<"$0"
    /usr/bin/lockf -t 5 9
    uses_usb_queue
    grep -Fq ' /Applications/M1520D.app/Contents/Helpers/m1520d-cups-filter"' "/etc/cups/ppd/$QUEUE.ppd"
    # A disabled system job can survive removal of both its plist and the App.
    # Keep its cleanup configuration on disk without overriding the system setting.
    overrides=$(launchctl print-disabled system)
    want_loaded=$(printf '%s\n' "$overrides" | awk -v label="$USB_AIRPRINT_LABEL" '
        $1 == "\"" label "\"" && $2 == "=>" && ($3 == "disabled" || $3 == "true") { disabled=1 }
        END { print disabled ? "false" : "true" }')
    if [ "$1" = airprint ] && ! $want_loaded; then
        echo 'macOS 已停用 M1520D 的 AirPrint 后台项目。本机 USB 打印和扫描仍可使用；如需共享，请先在系统设置中允许该后台项目。' >&2
        exit 3
    fi
    case "$1" in
        serve) shared=false ;;
        airprint)
            shared=true
            if ! /usr/sbin/cupsctl | grep -Fxq '_share_printers=1'; then
                echo '请先在「系统设置 → 通用 → 共享」开启打印机共享。' >&2
                exit 1
            fi
            queue_url="ipp://127.0.0.1:631/printers/$QUEUE"
            uuid=$(/usr/bin/ipptool -tv -T 3 "$queue_url" /usr/share/cups/ipptool/get-printer-attributes.test |
                sed -n 's/^.*printer-uuid (uri) = urn:uuid:\([0-9A-Fa-f-]*\)$/\1/p')
            [ "${#uuid}" -eq 36 ]
            ;;
        *) exit 2 ;;
    esac
    previous_shared=$(usb_queue_sharing)
    case "$previous_shared" in true|false) ;; *) exit 1 ;; esac
    loaded=false
    if launchctl print "$USB_AIRPRINT_SERVICE" >/dev/null 2>&1; then loaded=true; fi
    [ ! -L "$USB_AIRPRINT_PLIST" ]
    if [ -e "$USB_AIRPRINT_PLIST" ]; then
        [ -f "$USB_AIRPRINT_PLIST" ]
        [ "$(plutil -extract Label raw "$USB_AIRPRINT_PLIST")" = "$USB_AIRPRINT_LABEL" ]
        [ "$(plutil -extract ProgramArguments.3 raw "$USB_AIRPRINT_PLIST")" = m1520d-airprint ]
    elif $loaded; then
        echo '找不到现有注册的配置，已保留原设置。' >&2
        exit 1
    fi

    work=$(mktemp -d "/var/run/$USB_AIRPRINT_LABEL.XXXXXX")
    staging="$work/next.plist"
    replaced=false
    tried_share=false
    finish_registration() {
        status=$?
        trap - EXIT HUP INT TERM
        if [ "$status" -ne 0 ]; then
            if $tried_share; then
                /usr/sbin/lpadmin -p "$QUEUE" -o "printer-is-shared=$previous_shared" || echo '恢复队列共享状态失败。' >&2
            fi
            if $replaced; then
                if launchctl print "$USB_AIRPRINT_SERVICE" >/dev/null 2>&1; then
                    launchctl bootout "$USB_AIRPRINT_SERVICE" || echo '撤回新注册失败。' >&2
                fi
                if [ -e "$work/previous.plist" ]; then
                    mv -f "$work/previous.plist" "$USB_AIRPRINT_PLIST"
                    if $loaded; then launchctl bootstrap system "$USB_AIRPRINT_PLIST"; fi
                else
                    rm -f "$USB_AIRPRINT_PLIST"
                fi
            fi
        fi
        rm -rf "$work"
        exit "$status"
    }
    trap finish_registration EXIT
    trap 'exit 1' HUP INT TERM
    plutil -create xml1 "$staging"
    plutil -insert Label -string "$USB_AIRPRINT_LABEL" "$staging"
    plutil -insert ProgramArguments -array "$staging"
    # This must still work after the app and its helpers have been removed.
    clean_pdf='set -eu
[ ! -e "$1" ] && [ ! -L "$1" ] || exit 0
link="$HOME/Library/PDF Services/M1520D 本次打印.app"
if [ -L "$link" ] && [ "$(/usr/bin/readlink "$link")" = "$1" ]; then
    /bin/rm "$link"
fi'
    clean='set -eu
export LC_ALL=C
unset CUPS_SERVER IPP_PORT
marker=/var/run/io.github.m1520d.settings.installing
app=/Applications/M1520D.app
check_absent() {
    if [ -e "$app" ] || [ -L "$app" ]; then exit 0; fi
    if [ -e "$marker" ] && [ -n "$(/usr/bin/find "$marker" -mmin -10 -print)" ]; then exit 0; fi
}
# Leave the on-disk plist for the next system boot. Unloading this job stops
# PathState from restarting it while the app is absent and documents are held.
defer_cleanup() {
    check_absent
    /bin/launchctl bootout "$1"
    exit 0
}
check_absent
ppd="/etc/cups/ppd/$1.ppd"
if [ -f "$ppd" ] && /usr/bin/grep -Fq " $app/Contents/Helpers/m1520d-cups-filter\"" "$ppd"; then
    if ! route=$(/usr/bin/lpstat -v "$1" 2>/dev/null); then
        # An orphaned PPD may outlive a removed queue. Defer if CUPS is down.
        /usr/bin/lpstat -v >/dev/null 2>&1 || defer_cleanup "$3"
        route=
    fi
    case "$route" in
        *://*usb://*) ;; # A different URI containing the USB route.
        *[[:space:]:]"usb://Lenovo/M1520D?"*|*"：usb://Lenovo/M1520D?"*)
            jobs=$(/usr/bin/lpstat -W not-completed -o "$1") || defer_cleanup "$3"
            [ -z "$jobs" ] || defer_cleanup "$3"
            check_absent
            /usr/sbin/lpadmin -x "$1"
            ;;
    esac
fi
check_absent
link="/Library/Image Capture/Devices/io.github.m1520d.settings.ica.app"
if [ -L "$link" ] && [ "$(/usr/bin/readlink "$link")" = "$app/Contents/PlugIns/M1520D-Scanner.app" ]; then
    /bin/rm "$link"
fi
/bin/rm -f "/Library/Printers/io.github.m1520d.settings.icns"
# A PDF Services link belongs to its user. Drop privileges before touching
# a home directory, including homes outside /Users.
if accounts=$(/usr/bin/dscl . -list /Users UniqueID); then
    printf "%s\n" "$accounts" | while read -r account uid; do
        case "$account" in ""|_*) continue ;; esac
        case "$uid" in ""|*[!0-9]*) continue ;; esac
        [ "$uid" -ge 500 ] && [ "$uid" -lt 2147483647 ] || continue
        /usr/bin/sudo -n -H -u "#$uid" -- /bin/sh -c "$4" m1520d-pdf-cleanup "$app" ||
            echo "Could not clean the M1520D PDF Services link for uid $uid." >&2
    done
else
    echo "Could not enumerate users for M1520D PDF Services cleanup." >&2
fi
check_absent
/bin/rm -f "$2"
/bin/launchctl bootout "$3"'
    index=0
    for argument in /bin/sh -c "$clean" m1520d-airprint "$QUEUE" "$USB_AIRPRINT_PLIST" "$USB_AIRPRINT_SERVICE" "$clean_pdf"; do
        plutil -insert "ProgramArguments.$index" -string "$argument" "$staging"
        index=$((index + 1))
    done
    plutil -insert KeepAlive -xml '<dict><key>PathState</key><dict><key>/Applications/M1520D.app</key><false/></dict></dict>' "$staging"
    plutil -insert ThrottleInterval -integer 30 "$staging"
    if $shared; then write_bonjour_event "$staging" cups-airprint "$uuid"; fi
    plutil -lint "$staging" >/dev/null
    chmod 644 "$staging"
    chown root:wheel "$staging"
    if [ "$loaded" != "$want_loaded" ] || ! cmp -s "$staging" "$USB_AIRPRINT_PLIST"; then
        if [ -f "$USB_AIRPRINT_PLIST" ]; then cp -p "$USB_AIRPRINT_PLIST" "$work/previous.plist"; fi
        if $loaded; then launchctl bootout "$USB_AIRPRINT_SERVICE"; fi
        replaced=true
        mv -f "$staging" "$USB_AIRPRINT_PLIST"
        if $want_loaded; then
            launchctl bootstrap system "$USB_AIRPRINT_PLIST"
            launchctl print "$USB_AIRPRINT_SERVICE" >/dev/null
        fi
    fi
    if [ "$shared" != "$previous_shared" ]; then
        tried_share=true
        /usr/sbin/lpadmin -p "$QUEUE" -o "printer-is-shared=$shared"
        [ "$(usb_queue_sharing)" = "$shared" ] || {
            echo '打印队列的实际共享状态与请求不符，正在恢复原设置。' >&2
            exit 1
        }
    fi
)

install_activated_service() (
    destination=$1
    label=$2
    endpoint_port=$3
    mode=$4
    shift 4
    bundle=$(dirname "$(dirname "$(dirname "$1")")")
    mkdir -p "$(dirname "$destination")"
    if launchctl print "gui/$UID_NUMBER/$label" >/dev/null 2>&1; then
        echo "Service $label is already registered." >&2
        exit 1
    fi
    work=$(mktemp -d "$destination.XXXXXX")
    staging="$work/new.plist"
    installed=false
    rollback() {
        if $installed; then
            launchctl bootout "gui/$UID_NUMBER/$label" 2>/dev/null || true
            if [ -f "$work/previous.plist" ]; then
                mv -f "$work/previous.plist" "$destination"
            else
                rm -f "$destination"
            fi
        fi
        rm -rf "$work"
    }
    trap rollback EXIT
    trap 'exit 1' HUP INT TERM
    if [ -f "$destination" ]; then cp -p "$destination" "$work/previous.plist"; fi
    plutil -create xml1 "$staging"
    plutil -insert Label -string "$label" "$staging"
    plutil -insert ProgramArguments -array "$staging"
    activation='
plist=$1
label=$2
bundle=$3
workflow=$4
shift 4
if [ -x "$1" ]; then exec "$@"; fi
rm -f "$plist"
if [ -L "$workflow" ] && [ "$(readlink "$workflow")" = "$bundle" ]; then
    rm -f "$workflow"
fi
/bin/launchctl bootout "gui/$(id -u)/$label"
'
    index=0
    if [ "$mode" = serve ] && [ "${2:-}" = activate ]; then
        program=$1
        shift 2
        set -- "$program" activate-local "$@"
    fi
    for argument in /bin/sh -c "$activation" m1520d-activate "$destination" "$label" "$bundle" "$PDF_WORKFLOW" "$@"; do
        plutil -insert "ProgramArguments.$index" -string "$argument" "$staging"
        index=$((index + 1))
    done
    # Wake the cleanup command if Finder removes the app, without running a driver while idle.
    bundle_xml=$(printf '%s' "$bundle" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g')
    plutil -insert KeepAlive -xml "<dict><key>PathState</key><dict><key>$bundle_xml</key><false/></dict></dict>" "$staging"
    plutil -insert Sockets -dictionary "$staging"
    write_socket "$staging" Sockets.Listener 127.0.0.1 "$endpoint_port"
    case "$mode" in
        airprint)
            write_socket "$staging" Sockets.AirPrint 0.0.0.0 "$AIRPRINT_PORT"
            write_bonjour_event "$staging" airprint
            ;;
        scan)
            write_bonjour_event "$staging" scan
            ;;
    esac
    mv -f "$staging" "$destination"
    installed=true
    if ! launchctl bootstrap "gui/$UID_NUMBER" "$destination"; then exit 1; fi
    installed=false
)

set_airprint_mode() (
    mode=$1
    current_mode=$(cat "$SESSION_MODE")
    [ "$mode" != "$current_mode" ] || exit 0
    executable="$ROOT/Helpers/m1520d-printer"
    test -x "$executable"
    [ "$(/usr/bin/lpstat -W not-completed -o "$QUEUE")" = "" ] || {
        echo '请等当前打印完成后，再改变 AirPrint 设置。' >&2
        exit 1
    }
    backup=$(mktemp)
    cp "$PLIST" "$backup"
    restore() {
        if [ -f "$backup" ]; then
            launchctl bootout "$SERVICE" 2>/dev/null || true
            mv -f "$backup" "$PLIST"
            launchctl bootstrap "gui/$UID_NUMBER" "$PLIST" || true
        fi
    }
    trap restore EXIT
    trap 'exit 1' HUP INT TERM
    launchctl bootout "$SERVICE"
    install_activated_service "$PLIST" "$LABEL" "$PORT" "$mode" \
        "$executable" activate "$SPOOL" "$PORT"
    (save_print_settings "$SESSION_MODE" "$mode")
    rm -f "$backup"
)

install_visible_app() (
    source_app="$ROOT/M1520D-Settings.app"
    if [ ! -d "$source_app" ]; then source_app="$ROOT/build/M1520D-Settings.app"; fi
    test -d "$source_app"
    app_dir=/Applications
    if [ ! -w "$app_dir" ]; then app_dir="$HOME/Applications"; fi
    mkdir -p "$app_dir"
    target_app="$app_dir/M1520D.app"
    if [ -e "$target_app" ] || [ -L "$target_app" ]; then
        if [ -L "$target_app" ] ||
            [ "$(plutil -extract CFBundleIdentifier raw "$target_app/Contents/Info.plist" 2>/dev/null)" != io.github.m1520d.settings ]; then
            echo "An unrelated application already uses $target_app." >&2
            exit 1
        fi
    fi
    stage=$(mktemp -d "$app_dir/.m1520d.XXXXXX")
    trap 'rm -rf "$stage"' EXIT
    trap 'exit 1' HUP INT TERM
    /usr/bin/ditto "$source_app" "$stage/next.app"
    app_info="$stage/next.app/Contents/Info.plist"
    plutil -replace CFBundleDisplayName -string M1520D "$app_info"
    plutil -replace CFBundleName -string M1520D "$app_info"
    if [ -r "$LENOVO_DEVICE_ICON" ]; then
        install -m 644 "$LENOVO_DEVICE_ICON" "$stage/next.app/Contents/Resources/M1520D.icns"
        plutil -insert CFBundleIconFile -string M1520D.icns "$app_info"
    fi
    /usr/bin/codesign --force --sign - "$stage/next.app"
    /usr/bin/codesign --verify --deep --strict "$stage/next.app"
    if [ -d "$target_app" ]; then mv "$target_app" "$stage/previous.app"; fi
    if ! mv "$stage/next.app" "$target_app"; then
        if [ -d "$stage/previous.app" ]; then mv "$stage/previous.app" "$target_app"; fi
        exit 1
    fi
    printf '%s\n' "$target_app"
)

owns_pdf_app_link() {
    [ -L "$PDF_WORKFLOW" ] || return 1
    case "$(readlink "$PDF_WORKFLOW")" in
        /Applications/M1520D.app|"$HOME/Applications/M1520D.app") return 0 ;;
        *) return 1 ;;
    esac
}

install_pdf_app_link() (
    if { [ -e "$PDF_WORKFLOW" ] || [ -L "$PDF_WORKFLOW" ]; } &&
        ! owns_pdf_app_link && ! owns_pdf_workflow; then
        echo "An unrelated PDF workflow already uses $PDF_WORKFLOW." >&2
        exit 1
    fi
    mkdir -p "$(dirname "$PDF_WORKFLOW")"
    stage=$(mktemp -d "$(dirname "$PDF_WORKFLOW")/.m1520d.XXXXXX")
    trap 'rm -rf "$stage"' EXIT
    ln -s "$1" "$stage/M1520D.app"
    if [ -e "$PDF_WORKFLOW" ] || [ -L "$PDF_WORKFLOW" ]; then
        mv "$PDF_WORKFLOW" "$stage/previous"
    fi
    if ! mv "$stage/M1520D.app" "$PDF_WORKFLOW"; then
        if [ -e "$stage/previous" ] || [ -L "$stage/previous" ]; then
            mv "$stage/previous" "$PDF_WORKFLOW"
        fi
        exit 1
    fi
)

owns_pdf_workflow() {
    [ ! -L "$PDF_WORKFLOW" ] &&
        [ "$(plutil -extract CFBundleIdentifier raw "$PDF_WORKFLOW/Contents/Info.plist" 2>/dev/null)" = io.github.m1520d.settings ]
}

install_pdf_workflow() (
    app="$ROOT/M1520D-Settings.app"
    if [ ! -d "$app" ]; then app="$ROOT/build/M1520D-Settings.app"; fi
    if [ ! -d "$app" ]; then
        echo 'Missing M1520D-Settings.app. Run make settings or use the compiled release.' >&2
        exit 1
    fi
    if { [ -e "$PDF_WORKFLOW" ] || [ -L "$PDF_WORKFLOW" ]; } && ! owns_pdf_workflow; then
        echo "An unrelated PDF workflow already uses $PDF_WORKFLOW." >&2
        exit 1
    fi
    mkdir -p "$HOME/Library/PDF Services"
    staging=$(mktemp -d "$HOME/Library/PDF Services/.m1520d.XXXXXX")
    trap 'rm -rf "$staging"' EXIT
    trap 'exit 1' HUP INT TERM
    /usr/bin/ditto "$app" "$staging/next.app"
    if owns_pdf_workflow; then mv "$PDF_WORKFLOW" "$staging/previous.app"; fi
    if ! mv "$staging/next.app" "$PDF_WORKFLOW"; then
        if [ -d "$staging/previous.app" ]; then mv "$staging/previous.app" "$PDF_WORKFLOW"; fi
        exit 1
    fi
)

scanner_ready() {
    /usr/bin/curl --noproxy '*' -fsS --max-time 1 \
        http://127.0.0.1:18632/eSCL/ScannerCapabilities 2>/dev/null |
        grep -Fq "<scan:UUID>$SCAN_UUID</scan:UUID>"
}

install_scanner() (
    if [ "$(uname -m)" != arm64 ] || [ "$UID_NUMBER" -eq 0 ]; then
        echo 'Run this from a regular Apple silicon macOS login, without sudo.' >&2
        exit 1
    fi
    if [ ! -x "$ROOT/build/m1520d-scan-service" ] || [ ! -x "$ROOT/build/m1520d-capture" ]; then
        echo 'Missing scanner tools. Run make scan or use the compiled release.' >&2
        exit 1
    fi
    if ! launchctl print "$SCAN_SERVICE" >/dev/null 2>&1 && scanner_ready; then
        echo 'Stop the foreground Scan.command session before installing the login service.' >&2
        exit 1
    fi

    umask 077
    mkdir -p "$SCAN_DATA" "$HOME/Library/LaunchAgents"
    staging=$(mktemp -d "$SCAN_DATA/.install.XXXXXX")
    trap 'rm -rf "$staging"' EXIT
    trap 'exit 1' HUP INT TERM
    for tool in m1520d-scan-service m1520d-capture; do
        install -m 755 "$ROOT/build/$tool" "$staging/$tool"
    done
    snapshot_login_service "$SCAN_LABEL" "$SCAN_PLIST" "$staging"
    for tool in m1520d-scan-service m1520d-capture; do
        if [ -f "$SCAN_DATA/$tool" ]; then cp -p "$SCAN_DATA/$tool" "$staging/$tool.previous"; fi
    done
    new_plist="$staging/new.plist"
    plutil -create xml1 "$new_plist"
    plutil -insert Label -string "$SCAN_LABEL" "$new_plist"
    plutil -insert ProgramArguments -array "$new_plist"
    plutil -insert ProgramArguments.0 -string "$SCAN_DATA/m1520d-scan-service" "$new_plist"
    plutil -insert RunAtLoad -bool YES "$new_plist"
    plutil -insert KeepAlive -bool YES "$new_plist"
    if launchctl print "$SCAN_SERVICE" >/dev/null 2>&1; then
        launchctl bootout "$SCAN_SERVICE"
    fi
    rollback_scanner() {
        if launchctl print "$SCAN_SERVICE" >/dev/null 2>&1; then
            launchctl bootout "$SCAN_SERVICE" || true
        fi
        for tool in m1520d-scan-service m1520d-capture; do
            if [ -f "$staging/$tool.previous" ]; then
                mv -f "$staging/$tool.previous" "$SCAN_DATA/$tool"
            else
                rm -f "$SCAN_DATA/$tool"
            fi
        done
        restore_login_service "$SCAN_LABEL" "$SCAN_PLIST" "$staging" || true
        rm -rf "$staging"
    }
    trap rollback_scanner EXIT
    for tool in m1520d-scan-service m1520d-capture; do
        mv -f "$staging/$tool" "$SCAN_DATA/$tool"
    done
    mv -f "$new_plist" "$SCAN_PLIST"
    if ! launchctl bootstrap "gui/$UID_NUMBER" "$SCAN_PLIST"; then
        launchctl bootout "$SCAN_SERVICE" 2>/dev/null || true
        rm -f "$SCAN_PLIST"
        echo 'macOS could not register the scanner login service.' >&2
        exit 1
    fi
    for attempt in 1 2 3 4 5; do
        if launchctl print "$SCAN_SERVICE" >/dev/null 2>&1 && scanner_ready; then
            if ! configure_queue_metadata attach; then
                echo 'Warning: could not add the scan button to this queue. Use Image Capture.' >&2
            fi
            echo 'Scanner login service is running. Open it from Printers & Scanners or Image Capture.'
            trap 'rm -rf "$staging"' EXIT
            exit 0
        fi
        sleep 1
    done
    launchctl bootout "$SCAN_SERVICE" 2>/dev/null || true
    rm -f "$SCAN_PLIST"
    echo "The scanner service did not start. In Console, look for io.github.m1520d.scanner." >&2
    exit 1
)

uninstall_scanner() {
    if launchctl print "$SCAN_SERVICE" >/dev/null 2>&1; then
        launchctl bootout "$SCAN_SERVICE"
    fi
    rm -f "$SCAN_PLIST" "$SCAN_DATA/m1520d-capture" "$SCAN_DATA/m1520d-scan-service"
}

queue_exists() {
    /usr/bin/lpstat -v "$QUEUE" >/dev/null 2>&1
}

owns_queue() {
    route=$(/usr/bin/lpstat -v "$QUEUE" 2>/dev/null) || return 1
    case "$route" in
        *"$URI") return 0 ;;
        *) return 1 ;;
    esac
}

uses_usb_queue() {
    route=$(/usr/bin/lpstat -v "$QUEUE" 2>/dev/null) || return 1
    case "$route" in
        *://*usb://*) return 1 ;;
        *[[:space:]:]'usb://Lenovo/M1520D?'*|*'：usb://Lenovo/M1520D?'*) return 0 ;;
        *) return 1 ;;
    esac
}

update_usb_queue_defaults() {
    if uses_usb_queue; then /usr/sbin/lpadmin -p "$QUEUE" "$@"; fi
}

configure_queue_metadata() (
    owns_queue || exit 0
    ppd="/etc/cups/ppd/$QUEUE.ppd"
    uuid=$(printf '%s' "$SCAN_UUID" | tr '[:lower:]' '[:upper:]')
    case "$1" in
        icon)
            if [ ! -r "$LENOVO_DEVICE_ICON" ] || [ ! -r "$ppd" ]; then
                echo 'Warning: could not set the optional printer icon.' >&2
                exit 0
            fi
            ;;
        detach)
            grep -Fqx "*APScannerUUID: \"$uuid\"" "$ppd" 2>/dev/null || exit 0
            ;;
        attach)
            if [ ! -r "$ppd" ] || [ ! -d "$SCAN_APP" ]; then
                echo 'The print queue or the macOS AirScan module is unavailable. You can scan in Image Capture.' >&2
                exit 1
            fi
            if grep -Fqx "*APScannerUUID: \"$uuid\"" "$ppd" &&
                grep -Fqx '*APICADriver: True' "$ppd" &&
                grep -Fqx "*APScannerModulePath: \"$SCAN_APP\"" "$ppd"; then
                exit 0
            fi
            ;;
    esac

    # Keep the existing print settings and change only the requested macOS metadata.
    staging=$(mktemp -d)
    trap 'rm -rf "$staging"' EXIT
    trap 'exit 1' HUP INT TERM
    configured="$staging/m1520d.ppd"
    if [ "$1" = icon ]; then
        if grep -Fqx "*APPrinterIconPath: \"$LENOVO_DEVICE_ICON\"" "$ppd"; then
            exit 0
        fi
        sed '/^\*APPrinterIconPath:/d' "$ppd" > "$configured"
        printf '*APPrinterIconPath: "%s"\n' "$LENOVO_DEVICE_ICON" >> "$configured"
    else
        sed '/^\*APScannerUUID:/d; /^\*APICADriver:/d; /^\*APScannerModulePath:/d' "$ppd" > "$configured"
        if [ "$1" = attach ]; then
            printf '*APScannerUUID: "%s"\n*APICADriver: True\n*APScannerModulePath: "%s"\n' \
                "$uuid" "$SCAN_APP" >> "$configured"
        fi
    fi
    owns_queue && /usr/sbin/lpadmin -p "$QUEUE" -P "$configured"
)

save_print_settings() {
    target=$1
    shift
    umask 077
    mkdir -p "$SPOOL"
    tmp_settings=$(mktemp "$target.XXXXXX")
    trap 'rm -f "$tmp_settings"' EXIT HUP INT TERM
    printf '%s\n' "$*" > "$tmp_settings"
    mv -f "$tmp_settings" "$target"
}

case "${1:-install}" in
native-migrate)
    uses_usb_queue
    native_app=$(dirname "$ROOT")
    [ "$native_app" = /Applications/M1520D.app ]
    set -- $(/bin/sh "$0" tone)
    /bin/sh "$0" tone "$@"
    set -- $(/bin/sh "$0" pages)
    /bin/sh "$0" pages "$@"
    /bin/sh "$0" toner "$(/bin/sh "$0" toner)"
    install_pdf_app_link "$native_app"
    if ! stop_login_services; then
        for label in "$LABEL" "$SCAN_LABEL"; do
            previous="$HOME/Library/LaunchAgents/$label.plist"
            if [ -f "$previous" ] && ! launchctl print "gui/$UID_NUMBER/$label" >/dev/null 2>&1; then
                launchctl bootstrap "gui/$UID_NUMBER" "$previous" || true
            fi
        done
        exit 1
    fi
    rm -f "$SESSION_MODE" "$PRINT_UUID"
    ;;
install-session)
    mode=serve
    case "${2:-}" in
        '') ;;
        --airprint) mode=airprint ;;
        *) echo "Usage: $0 install-session [--airprint]" >&2; exit 2 ;;
    esac
    [ "$#" -le 2 ] || exit 2
    previous_agents=$(mktemp -d)
    trap 'rm -rf "$previous_agents"' EXIT
    trap 'exit 1' HUP INT TERM
    snapshot_login_service "$LABEL" "$PLIST" "$previous_agents"
    snapshot_login_service "$SCAN_LABEL" "$SCAN_PLIST" "$previous_agents"
    rollback_session() {
        restore_login_service "$LABEL" "$PLIST" "$previous_agents" || true
        restore_login_service "$SCAN_LABEL" "$SCAN_PLIST" "$previous_agents" || true
        rm -rf "$previous_agents"
    }
    trap rollback_session EXIT
    trap 'exit 1' HUP INT TERM
    M1520D_SESSION_INSTALL=yes /bin/sh "$0" install
    printer_uuid=$(/usr/bin/ipptool -tv -T 3 "$URI" /usr/share/cups/ipptool/get-printer-attributes.test |
        sed -n 's/^.*printer-uuid (uri) = urn:uuid:\([0-9A-Fa-f-]*\)$/\1/p')
    [ "${#printer_uuid}" -eq 36 ]
    (save_print_settings "$PRINT_UUID" "$printer_uuid")
    stop_login_services
    installed_app=$(install_visible_app)
    install_pdf_app_link "$installed_app"
    install_activated_service "$PLIST" "$LABEL" "$PORT" "$mode" \
        "$installed_app/Contents/Helpers/m1520d-printer" activate "$SPOOL" "$PORT"
    install_activated_service "$SCAN_PLIST" "$SCAN_LABEL" "$SCAN_PORT" scan \
        "$installed_app/Contents/Helpers/m1520d-scan-service" activate
    (save_print_settings "$SESSION_MODE" "$mode")
    trap - EXIT HUP INT TERM
    rm -rf "$previous_agents"
    rm -f "$DATA/m1520d-printer" "$SCAN_DATA/m1520d-capture" "$SCAN_DATA/m1520d-scan-service"
    printf 'M1520D_APP_PATH=%s\n' "$installed_app"
    ;;
session-mode)
    [ "$QUEUE" = Lenovo_M1520D_Native ] || exit 1
    if uses_usb_queue; then
        case "$#" in
            1)
                if launchctl print "$USB_AIRPRINT_SERVICE" >/dev/null 2>&1 &&
                    plutil -extract LaunchEvents xml1 -o - "$USB_AIRPRINT_PLIST" 2>/dev/null | grep -Fq '<key>m1520d-cups-airprint</key>' &&
                    [ "$(usb_queue_sharing)" = true ]; then
                    printf '%s\n' airprint
                else
                    printf '%s\n' serve
                fi
                ;;
            2) set_usb_airprint "$2" ;;
            *) exit 2 ;;
        esac
        exit 0
    fi
    test -f "$SESSION_MODE"
    if [ "$#" -eq 1 ]; then
        cat "$SESSION_MODE"
    else
        [ "$#" -eq 2 ] && { [ "$2" = serve ] || [ "$2" = airprint ]; }
        set_airprint_mode "$2"
    fi
    ;;
session-ready)
    /usr/bin/ipptool -q -T 2 "$URI" /usr/share/cups/ipptool/get-printer-attributes.test >/dev/null 2>&1
    scanner_ready
    ;;
session-scanner-ready)
    scanner_ready
    ;;
install)
    mode=serve
    case "${2:-}" in
        '') ;;
        --airprint) mode=airprint ;;
        *) echo "Usage: $0 install [--airprint]" >&2; exit 2 ;;
    esac
    if [ "$#" -gt 2 ]; then
        echo "Usage: $0 install [--airprint]" >&2
        exit 2
    fi
    if [ "$(uname -m)" != arm64 ] || [ "$UID_NUMBER" -eq 0 ]; then
        echo 'Run this from a regular Apple silicon macOS login, without sudo.' >&2
        exit 1
    fi
    case "$(sw_vers -productVersion)" in
        27.0*|27.1|27.1.*|26.*|25.*|15.*|14.*|13.*|12.*|11.*)
            echo 'This build requires macOS 27.2 or newer.' >&2
            exit 1 ;;
    esac
    test -x "$ROOT/build/m1520d-printer" || {
        echo 'Missing build/m1520d-printer. Run make deps && make, or use the compiled release.' >&2
        exit 1
    }
    if queue_exists && ! owns_queue; then
        echo "The CUPS queue $QUEUE belongs to another device." >&2
        exit 1
    fi
    # Install into this login account and use a separate CUPS printer queue.
    umask 077
    mkdir -p "$DATA" "$HOME/Library/LaunchAgents"
    if launchctl print "$SERVICE" >/dev/null 2>&1; then
        launchctl bootout "$SERVICE"
    fi
    install -m 755 "$ROOT/build/m1520d-printer" "$DATA/m1520d-printer.new"
    mv -f "$DATA/m1520d-printer.new" "$DATA/m1520d-printer"
    tmp_plist=$(mktemp "$PLIST.XXXXXX")
    trap 'rm -f "$tmp_plist"' EXIT HUP INT TERM
    plutil -create xml1 "$tmp_plist"
    plutil -insert Label -string "$LABEL" "$tmp_plist"
    plutil -insert ProgramArguments -array "$tmp_plist"
    plutil -insert ProgramArguments.0 -string "$DATA/m1520d-printer" "$tmp_plist"
    plutil -insert ProgramArguments.1 -string "$mode" "$tmp_plist"
    plutil -insert ProgramArguments.2 -string "$SPOOL" "$tmp_plist"
    plutil -insert ProgramArguments.3 -string "$PORT" "$tmp_plist"
    plutil -insert RunAtLoad -bool YES "$tmp_plist"
    plutil -insert KeepAlive -bool YES "$tmp_plist"
    plutil -insert EnvironmentVariables -dictionary "$tmp_plist"
    plutil -insert EnvironmentVariables.M1520D_MANAGED_LOG -string 1 "$tmp_plist"
    mv "$tmp_plist" "$PLIST"
    trap 'launchctl bootout "$SERVICE" 2>/dev/null || true; rm -f "$PLIST" "$tmp_plist"' EXIT
    trap 'exit 1' HUP INT TERM
    launchctl bootstrap "gui/$UID_NUMBER" "$PLIST"
    attempt=0
    until launchctl print "$SERVICE" 2>/dev/null | grep -q 'state = running' &&
          ipptool -q -T 2 "$URI" /usr/share/cups/ipptool/get-printer-attributes.test >/dev/null 2>&1; do
        attempt=$((attempt + 1))
        if [ "$attempt" -eq 8 ]; then
            echo "The printer service did not start. Check $SPOOL/printer.log and launchctl print $SERVICE." >&2
            launchctl bootout "$SERVICE" 2>/dev/null || true
            exit 1
        fi
        sleep 1
    done
    if ! /usr/sbin/lpadmin -p "$QUEUE" -D 'Lenovo M1520D' -v "$URI" \
        -m everywhere -o printer-is-shared=false -E; then
        echo 'macOS could not add the queue. Try adding the IPP address in Printers & Scanners.' >&2
        printf '%s\n' "$URI" >&2
        exit 1
    fi
    /usr/bin/lpstat -v "$QUEUE"
    trap - EXIT HUP INT TERM
    if ! configure_queue_metadata icon; then
        echo 'Warning: could not set the optional printer icon.' >&2
    fi
    if [ "$mode" = airprint ]; then
        echo 'AirPrint sharing enabled. Look for Lenovo M1520D (AirPrint) on the same local network.'
    fi
    if [ "${M1520D_SESSION_INSTALL:-}" != yes ] &&
        { [ -d "$ROOT/M1520D-Settings.app" ] || [ -d "$ROOT/build/M1520D-Settings.app" ]; }; then
        install_pdf_workflow
    fi
    if [ -x "$ROOT/build/m1520d-scan-service" ] && [ -x "$ROOT/build/m1520d-capture" ]; then
        install_scanner
    elif launchctl print "$SCAN_SERVICE" >/dev/null 2>&1 && scanner_ready; then
        configure_queue_metadata attach
    fi
    rm -f "$SESSION_MODE"
    ;;
scan-install)
    install_scanner
    ;;
pdf-workflow-install)
    install_pdf_workflow
    ;;
scan-status)
    if launchctl print "$SCAN_SERVICE" >/dev/null 2>&1 && scanner_ready; then
        echo 'Scanner login service is running.'
    else
        echo 'Scanner login service is inactive.' >&2
        exit 1
    fi
    ;;
scan-uninstall)
    configure_queue_metadata detach
    uninstall_scanner
    echo 'Removed the scanner login service.'
    ;;
uninstall)
    if owns_queue; then
        /usr/sbin/lpadmin -x "$QUEUE"
    fi
    if launchctl print "$SERVICE" >/dev/null 2>&1; then
        launchctl bootout "$SERVICE"
    fi
    rm -f "$PLIST" "$SESSION_MODE" "$PRINT_UUID" "$DATA/m1520d-printer" "$DATA/m1520d-printer.new"
    uninstall_scanner
    if owns_pdf_app_link; then rm -f "$PDF_WORKFLOW"; fi
    if owns_pdf_workflow; then rm -rf "$PDF_WORKFLOW"; fi
    echo 'Removed the native printer and scanner services and the print queue.'
    ;;
status)
    /usr/bin/lpstat -v "$QUEUE"
    trap - EXIT HUP INT TERM
    if ! attributes=$(ipptool -tv -T 4 "$URI" /usr/share/cups/ipptool/get-printer-attributes.test); then
        printf '%s\n' "$attributes" >&2
        exit 1
    fi
    printf '%s\n' "$attributes" | awk '
        $1 == "printer-state-reasons" { print "Printer status: " $4 }
        $1 == "marker-levels" {
            sub(/^[^=]*=[[:space:]]*/, "")
            count = split($0, levels, /,[[:space:]]*/)
            if (levels[1] ~ /^[0-9]+$/) print "Black toner: " levels[1] "%"
            if (count >= 2 && levels[2] ~ /^[0-9]+$/) print "Drum: " levels[2] "%"
        }
    '
    ;;
tone)
    if [ "$#" -eq 1 ]; then
        if [ -f "$TONE" ]; then cat "$TONE"; else printf '0 0 0 0\n'; fi
        exit 0
    fi
    if [ "$#" -ne 5 ]; then
        echo "Usage: $0 tone [darkness low-density mid-density high-density]" >&2
        exit 2
    fi
    case "$2" in
        -[0-9]|-[0-9][0-9]|-100|[0-9]|[0-9][0-9]|100) ;;
        *) echo 'Darkness must be an integer between -100 and 100.' >&2; exit 2 ;;
    esac
    for level in "$3" "$4" "$5"; do
        case "$level" in
            -[1-3]|[0-3]) ;;
            *) echo 'Each density must be an integer between -3 and 3.' >&2; exit 2 ;;
        esac
    done
    update_usb_queue_defaults -o "m1520d-tone-default=$2:$3:$4:$5"
    save_print_settings "$TONE" "$2" "$3" "$4" "$5"
    echo 'Tone settings saved for new print jobs.'
    ;;
pages)
    if [ "$#" -eq 1 ]; then
        if [ -f "$PAGES" ]; then cat "$PAGES"; else printf '0 off\n'; fi
        exit 0
    fi
    if [ "$#" -ne 3 ]; then
        echo "Usage: $0 pages [rotation skip-blank]" >&2
        exit 2
    fi
    case "$2" in
        0|180) ;;
        *) echo 'Rotation must be 0 or 180 degrees.' >&2; exit 2 ;;
    esac
    case "$3" in
        off|on) ;;
        *) echo 'Skip blank pages must be off or on.' >&2; exit 2 ;;
    esac
    update_usb_queue_defaults -o "m1520d-rotation-default=$2" -o "m1520d-skip-blank-default=$3"
    save_print_settings "$PAGES" "$2" "$3"
    echo 'Page settings saved for new print jobs.'
    ;;
toner)
    if [ "$#" -eq 1 ]; then
        if [ -f "$TONER_SAVE" ]; then cat "$TONER_SAVE"; else printf 'auto\n'; fi
        exit 0
    fi
    if [ "$#" -ne 2 ]; then
        echo "Usage: $0 toner [auto|on|off]" >&2
        exit 2
    fi
    case "$2" in
        auto|on|off) ;;
        *) echo 'Toner saving must be auto, on, or off.' >&2; exit 2 ;;
    esac
    update_usb_queue_defaults -o "m1520d-toner-default=$2"
    save_print_settings "$TONER_SAVE" "$2"
    echo 'Toner saving mode saved for new print jobs.'
    ;;
*) echo "Usage: $0 [install [--airprint]|install-session [--airprint]|status|scan-install|scan-status|scan-uninstall|pdf-workflow-install|tone|pages|toner|uninstall]" >&2; exit 2 ;;
esac

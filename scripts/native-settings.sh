#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
UID_NUMBER=$(id -u)
LABEL=io.github.m1520d.printer
QUEUE=Lenovo_M1520D_Native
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
PDF_WORKFLOW="$HOME/Library/PDF Services/M1520D 本次打印.app"
SESSION_MODE="$DATA/session-mode"
PRINT_UUID="$DATA/printer-uuid"
USB_AIRPRINT_LABEL=io.github.m1520d.cups.airprint
USB_AIRPRINT_SERVICE="system/$USB_AIRPRINT_LABEL"
USB_AIRPRINT_PLIST="/Library/LaunchDaemons/$USB_AIRPRINT_LABEL.plist"

stop_login_services() {
    for service in "$SERVICE" "$SCAN_SERVICE"; do
        if launchctl print "$service" >/dev/null 2>&1; then
            launchctl bootout "$service" || return 1
        fi
    done
    rm -f "$PLIST" "$SCAN_PLIST"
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
            settings=$(/usr/sbin/cupsctl) || exit 1
            case "$(printf '%s\n' "$settings" | sed -n 's/^_share_printers=//p')" in
                1) ;;
                0) echo '请先在「系统设置 → 通用 → 共享」开启打印机共享。' >&2
                   exit 4 ;;
                *) echo '无法确定系统打印机共享状态。' >&2
                   exit 1 ;;
            esac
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
    # Apply the guest-device ACL last, after the share and advertisement are verified.
    if $shared; then
        /usr/sbin/lpadmin -p "$QUEUE" -u allow:all
    fi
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

uses_usb_queue() {
    route=$(/usr/bin/lpstat -v "$QUEUE" 2>/dev/null) || return 1
    case "$route" in
        *://*usb://*) return 1 ;;
        *[[:space:]:]'usb://Lenovo/M1520D?'*|*'：usb://Lenovo/M1520D?'*) return 0 ;;
        *) return 1 ;;
    esac
}

update_usb_queue_defaults() {
    unset CUPS_SERVER IPP_PORT
    uses_usb_queue || { echo '找不到本机 M1520D USB 队列。' >&2; return 1; }
    if /usr/sbin/lpadmin -p "$QUEUE" "$@"; then return; fi
    [ "$UID_NUMBER" != 0 ] || return 1
    /usr/bin/osascript - "$QUEUE" "$@" <<'APPLESCRIPT'
on run argv
    set cmd to "/usr/sbin/lpadmin -p"
    repeat with arg in argv
        set cmd to cmd & " " & quoted form of (contents of arg)
    end repeat
    do shell script cmd with administrator privileges
end run
APPLESCRIPT
}

read_queue_setting() {
    attributes=$(LC_ALL=C /usr/bin/ipptool -tv -T 3 "ipp://localhost/printers/$QUEUE" /dev/stdin <<'IPP'
{
    OPERATION Get-Printer-Attributes
    GROUP operation-attributes-tag
    ATTR charset attributes-charset utf-8
    ATTR language attributes-natural-language en
    ATTR uri printer-uri $uri
    ATTR keyword requested-attributes m1520d-tone-default,m1520d-rotation-default,m1520d-skip-blank-default,m1520d-toner-default
    STATUS successful-ok
}
IPP
    ) ||
        { echo '无法读取打印队列的默认值。' >&2; return 1; }
    get_value() {
        printf '%s\n' "$attributes" | awk -v key="m1520d-$1-default" -v fallback="$2" '
            $1 == key && $3 == "=" { print $4; found=1; exit }
            END { if (!found) print fallback }'
    }
    case "$1" in
        tone) get_value tone 0:0:0:0 | tr ':' ' ' ;;
        pages) printf '%s %s\n' "$(get_value rotation 0)" "$(get_value skip-blank off)" ;;
        toner) get_value toner auto ;;
    esac
}

case "${1:-install}" in
legacy-defaults)
    # Installer reads these as the console user. Only validated values may be
    # applied by the privileged caller.
    case "$2" in
        tone) file=$TONE ;;
        pages) file=$PAGES ;;
        toner) file=$TONER_SAVE ;;
        *) exit 2 ;;
    esac
    if [ -f "$file" ]; then head -c 128 "$file"; fi
    ;;
native-migrate)
    uses_usb_queue
    native_app=$(dirname "$ROOT")
    [ "$native_app" = /Applications/M1520D.app ]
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
system-sharing)
    unset CUPS_SERVER IPP_PORT
    settings=$(/usr/sbin/cupsctl)
    printf '%s\n' "$settings" | sed -n 's/^_share_printers=//p'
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
    exit 1
    ;;
tone)
    if [ "$#" -eq 1 ]; then
        read_queue_setting "$1"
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
    echo 'Tone settings saved for new print jobs.'
    ;;
pages)
    if [ "$#" -eq 1 ]; then
        read_queue_setting "$1"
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
    echo 'Page settings saved for new print jobs.'
    ;;
toner)
    if [ "$#" -eq 1 ]; then
        read_queue_setting "$1"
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
    echo 'Toner saving mode saved for new print jobs.'
    ;;
*) exit 2 ;;
esac

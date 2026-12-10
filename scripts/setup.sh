#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
UID_NUMBER=$(id -u)
LABEL=io.github.m1520d.printer
QUEUE=Lenovo_M1520D_Native
PORT=18631
URI="ipp://127.0.0.1:$PORT/ipp/print"
DATA="$HOME/Library/Application Support/Lenovo M1520D Native"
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
SCAN_LOG="$DATA/scanner.log"
SCAN_UUID=942ea7fe-284b-4c12-ad32-655e5a8924d1
SCAN_APP="/System/Library/Image Capture/Devices/AirScanScanner.app"
PDF_WORKFLOW="$HOME/Library/PDF Services/M1520D 本次打印.app"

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
    new_plist="$staging/$SCAN_LABEL.plist"
    plutil -create xml1 "$new_plist"
    plutil -insert Label -string "$SCAN_LABEL" "$new_plist"
    plutil -insert ProgramArguments -array "$new_plist"
    plutil -insert ProgramArguments.0 -string "$SCAN_DATA/m1520d-scan-service" "$new_plist"
    plutil -insert RunAtLoad -bool YES "$new_plist"
    plutil -insert KeepAlive -bool YES "$new_plist"
    plutil -insert StandardOutPath -string "$SCAN_LOG" "$new_plist"
    plutil -insert StandardErrorPath -string "$SCAN_LOG" "$new_plist"
    if launchctl print "$SCAN_SERVICE" >/dev/null 2>&1; then
        launchctl bootout "$SCAN_SERVICE"
    fi
    for tool in m1520d-scan-service m1520d-capture; do
        mv -f "$staging/$tool" "$SCAN_DATA/$tool"
    done
    mv -f "$new_plist" "$SCAN_PLIST"
    if ! launchctl bootstrap "gui/$UID_NUMBER" "$SCAN_PLIST"; then
        rm -f "$SCAN_PLIST"
        echo 'macOS could not register the scanner login service.' >&2
        exit 1
    fi
    for attempt in 1 2 3 4 5; do
        if launchctl print "$SCAN_SERVICE" >/dev/null 2>&1 && scanner_ready; then
            configure_queue_scanner attach
            echo 'Scanner login service is running. Open it from Printers & Scanners or Image Capture.'
            exit 0
        fi
        sleep 1
    done
    launchctl bootout "$SCAN_SERVICE" 2>/dev/null || true
    rm -f "$SCAN_PLIST"
    echo "The scanner service did not start. See $SCAN_LOG" >&2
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

configure_queue_scanner() (
    owns_queue || exit 0
    ppd="/etc/cups/ppd/$QUEUE.ppd"
    uuid=$(printf '%s' "$SCAN_UUID" | tr '[:lower:]' '[:upper:]')
    if [ "$1" = detach ]; then
        grep -Fqx "*APScannerUUID: \"$uuid\"" "$ppd" 2>/dev/null || exit 0
    elif [ ! -r "$ppd" ] || [ ! -d "$SCAN_APP" ]; then
        echo 'The print queue or the macOS AirScan module is unavailable. You can scan in Image Capture.' >&2
        exit 1
    fi

    # Keep CUPS-generated print capabilities and add the same scan metadata as macOS AirPrint setup.
    staging=$(mktemp -d)
    trap 'rm -rf "$staging"' EXIT
    trap 'exit 1' HUP INT TERM
    configured="$staging/m1520d.ppd"
    if [ "$1" = attach ] &&
        grep -Fqx "*APScannerUUID: \"$uuid\"" "$ppd" &&
        grep -Fqx '*APICADriver: True' "$ppd" &&
        grep -Fqx "*APScannerModulePath: \"$SCAN_APP\"" "$ppd"; then
        exit 0
    fi
    sed '/^\*APScannerUUID:/d; /^\*APICADriver:/d; /^\*APScannerModulePath:/d' "$ppd" > "$configured"
    if [ "$1" = attach ]; then
        printf '*APScannerUUID: "%s"\n*APICADriver: True\n*APScannerModulePath: "%s"\n' \
            "$uuid" "$SCAN_APP" >> "$configured"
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
    plutil -insert StandardOutPath -string "$DATA/service.log" "$tmp_plist"
    plutil -insert StandardErrorPath -string "$DATA/service.log" "$tmp_plist"
    mv "$tmp_plist" "$PLIST"
    launchctl bootstrap "gui/$UID_NUMBER" "$PLIST"
    attempt=0
    until launchctl print "$SERVICE" 2>/dev/null | grep -q 'state = running' &&
          ipptool -q -T 2 "$URI" /usr/share/cups/ipptool/get-printer-attributes.test >/dev/null 2>&1; do
        attempt=$((attempt + 1))
        if [ "$attempt" -eq 8 ]; then
            echo "The printer service did not start. See $DATA/service.log" >&2
            launchctl bootout "$SERVICE" 2>/dev/null || true
            exit 1
        fi
        sleep 1
    done
    if ! /usr/sbin/lpadmin -p "$QUEUE" -D 'Lenovo M1520D (Native)' -v "$URI" \
        -m everywhere -o printer-is-shared=false -E; then
        echo 'macOS could not add the queue. Try adding the IPP address in Printers & Scanners.' >&2
        printf '%s\n' "$URI" >&2
        exit 1
    fi
    /usr/bin/lpstat -v "$QUEUE"
    if [ "$mode" = airprint ]; then
        echo 'AirPrint sharing enabled. Look for Lenovo M1520D (AirPrint) on the same local network.'
    fi
    if [ -d "$ROOT/M1520D-Settings.app" ] || [ -d "$ROOT/build/M1520D-Settings.app" ]; then
        install_pdf_workflow
    fi
    if [ -x "$ROOT/build/m1520d-scan-service" ] && [ -x "$ROOT/build/m1520d-capture" ]; then
        install_scanner
    elif launchctl print "$SCAN_SERVICE" >/dev/null 2>&1 && scanner_ready; then
        configure_queue_scanner attach
    fi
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
    configure_queue_scanner detach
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
    rm -f "$PLIST" "$DATA/m1520d-printer" "$DATA/m1520d-printer.new"
    uninstall_scanner
    if owns_pdf_workflow; then rm -rf "$PDF_WORKFLOW"; fi
    echo 'Removed the native printer and scanner services and the print queue.'
    ;;
status)
    /usr/bin/lpstat -v "$QUEUE"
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
    save_print_settings "$TONER_SAVE" "$2"
    echo 'Toner saving mode saved for new print jobs.'
    ;;
*) echo "Usage: $0 [install [--airprint]|status|scan-install|scan-status|scan-uninstall|pdf-workflow-install|tone|pages|toner|uninstall]" >&2; exit 2 ;;
esac

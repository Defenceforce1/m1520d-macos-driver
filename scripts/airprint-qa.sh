#!/bin/sh
# Per-user socket activation. Never change the default printer selection.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH LC_ALL=C
unset CUPS_SERVER IPP_PORT
umask 077
root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd -P)
module="$root/PlugIns/M1520D-Scanner.app"
spool="$HOME/Library/Application Support/M1520D AirPrint QA/spool"
queue=M1520D_AirPrint_Candidate
ppd="/etc/cups/ppd/$queue.ppd"
queue_icon="/Library/Printers/io.github.m1520d.airprint-qa.icns"
port=18636
in_place=false

local_uri="ipp://127.0.0.1:$port/ipp/print"
rc_uri=ipp://127.0.0.1:18636/ipp/print

use_previous_endpoint() {
    $in_place || exit 2
    port=18636
    local_uri=$rc_uri
    check_route && idle || fail '旧打印服务和队列不匹配或仍有作业。'
}

identify() {
    # Never infer ownership from a display name alone.
    attributes=$(ipptool -tv -T 3 "ipp://127.0.0.1:$port/ipp/print" /dev/stdin <<'IPP'
{
    OPERATION Get-Printer-Attributes
    GROUP operation-attributes-tag
    ATTR charset attributes-charset utf-8
    ATTR language attributes-natural-language en
    ATTR uri printer-uri $uri
    ATTR keyword requested-attributes printer-uuid
    STATUS successful-ok
}
IPP
    ) || return 1
    uuid=$(printf '%s\n' "$attributes" | awk '$1=="printer-uuid" && $3=="=" {sub(/^urn:uuid:/,"",$4); print tolower($4)}')
    [ "${#uuid}" = 36 ] && printf '%s\n' "$uuid" | grep -Eq '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' || return 1
    uri="dnssd://M1520D%20AirPrint%20Candidate._ipp._tcp.local./?uuid=$uuid"
}

check_route() {
    identify || return 1
    if ! same_destination; then
        uri=$local_uri
        same_destination || return 1
    fi
    valid_ppd "$ppd"
}

same_destination() {
    route=$(lpstat -v "$queue") || return 1
    route=${route##*：}
    [ "${route##* }" = "$uri" ]
}

valid_ppd() {
    [ -f "$1" ] && [ ! -L "$1" ] &&
        grep -Fxiq "*PrinterUUID: \"$uuid\"" "$1" &&
        grep -Fxq '*APAirPrint: True' "$1" &&
        grep -Fxq '*ModelName: "Lenovo M1520D"' "$1" &&
        grep -Fxq '*cupsFilter2: "image/urf image/urf 10 -"' "$1"
}

usb_serial() {
    usb=$(lpinfo --include-schemes usb -v) || return 1
    serial=$(printf '%s\n' "$usb" | awk '/^direct usb:\/\/Lenovo\/M1520D\?/ {
        n++; sub(/^[^?]*\?/, ""); count=split($0,a,"&")
        for(i=1;i<=count;i++) if(a[i]~/^serial=/){s++; serial=substr(a[i],8)}
    } END {if(n!=1 || s!=1 || serial !~ /^[A-Za-z0-9._~-]+$/)exit 1; print serial}') || return 1
    printf '%s\n' "$serial"
}

idle() {
    jobs=$(lpstat -W not-completed -o "$queue") && [ -z "$jobs" ] || return 1
    if $in_place; then return 0; fi
    default=$(lpstat -d) || return 1
    default=${default##*：}
    [ "${default##* }" != "$queue" ]
}

# The candidate runs in the console user's GUI domain. Never install a
# privileged network listener or toggle macOS-wide printer sharing.
label=io.github.m1520d.airprint-qa.print
domain=gui/$(id -u)
service="$domain/$label"
agents="$HOME/Library/LaunchAgents"
registration="$agents/$label.plist"
printer="$root/Helpers/m1520d-printer"
entry=$printer
if $in_place; then
    # macOS names a legacy agent after its executable or enclosing .app.
    # Keep one signed binary, and give the on-demand entry a descriptive name.
    entry="${spool%/spool}/领像 M1520D 隔空打印"
fi

owned_entry() {
    [ -L "$entry" ] && [ "$(readlink "$entry")" = "$printer" ]
}

fail() { printf '%s\n' "$1" >&2; exit 1; }

# Check both the on-disk job and launchd's source before touching either.
registration_state() {
    live=$(launchctl print "$service" 2>/dev/null) || live=
    if [ ! -e "$registration" ] && [ ! -L "$registration" ] && [ -z "$live" ]; then
        echo absent
        return
    fi
    [ -f "$registration" ] && [ ! -L "$registration" ] &&
        [ "$(plutil -extract Label raw "$registration")" = "$label" ] &&
        [ "$(plutil -extract ProgramArguments.0 raw "$registration")" = "${1:-$entry}" ] &&
        [ "$(plutil -extract ProgramArguments.2 raw "$registration")" = "$spool" ] &&
        [ "$(plutil -extract ProgramArguments.3 raw "$registration")" = "$port" ] &&
        printf '%s\n' "$live" | sed -n 's/^[[:space:]]*path = //p' | grep -Fxq "$registration" ||
        fail '测试服务已停用或注册来源不匹配，请检查登录项。'
    case "$(plutil -extract ProgramArguments.1 raw "$registration")" in
        activate-shared) echo existing ;;
        *) fail '无法识别测试服务。' ;;
    esac
}

service_idle() {
    result=$(ipptool -tv -T 3 "$local_uri" /dev/stdin <<'IPP'
{
    OPERATION Get-Printer-Attributes
    GROUP operation-attributes-tag
    ATTR charset attributes-charset utf-8
    ATTR language attributes-natural-language en
    ATTR uri printer-uri $uri
    ATTR keyword requested-attributes queued-job-count
    STATUS successful-ok
    EXPECT queued-job-count OF-TYPE integer WITH-VALUE 0
}
IPP
    ) || fail '打印服务正忙或无法确认作业状态，请稍后重试。'
    if lpstat -v "$queue" >/dev/null 2>&1; then
        idle || fail '测试队列为默认或有未完成的作业，暂不切换。'
    fi
}

# Reuse the registration on ordinary upgrades. A migration stages the old
# registration first so two services never advertise the same printer.
install_session() (
    if $in_place; then owned_entry && [ -x "$printer" ] || exit 1; fi
    state=$(registration_state)
    if [ "$state" = existing ]; then
        service_idle
        identify
        echo existing
        exit 0
    fi
    work=$(mktemp -d "$agents/.$label.XXXXXXXX")
    installed=false
    loaded=false
    rollback() {
        if $loaded; then
            launchctl bootout "$service" || { echo '撤回测试注册失败。' >&2; return; }
        fi
        if $installed; then rm -f "$registration"; fi
        rm -rf "$work"
    }
    trap rollback EXIT
    trap 'exit 1' HUP INT TERM
    start_job() {
        /bin/sh "$0" service-plist "$@" > "$work/next"
        plutil -lint "$work/next" >/dev/null
        mv -f "$work/next" "$registration"
        installed=true
        launchctl bootstrap "$domain" "$registration"
        loaded=true
        launchctl print "$service" >/dev/null
        identify || fail '测试服务未响应。'
    }
    # Obtain PAPPL's UUID before advertising. The temporary loopback and
    # final LAN listener never coexist and use the exact same label and port.
    start_job local
    expected=$uuid
    service_idle
    launchctl bootout "$service"
    loaded=false
    start_job shared "$expected"
    [ "$uuid" = "$expected" ] || fail '打印设备标识不一致。'
    trap - EXIT HUP INT TERM
    rm -rf "$work"
    echo created
)

case "${1:-}" in
    usb-serial) usb_serial ;;
    prepare-user|undo-user|commit-user)
        $in_place && [ "$(id -u)" != 0 ] || exit 2
        pdf="$HOME/Library/PDF Services/M1520D 本次打印.app"
        app=${root%/Contents}
        transaction="$spool/.install"
        undo_user() {
            if [ -f "$transaction/previous.plist" ]; then
                [ ! -L "$registration" ] || exit 1
                if [ -e "$registration" ]; then
                    cmp -s "$transaction/previous.plist" "$registration" || exit 1
                else
                    cp -p "$transaction/previous.plist" "$registration"
                fi
                if ! launchctl print "$service" >/dev/null 2>&1; then
                    launchctl bootstrap "$domain" "$registration" || fail '未能恢复旧打印服务，已保留注册备份。'
                fi
            fi
            if [ -f "$transaction/pdf" ] && [ -L "$pdf" ] && [ "$(readlink "$pdf")" = "$app" ]; then rm "$pdf"; fi
            if [ -f "$transaction/entry" ] && owned_entry; then rm "$entry"; fi
            for key in pages tone toner; do
                if [ -f "$transaction/$key" ]; then
                    if [ -f "$transaction/$key.old" ]; then
                        mv -f "$transaction/$key.old" "$spool/$key.conf"
                    else
                        rm -f "$spool/$key.conf"
                    fi
                fi
            done
            rm -rf "$transaction"
        }
        case "$1" in
            commit-user) rm -rf "$transaction"; exit ;;
            undo-user) undo_user; exit ;;
        esac
        mkdir -p "$spool" "$(dirname "$pdf")"
        mkdir "$transaction"
        trap undo_user EXIT
        trap 'exit 1' HUP INT TERM
        if [ ! -e "$pdf" ] && [ ! -L "$pdf" ]; then
            ln -s "$app" "$pdf"
            touch "$transaction/pdf"
        else
            [ -L "$pdf" ] && [ "$(readlink "$pdf")" = "$app" ] || fail 'PDF 服务入口已被其他应用占用。'
        fi
        if [ ! -e "$entry" ] && [ ! -L "$entry" ]; then
            ln -s "$printer" "$entry"
            touch "$transaction/entry"
        else
            owned_entry || fail '隔空打印入口已被占用，未改动原文件。'
        fi
        if [ "$2" = rc-port ] || { [ "$2" = airprint ] && [ -f "$registration" ] &&
            [ ! -L "$registration" ] && [ "$(plutil -extract ProgramArguments.0 raw "$registration")" = "$printer" ]; }; then
            if [ "$2" = rc-port ]; then use_previous_endpoint; else check_route && idle || exit 1; fi
            [ "$(registration_state "$printer")" = existing ] &&
                [ "$(plutil -extract Sockets.Listener.SockServiceName raw "$registration")" = "$port" ] ||
                fail '旧按需注册和打印地址不匹配。'
            cp -p "$registration" "$transaction/staged.plist"
            service_idle
            cmp -s "$registration" "$transaction/staged.plist" || exit 1
            mv "$transaction/staged.plist" "$transaction/previous.plist"
            launchctl bootout "$service"
            cmp -s "$registration" "$transaction/previous.plist" || exit 1
            rm "$registration"
        elif [ "$2" = usb ]; then
            attrs=$(ipptool -tv -T 3 "ipp://localhost/printers/$queue" /dev/stdin <<'IPP'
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
            )
            previous() {
                printf '%s\n' "$attrs" | awk -v key="m1520d-$1-default" -v fallback="$2" '
                    $1 == key && $3 == "=" {print $4; found=1; exit}
                    END {if(!found) print fallback}'
            }
            import_setting() {
                file="$spool/$1.conf"
                [ ! -L "$file" ] || exit 1
                if [ -f "$file" ]; then cp -p "$file" "$transaction/$1.old"; fi
                touch "$transaction/$1"
                /bin/sh "$0" "$@"
            }
            values=$(previous tone 0:0:0:0)
            printf '%s\n' "$values" | grep -Eq '^-?[0-9]{1,3}(:-?[0-9]){3}$' || exit 1
            IFS=: read -r darkness low middle high <<VALUES
$values
VALUES
            import_setting tone "$darkness" "$low" "$middle" "$high"
            import_setting pages "$(previous rotation 0)" "$(previous skip-blank off)"
            import_setting toner "$(previous toner auto)"
        fi
        trap - EXIT HUP INT TERM ;;
    install-session|revert-session)
        [ "$(id -u)" != 0 ] || exit 2
        mkdir -p "$agents" "$spool"
        exec lockf -t 0 "$spool/.configure.lock" /bin/sh "$0" configure "$1" ;;
    configure)
        [ "$(id -u)" != 0 ] || exit 2
        case "$2" in
            install-session) install_session ;;
            revert-session)
                state=$(registration_state)
                [ "$state" = existing ] || exit 1
                service_idle
                launchctl bootout "$service"
                rm "$registration" ;;
            *) exit 2 ;;
        esac ;;
    service-plist)
        # Emit a launchd job for the current user. This does not register it.
        case "${2:-}" in
            local) action=activate-local ;;
            shared)
                action=activate-shared
                [ "${#3}" = 36 ] && printf '%s\n' "$3" | grep -Eq '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' || exit 2 ;;
            *) exit 2 ;;
        esac
        tmp=$(mktemp -d)
        trap 'rm -rf "$tmp"' EXIT
        plist="$tmp/activation.plist"
        plutil -create xml1 "$plist"
        plutil -insert Label -string io.github.m1520d.airprint-qa.print "$plist"
        plutil -insert ProgramArguments -array "$plist"
        index=0
        for arg in "$entry" "$action" "$spool" "$port"; do
            plutil -insert "ProgramArguments.$index" -string "$arg" "$plist"
            index=$((index+1))
        done
        plutil -insert Sockets -dictionary "$plist"
        socket_entry() {
            plutil -insert "Sockets.$1" -dictionary "$plist"
            plutil -insert "Sockets.$1.SockNodeName" -string "$2" "$plist"
            plutil -insert "Sockets.$1.SockServiceName" -string "$3" "$plist"
            plutil -insert "Sockets.$1.SockFamily" -string IPv4 "$plist"
            plutil -insert "Sockets.$1.SockType" -string stream "$plist"
            plutil -insert "Sockets.$1.SockProtocol" -string TCP "$plist"
        }
        if [ "$action" = activate-local ]; then
            socket_entry Listener 127.0.0.1 "$port"
        else
            socket_entry Listener 0.0.0.0 "$port"
            txt_record() {
                for item; do
                    printf "\\$(printf '%03o' "${#item}")"
                    printf '%s' "$item"
                done | base64 | tr -d '\n'
            }
            txt=$(txt_record 'txtvers=1' 'qtotal=1' 'rp=ipp/print' 'ty=Lenovo M1520D' \
                'product=(Lenovo M1520D)' "UUID=$3" 'pdl=image/urf,image/pwg-raster' \
                'URF=V1.5,W8,PQ3-4-5,DM1,FN3,IS0-1,MT1-5,OB10,RS600-1200' \
                'Color=F' 'Duplex=T' 'Fax=F' 'Scan=F' 'kind=document')
            plutil -insert LaunchEvents -xml "<dict><key>com.apple.bonjour.registration</key><dict>
<key>m1520d-qa</key><dict><key>Name</key><string>M1520D AirPrint Candidate</string>
<key>RegistrationType</key><string>_ipp._tcp,_universal,_print</string>
<key>Domain</key><string>local.</string><key>Port</key><integer>$port</integer>
<key>InterfaceIndex</key><integer>0</integer><key>TXTRecord</key><data>$txt</data>
</dict></dict></dict>" "$plist"
        fi
        cat "$plist" ;;
    serve)
        mkdir -p "$spool"
        exec "$root/Helpers/m1520d-printer" airprint "$spool" "$port" ;;
    preflight|preflight-rc)
        usb_serial >/dev/null || fail '请只连接一台已开机的 M1520D。'
        lpstat -r >/dev/null
        if [ "$1" = preflight-rc ]; then use_previous_endpoint; fi
        if lpstat -v "$queue" >/dev/null 2>&1; then
            uri=$local_uri
            same_destination && idle && [ -f "$ppd" ] && [ ! -L "$ppd" ] &&
                grep -Fxq "*APScannerModulePath: \"$module\"" "$ppd" ||
                fail '测试队列已占用、处于默认状态或仍有作业。'
        else
            [ ! -e "$ppd" ] && [ ! -L "$ppd" ] || exit 1
        fi ;;
    replace-rc-port)
        $in_place && [ "$#" = 2 ] || exit 2
        backup=$2
        identify || exit 1
        uri=$(cat "$backup/previous-route")
        [ "$uri" = "$rc_uri" ] && same_destination && idle &&
            cmp -s "$ppd" "$backup/previous.ppd" || exit 1
        # Keep the system-generated PPD and the USB scanner identity intact.
        sed -e "s|^\*PrinterUUID: .*|*PrinterUUID: \"$uuid\"|" \
            -e "s|127\.0\.0\.1:18636/|127.0.0.1:$port/|g" \
            "$backup/previous.ppd" > "$backup/next.ppd"
        valid_ppd "$backup/next.ppd" || exit 1
        cupstestppd -q -W translations "$backup/next.ppd"
        same_destination && idle && cmp -s "$ppd" "$backup/previous.ppd" || exit 1
        touch "$backup/changing"
        uri=$local_uri
        lpadmin -p "$queue" -v "$uri" -P "$backup/next.ppd" -o printer-is-shared=false
        same_destination && valid_ppd "$ppd" && cmp -s "$backup/next.ppd" "$ppd" || exit 1 ;;
    create|replace-usb)
        upgrade=false
        if [ "$1" = replace-usb ]; then
            $in_place && [ "$#" = 2 ] || exit 2
            backup=$2
            upgrade=true
        fi
        # Apple's helper produces the same AirPrint PPD as Add Printer here.
        # It is not a public API: fail closed if the OS changes its output.
        identify || exit 1
        if ! $upgrade; then
            if lpstat -v "$queue" >/dev/null 2>&1; then
                check_route && idle || exit 1
                exec /bin/sh "$0" attach
            fi
            [ ! -e "$ppd" ] && [ ! -L "$ppd" ] || exit 1
        fi
        tool=/System/Library/Printers/Libraries/ipp2ppd
        base=/System/Library/Frameworks/ApplicationServices.framework/Frameworks/PrintCore.framework/Resources/AirPrint.ppd
        [ -x "$tool" ] && [ -r "$base" ] || { echo '请通过系统设置使用隔空打印添加测试队列。' >&2; exit 1; }
        tmp=$(mktemp -d)
        trap 'rm -rf "$tmp"' EXIT
        trap 'exit 1' HUP INT TERM
        cp "$base" "$tmp/input.ppd"
        "$tool" "$local_uri" "$tmp/input.ppd" > "$tmp/airprint.ppd"
        valid_ppd "$tmp/airprint.ppd" || exit 1
        for option in Draft Normal High; do
            grep -Fq "*cupsPrintQuality $option:" "$tmp/airprint.ppd" || exit 1
        done
        if $in_place; then
            # Map only known settings. Never copy filter paths from the USB PPD.
            page=A4
            stock=stationery
            quality=Normal
            if $upgrade; then
                previous_default() {
                    awk -v key="*Default$1:" '$1==key {print $2; exit}' "$backup/previous.ppd"
                }
                page=$(previous_default PageSize)
                quality=$(previous_default cupsPrintQuality)
                case "$(previous_default MediaType)" in
                    Stationery) stock=stationery ;;
                    StationeryRecycled) stock=stationery-recycled ;;
                    StationeryHeavyweight) stock=stationery-heavyweight ;;
                    Labels) stock=labels ;;
                    *) exit 1 ;;
                esac
            fi
            case "$page" in A4|Letter|A5|A6|B5|B6|Executive|185x260mm) ;; *) exit 1;; esac
            case "$quality" in Normal|Draft|High) ;; *) exit 1;; esac
            case "$page:$stock" in
                A4:stationery|Letter:stationery|A4:stationery-recycled|Letter:stationery-recycled) binding=DuplexNoTumble ;;
                *) binding=None ;;
            esac
            sed -E -e "s/^\*Default(PageSize|PageRegion|ImageableArea|PaperDimension):.*/\*Default\1: $page/" \
                -e "s/^\*DefaultMediaType:.*/\*DefaultMediaType: $stock/" \
                -e "s/^\*DefaultcupsPrintQuality:.*/\*DefaultcupsPrintQuality: $quality/" \
                -e "s/^\*DefaultDuplex:.*/\*DefaultDuplex: $binding/" "$tmp/airprint.ppd" > "$tmp/defaults"
            mv "$tmp/defaults" "$tmp/airprint.ppd"
            check_defaults() {
                for pair in "Duplex: $binding" "PageSize: $page" "MediaType: $stock" "cupsPrintQuality: $quality"; do
                    grep -Fxq "*Default$pair" "$1" || return 1
                done
            }
            check_defaults "$tmp/airprint.ppd"
        fi
        cupstestppd -q -W translations "$tmp/airprint.ppd"
        # Require a functioning local scheduler before deciding the name is free.
        lpstat -r >/dev/null
        if $upgrade; then
            uri=$(cat "$backup/previous-route")
            same_destination && idle && cmp -s "$ppd" "$backup/previous.ppd" || exit 1
            touch "$backup/changing"
            uri=$local_uri
            lpadmin -p "$queue" -v "$uri" -P "$tmp/airprint.ppd" -o printer-is-shared=false
            same_destination && valid_ppd "$ppd" || exit 1
            check_defaults "$ppd" || fail '系统未应用新的打印默认值。'
            /bin/sh "$0" attach
            exit 0
        fi
        if lpstat -v "$queue" >/dev/null 2>&1 || [ -e "$ppd" ] || [ -L "$ppd" ]; then exit 1; fi
        uri=$local_uri
        if ! { lpadmin -p "$queue" -D "M1520D AirPrint Candidate" -v "$uri" -P "$tmp/airprint.ppd" -o printer-is-shared=false -E &&
            same_destination && valid_ppd "$ppd" && { ! $in_place || check_defaults "$ppd"; } &&
            /bin/sh "$0" attach; }; then
            if same_destination && idle && valid_ppd "$ppd"; then lpadmin -x "$queue"; fi
            exit 1
        fi ;;
    bound-uri)
        check_route || exit 1
        printf '%s\n' "$uri" ;;
    attach|detach)
        check_route && idle || exit 1
        [ -x "$module/Contents/MacOS/M1520DScanner" ] || exit 1
        [ "$module" = /Applications/M1520D-AirPrint-QA.app/Contents/PlugIns/M1520D-Scanner.app ] || exit 1
        tmp=$(mktemp -d)
        trap 'rm -rf "$tmp"' EXIT
        trap 'exit 1' HUP INT TERM
        cp "$ppd" "$tmp/original"
        sed '/^\*APScannerUUID:/d; /^\*APICADriver:/d; /^\*APScannerModulePath:/d' "$tmp/original" > "$tmp/base"
        cp "$tmp/base" "$tmp/new.ppd"
        if ! cmp -s "$tmp/base" "$tmp/original"; then
            grep -Fxq "*APScannerModulePath: \"$module\"" "$tmp/original" || exit 1
        fi
        if [ "$1" = attach ]; then
            # Keep Apple's generated icon when there is no local Lenovo artwork.
            if [ -f "$queue_icon" ] && [ ! -L "$queue_icon" ] && [ -s "$queue_icon" ]; then
                sed '/^\*APPrinterIconPath:/d' "$tmp/base" > "$tmp/new.ppd"
                printf '*APPrinterIconPath: "%s"\n' "$queue_icon" >> "$tmp/new.ppd"
            fi
            serial=$(usb_serial)
            scanner=$(printf '%.16s' "$serial" | hexdump -ve '/1 "%02X"' |
                awk '{s=$0 "00000000000000000000000000000000"; print substr(s,1,8) "-" substr(s,9,4) "-" substr(s,13,4) "-" substr(s,17,4) "-" substr(s,21,12)}')
            printf '*APScannerUUID: "%s"\n*APICADriver: True\n*APScannerModulePath: "%s"\n' "$scanner" "$module" >> "$tmp/new.ppd"
        fi
        if cmp -s "$tmp/original" "$tmp/new.ppd"; then exit 0; fi
        cupstestppd -q -W translations "$tmp/new.ppd"
        check_route && idle && cmp -s "$ppd" "$tmp/original" || exit 1
        if lpadmin -p "$queue" -P "$tmp/new.ppd" &&
            same_destination && cmp -s "$ppd" "$tmp/new.ppd"; then exit 0; fi
        if ! cmp -s "$ppd" "$tmp/original"; then
            if ! { same_destination && idle &&
                   lpadmin -p "$queue" -P "$tmp/original" &&
                   cmp -s "$ppd" "$tmp/original"; }; then
                trap - EXIT
                echo "无法自动恢复测试队列。已保留原始配置 $tmp/original" >&2
            fi
        fi
        exit 1 ;;
    pages|tone|toner)
        file="$spool/$1.conf"
        if [ "$#" = 1 ]; then
            if [ -f "$file" ]; then cat "$file"; exit; fi
            case "$1" in tone) echo '0 0 0 0';; pages) echo '0 off';; toner) echo auto;; esac
            exit
        fi
        case "$1" in
            pages) [ "$#" = 3 ] || exit 2
                case "$2:$3" in 0:off|0:on|180:off|180:on) ;; *) exit 2;; esac ;;
            tone) [ "$#" = 5 ] || exit 2
                [ "$2" -ge -100 ] && [ "$2" -le 100 ] || exit 2
                for level in "$3" "$4" "$5"; do
                    [ "$level" -ge -3 ] && [ "$level" -le 3 ] || exit 2
                done ;;
            toner) [ "$#" = 2 ] || exit 2
                case "$2" in auto|on|off) ;; *) exit 2;; esac ;;
        esac
        shift
        mkdir -p "$spool"
        tmp=$(mktemp "$file.XXXXXX")
        trap 'rm -f "$tmp"' EXIT
        printf '%s\n' "$*" > "$tmp"
        mv -f "$tmp" "$file" ;;
    *) exit 2 ;;
esac

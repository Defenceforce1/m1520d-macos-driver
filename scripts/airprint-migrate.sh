# Private installer functions, sourced only by the in-place profile.
queue=Lenovo_M1520D_Native
ppd="/etc/cups/ppd/$queue.ppd"
old_label=io.github.m1520d.cups.airprint
old_job="system/$old_label"
old_file="/Library/LaunchDaemons/$old_label.plist"
marker=/var/run/io.github.m1520d.settings.installing
destination=ipp://127.0.0.1:18637/ipp/print
helper="$scripts/queue-helper"

route_uri() {
    route=$(lpstat -v "$queue") || return 1
    route=${route##*：}
    printf '%s\n' "${route##* }"
}

no_jobs() {
    jobs=$(lpstat -W not-completed -o "$queue") && [ -z "$jobs" ]
}

queue_sharing() {
    lpoptions -p "$queue" | tr ' ' '\n' | sed -n 's/^printer-is-shared=//p'
}

prepare_migration() {
    if [ -e /Applications/M1520D-AirPrint-QA.app ] || lpstat -v M1520D_AirPrint_Candidate >/dev/null 2>&1; then
        echo '请先移除独立验收版及其占用的打印服务。' >&2
        exit 1
    fi
    lpstat -r >/dev/null
    kind=new
    if previous=$(route_uri 2>/dev/null); then
        [ -d "$state/previous.app" ] && [ -f "$ppd" ] && [ ! -L "$ppd" ] && no_jobs || exit 1
        case "$previous" in
            'usb://Lenovo/M1520D?'*)
                kind=usb
                serial=$(/bin/sh "$helper" usb-serial)
                [ -n "$serial" ] && [ "$(printf '%s\n' "${previous#*\?}" | tr '&' '\n' | sed -n 's/^serial=//p')" = "$serial" ] ||
                    { echo '原队列与当前 USB 设备不匹配。' >&2; exit 1; }
                grep -Fq " $app/Contents/Helpers/m1520d-cups-filter\"" "$ppd" &&
                    grep -Fxq "*APScannerModulePath: \"$module\"" "$ppd" || exit 1 ;;
            "$destination") kind=airprint ;;
            ipp://127.0.0.1:18636/ipp/print)
                # Only RC1 and RC2 shared the QA endpoint under the daily ID.
                info="$state/previous.app/Contents/Info.plist"
                [ "$(plutil -extract CFBundleShortVersionString raw "$info")" = 1.0.0 ] || exit 1
                case "$(plutil -extract CFBundleVersion raw "$info")" in
                    39|40) kind=rc-port ;;
                    *) exit 1 ;;
                esac ;;
            *) exit 1 ;;
        esac
        cp "$ppd" "$state/previous.ppd"
        echo "$previous" > "$state/previous-route"
        sharing=$(queue_sharing)
        case "$sharing" in true|false) echo "$sharing" > "$state/sharing" ;; *) exit 1;; esac
    fi
    case "$kind" in
        rc-port) [ "$sharing" = false ] || exit 1
            /bin/sh "$helper" preflight-rc ;;
        new|airprint) /bin/sh "$helper" preflight ;;
    esac
    echo "$kind" > "$state/kind"
    [ ! -L "$old_file" ] && [ ! -L "$marker" ] || exit 1
    if [ -e "$old_file" ]; then
        [ "$kind" = usb ] && [ -f "$old_file" ] &&
            [ "$(plutil -extract Label raw "$old_file")" = "$old_label" ] &&
            [ "$(plutil -extract ProgramArguments.3 raw "$old_file")" = m1520d-airprint ] &&
            [ "$(plutil -extract ProgramArguments.4 raw "$old_file")" = "$queue" ] || exit 1
        cp -p "$old_file" "$state/old.plist"
    fi
    if live=$(launchctl print "$old_job" 2>/dev/null); then
        [ -f "$state/old.plist" ] && printf '%s\n' "$live" |
            sed -n 's/^[[:space:]]*path = //p' | grep -Fxq "$old_file" || exit 1
        touch "$state/loaded"
    fi
    # The legacy registration checks the timestamp before starting cleanup.
    if [ -f "$state/old.plist" ]; then touch "$marker"; fi
}

migrate_queue() {
    if [ -f "$state/old.plist" ]; then
        cmp -s "$old_file" "$state/old.plist"
        if [ -f "$state/loaded" ]; then launchctl bootout "$old_job"; fi
        rm "$old_file"
    fi
    kind=$(cat "$state/kind")
    if [ "$kind" = usb ] || [ "$kind" = rc-port ]; then
        [ "$(queue_sharing)" = "$(cat "$state/sharing")" ] || exit 1
        /bin/sh "$helper" "replace-$kind" "$state"
        [ "$(queue_sharing)" = false ] || exit 1
    else
        /bin/sh "$helper" create
    fi
    if [ -f "$state/old.plist" ]; then rm -f "$marker"; fi
}

undo_migration() {
    if [ -f "$state/changing" ]; then
        previous=$(cat "$state/previous-route")
        current=$(route_uri) && no_jobs || return 1
        case "$current" in "$destination"|"$previous") ;; *) return 1;; esac
        lpadmin -p "$queue" -v "$previous" -P "$state/previous.ppd" \
            -o "printer-is-shared=$(cat "$state/sharing")" &&
            [ "$(route_uri)" = "$previous" ] && cmp -s "$ppd" "$state/previous.ppd" || {
                echo '恢复原队列失败，请保留安装记录。' >&2
                return 1
            }
    fi
}

restore_legacy() {
    if [ -f "$state/old.plist" ]; then
        if [ ! -e "$old_file" ] && [ ! -L "$old_file" ]; then
            cp -p "$state/old.plist" "$old_file" || return 1
        fi
        if [ -f "$state/loaded" ] && ! launchctl print "$old_job" >/dev/null 2>&1; then
            cmp -s "$old_file" "$state/old.plist" && launchctl bootstrap system "$old_file" || return 1
        fi
        rm -f "$marker"
    fi
}

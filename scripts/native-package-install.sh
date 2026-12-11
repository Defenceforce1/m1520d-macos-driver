#!/bin/sh
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH LC_ALL=C
unset CUPS_SERVER IPP_PORT

phase=$1
profile=$2
target=$3
[ "$(id -u)" = 0 ] && [ "$target" = / ]
case "$profile" in
    native)
        app=/Applications/M1520D.app
        name='Lenovo M1520D'
        queue=Lenovo_M1520D_Native
        bundle_id=io.github.m1520d.settings
        ;;
    test)
        app='/Applications/M1520D-Install-Test.app'
        name='Lenovo M1520D Install Test'
        queue=Lenovo_M1520D_Install_Test
        bundle_id=io.github.m1520d.settings.install-test
        ;;
    *) exit 2 ;;
esac
state=$(dirname "$0")/install-state
module="$app/Contents/PlugIns/M1520D-Scanner.app"
scanner_link="/Library/Image Capture/Devices/$bundle_id.ica.app"
ppd="/etc/cups/ppd/$queue.ppd"
queue_icon="/Library/Printers/$bundle_id.icns"
filter="$app/Contents/Helpers/m1520d-cups-filter"
legacy_route=ipp://127.0.0.1:18631/ipp/print
marker="/var/run/$bundle_id.installing"
registration=/Library/LaunchDaemons/io.github.m1520d.cups.airprint.plist
service=system/io.github.m1520d.cups.airprint

discover_usb() {
    lpinfo --include-schemes usb -v | sed -n 's|^direct \(usb://Lenovo/M1520D?[^[:space:]]*\)$|\1|p'
}

# lpstat can localize its prefix even in the C locale.
queue_uri() {
    case "$1" in *://*://*) return 1 ;; esac
    value=${1##*：}
    printf '%s\n' "${value##* }"
}

# Compare the complete decoded serial; keep the original URI for CUPS and rollback.
usb_serial() {
    printf '%s\n' "$1" | awk '
        BEGIN { digits = "0123456789ABCDEF" }
        NR != 1 || !/^usb:\/\/Lenovo\/M1520D\?/ || /[[:space:]#]/ { exit 1 }
        {
            sub(/^[^?]*\?/, "")
            n = split($0, fields, "&")
            for (i = 1; i <= n; i++) {
                if (fields[i] !~ /^serial=/) continue
                if (++seen != 1) exit 1
                value = substr(fields[i], 8)
                for (j = 1; j <= length(value); j++) {
                    c = substr(value, j, 1)
                    if (c == "%") {
                        pair = toupper(substr(value, j+1, 2))
                        if (pair !~ /^[0-9A-F][0-9A-F]$/) exit 1
                        byte = 16*(index(digits, substr(pair, 1, 1))-1) + index(digits, substr(pair, 2, 1))-1
                        if (byte < 32 || byte == 127) exit 1
                        c = sprintf("%c", byte)
                        j += 2
                    } else if (c !~ /^[A-Za-z0-9._~-]$/) exit 1
                    serial = serial c
                }
            }
            if (!length(serial)) exit 1
            print serial
        }'
}

fail() {
    printf '%s\n' "$1" >&2
    exit 1
}

case "$phase" in
    preinstall)
        usb=$(discover_usb)
        serial=$(usb_serial "$usb") ||
            fail '请只连接一台已开机的 M1520D，再重新运行安装器。'
        if [ -e "$scanner_link" ] || [ -L "$scanner_link" ]; then
            [ -L "$scanner_link" ] && [ "$(readlink "$scanner_link")" = "$module" ] ||
                fail '扫描仪注册路径已被其他软件使用。'
        fi
        if [ -e "$app" ] || [ -L "$app" ]; then
            [ ! -L "$app" ] &&
                [ "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist" 2>/dev/null)" = "$bundle_id" ] ||
                fail '应用程序文件夹中的目标名称已被其他软件使用。'
        fi
        original_route=
        if route=$(lpstat -v "$queue" 2>/dev/null); then
            route=$(queue_uri "$route") || fail '同名打印队列已被其他驱动使用。'
            case "$route" in
                "$legacy_route")
                    [ "$profile" = native ] || fail '同名打印队列已被其他驱动使用。'
                    original_route=$legacy_route
                    ;;
                'usb://Lenovo/M1520D?'*)
                    grep -Fq " $filter\"" "$ppd" || fail '同名打印队列已被其他驱动使用。'
                    bound=$(usb_serial "$route") && [ "$bound" = "$serial" ] ||
                        fail '同名队列已绑定到其他设备。若要更换机器，请先处理该队列的待打印作业，再移除旧队列并重新安装。'
                    original_route=$route ;;
                *) fail '同名打印队列已被其他驱动使用。' ;;
            esac
            jobs=$(lpstat -W not-completed -o "$queue") || fail '无法读取打印队列的作业状态。'
            [ -z "$jobs" ] || fail '请等打印队列中的作业完成后再安装。'
            [ -r "$ppd" ] || fail '无法备份现有打印队列。'
        fi
        mkdir -m 700 "$state"
        if [ -L "$queue_icon" ] || { [ -e "$queue_icon" ] && [ ! -f "$queue_icon" ]; }; then
            fail '打印队列图标位置已被其他文件占用。'
        fi
        if [ -f "$queue_icon" ]; then
            [ -n "$original_route" ] || [ -d "$app" ] || pkgutil --pkg-info "$bundle_id" >/dev/null 2>&1 ||
                fail '打印队列图标位置已被其他文件占用。'
            cp -p "$queue_icon" "$state/previous.icns"
        fi
        printf '%s\n' "$usb" > "$state/usb"
        if [ -n "$original_route" ]; then
            cp "$ppd" "$state/previous.ppd"
            printf '%s\n' "$original_route" > "$state/previous-route"
            sharing=$(lpoptions -p "$queue" | tr ' ' '\n' | sed -n 's/^printer-is-shared=//p')
            case "$sharing" in true|false) ;; *) fail '无法读取打印队列的共享状态。' ;; esac
            printf '%s\n' "$sharing" > "$state/previous-sharing"
        fi
        if [ "$profile" = native ]; then
            [ ! -L "$registration" ] || fail 'AirPrint 注册路径已被其他文件占用。'
            if [ -e "$registration" ]; then
                [ -f "$registration" ] &&
                    [ "$(plutil -extract Label raw "$registration")" = "${service#system/}" ] &&
                    [ "$(plutil -extract ProgramArguments.3 raw "$registration")" = m1520d-airprint ] ||
                    fail 'AirPrint 注册路径已被其他服务占用。'
                cp -p "$registration" "$state/previous.plist"
            fi
            if launchctl print "$service" >/dev/null 2>&1; then
                [ -f "$state/previous.plist" ] || fail '无法备份已有 AirPrint 注册。'
                touch "$state/previous-loaded"
            fi
        fi
        if [ -L "$scanner_link" ]; then touch "$state/previous-link"; fi
        if [ -d "$app" ]; then /usr/bin/ditto "$app" "$state/previous.app"; fi
        touch "$state/prepared"
        touch "$marker"
        ;;
    postinstall)
        [ -f "$state/prepared" ] || fail '无法读取安装预检结果。'
        queue_modified=false
        enabled_system_sharing=false
        registered=false
        rollback() {
            result=$?
            set +e
            [ "$result" -ne 0 ] || { rm -f "$marker"; return 0; }
            if $enabled_system_sharing; then cupsctl --no-share-printers; fi
            if $registered; then
                launchctl bootout "$service" 2>/dev/null || true
                if [ -f "$state/previous.plist" ]; then
                    cp -p "$state/previous.plist" "$registration"
                    if [ -f "$state/previous-loaded" ]; then launchctl bootstrap system "$registration"; fi
                else
                    rm -f "$registration"
                fi
            fi
            if [ -f "$state/previous.icns" ]; then
                mv -f "$state/previous.icns" "$queue_icon"
            else
                rm -f "$queue_icon"
            fi
            if $queue_modified; then
                if [ -f "$state/previous.ppd" ]; then
                    lpadmin -p "$queue" -v "$(cat "$state/previous-route")" -P "$state/previous.ppd" \
                        -o "printer-is-shared=$(cat "$state/previous-sharing")" || true
                else
                    lpadmin -x "$queue" || true
                fi
            fi
            if [ ! -e "$state/previous-link" ] && [ -L "$scanner_link" ] &&
                [ "$(readlink "$scanner_link")" = "$module" ]; then rm -f "$scanner_link"; fi
            if [ -d "$app" ] && [ ! -L "$app" ] &&
                [ "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist" 2>/dev/null)" = "$bundle_id" ]; then
                if [ -d "$state/previous.app" ]; then
                    # Stage on the Applications volume before moving the installed app.
                    restore=$(mktemp -d "$(dirname "$app")/.m1520d-restore.XXXXXXXX")
                    if [ -n "$restore" ] && /usr/bin/ditto "$state/previous.app" "$restore/previous.app" &&
                        mv "$app" "$restore/new.app"; then
                        if mv "$restore/previous.app" "$app"; then
                            rm -rf "$restore"
                        else
                            mv "$restore/new.app" "$app"
                            echo "回滚未完成，原程序备份位于 $restore/previous.app" >&2
                        fi
                    fi
                else
                    rm -rf "$app"
                fi
            fi
            rm -f "$marker"
        }
        trap rollback EXIT
        trap 'exit 1' HUP INT TERM
        codesign --verify --deep --strict "$app" || fail '安装后的设置 App 签名校验失败。'
        [ -L "$scanner_link" ] && [ "$(readlink "$scanner_link")" = "$module" ] ||
            fail '没有找到指向扫描模块的系统链接。'
        [ -x "$filter" ] && [ -e "$module/Contents/MacOS/M1520DScanner" ] ||
            fail '安装后的打印滤镜或扫描模块缺失。'
        saved_serial=$(usb_serial "$(cat "$state/usb")")
        usb=$(discover_usb)
        serial=$(usb_serial "$usb") && [ "$serial" = "$saved_serial" ] || fail '安装时 USB 连接发生变化，请重新连接后再试。'
        # macOS identifies this USB scanner by the first 16 bytes of its serial.
        uuid=$(printf '%.16s' "$serial" | hexdump -ve '/1 "%02X"' |
            awk '{s=$0 "00000000000000000000000000000000"; print substr(s,1,8) "-" substr(s,9,4) "-" substr(s,13,4) "-" substr(s,17,4) "-" substr(s,21,12)}')
        configured="$state/M1520D.ppd"
        sed "s|/Applications/M1520D.app/Contents/Helpers/m1520d-cups-filter|$filter|g" \
            "$app/Contents/Resources/M1520D.ppd" > "$configured"
        printf '*APScannerUUID: "%s"\n*APICADriver: True\n*APScannerModulePath: "%s"\n' "$uuid" "$module" >> "$configured"
        icon="$app/Contents/Resources/M1520D.icns"
        if [ -f "$icon" ] && [ -r "$icon" ]; then
            # CUPS requires a root-owned data file with no executable bits. The OEM
            # ICNS is commonly 0755. Keep the original and the signed App intact.
            install -S -o root -g wheel -m 0644 "$icon" "$queue_icon"
            printf '*APPrinterIconPath: "%s"\n' "$queue_icon" >> "$configured"
        else
            rm -f "$queue_icon"
        fi
        if ! cupstestppd -q "$configured"; then
            cupstestppd -v "$configured" >&2 || true
            fail '打印队列配置未通过 macOS 校验。'
        fi
        sharing=false
        if [ -f "$state/previous-sharing" ] && [ "$(cat "$state/previous-sharing")" = true ]; then sharing=true; fi
        queue_modified=true
        lpadmin -p "$queue" -D "$name" -v "$usb" -P "$configured" -o "printer-is-shared=$sharing" -E ||
            fail 'macOS 未能注册打印队列。'
        if [ -f "$queue_icon" ]; then
            grep -Fqx "*APPrinterIconPath: \"$queue_icon\"" "$ppd" ||
                fail 'macOS 未保存打印队列图标。'
        fi
        route=$(lpstat -v "$queue") && route=$(queue_uri "$route") &&
            bound=$(usb_serial "$route") && [ "$bound" = "$serial" ] ||
            fail '打印队列未绑定到预期的 USB 设备。'
        if [ "$profile" = native ]; then
            setup="$app/Contents/Resources/setup.sh"
            mode=$(/bin/sh "$setup" session-mode)
            console_user=$(stat -f '%Su' /dev/console)
            console_uid=$(stat -f '%u' /dev/console)
            if [ "$console_uid" -gt 0 ] && [ "$console_user" != _mbsetupuser ]; then
                if [ -f "$state/previous-route" ] && [ "$(cat "$state/previous-route")" = "$legacy_route" ]; then
                    legacy_mode=$(sudo -H -u "$console_user" /bin/sh -c '
                        config="$HOME/Library/Application Support/Lenovo M1520D Native/session-mode"
                        if [ -f "$config" ]; then /bin/cat "$config"; fi')
                    if [ "$legacy_mode" = airprint ]; then mode=airprint; fi
                fi
            fi
            if [ "$console_uid" -gt 0 ] && [ "$console_user" != _mbsetupuser ]; then
                if [ ! -f "$state/previous-route" ] || [ "$(cat "$state/previous-route")" = "$legacy_route" ]; then
                    set -f
                    for group in tone pages toner; do
                        if ! values=$(sudo -H -u "$console_user" /bin/sh "$setup" legacy-defaults "$group"); then
                            echo "无法读取旧设置，沿用队列默认值：$group" >&2
                            continue
                        fi
                        [ -n "$values" ] || continue
                        set -- $values
                        case "$group:$#" in tone:4|pages:2|toner:1) ;; *) continue ;; esac
                        status=0
                        /bin/sh "$setup" "$group" "$@" || status=$?
                        case "$status" in
                            0) ;;
                            2) echo "跳过无效的旧设置：$group" >&2 ;;
                            *) fail "未能迁移打印设置：$group" ;;
                        esac
                    done
                fi
                launchctl asuser "$console_uid" sudo -H -u "$console_user" /bin/sh \
                    "$setup" native-migrate
            fi
            # Apply network access only after the remaining migration steps succeed.
            if [ ! -e "$state/previous.plist" ] && [ ! -d "$state/previous.app" ] &&
                { [ ! -f "$state/previous-route" ] || [ "$(cat "$state/previous-route")" != "$legacy_route" ]; }; then
                status=0
                /bin/sh "$setup" session-mode airprint || status=$?
                if [ "$status" = 4 ]; then
                    enabled_system_sharing=true
                    if cupsctl --share-printers; then
                        status=0
                        /bin/sh "$setup" session-mode airprint || status=$?
                    fi
                fi
                if [ "$status" != 0 ]; then
                    if $enabled_system_sharing; then
                        cupsctl --no-share-printers
                        enabled_system_sharing=false
                    fi
                    echo 'AirPrint 未能自动开启，保留本机 USB 打印和扫描。' >&2
                    /bin/sh "$setup" session-mode serve
                fi
            else
                status=0
                /bin/sh "$setup" session-mode "$mode" || status=$?
                if [ "$mode" = airprint ] && { [ "$status" = 3 ] || [ "$status" = 4 ]; }; then
                    /bin/sh "$setup" session-mode serve
                elif [ "$status" != 0 ]; then
                    exit "$status"
                fi
            fi
            registered=true
        fi
        rm -f "$marker"
        trap - EXIT HUP INT TERM
        # Keep isolated test installs entirely free of jobs on a USB queue.
        if [ "$profile" = native ]; then
            printf '#CUPS-COMMAND\nReportLevels\n' |
                lp -d "$queue" -t 'M1520D ReportLevels' -o job-sheets=none \
                    -o document-format=application/vnd.cups-command || true
        fi
        ;;
    *) exit 2 ;;
esac

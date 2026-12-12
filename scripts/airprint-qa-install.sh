#!/bin/sh
# CUPS changes use the installer's private
# script. The network endpoint and its persistent data belong to the GUI user.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH LC_ALL=C
unset CUPS_SERVER IPP_PORT
umask 077
[ "$2" = airprint-qa ] && [ "$3" = / ] && [ "$(id -u)" = 0 ] || exit 2
id=io.github.m1520d.airprint-qa
app=/Applications/M1520D-AirPrint-QA.app
module="$app/Contents/PlugIns/M1520D-Scanner.app"
link="/Library/Image Capture/Devices/$id.ica.app"
icon="/Library/Printers/$id.icns"
original="/Library/Printers/Lenovo/Icons/Lenovo CMFP.icns"
setup="$app/Contents/Resources/setup.sh"
scripts=$(CDPATH= cd -- "$(dirname "$0")" && pwd -P)
state="$scripts/qa-state"
in_place=false
if $in_place; then . "$scripts/migration"; fi
console_uid=$(stat -f %u /dev/console)
console_user=$(stat -f %Su /dev/console)

console_ready() {
    [ "$console_uid" -gt 0 ] && [ "$console_user" != _mbsetupuser ] &&
        [ "$(id -u "$console_user")" = "$console_uid" ] &&
        launchctl print "gui/$console_uid" >/dev/null
}

as_user() {
    launchctl asuser "$console_uid" sudo -n -H -u "#$console_uid" /bin/sh "$setup" "$@"
}

candidate() {
    [ -d "$app" ] && [ ! -L "$app" ] &&
        [ "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = "$id" ]
}

rollback() {
    set +e
    if $in_place; then undo_migration || return; fi
    if [ -f "$state/previous.icns" ]; then
        install -S -m 0644 "$state/previous.icns" "$icon"
    elif [ -f "$icon" ] && [ ! -L "$icon" ]; then
        rm -f "$icon"
    fi
    if [ "$session" = created ]; then
        as_user revert-session || { echo '无法安全撤回验收服务，已保留其程序。' >&2; return; }
    fi
    if $in_place && [ -f "$state/user-prepared" ]; then as_user undo-user; fi
    if [ ! -e "$state/had-link" ] && [ -L "$link" ] && [ "$(readlink "$link")" = "$module" ]; then
        rm -f "$link"
    fi
    if candidate; then
        restore=$(mktemp -d "$(dirname "$app")/.m1520d-qa.XXXXXXXX") || return
        if [ -d "$state/previous.app" ]; then
            ditto "$state/previous.app" "$restore/previous.app" || return
        fi
        mv "$app" "$restore/new.app" || return
        if [ -d "$restore/previous.app" ] && ! mv "$restore/previous.app" "$app"; then
            mv "$restore/new.app" "$app"
            echo "上个验收版本保存在 $restore" >&2
            return
        fi
        rm -rf "$restore"
    fi
    if $in_place; then restore_legacy; fi
}

case "$1" in
    preinstall)
        console_ready || { echo '请在登录 Mac 后安装。' >&2; exit 1; }
        mkdir "$state"
        if [ -e "$app" ] || [ -L "$app" ]; then
            candidate || exit 1
            ditto "$app" "$state/previous.app"
        fi
        if [ -e "$link" ] || [ -L "$link" ]; then
            [ -L "$link" ] && [ "$(readlink "$link")" = "$module" ] || exit 1
            touch "$state/had-link"
        fi
        [ ! -L "$icon" ] || exit 1
        if [ -e "$icon" ]; then
            [ -f "$icon" ] && [ -d "$state/previous.app" ] || exit 1
            cp -p "$icon" "$state/previous.icns"
        fi
        if $in_place; then
            prepare_migration
        else
            /bin/sh "$scripts/queue-helper" preflight
        fi
        echo "$console_uid" > "$state/uid" ;;
    postinstall)
        [ -f "$state/uid" ] || exit 1
        session=none
        trap rollback EXIT
        trap 'exit 1' HUP INT TERM
        console_ready && [ "$console_uid" = "$(cat "$state/uid")" ] || exit 1
        candidate && [ "$(readlink "$link")" = "$module" ] &&
        [ "$(plutil -extract CFBundleIdentifier raw "$module/Contents/Info.plist")" = "$id.ica" ] &&
        [ -x "$module/Contents/MacOS/M1520DScanner" ] &&
        [ -x "$module/Contents/MacOS/m1520d-capture" ] &&
        [ -f "$module/Contents/Resources/DeviceMatchingInfo.plist" ] &&
        [ -x "$app/Contents/Helpers/m1520d-printer" ] &&
        codesign --verify --deep --strict "$app" || exit 1
        # CUPS expects a non-executable icon. Do not chmod the original or
        # change the signed app. The package contains only an empty receipt file.
        [ ! -L "$icon" ] && [ -f "$icon" ] || exit 1
        if [ -f "$original" ] && [ ! -L "$original" ] && [ -r "$original" ] &&
           [ "$(head -c 4 "$original")" = icns ]; then
            install -S -m 0644 "$original" "$icon"
        elif [ -s "$state/previous.icns" ]; then
            install -S -m 0644 "$state/previous.icns" "$icon"
        else
            rm -f "$icon"
        fi
        if $in_place; then
            as_user prepare-user "$(cat "$state/kind")"
            touch "$state/user-prepared"
        fi
        session=$(as_user install-session)
        case "$session" in created|existing) ;; *) exit 1 ;; esac
        if $in_place; then
            migrate_queue
        else
            /bin/sh "$scripts/queue-helper" create
        fi
        trap - EXIT HUP INT TERM
        if $in_place; then
            as_user commit-user || echo '打印队列已就绪，未能清除设置迁移备份。' >&2
        fi ;;
    *) exit 2 ;;
esac

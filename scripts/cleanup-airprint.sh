#!/bin/sh
# Post-removal cleanup for the 1.0 AirPrint package. Run as the installing
# user. Never run this script as root or execute anything from the old App.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH LC_ALL=C
unset CUPS_SERVER IPP_PORT CUPS_USER
case "$#:$*" in
    0:|1:--check) remove=false ;;
    1:--remove) remove=true ;;
    *) echo '用法：cleanup-airprint.sh [--check | --remove]' >&2; exit 2 ;;
esac
stop() { echo "已停止。$1" >&2; exit 1; }
uid=$(id -u)
[ "$uid" != 0 ] && [ "$uid" = "$(stat -f %u /dev/console)" ] ||
    stop '请用安装时登录的账户运行，不要在命令前加 sudo。'
app=/Applications/M1520D.app
printer="$app/Contents/Helpers/m1520d-printer"
id=io.github.m1520d.settings
label=io.github.m1520d.airprint.print
agent="$HOME/Library/LaunchAgents/$label.plist"
service="gui/$uid/$label"
folder="$HOME/Library/Application Support/M1520D AirPrint"
entry="$folder/领像 M1520D 隔空打印"
spool="$folder/spool"
pdf="$HOME/Library/PDF Services/M1520D 本次打印.app"
queue=Lenovo_M1520D_Native
ppd="/etc/cups/ppd/$queue.ppd"
scanner="/Library/Image Capture/Devices/$id.ica.app"
module="$app/Contents/PlugIns/M1520D-Scanner.app"
icon="/Library/Printers/$id.icns"

present() { [ -e "$1" ] || [ -L "$1" ]; }
check_link() {
    if present "$1"; then
        [ -L "$1" ] && [ "$(readlink "$1")" = "$2" ] || stop "链接不属于该版本，保留 $1"
    fi
}
check_queue() {
    has_queue=false
    if route=$(lpstat -v "$queue" 2>/dev/null); then
        route=${route##*：}
        case "${route##* }" in
            ipp://127.0.0.1:1863[67]/ipp/print) ;;
            *) stop '打印队列指向其他设备。' ;;
        esac
        [ -f "$ppd" ] && [ ! -L "$ppd" ] &&
            grep -Fxq '*APAirPrint: True' "$ppd" &&
            grep -Fxq '*ModelName: "Lenovo M1520D"' "$ppd" &&
            grep -Fxq "*APScannerModulePath: \"$module\"" "$ppd" || stop '无法核实原生隔空打印队列。'
        jobs=$(lpstat -W not-completed -o "$queue") && [ -z "$jobs" ] ||
            stop '队列里还有作业或无法读取状态。请先处理作业。'
        has_queue=true
    else
        names=$(lpstat -e) || stop '无法读取打印队列。'
        if present "$ppd" || printf '%s\n' "$names" | grep -Fxq "$queue"; then
            stop '队列信息不完整，保留现状。'
        fi
    fi
}
check_state() {
    if $remove && present "$app"; then stop 'App 仍在应用程序目录。请先完成作业、退出并移除 App。'; fi
    has_receipt=false
    if receipt=$(pkgutil --pkg-info "$id" 2>/dev/null); then
        printf '%s\n' "$receipt" | grep -Eq '^version: 1\.0\.[0-3]\.[0-9]+$' ||
            stop '安装收据属于其他版本。'
        has_receipt=true
    fi
    for dir in "$folder" "$spool" "$HOME/Library/LaunchAgents" "$HOME/Library/PDF Services"; do
        [ ! -L "$dir" ] || stop "目录是符号链接，保留 $dir"
    done
    check_link "$entry" "$printer"
    check_link "$pdf" "$app"
    check_link "$scanner" "$module"
    if present "$icon"; then
        [ -f "$icon" ] && [ ! -L "$icon" ] && { [ ! -s "$icon" ] || [ "$(head -c 4 "$icon")" = icns ]; } ||
            stop '队列图标类型不匹配。'
    fi
    if present "$spool/.install"; then stop '存在未完成的安装事务。'; fi
    if present "$spool"; then
        [ -d "$spool" ] && [ -r "$spool" ] && [ -x "$spool" ] || stop '无法读取打印缓存。'
        for dir in "$spool"/queue-*; do
            if ! present "$dir"; then continue; fi
            [ "$dir" = "$spool/queue-1" ] && [ -d "$dir" ] && [ ! -L "$dir" ] &&
                [ -r "$dir" ] && [ -x "$dir" ] && [ "$(stat -f %u "$dir")" = "$uid" ] ||
                stop '无法确认打印缓存归属。'
            # Never mistake a document, symlink, nested item or malformed
            # name for the terminal output marker. Check hidden files too.
            for item in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
                if ! present "$item"; then continue; fi
                [ -f "$item" ] && [ ! -L "$item" ] && [ "$(stat -f %u "$item")" = "$uid" ] ||
                    stop '缓存中存在未知文件或链接。'
                case "${item##*/}" in
                    sequence) ;;
                    000000000.out) stop '无效的作业编号。' ;;
                    [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9].out) ;;
                    *) stop '隔空打印缓存里还有文档或未完成的作业。' ;;
                esac
            done
        done
    fi
    check_queue
    if present "$agent"; then
        [ -f "$agent" ] && [ ! -L "$agent" ] &&
            [ "$(plutil -extract Label raw "$agent")" = "$label" ] &&
            [ "$(plutil -extract ProgramArguments.1 raw "$agent")" = activate-shared ] &&
            [ "$(plutil -extract ProgramArguments.2 raw "$agent")" = "$spool" ] ||
            stop '注册文件与当前用户的打印服务不匹配。'
        case "$(plutil -extract ProgramArguments.0 raw "$agent")" in
            "$printer"|"$entry") ;; *) stop '注册指向了其他程序。' ;;
        esac
    fi
    loaded=false
    if live=$(launchctl print "$service" 2>/dev/null); then
        printf '%s\n' "$live" | sed -n 's/^[[:space:]]*path = //p' | grep -Fxq "$agent" ||
            stop '当前服务来自其他位置。'
        if printf '%s\n' "$live" | grep -Eq '^[[:space:]]*pid = [0-9]+'; then
            stop '打印服务正在运行，请等它空闲退出。'
        fi
        loaded=true
    else
        launchctl print "gui/$uid" >/dev/null 2>&1 || stop '无法读取登录会话。'
    fi
    if $has_queue || present "$scanner" || present "$icon" || $has_receipt; then
        if ! present "$agent" && ! present "$entry" && ! present "$spool/queue-1/sequence"; then
            stop '当前账户缺少 1.0 安装记录，请切换回安装时的账户。'
        fi
    fi
}
check_state
if $has_queue; then echo "已确认原生隔空打印队列 $queue"; fi
if $loaded; then echo '已加载「领像 M1520D 隔空打印」。'; fi
if $has_receipt; then echo '已找到 1.0 安装收据。'; fi
for file in "$agent" "$entry" "$pdf" "$scanner" "$icon"; do
    if present "$file"; then printf '%s\n' "$file"; fi
done
if ! $remove; then echo '仅检查，未更改任何文件或队列。'; exit 0; fi
if $has_queue || present "$scanner" || present "$icon" || $has_receipt; then
    sudo -v
    check_state
fi
if $loaded; then launchctl bootout "$service"; fi
check_state
if $loaded; then stop '服务尚未停止。'; fi
# Only after bootout and final idle check. Keep preferences and sequence.
for item in "$spool"/queue-1/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9].out; do
    if present "$item"; then unlink "$item"; fi
done
if $has_queue; then sudo /usr/sbin/lpadmin -x "$queue"; fi
if present "$scanner"; then sudo /bin/unlink "$scanner"; fi
if present "$icon"; then sudo /bin/unlink "$icon"; fi
if $has_receipt; then sudo /usr/sbin/pkgutil --forget "$id"; fi
for file in "$agent" "$entry" "$pdf"; do
    if present "$file"; then unlink "$file"; fi
done
echo '已移除可确认归属的 1.0 注册与队列。用户偏好、日志和扫描文件均保留。'

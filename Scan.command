#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
if [ "$(uname -m)" != arm64 ]; then
    echo '此扫描服务需要 Apple 芯片 Mac。' >&2
    exit 1
fi
if launchctl print "gui/$(id -u)/io.github.m1520d.scanner" >/dev/null 2>&1; then
    exec "$root/scripts/setup.sh" scan-status
fi
if [ ! -x "$root/build/m1520d-scan-service" ] || [ ! -x "$root/build/m1520d-capture" ]; then
    echo '请先在项目目录运行 make deps 和 make scan，或使用已编译的扫描包。' >&2
    exit 1
fi
printf '%s\n' '请打开「图像捕捉」，选择 Lenovo M1520D Native Scanner。' \
    '扫描时保持此窗口打开。按 Control-C 可停止服务。'
exec "$root/build/m1520d-scan-service"

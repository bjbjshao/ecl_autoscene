#!/system/bin/sh
# 开机：先确保官方档 → 带看护启动守护进程（异常退出 30 秒后重启）
MODDIR=${0%/*}; [ "$MODDIR" = "$0" ] && MODDIR=.
MODDIR=$(cd "$MODDIR" 2>/dev/null && pwd || echo "$MODDIR")
ROOT=${ECL_ROOT:-}
DATA=$ROOT/data/adb/ecl_autoscene

while [ "$(getprop sys.boot_completed)" != "1" ]; do
    sleep 2
done

mkdir -p "$DATA" 2>/dev/null
chmod 755 "$MODDIR"/*.sh "$MODDIR"/bin/* 2>/dev/null
[ -f "$DATA/config.conf" ] || cp -f "$MODDIR/config.conf" "$DATA/config.conf" 2>/dev/null

# 尽早切回官方，避免上次异常断电后开机等待期残留极速配置
sh "$MODDIR/switch.sh" official

# 有 disable 文件就不启动，保持官方
[ -f "$DATA/disable" ] && exit 0

sleep 20

# 防重复拉起看护循环
if [ -f "$DATA/service.pid" ]; then
    _old=$(cat "$DATA/service.pid" 2>/dev/null)
    if [ -n "$_old" ] && kill -0 "$_old" 2>/dev/null; then
        if [ ! -r "/proc/$_old/cmdline" ] || tr '\0' ' ' < "/proc/$_old/cmdline" 2>/dev/null | grep -qF "service.sh"; then
            exit 0
        fi
    fi
fi

(
    while [ -d "$DATA" ]; do
        sh "$MODDIR/daemon.sh"
        sleep 30
    done
) </dev/null >/dev/null 2>&1 &
echo $! > "$DATA/service.pid" 2>/dev/null
exit 0

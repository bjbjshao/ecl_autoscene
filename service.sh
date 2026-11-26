#!/system/bin/sh
# 开机：先确保官方档 → 带看护启动守护进程（异常退出 30 秒后重启）
MODDIR=${0%/*}; [ "$MODDIR" = "MODDIR=${0%/*}" ] && MODDIR=.
ROOT=${ECL_ROOT:-}
DATA=$ROOT/data/adb/ecl_autoscene

while [ "$(getprop sys.boot_completed)" != "1" ]; do
    sleep 2
done
sleep 20

mkdir -p "$DATA" 2>/dev/null
chmod 755 "$MODDIR"/*.sh "$MODDIR"/bin/* 2>/dev/null
[ -f "$DATA/config.conf" ] || cp -f "$MODDIR/config.conf" "$DATA/config.conf" 2>/dev/null

# 有 disable 文件就不启动，保持官方
[ -f "$DATA/disable" ] && exit 0

sh "$MODDIR/switch.sh" official

(
    while [ -d "$DATA" ]; do
        sh "$MODDIR/daemon.sh"
        sleep 30
    done
) >/dev/null 2>&1 &
exit 0
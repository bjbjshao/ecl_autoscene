#!/system/bin/sh
# 卸载：先停看护与守护 → 再清空温控目录回官方 → 最后删运行时目录（杜绝竞态重建）
MODDIR=${0%/*}; [ "$MODDIR" = "$0" ] && MODDIR=.
MODDIR=$(cd "$MODDIR" 2>/dev/null && pwd || echo "$MODDIR")
ROOT=${ECL_ROOT:-}
DATA=$ROOT/data/adb/ecl_autoscene
T=$ROOT/data/vendor/thermal
C=$T/config

# 1. 先打停止标记，再杀掉看护（service.sh）与守护（daemon.sh），排除当前 uninstall.sh 自身
[ -d "$DATA" ] && touch "$DATA/disable" 2>/dev/null

for _pf in "$DATA/service.pid" "$DATA/daemon.pid"; do
    if [ -f "$_pf" ]; then
        _p=$(cat "$_pf" 2>/dev/null)
        [ -n "$_p" ] && [ "$_p" != "$$" ] && kill "$_p" 2>/dev/null
    fi
done

pkill -f "[e]cl_autoscene/service.sh" 2>/dev/null
pkill -f "[e]cl_autoscene/daemon.sh" 2>/dev/null

i=0
while [ $i -lt 3 ]; do
    _alive=$(ps -A -o PID,ARGS 2>/dev/null | grep -E "ecl_autoscene/(service|daemon)\.sh" | grep -v grep | awk '{print $1}')
    [ -z "$_alive" ] && break
    for _p in $_alive; do
        [ "$_p" != "$$" ] && kill -9 "$_p" 2>/dev/null
    done
    sleep 1
    i=$((i + 1))
done

# 2. 等待可能正在运行的 switch.sh 释放或清空温控目录回到官方
chattr -i "$T" "$C" 2>/dev/null
rm -f "$C"/*.conf 2>/dev/null
chown -R root:system "$C" 2>/dev/null
chmod 0771 "$T" "$C" 2>/dev/null
restorecon -DFR "$C" 2>/dev/null
setprop ctl.restart mi_thermald 2>/dev/null

# 3. 最后删除运行时目录，确保没有任何后台进程再建回它
rm -rf "$DATA" 2>/dev/null
exit 0

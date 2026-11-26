#!/system/bin/sh
# 卸载：停守护 → 清空温控目录回官方 → 删运行时目录（不留残留）
MODDIR=${0%/*}; [ "$MODDIR" = "MODDIR=${0%/*}" ] && MODDIR=.
ROOT=${ECL_ROOT:-}
DATA=$ROOT/data/adb/ecl_autoscene
T=$ROOT/data/vendor/thermal
C=$T/config

# 先删运行时目录：守护与看护循环都以它存在为前提，删掉后不会再自启
rm -rf "$DATA" 2>/dev/null

i=0
while [ $i -lt 3 ]; do
    pkill -f "ecl_autoscene/daemon.sh" 2>/dev/null
    sleep 1
    i=$((i + 1))
done
ps -A -o PID,ARGS 2>/dev/null | grep "ecl_autoscene/daemon.sh" | grep -v grep | awk '{print $1}' | xargs -r kill -9 2>/dev/null

chattr -i "$T" "$C" 2>/dev/null
rm -f "$C"/*.conf 2>/dev/null
chown -R root:system "$C" 2>/dev/null
chmod -R 0771 "$T" 2>/dev/null
restorecon -DFR "$T" 2>/dev/null
setprop ctl.restart mi_thermald 2>/dev/null
exit 0
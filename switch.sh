#!/system/bin/sh
# 切档：extreme = 投放极速配置（极速底座 + 游戏场景）；official = 清空回官方
# 用法：switch.sh extreme|official
MODE=$1
MODDIR=${0%/*}; [ "$MODDIR" = "$0" ] && MODDIR=.
MODDIR=$(cd "$MODDIR" 2>/dev/null && pwd || echo "$MODDIR")
ROOT=${ECL_ROOT:-}          # 测试时可用 ECL_ROOT 指向临时目录，真机上为空
DATA=$ROOT/data/adb/ecl_autoscene
T=$ROOT/data/vendor/thermal
C=$T/config
BIN=$MODDIR/bin/ecrypt
CACHE=$DATA/cache
LOCK=$DATA/.switch.lock

case "$MODE" in
    extreme|official) ;;
    *) echo "用法: switch.sh extreme|official" >&2; exit 2 ;;
esac

mkdir -p "$DATA" "$CACHE" "$C" 2>/dev/null

log() { echo "$(date '+%F %T') [switch] $*" >> "$DATA/autoswitch.log"; }
scenes() { sed -e 's/#.*//' -e 's/[[:space:]]//g' "$MODDIR/scenes.conf" 2>/dev/null | grep -v '^$'; }
count() { ls "$C"/*.conf 2>/dev/null | wc -l | tr -d ' '; }
dec_seg() { grep -c '^\[' "$T/decrypt.txt" 2>/dev/null || echo 0; }

# 原子目录锁：防止后台守护、daemon.sh --once、service.sh 并发踩踏温控目录
acquire_lock() {
    _tries=0
    while ! mkdir "$LOCK" 2>/dev/null; do
        _lpid=$(cat "$LOCK/pid" 2>/dev/null)
        _stale=0
        if [ -n "$_lpid" ] && ! kill -0 "$_lpid" 2>/dev/null; then
            _stale=1
        fi
        if [ "$_stale" -eq 1 ] || [ "$_tries" -ge 15 ]; then
            rm -rf "$LOCK" 2>/dev/null
            if mkdir "$LOCK" 2>/dev/null; then
                break
            fi
            [ "$_tries" -ge 15 ] && return 1
        fi
        _tries=$((_tries + 1))
        sleep 1
    done
    echo $$ > "$LOCK/pid" 2>/dev/null
    trap 'rm -rf "$LOCK" 2>/dev/null' EXIT INT TERM
    return 0
}

acquire_lock || { log "获取切档锁超时，跳过 $MODE"; exit 1; }

# 从 sysfs 读硬件上限，读不到就用默认值（换机型/OTA 后仍能自洽）
hw_max() {
    _v=$(cat "/sys/devices/system/cpu/cpu$1/cpufreq/cpuinfo_max_freq" 2>/dev/null)
    case "$_v" in
        ''|*[!0-9]*) echo "$2" ;;
        *) echo "$_v" ;;
    esac
}
HW0=$(hw_max 0 2400000)
HW4=$(hw_max 4 3300000)
HW7=$(hw_max 7 3730000)
GPULV=15   # GPU 档位号：0=1612 MHz，15=1222 MHz（官方 nolimits 档），27=910 MHz

# 把占位符替换成真实值，生成要加密的明文
render() { # $1=源文件 $2=输出
    sed -e "s/@CPU0MAX@/$HW0/g" -e "s/@CPU4MAX@/$HW4/g" -e "s/@CPU7MAX@/$HW7/g" \
        -e "s/@GPULEVEL@/$GPULV/g" "$1" > "$2"
}

# 等到 mi_thermald 真正完成重启（新 PID 拉起），避免紧接着读到旧的 decrypt.txt
restart_thermal() {
    _old=$(pidof mi_thermald 2>/dev/null)
    setprop ctl.restart mi_thermald 2>/dev/null
    i=0
    while [ $i -lt 5 ]; do
        sleep 1
        _cur=$(pidof mi_thermald 2>/dev/null)
        if [ -n "$_cur" ] && [ "$_cur" != "$_old" ]; then
            return 0
        fi
        i=$((i + 1))
    done
    if [ -z "$(pidof mi_thermald 2>/dev/null)" ]; then
        setprop ctl.start mi_thermald 2>/dev/null
        sleep 2
    fi
}

# 把 conf/<名字> 渲染 + 加密进 cache/，并解密回读比对（防止密钥不对导致 mi_thermald 静默忽略）
prepare() {
    _src=$MODDIR/conf/$1
    _plain=$CACHE/.plain-$1
    _dst=$CACHE/$1
    _tmp=$CACHE/.verify.txt
    [ -f "$_src" ] || return 1
    [ -x "$BIN" ] || { log "缺少 bin/ecrypt"; return 1; }

    render "$_src" "$_plain" || return 1

    # 缓存按内容命中：解密出来跟当前明文一致就复用，避免每次切档都重新加密
    if [ -f "$_dst" ]; then
        "$BIN" dec "$_dst" "$_tmp" 2>/dev/null && cmp -s "$_tmp" "$_plain" && { rm -f "$_tmp" "$_plain"; return 0; }
    fi

    "$BIN" enc "$_plain" "$_dst" 2>/dev/null
    if ! { "$BIN" dec "$_dst" "$_tmp" 2>/dev/null && cmp -s "$_tmp" "$_plain"; }; then
        "$BIN" enc "$_plain" "$_dst" -n 2>/dev/null
        if ! { "$BIN" dec "$_dst" "$_tmp" 2>/dev/null && cmp -s "$_tmp" "$_plain"; }; then
            rm -f "$_tmp" "$_dst" "$_plain" 2>/dev/null
            log "加密校验失败: $1"
            return 1
        fi
    fi
    rm -f "$_tmp" "$_plain"
    chmod 600 "$_dst" 2>/dev/null
    return 0
}

chattr -i "$T" "$C" 2>/dev/null

if [ "$MODE" = official ]; then
    if [ "$(count)" -eq 0 ]; then
        echo official > "$DATA/state"
        exit 0
    fi
    rm -f "$C"/*.conf 2>/dev/null
    chown -R root:system "$C" 2>/dev/null
    chmod 0771 "$T" "$C" 2>/dev/null
    restorecon -DFR "$C" 2>/dev/null
    restart_thermal
    echo official > "$DATA/state"
    log "回官方（config 0 个，decrypt $(dec_seg) 段）"
    exit 0
fi

NEED=$(scenes | tr '\n' ' ')
if [ -z "$NEED" ]; then
    log "scenes.conf 为空，无法切档"
    exit 1
fi

# 先全部准备进 cache/ 并校验通过，再原子替换 $C/*.conf，避免中途失败留下残缺配置
ok=0
want=0
READY=''
for f in $NEED; do
    if [ ! -f "$MODDIR/conf/$f" ]; then
        log "跳过缺失配置源文件: $f"
        continue
    fi
    want=$((want + 1))
    prepare "$f" || continue
    READY="$READY $f"
    ok=$((ok + 1))
done

HAS_NORMAL=0
for f in $READY; do
    [ "$f" = "thermal-normal.conf" ] && HAS_NORMAL=1
done

# 底座（thermal-normal.conf）必选，且所有存在的场景源文件均须加密校验通过，防止半成品与死循环重切
if [ "$ok" -eq 0 ] || [ "$HAS_NORMAL" -eq 0 ] || [ "$ok" -ne "$want" ]; then
    log "配置不完整（$ok/$want，底座$([ "$HAS_NORMAL" -eq 1 ] && echo 在 || echo 缺)），保持官方"
    rm -f "$C"/*.conf 2>/dev/null
    chown -R root:system "$C" 2>/dev/null
    chmod 0771 "$T" "$C" 2>/dev/null
    restorecon -DFR "$C" 2>/dev/null
    echo official > "$DATA/state"
    restart_thermal
    exit 1
fi

# 切档前清空旧 .conf，确保不会残留已从 scenes.conf 删除的场景文件
rm -f "$C"/*.conf 2>/dev/null
copied=0
for f in $READY; do
    cp -f "$CACHE/$f" "$C/$f" 2>/dev/null && copied=$((copied + 1))
done

if [ "$copied" -eq 0 ] || [ ! -f "$C/thermal-normal.conf" ]; then
    log "写入系统目录失败（$copied/$ok），保持官方"
    rm -f "$C"/*.conf 2>/dev/null
    chown -R root:system "$C" 2>/dev/null
    chmod 0771 "$T" "$C" 2>/dev/null
    restorecon -DFR "$C" 2>/dev/null
    echo official > "$DATA/state"
    restart_thermal
    exit 1
fi

chmod 0771 "$C" "$C"/*.conf 2>/dev/null
chown root:system "$C"/*.conf 2>/dev/null
restorecon -DFR "$C" 2>/dev/null
restart_thermal
echo extreme > "$DATA/state"
log "切到极速（config $copied/$want 个，decrypt $(dec_seg) 段）"
# 段数异常只报警不改状态：场景可能刚好在切换中
[ "$(dec_seg)" -lt 5 ] && log "注意：decrypt 只有 $(dec_seg) 段，可能 mi_thermald 没读到配置"
exit 0

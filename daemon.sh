#!/system/bin/sh
# 守护进程：自适应轮询前台，决定切不切档。无常驻 logcat、无日志解析。
#   - 有目标进程在跑：每 30 秒一轮（进游戏/退游戏都快）
#   - 没有目标进程：每 5 分钟一轮（几乎不耗电）
# 规则：
#   目标应用在前台            → 极速档
#   进程还在但已离开前台      → 保持，满 30 分钟回官方
#   进程消失（划掉/被杀/崩溃）→ 回官方
#   灭屏 / 锁屏               → 保持现状，30 分钟计时暂停
#   下拉通知/分屏/小窗        → 仍算前台（用 mFocusedApp 判断）
MODDIR=${0%/*}; [ "$MODDIR" = "MODDIR=${0%/*}" ] && MODDIR=.
ROOT=${ECL_ROOT:-}          # 测试时可用 ECL_ROOT 指向临时目录，真机上为空
DATA=$ROOT/data/adb/ecl_autoscene
CONF=$DATA/config.conf
LOG=$DATA/autoswitch.log
DEC=$ROOT/data/vendor/thermal/decrypt.txt

IDLE_MAX=1800     # 离开前台多久回官方（秒）
POLL_ACTIVE=30    # 有目标进程时的轮询间隔（秒）
POLL_IDLE=300     # 没有目标进程时的轮询间隔（秒）
LOG_MAX=65536     # 日志超过这个大小就裁剪
FG_LAST=''        # 最近一次查到的前台包名（--once 输出用，避免重复查）

mkdir -p "$DATA" 2>/dev/null
[ -f "$CONF" ] || cp -f "$MODDIR/config.conf" "$CONF" 2>/dev/null
[ -f "$DATA/state" ] || echo official > "$DATA/state"

log() { echo "$(date '+%F %T') $*" >> "$LOG"; }
st() { cat "$DATA/state" 2>/dev/null || echo official; }
pkgs() { sed -n 's/^pkg=//p' "$CONF" 2>/dev/null | tr -d ' \r' | grep -v '^$'; }
conf_count() { ls $ROOT/data/vendor/thermal/config/*.conf 2>/dev/null | wc -l | tr -d ' '; }
dec_seg() { grep -c '^\[' "$DEC" 2>/dev/null || echo 0; }
fg_pkg() { dumpsys window 2>/dev/null | grep -m1 mFocusedApp | sed -n 's/.*u0 \([^/ ]*\)\/.*/\1/p'; }

# 取所有进程名：优先 ps -o ARGS（完整命令行，不会被列宽截断）；不行就扫 /proc
proc_list() {
    _l=$(ps -A -o ARGS 2>/dev/null)
    if [ -z "$_l" ]; then
        _l=$(cat /proc/[0-9]*/cmdline 2>/dev/null | tr '\0' '\n')
    fi
    printf '%s\n' "$_l" | sed 's/[[:space:]]*$//'
}

rotate_log() {
    [ -f "$LOG" ] || return 0
    _sz=$(stat -c %s "$LOG" 2>/dev/null || echo 0)
    [ "$_sz" -gt "$LOG_MAX" ] || return 0
    tail -n 200 "$LOG" > "$LOG.new" 2>/dev/null && mv -f "$LOG.new" "$LOG"
}

# $1 = ps 的进程名列表（一次 ps 复用，别每个包名都跑一次）
any_alive() {
    _l=$1
    for _p in $(pkgs); do
        printf '%s\n' "$_l" | grep -qx "$_p" && return 0
    done
    return 1
}

do_switch() {
    if [ "$(st)" = "$1" ]; then
        # 档位已经对了，但配置文件被人清掉/系统清了目录时，重放一次
        if [ "$1" = extreme ] && [ "$(conf_count)" -eq 0 ]; then
            log "配置缺失，重新投放"
        else
            return 0
        fi
    fi
    if sh "$MODDIR/switch.sh" "$1" >>"$LOG" 2>&1; then
        log "切换 → $1（config $(conf_count) 个，decrypt $(dec_seg) 段）"
    else
        log "切换 $1 失败"
    fi
}

one_round() {
    if [ -f "$DATA/disable" ]; then
        rm -f "$DATA/idle_since"
        [ "$(st)" = official ] || { do_switch official; log "检测到 disable，回官方"; }
        return 0
    fi

    [ -z "$(pkgs)" ] && return 0

    FG_LAST=''
    LIST=$(proc_list)
    if ! any_alive "$LIST"; then
        rm -f "$DATA/idle_since"
        [ "$(st)" = official ] || { do_switch official; log "目标进程全部退出"; }
        return 0
    fi

    W=$(dumpsys window 2>/dev/null)
    FG=$(printf '%s\n' "$W" | grep -m1 mFocusedApp | sed -n 's/.*u0 \([^/ ]*\)\/.*/\1/p')
    FG_LAST=$FG
    LOCKED=$(printf '%s\n' "$W" | grep -c mDreamingLockscreen=true)
    AWAKE=$(dumpsys power 2>/dev/null | grep -c mWakefulness=Awake)

    HIT=0
    for _p in $(pkgs); do [ "$FG" = "$_p" ] && HIT=1; done

    if [ "$HIT" = 1 ]; then
        rm -f "$DATA/idle_since"
        do_switch extreme
        return 0
    fi

    # 灭屏或锁屏：保持现状，暂停计时
    if [ "$AWAKE" -eq 0 ] || [ "$LOCKED" -gt 0 ]; then
        return 0
    fi

    if [ -f "$DATA/idle_since" ]; then
        NOW=$(date +%s)
        SINCE=$(cat "$DATA/idle_since" 2>/dev/null)
        if [ -n "$SINCE" ] && [ $((NOW - SINCE)) -ge $IDLE_MAX ]; then
            do_switch official
            log "离开前台满 $((IDLE_MAX / 60)) 分钟，回官方"
            rm -f "$DATA/idle_since"
        fi
    else
        date +%s > "$DATA/idle_since"
        log "目标应用退到后台，开始计时"
    fi
    return 0
}

if [ "$1" = "--once" ]; then
    one_round
    echo "前台=${FG_LAST:-（本轮未查询）}"
    echo "档位=$(st) config=$(conf_count) 个 decrypt=$(dec_seg) 段 计时=$(cat "$DATA/idle_since" 2>/dev/null || echo 无)"
    exit 0
fi

# 单实例
if [ -f "$DATA/daemon.pid" ]; then
    _old=$(cat "$DATA/daemon.pid" 2>/dev/null)
    [ -n "$_old" ] && kill -0 "$_old" 2>/dev/null && exit 0
fi
echo $$ > "$DATA/daemon.pid"

log "守护启动 pid=$$ 目标=$(pkgs | tr '\n' ' ')"
one_round

while true; do
    LIST=$(proc_list)
    if any_alive "$LIST"; then
        sleep $POLL_ACTIVE
    else
        sleep $POLL_IDLE
    fi
    [ -d "$DATA" ] || exit 0
    rotate_log
    one_round
done
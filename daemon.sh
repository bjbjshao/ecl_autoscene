#!/system/bin/sh
# 守护进程：自适应轮询前台，决定切不切档。无常驻 logcat、无日志解析。
#   - 有目标进程在跑：每 30 秒一轮（进游戏/退游戏都快）
#   - 没有目标进程：每 5 分钟一轮（几乎不耗电）
# 规则：
#   目标应用在前台            → 极速档
#   进程还在但已离开前台      → 保持，累计亮屏后台满 30 分钟回官方
#   进程消失（划掉/被杀/崩溃）→ 回官方
#   灭屏 / 锁屏               → 保持现状，后台计时暂停（不计入灭屏时间）
#   下拉通知/分屏/小窗        → 仍算前台（用 mFocusedApp 判断）
MODDIR=${0%/*}; [ "$MODDIR" = "$0" ] && MODDIR=.
MODDIR=$(cd "$MODDIR" 2>/dev/null && pwd || echo "$MODDIR")
ROOT=${ECL_ROOT:-}          # 测试时可用 ECL_ROOT 指向临时目录，真机上为空
DATA=$ROOT/data/adb/ecl_autoscene
CONF=$DATA/config.conf
LOG=$DATA/autoswitch.log
DEC=$ROOT/data/vendor/thermal/decrypt.txt

IDLE_MAX=1800     # 离开前台累计多久回官方（秒）
POLL_ACTIVE=30    # 有目标进程时的轮询间隔（秒）
POLL_IDLE=300     # 没有目标进程时的轮询间隔（秒）
DELTA_MAX=300     # 单步允许累计的最大时间跨度（防 NTP 校时跳变误超时）
LOG_MAX=65536     # 日志超过这个大小就裁剪
FG_LAST=''        # 最近一次查到的前台包名（--once 输出用，避免重复查）
LAST_ALIVE=0      # 本轮是否检测到目标进程存活（供主循环决定休眠间隔）

mkdir -p "$DATA" 2>/dev/null
[ -f "$CONF" ] || cp -f "$MODDIR/config.conf" "$CONF" 2>/dev/null
[ -f "$DATA/state" ] || echo official > "$DATA/state"

log() { echo "$(date '+%F %T') $*" >> "$LOG"; }
st() { cat "$DATA/state" 2>/dev/null || echo official; }
pkgs() { sed -n -e 's/#.*//' -e 's/^pkg=//p' "$CONF" 2>/dev/null | tr -d ' \t\r' | grep -v '^$'; }
scenes_count() { sed -e 's/#.*//' -e 's/[[:space:]]//g' "$MODDIR/scenes.conf" 2>/dev/null | grep -v '^$' | wc -l | tr -d ' '; }
conf_count() { ls "$ROOT/data/vendor/thermal/config"/*.conf 2>/dev/null | wc -l | tr -d ' '; }
dec_seg() { grep -c '^\[' "$DEC" 2>/dev/null || echo 0; }
clear_idle() { rm -f "$DATA/idle_acc" "$DATA/idle_tick" "$DATA/idle_since" 2>/dev/null; }

# 校验 PID 是否真的属于指定脚本（防止断电重启后 PID 被无关系统进程复用）
pid_matches() {
    _pid=$1
    _pat=$2
    [ -n "$_pid" ] || return 1
    kill -0 "$_pid" 2>/dev/null || return 1
    if [ -r "/proc/$_pid/cmdline" ]; then
        tr '\0' ' ' < "/proc/$_pid/cmdline" 2>/dev/null | grep -qF "$_pat" && return 0
        return 1
    fi
    return 0
}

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

# $1 = ps 的进程名列表（一次 ps 复用，别每个包名都跑一次；-F 固定字面匹配防包名点号变通配符）
any_alive() {
    _l=$1
    for _p in $(pkgs); do
        printf '%s\n' "$_l" | grep -qxF "$_p" && return 0
    done
    return 1
}

do_switch() {
    _target=$1
    _reason=${2:-}
    if [ "$(st)" = "$_target" ]; then
        # 档位已经对了，但配置不完整（缺底座或文件数与 scenes.conf 不符）时重放
        if [ "$_target" = extreme ]; then
            _want=$(scenes_count)
            if [ ! -f "$ROOT/data/vendor/thermal/config/thermal-normal.conf" ] || [ "$(conf_count)" -ne "$_want" ]; then
                log "配置不完整（config $(conf_count)/$_want），重新投放"
            else
                return 0
            fi
        else
            return 0
        fi
    fi
    if sh "$MODDIR/switch.sh" "$_target" >>"$LOG" 2>&1; then
        if [ -n "$_reason" ]; then
            log "切换 → $_target（$_reason；config $(conf_count) 个，decrypt $(dec_seg) 段）"
        else
            log "切换 → $_target（config $(conf_count) 个，decrypt $(dec_seg) 段）"
        fi
    else
        log "切换 $_target 失败${_reason:+（$_reason）}"
        return 1
    fi
}

one_round() {
    LAST_ALIVE=0
    FG_LAST=''

    if [ -f "$DATA/disable" ]; then
        clear_idle
        [ "$(st)" = official ] || do_switch official "检测到 disable"
        return 0
    fi

    [ -z "$(pkgs)" ] && return 0

    LIST=$(proc_list)
    if ! any_alive "$LIST"; then
        clear_idle
        [ "$(st)" = official ] || do_switch official "目标进程全部退出"
        return 0
    fi

    LAST_ALIVE=1
    W=$(dumpsys window 2>/dev/null)
    FG=$(printf '%s\n' "$W" | grep -m1 mFocusedApp | sed -n 's/.*u0 \([^/ ]*\)\/.*/\1/p')
    FG_LAST=$FG
    LOCKED=$(printf '%s\n' "$W" | grep -c mDreamingLockscreen=true)
    AWAKE=$(dumpsys power 2>/dev/null | grep -c mWakefulness=Awake)

    HIT=0
    for _p in $(pkgs); do [ "$FG" = "$_p" ] && HIT=1; done

    if [ "$HIT" = 1 ]; then
        clear_idle
        do_switch extreme
        return 0
    fi

    # 灭屏或锁屏：保持现状，删除 tick 暂停计时（保留累计秒数 idle_acc）
    if [ "$AWAKE" -eq 0 ] || [ "$LOCKED" -gt 0 ]; then
        rm -f "$DATA/idle_tick" 2>/dev/null
        return 0
    fi

    # 切页瞬态或 dumpsys 异常返回空包名：不推进计时
    [ -z "$FG" ] && return 0

    NOW=$(date +%s)
    ACC=$(cat "$DATA/idle_acc" 2>/dev/null)
    case "$ACC" in ''|*[!0-9]*) ACC=0 ;; esac

    if [ -f "$DATA/idle_tick" ]; then
        TICK=$(cat "$DATA/idle_tick" 2>/dev/null)
        case "$TICK" in ''|*[!0-9]*) TICK=0 ;; esac
        if [ "$TICK" -gt 0 ] && [ "$NOW" -gt "$TICK" ]; then
            DELTA=$((NOW - TICK))
            [ "$DELTA" -le "$DELTA_MAX" ] && ACC=$((ACC + DELTA))
        fi
    else
        [ -f "$DATA/idle_acc" ] || log "目标应用退到后台，开始计时"
    fi

    echo "$ACC" > "$DATA/idle_acc"
    echo "$NOW" > "$DATA/idle_tick"

    if [ "$ACC" -ge "$IDLE_MAX" ]; then
        if do_switch official "离开前台累计满 $((IDLE_MAX / 60)) 分钟"; then
            clear_idle
        fi
    fi
    return 0
}

if [ "$1" = "--once" ]; then
    one_round
    _acc=$(cat "$DATA/idle_acc" 2>/dev/null)
    [ -n "$_acc" ] && _acc="${_acc}秒" || _acc="无"
    echo "前台=${FG_LAST:-（本轮未查询）}"
    echo "档位=$(st) config=$(conf_count) 个 decrypt=$(dec_seg) 段 后台累计=$_acc"
    exit 0
fi

# 单实例（校验进程命令行，防止 PID 复用误判）
if [ -f "$DATA/daemon.pid" ]; then
    _old=$(cat "$DATA/daemon.pid" 2>/dev/null)
    pid_matches "$_old" "daemon.sh" && exit 0
fi
echo $$ > "$DATA/daemon.pid"

log "守护启动 pid=$$ 目标=$(pkgs | tr '\n' ' ')"
one_round

while true; do
    if [ "$LAST_ALIVE" -eq 1 ]; then
        sleep $POLL_ACTIVE
    else
        sleep $POLL_IDLE
    fi
    [ -d "$DATA" ] || exit 0
    rotate_log
    one_round
done

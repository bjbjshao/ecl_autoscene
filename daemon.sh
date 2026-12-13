#!/system/bin/sh
# 守护进程：自适应轮询前台，决定切不切档。无常驻 logcat、无日志解析。
#   - 有目标进程在跑：每 30 秒一轮（稳态前台走 /proc/<pid>/cpuset 零 dumpsys 快路径）
#   - 没有目标进程：每 60 秒一轮（多参 pidof 探测，几乎不耗电）
# 规则：
#   目标应用在前台            → 极速档
#   进程还在但已离开前台      → 保持，累计亮屏后台满 30 分钟回官方
#   进程消失（划掉/被杀/崩溃）→ 回官方
#   灭屏 / 锁屏               → 保持现状，后台计时暂停（不计入灭屏时间）
#   下拉通知/分屏/小窗        → 仍算前台（离开 /top-app 时回落 dumpsys window displays 判 mFocusedApp）
MODDIR=${0%/*}; [ "$MODDIR" = "$0" ] && MODDIR=.
MODDIR=$(cd "$MODDIR" 2>/dev/null && pwd || echo "$MODDIR")
ROOT=${ECL_ROOT:-}          # 测试时可用 ECL_ROOT 指向临时目录，真机上为空
PROC=${ECL_PROC:-/proc}     # 测试时可用 ECL_PROC 注入模拟 /proc，真机上为 /proc
DATA=$ROOT/data/adb/ecl_autoscene
CONF=$DATA/config.conf
LOG=$DATA/autoswitch.log
CFG=$ROOT/data/vendor/thermal/config
DEC=$ROOT/data/vendor/thermal/decrypt.txt

IDLE_MAX=1800     # 离开前台累计多久回官方（秒）
POLL_ACTIVE=30    # 有目标进程时的轮询间隔（秒）
POLL_IDLE=60      # 没有目标进程时的轮询间隔（秒）
DELTA_MAX=300     # 单步允许累计的最大时间跨度（防 NTP 校时跳变误超时）
LOG_MAX=65536     # 日志超过这个大小就裁剪
VERIFY_EVERY=20   # cpuset 快路径每连续命中多少轮强制用 displays 抽检复核一次（20*30s=10 分钟）

FG_LAST=''        # 最近一次查到的前台包名（--once 输出用）
LAST_ALIVE=0      # 本轮是否检测到目标进程存活（供主循环决定休眠间隔）
CACHED_PID=''     # 最近一次确认处于前台的主进程 PID
CACHED_PKG=''     # 对应包名
CALIBRATED=0      # 是否已通过 dumpsys window displays 首次校准本机 /top-app 语义
CPUSET_OK=1       # 1=允许 cpuset 快路径；抽检发现假阳性时自动置 0 永久回退 displays
FAST_STREAK=0     # 连续走 cpuset 快路径的轮数
LOG_DIRTY=0       # 自上次检查后是否有新日志写入（稳态跳过 rotate_log 的 stat）

NL='
'
CR=$(printf '\r')
TAB=$(printf '\t')

mkdir -p "$DATA" 2>/dev/null
[ -f "$CONF" ] || cp -f "$MODDIR/config.conf" "$CONF" 2>/dev/null
[ -f "$DATA/state" ] || echo official > "$DATA/state"

log() {
    echo "$(date '+%F %T') $*" >> "$LOG"
    LOG_DIRTY=1
}

# 纯内建读写小文件（零 fork）
read_first_line() {
    REPLY=''
    [ -r "$1" ] || return 1
    IFS= read -r REPLY < "$1" 2>/dev/null || true
    return 0
}

st() {
    if read_first_line "$DATA/state" && [ -n "$REPLY" ]; then
        printf '%s\n' "$REPLY"
    else
        echo official
    fi
}

st_var() {
    if read_first_line "$DATA/state" && [ -n "$REPLY" ]; then
        CUR_STATE=$REPLY
    else
        CUR_STATE=official
    fi
}

# 纯内建去除所有空格/制表符/回车（零 fork）
strip_ws() {
    _s=$1
    while :; do
        case "$_s" in
            *" "*)     _s="${_s%% *}${_s#* }" ;;
            *"$TAB"*)  _s="${_s%%"$TAB"*}${_s#*"$TAB"}" ;;
            *"$CR"*)   _s="${_s%%"$CR"*}${_s#*"$CR"}" ;;
            *) break ;;
        esac
    done
    REPLY=$_s
}

# 纯内建解析 config.conf 中的 pkg= 列表，存入全局变量 PKGS（零 fork，热改即时生效）
load_pkgs() {
    PKGS=''
    [ -r "$CONF" ] || return 0
    while IFS= read -r _line || [ -n "$_line" ]; do
        _line=${_line%%#*}
        strip_ws "$_line"
        case "$REPLY" in
            pkg=*)
                _p=${REPLY#pkg=}
                [ -n "$_p" ] && PKGS="${PKGS:+$PKGS }$_p"
                ;;
        esac
    done < "$CONF"
}

# 统计 scenes.conf 中在 $MODDIR/conf/ 真实存在的有效配置数（与 switch.sh 对齐，防缺文件死循环重切）
valid_scenes_count() {
    _n=0
    [ -r "$MODDIR/scenes.conf" ] || { VALID_SCENES=0; return 0; }
    while IFS= read -r _line || [ -n "$_line" ]; do
        _line=${_line%%#*}
        strip_ws "$_line"
        [ -n "$REPLY" ] || continue
        [ -f "$MODDIR/conf/$REPLY" ] && _n=$((_n + 1))
    done < "$MODDIR/scenes.conf"
    VALID_SCENES=$_n
}

# 纯内建统计已投放 .conf 文件数（零 fork）
conf_count_var() {
    _n=0
    for _f in "$CFG"/*.conf; do
        [ -f "$_f" ] && _n=$((_n + 1))
    done
    CONF_CNT=$_n
}

conf_count() { conf_count_var; echo "$CONF_CNT"; }
dec_seg() { grep -c '^\[' "$DEC" 2>/dev/null || echo 0; }
clear_idle() {
    [ -e "$DATA/idle_acc" ] || [ -e "$DATA/idle_tick" ] || [ -e "$DATA/idle_since" ] || return 0
    rm -f "$DATA/idle_acc" "$DATA/idle_tick" "$DATA/idle_since" 2>/dev/null
}

pkg_in_list() {
    case " $PKGS " in
        *" $1 "*) return 0 ;;
        *) return 1 ;;
    esac
}

# 校验 PID 是否真的属于指定脚本（防止断电重启后 PID 被无关系统进程复用）
pid_matches() {
    _pid=$1
    _pat=$2
    [ -n "$_pid" ] || return 1
    kill -0 "$_pid" 2>/dev/null || return 1
    if [ -r "$PROC/$_pid/cmdline" ]; then
        tr '\0' ' ' < "$PROC/$_pid/cmdline" 2>/dev/null | grep -qF "$_pat" && return 0
        return 1
    fi
    return 0
}

# 精确校验主进程 PID 的 argv[0] 是否等于指定包名（零 fork，天然排除 :子进程）
proc_cmdline_is() {
    read_first_line "$PROC/$1/cmdline" || return 1
    [ "$REPLY" = "$2" ]
}

# 取所有进程名：优先 ps -o ARGS（完整命令行，不会被列宽截断）；不行就扫 /proc
proc_list() {
    _l=$(ps -A -o ARGS 2>/dev/null)
    if [ -z "$_l" ]; then
        _l=$(cat "$PROC"/[0-9]*/cmdline 2>/dev/null | tr '\0' '\n')
    fi
    printf '%s\n' "$_l" | sed 's/[[:space:]]*$//'
}

rotate_log() {
    [ "$LOG_DIRTY" -eq 1 ] || return 0
    LOG_DIRTY=0
    [ -f "$LOG" ] || return 0
    _sz=$(stat -c %s "$LOG" 2>/dev/null || echo 0)
    [ "$_sz" -gt "$LOG_MAX" ] || return 0
    tail -n 200 "$LOG" > "$LOG.new" 2>/dev/null && mv -f "$LOG.new" "$LOG"
}

# 探测存活的目标进程，产出：
#   ALIVE_FOUND=0|1
#   ALIVE_PAIRS="pid:pkg ..."（仅在 /proc 可读时非空）
#   TOPAPP_PID / TOPAPP_PKG（若某个存活目标主进程当前 cpuset == /top-app）
detect_alive() {
    ALIVE_FOUND=0
    ALIVE_PAIRS=''
    TOPAPP_PID=''
    TOPAPP_PKG=''

    # 非真机测试且未提供模拟 ECL_PROC 时，直接走 ps 路径兼容既有本地仿真
    _use_pidof=1
    if [ -n "$ROOT" ] && [ -z "${ECL_PROC:-}" ]; then
        _use_pidof=0
    elif ! command -v pidof >/dev/null 2>&1; then
        _use_pidof=0
    fi

    if [ "$_use_pidof" -eq 1 ]; then
        _pids=$(pidof $PKGS 2>/dev/null)
        if [ -z "$_pids" ]; then
            return 0
        fi
        _any_readable=0
        for _pid in $_pids; do
            if read_first_line "$PROC/$_pid/cmdline" && [ -n "$REPLY" ]; then
                _any_readable=1
                _cmd=$REPLY
                if pkg_in_list "$_cmd"; then
                    ALIVE_FOUND=1
                    ALIVE_PAIRS="${ALIVE_PAIRS:+$ALIVE_PAIRS }$_pid:$_cmd"
                    if [ -z "$TOPAPP_PID" ] && read_first_line "$PROC/$_pid/cpuset" && [ "$REPLY" = "/top-app" ]; then
                        TOPAPP_PID=$_pid
                        TOPAPP_PKG=$_cmd
                    fi
                fi
            fi
        done
        # 只要 /proc 可读，结果即权威；若全部 PID 不可读（如 mock pidof 或瞬间退出竞态），回退 ps 复核
        [ "$_any_readable" -eq 1 ] && return 0
    fi

    _l=$(proc_list)
    for _p in $PKGS; do
        if printf '%s\n' "$_l" | grep -qxF "$_p"; then
            ALIVE_FOUND=1
            return 0
        fi
    done
    return 0
}

# 纯内建解析 dumpsys window displays 输出（零 fork，跳过 mFocusedApp=null，兼提取 mAwake 与 mDreamingLockscreen）
parse_window_displays() {
    _w=$1
    FG=''
    LOCKED=0
    AWAKE=-1

    case "$_w" in
        *"mAwake=true"*)  AWAKE=1 ;;
        *"mAwake=false"*) AWAKE=0 ;;
    esac
    case "$_w" in
        *"mDreamingLockscreen=true"*) LOCKED=1 ;;
    esac

    _scan=$_w
    while :; do
        case "$_scan" in
            *"mFocusedApp="*)
                _rest=${_scan#*mFocusedApp=}
                _line=${_rest%%"$NL"*}
                case "$_line" in
                    *" u0 "*"/"*)
                        _tmp=${_line#* u0 }
                        _tmp=${_tmp%%/*}
                        case "$_tmp" in
                            ''|*" "*) ;;
                            *) FG=$_tmp; return 0 ;;
                        esac
                        ;;
                esac
                [ "$_rest" = "$_line" ] && return 0
                _scan=${_rest#*"$NL"}
                ;;
            *) return 0 ;;
        esac
    done
}

do_switch() {
    _target=$1
    _reason=${2:-}
    st_var
    if [ "$CUR_STATE" = "$_target" ]; then
        # 档位已经对了，但配置不完整（缺底座或文件数与有效 scenes 不符）时重放
        if [ "$_target" = extreme ]; then
            valid_scenes_count
            conf_count_var
            if [ ! -f "$CFG/thermal-normal.conf" ] || [ "$CONF_CNT" -ne "$VALID_SCENES" ]; then
                log "配置不完整（config $CONF_CNT/$VALID_SCENES），重新投放"
            else
                return 0
            fi
        else
            return 0
        fi
    fi
    if sh "$MODDIR/switch.sh" "$_target" >>"$LOG" 2>&1; then
        conf_count_var
        if [ -n "$_reason" ]; then
            log "切换 → $_target（$_reason；config $CONF_CNT 个，decrypt $(dec_seg) 段）"
        else
            log "切换 → $_target（config $CONF_CNT 个，decrypt $(dec_seg) 段）"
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
        CACHED_PID=''; CACHED_PKG=''; FAST_STREAK=0
        clear_idle
        st_var
        [ "$CUR_STATE" = official ] || do_switch official "检测到 disable"
        return 0
    fi

    load_pkgs
    if [ -z "$PKGS" ]; then
        CACHED_PID=''; CACHED_PKG=''; FAST_STREAK=0
        clear_idle
        st_var
        [ "$CUR_STATE" = official ] || do_switch official "配置目标列表为空"
        return 0
    fi

    # 1. 快路径：已校准且缓存的前台 PID 仍在目标列表、仍存活且仍在 /top-app，且未到抽检轮
    _need_verify=0
    if [ "$CPUSET_OK" -eq 1 ] && [ "$CALIBRATED" -eq 1 ] && [ -n "$CACHED_PID" ] && pkg_in_list "$CACHED_PKG"; then
        if proc_cmdline_is "$CACHED_PID" "$CACHED_PKG"; then
            if read_first_line "$PROC/$CACHED_PID/cpuset" && [ "$REPLY" = "/top-app" ]; then
                if [ "$FAST_STREAK" -lt "$VERIFY_EVERY" ]; then
                    LAST_ALIVE=1
                    FG_LAST=$CACHED_PKG
                    FAST_STREAK=$((FAST_STREAK + 1))
                    clear_idle
                    do_switch extreme
                    return 0
                fi
                # 到达抽检周期：跳过快路径，走 displays 复核一次以防第三方调度器造成假阳性
                _need_verify=1
            fi
        else
            CACHED_PID=''; CACHED_PKG=''; FAST_STREAK=0
        fi
    fi

    # 2. 进程探活（多参 pidof 优先，失败回退 ps）
    if [ "$_need_verify" -eq 1 ]; then
        ALIVE_FOUND=1
        TOPAPP_PID=$CACHED_PID
        TOPAPP_PKG=$CACHED_PKG
        ALIVE_PAIRS="$CACHED_PID:$CACHED_PKG"
    else
        detect_alive
        if [ "$ALIVE_FOUND" -eq 0 ]; then
            CACHED_PID=''; CACHED_PKG=''; FAST_STREAK=0
            clear_idle
            st_var
            [ "$CUR_STATE" = official ] || do_switch official "目标进程全部退出"
            return 0
        fi
    fi

    LAST_ALIVE=1

    # 3. 精准判定路径：单条 dumpsys window displays 同时取 mFocusedApp / mAwake / mDreamingLockscreen
    W=$(dumpsys window displays 2>/dev/null)
    parse_window_displays "$W"
    FG_LAST=$FG

    HIT=0
    [ -n "$FG" ] && pkg_in_list "$FG" && HIT=1

    if [ "$HIT" -eq 1 ]; then
        clear_idle
        do_switch extreme
        # 校准或刷新快路径缓存：仅当真实前台目标主进程当前 cpuset == /top-app 时启用
        FAST_STREAK=0
        if [ "$CPUSET_OK" -eq 1 ]; then
            _hit_pid=''
            for _pair in $ALIVE_PAIRS; do
                if [ "${_pair#*:}" = "$FG" ]; then
                    _cand=${_pair%%:*}
                    if read_first_line "$PROC/$_cand/cpuset" && [ "$REPLY" = "/top-app" ]; then
                        _hit_pid=$_cand
                        break
                    fi
                fi
            done
            if [ -n "$_hit_pid" ]; then
                CACHED_PID=$_hit_pid
                CACHED_PKG=$FG
                CALIBRATED=1
            fi
        fi
        return 0
    fi

    # 兼容无 mAwake= 的旧版系统或仿真 mock：仅在非前台时按需查 dumpsys power
    if [ "$AWAKE" -lt 0 ]; then
        AWAKE=$(dumpsys power 2>/dev/null | grep -c mWakefulness=Awake)
    fi

    # 假阳性熔断：若亮屏未锁屏、前台明确是别的应用，但目标进程却停在 /top-app，永久回退 displays
    if [ "$CPUSET_OK" -eq 1 ] && [ -n "$TOPAPP_PID" ] && [ "$AWAKE" -gt 0 ] && [ "$LOCKED" -eq 0 ] && [ -n "$FG" ]; then
        log "cpuset 复核不一致（$TOPAPP_PKG 在 /top-app 但前台=$FG），回退 dumpsys 模式"
        CPUSET_OK=0
        CALIBRATED=0
        CACHED_PID=''; CACHED_PKG=''; FAST_STREAK=0
    fi

    # 灭屏或锁屏：保持现状，删除 tick 暂停计时（保留累计秒数 idle_acc）
    if [ "$AWAKE" -eq 0 ] || [ "$LOCKED" -gt 0 ]; then
        [ -e "$DATA/idle_tick" ] && rm -f "$DATA/idle_tick" 2>/dev/null
        return 0
    fi

    # 切页瞬态或 dumpsys 异常返回空包名：不推进计时
    [ -z "$FG" ] && return 0

    NOW=$(date +%s)
    ACC=0
    if read_first_line "$DATA/idle_acc"; then
        case "$REPLY" in ''|*[!0-9]*) ACC=0 ;; *) ACC=$REPLY ;; esac
    fi

    if [ -f "$DATA/idle_tick" ]; then
        TICK=0
        if read_first_line "$DATA/idle_tick"; then
            case "$REPLY" in ''|*[!0-9]*) TICK=0 ;; *) TICK=$REPLY ;; esac
        fi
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

if [ "${ECL_SOURCE_ONLY:-0}" != 1 ]; then
    if [ "$1" = "--once" ]; then
        one_round
        _acc=''
        read_first_line "$DATA/idle_acc" && _acc=$REPLY
        [ -n "$_acc" ] && _acc="${_acc}秒" || _acc="无"
        echo "前台=${FG_LAST:-（本轮未查询）}"
        echo "档位=$(st) config=$(conf_count) 个 decrypt=$(dec_seg) 段 后台累计=$_acc"
        exit 0
    fi

    # 单实例（校验进程命令行，防止 PID 复用误判）
    if [ -f "$DATA/daemon.pid" ]; then
        _old=''
        read_first_line "$DATA/daemon.pid" && _old=$REPLY
        pid_matches "$_old" "daemon.sh" && exit 0
    fi
    echo $$ > "$DATA/daemon.pid"

    load_pkgs
    log "守护启动 pid=$$ 目标=$PKGS"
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
fi

#!/usr/bin/env bash
# ecl_autoscene 本地逻辑仿真：用假 dumpsys/ps/date 驱动 daemon.sh 与 switch.sh，
# 覆盖「前台命中 / 退到后台 / 满 30 分钟 / 进程消失 / 灭屏 / 锁屏 / 通知下拉 / disable」等分支。
# 用法（Git Bash）：bash test-logic.sh <模块目录>
set -u

MOD=${1:?用法: test-logic.sh <模块目录>}
MOD=$(cd "$MOD" && pwd)
WORK=$(mktemp -d)
ROOT=$WORK/root
MOCKS=$WORK/mocks
DATA=$ROOT/data/adb/ecl_autoscene
CFG=$ROOT/data/vendor/thermal/config
mkdir -p "$MOCKS" "$DATA" "$CFG"

PASS=0
FAIL=0
ok()   { PASS=$((PASS+1)); echo "  PASS  $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL  $1（实际：$2）"; }
check() { # 期望 实际 描述
    if [ "$1" = "$2" ]; then ok "$3"; else bad "$3" "$2"; fi
}

# ---------- 假命令 ----------
cat > "$MOCKS/dumpsys" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$MOCK_DIR/dumpsys.log"
if [ "$1" = power ]; then cat "$MOCK_DIR/power.txt"; fi
if [ "$1" = window ]; then cat "$MOCK_DIR/window.txt"; fi
EOF

cat > "$MOCKS/ps" <<'EOF'
#!/usr/bin/env bash
cat "$MOCK_DIR/procs.txt"
EOF

cat > "$MOCKS/pidof" <<'EOF'
#!/usr/bin/env bash
echo 1234
EOF

cat > "$MOCKS/setprop" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$MOCK_DIR/prop.log"
EOF

cat > "$MOCKS/getprop" <<'EOF'
#!/usr/bin/env bash
echo 1
EOF

cat > "$MOCKS/restorecon" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MOCKS/chattr" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MOCKS/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MOCKS/date" <<'EOF'
#!/usr/bin/env bash
case "$1" in
    +%s) cat "$MOCK_DIR/now" ;;
    *)   echo "2026-11-25 23:00:00" ;;
esac
EOF

cat > "$MOCKS/stat" <<'EOF'
#!/usr/bin/env bash
# 只支持 stat -c %s <file>
if [ "$1" = "-c" ] && [ "$2" = "%s" ]; then wc -c < "$3" | tr -d ' '; exit 0; fi
exit 1
EOF

chmod +x "$MOCKS"/*

# 加密/解密用替身（真机上是 aarch64 的 ecrypt，本地跑不了）
TESTMOD=$WORK/mod
cp -r "$MOD" "$TESTMOD"
printf '#!/usr/bin/env bash\ncase "$1" in enc|dec) cp "$2" "$3" ;; esac\n' > "$TESTMOD/bin/ecrypt"
chmod +x "$TESTMOD/bin/ecrypt"

# ---------- 场景辅助 ----------
set_time() { echo "$1" > "$WORK/now"; }
set_procs() { printf '%s\n' "$@" > "$WORK/procs.txt"; }
set_window() { # $1 = mFocusedApp 包名（空表示没有焦点行）
    if [ -z "${1:-}" ]; then : > "$WORK/window.txt"; else
        printf '  mCurrentFocus=Window{abc u0 NotificationShade}\n  mFocusedApp=ActivityRecord{def u0 %s/.Main t1}\n' "$1" > "$WORK/window.txt"
    fi
}
set_screen() { # awake|off|locked
    case "${1:-awake}" in
        awake)  printf '  mWakefulness=Awake\n' > "$WORK/power.txt"; echo "mShowingDream=false mDreamingLockscreen=false" >> "$WORK/window.txt" ;;
        off)    printf '  mWakefulness=Dozing\n' > "$WORK/power.txt"; echo "mShowingDream=false mDreamingLockscreen=false" >> "$WORK/window.txt" ;;
        locked) printf '  mWakefulness=Awake\n' > "$WORK/power.txt"; echo "mShowingDream=false mDreamingLockscreen=true" >> "$WORK/window.txt" ;;
    esac
}
round() { # 跑一轮
    ( cd "$TESTMOD" && ECL_ROOT=$ROOT MOCK_DIR=$WORK PATH="$MOCKS:$PATH" sh ./daemon.sh --once 2>&1 )
}
state() { cat "$DATA/state" 2>/dev/null || echo none; }
nconf() { ls "$CFG"/*.conf 2>/dev/null | wc -l | tr -d ' '; }
reset_all() {
    rm -rf "$DATA" "$CFG"; mkdir -p "$DATA" "$CFG"
    : > "$WORK/procs.txt"; : > "$WORK/dumpsys.log"; : > "$WORK/prop.log"
    set_time 1000000; set_screen awake; set_window com.miui.home
}

echo "模块：$MOD"
echo "工作区：$WORK"
echo

# ---------- 1. 没有目标进程、官方档：不该调用 dumpsys ----------
echo "[1] 空闲 + 官方档 → 快速路径"
reset_all
out=$(round)
check "official" "$(state)" "档位保持 official"
check "0" "$(wc -l < "$WORK/dumpsys.log" | tr -d ' ')" "完全没调用 dumpsys"
check "0" "$(nconf)" "config 无文件"

# ---------- 2. 目标进程在前台 → 极速档 ----------
echo "[2] 王者在游戏前台 → 切极速"
reset_all
set_procs com.tencent.tmgp.sgame
set_window com.tencent.tmgp.sgame
round >/dev/null
check "extreme" "$(state)" "档位切到 extreme"
check "3" "$(nconf)" "投放 3 个配置文件"
check "thermal-normal.conf" "$(ls "$CFG" | grep -c normal >/dev/null && echo thermal-normal.conf)" "底座文件已投放"

# ---------- 3. 退到桌面（进程还在）→ 保持 + 开始计时 ----------
echo "[3] 按 Home 回桌面（进程仍在）→ 保持极速并计时"
reset_all
set_procs com.tencent.tmgp.sgame
set_window com.tencent.tmgp.sgame
round >/dev/null
set_window com.miui.home
set_time 1000100
round >/dev/null
check "extreme" "$(state)" "仍为 extreme"
check "1" "$([ -f "$DATA/idle_since" ] && echo 1 || echo 0)" "已写入 idle_since"
check "1000100" "$(cat "$DATA/idle_since" 2>/dev/null)" "计时起点正确"

# ---------- 4. 后台满 30 分钟 → 回官方 ----------
echo "[4] 后台满 30 分钟 → 回官方"
set_time 1000100; echo 1000100 > "$DATA/idle_since"
set_time 1001901
round >/dev/null
check "official" "$(state)" "档位回到 official"
check "0" "$(nconf)" "config 已清空"
check "0" "$([ -f "$DATA/idle_since" ] && echo 1 || echo 0)" "计时文件已删除"

# ---------- 5. 进程消失 → 立即回官方 ----------
echo "[5] 划掉游戏（进程消失）→ 回官方"
reset_all
set_procs com.tencent.tmgp.sgame
set_window com.tencent.tmgp.sgame
round >/dev/null
set_procs
set_window com.miui.home
round >/dev/null
check "official" "$(state)" "档位回到 official"
check "0" "$(nconf)" "config 已清空"

# ---------- 6. 灭屏时计时暂停 ----------
echo "[6] 灭屏保活：不因超时回官方"
reset_all
set_procs com.tencent.tmgp.sgame
set_window com.tencent.tmgp.sgame
round >/dev/null
set_window com.miui.home; set_screen off
set_time 1000000; round >/dev/null
set_time 1005000
round >/dev/null
check "extreme" "$(state)" "灭屏 5000 秒仍保持 extreme"
check "0" "$([ -f "$DATA/idle_since" ] && echo 1 || echo 0)" "灭屏不写计时"

# ---------- 7. 锁屏时同样暂停 ----------
echo "[7] 锁屏：保持现状"
reset_all
set_procs com.tencent.tmgp.sgame
set_window com.tencent.tmgp.sgame
round >/dev/null
set_window com.android.systemui; set_screen locked
set_time 1000000; round >/dev/null
set_time 1005000; round >/dev/null
check "extreme" "$(state)" "锁屏 5000 秒仍保持 extreme"

# ---------- 8. 通知下拉不算退出 ----------
echo "[8] 下拉通知栏 → 仍算前台"
reset_all
set_procs com.tencent.tmgp.sgame
set_window com.tencent.tmgp.sgame
round >/dev/null
round >/dev/null
check "extreme" "$(state)" "仍是 extreme"
check "0" "$([ -f "$DATA/idle_since" ] && echo 1 || echo 0)" "没有开始计时"

# ---------- 9. disable 开关 ----------
echo "[9] disable 文件 → 回官方"
touch "$DATA/disable"
round >/dev/null
check "official" "$(state)" "档位回 official"
rm -f "$DATA/disable"

# ---------- 10. 子进程误判 ----------
echo "[10] 只有子进程残留（:xg_vip_service）→ 视为退出"
reset_all
set_procs "com.tencent.tmgp.sgame:xg_vip_service"
set_window com.miui.home
round >/dev/null
check "official" "$(state)" "官方档，子进程不算存活"

# ---------- 11. switch.sh 幂等 ----------
echo "[11] switch.sh 重复调用"
reset_all
( cd "$TESTMOD" && ECL_ROOT=$ROOT MOCK_DIR=$WORK PATH="$MOCKS:$PATH" sh ./switch.sh extreme ) >/dev/null 2>&1
a=$(nconf)
( cd "$TESTMOD" && ECL_ROOT=$ROOT MOCK_DIR=$WORK PATH="$MOCKS:$PATH" sh ./switch.sh extreme ) >/dev/null 2>&1
b=$(nconf)
check "3" "$a" "第一次投放 3 个文件"
check "$a" "$b" "第二次调用文件数不变"
( cd "$TESTMOD" && ECL_ROOT=$ROOT MOCK_DIR=$WORK PATH="$MOCKS:$PATH" sh ./switch.sh official ) >/dev/null 2>&1
check "0" "$(nconf)" "回官方后 config 清空"
check "official" "$(cat "$DATA/state")" "state 写入 official"

# ---------- 12. 空包名列表 ----------
echo "[12] config.conf 里没有 pkg= → 什么都不做"
reset_all
echo "# 空" > "$DATA/config.conf"
round >/dev/null
check "official" "$(state)" "保持 official"

# ---------- 13. 配置被清空后自愈 ----------
echo "[13] 极速档但 config 被清空 → 自动重放"
reset_all
set_procs com.tencent.tmgp.sgame
set_window com.tencent.tmgp.sgame
round >/dev/null
rm -f "$CFG"/*.conf          # 模拟被系统或用户清掉
round >/dev/null
check "extreme" "$(state)" "档位仍为 extreme"
check "3" "$(nconf)" "配置被重新投放"

# ---------- 14. 底座缺失 → 拒绝切档并回官方 ----------
echo "[14] conf/ 里缺 thermal-normal.conf → 拒绝切档"
reset_all
BROKEN=$WORK/mod-broken
rm -rf "$BROKEN"; cp -r "$TESTMOD" "$BROKEN"; rm -f "$BROKEN/conf/thermal-normal.conf"
( cd "$BROKEN" && ECL_ROOT=$ROOT MOCK_DIR=$WORK PATH="$MOCKS:$PATH" sh ./switch.sh extreme ) >/dev/null 2>&1
code=$?
check "official" "$(cat "$DATA/state" 2>/dev/null)" "档位留在 official"
check "0" "$(nconf)" "config 没有半成品"
check "1" "$code" "返回码为 1"

echo
echo "结果：PASS=$PASS FAIL=$FAIL"
echo "（工作区留在 $WORK 便于排查，可自行删除）"
[ "$FAIL" -eq 0 ]
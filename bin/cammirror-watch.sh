#!/system/bin/sh
# cammirror-watch.sh —— 守护进程：盯相机进程 + 负责所有界面重建
# 重建只在这里做，CGI 不再插手，避免双重重建互相打架。
#
# v5003：进程身份改为 pid+starttime，避免 pid 复用导致漏注入；
#        注入失败按 2s/5s/10s 退避重试，共 3 次；
#        lastinject 增加 st/attempt 字段，供控制台识别陈旧记录。

BASE=/data/local/cammirror
INJ=$BASE/bin/frida-inject16
JS=$BASE/bin/cammirror.js
MODEF=$BASE/mode
LOG=$BASE/daemon.log

# 日志轮转：启动时若超过 512KB 就清空，避免长期运行把 /data/local 写满
[ -f "$LOG" ] && [ "$(wc -c < "$LOG" 2>/dev/null || echo 0)" -gt 524288 ] && : > "$LOG"

echo $$ > $BASE/daemon.pid
trap 'rm -f $BASE/daemon.pid; exit 0' TERM INT

# 进程身份 = pid:starttime（/proc/<pid>/stat 第 22 字段），pid 被复用也能区分
proc_id() {
    [ -n "$1" ] && [ -d /proc/$1 ] || return 1
    ST=$(awk '{print $22}' /proc/$1/stat 2>/dev/null)
    [ -n "$ST" ] || return 1
    echo "$1:$ST"
}

# 进程里是否已经有 hook（守护被重启时避免重复注入，二次注入会挂两遍 hook）
already_hooked() {
    grep -qi 'frida' /proc/$1/maps 2>/dev/null
}

write_state() {   # $1=pid $2=rc $3=st $4=attempt
    printf 'pid=%s\nrc=%s\nst=%s\nattempt=%s\ntime=%s\n' \
        "$1" "$2" "$3" "$4" "$(date '+%F %T')" > $BASE/lastinject
}

# 重建一次界面；相机若被 finish 会自动拉回
rebuild_ui() {
    am start -n com.android.camera/.CameraActivity --activity-clear-task > /dev/null 2>&1
    sleep 2
    # clear-task 会让相机自行退出进程；无条件再拉一次（幂等：活着就带到前台）
    am start -n com.android.camera/.CameraActivity > /dev/null 2>&1
    echo "$(date '+%F %T') ui rebuilt ($1)" >> $LOG
}

LAST_ID=""      # 已处理过的进程身份
TRY=0           # 当前进程已尝试次数
NEXT_TRY=0      # 下次允许尝试的时间戳（秒）
DONE=0          # 当前进程是否已注入成功
LASTMODE=""

while true; do
    MODE=$(cat $MODEF 2>/dev/null)
    [ -z "$MODE" ] && MODE=C

    PID=$(pidof com.android.camera 2>/dev/null | awk '{print $1}')
    ID=$(proc_id "$PID")
    NOW=$(date +%s)

    # ---- 1. 模式变化 → 相机已在跑且已注入时，重建界面（只重建一次）----
    if [ -n "$LASTMODE" ] && [ "$MODE" != "$LASTMODE" ]; then
        case "$MODE$LASTMODE" in
            *A*)
                if [ -n "$ID" ] && [ "$ID" = "$LAST_ID" ] && [ "$DONE" = "1" ]; then
                    sleep 1.5                       # 等脚本自己换好 hook
                    rebuild_ui "mode $LASTMODE->$MODE"
                fi
                ;;
        esac
    fi
    LASTMODE=$MODE

    # ---- 2. 相机进程变化（含 pid 复用）→ 重置状态并注入 ----
    if [ -z "$ID" ]; then
        LAST_ID=""; TRY=0; NEXT_TRY=0; DONE=0
    else
        if [ "$ID" != "$LAST_ID" ]; then
            LAST_ID=$ID; TRY=0; NEXT_TRY=0; DONE=0
            # 守护重启 / 本脚本重入时，进程里已经有 hook 就别再注一遍
            if already_hooked "$PID"; then
                DONE=1
                echo "$(date '+%F %T') already hooked pid=$PID, skip inject" >> $LOG
            fi
        fi

        if [ "$MODE" != "OFF" ] && [ "$DONE" = "0" ] && [ "$TRY" -lt 3 ] && [ "$NOW" -ge "$NEXT_TRY" ]; then
            $INJ -p "$PID" -s "$JS" -e >> $LOG 2>&1
            RC=$?
            TRY=$((TRY + 1))
            write_state "$PID" "$RC" "${ID#*:}" "$TRY"

            if [ "$RC" = "0" ]; then
                DONE=1
                # 注入成功后，A 模式需要重建一次界面
                if [ "$MODE" = "A" ]; then
                    sleep 1.5
                    if [ -n "$(pidof com.android.camera)" ]; then
                        rebuild_ui "inject pid=$PID"
                    else
                        echo "$(date '+%F %T') skip rebuild: camera gone" >> $LOG
                    fi
                fi
            else
                # 退避：第 1 次失败等 2s，第 2 次 5s，第 3 次 10s
                case $TRY in
                    1) WAIT=2 ;;
                    2) WAIT=5 ;;
                    *) WAIT=10 ;;
                esac
                NEXT_TRY=$((NOW + WAIT))
                echo "$(date '+%F %T') inject failed pid=$PID rc=$RC attempt=$TRY, retry in ${WAIT}s" >> $LOG
            fi
        fi

        # 重试期间进程被替换则下一轮自动重新识别
        if [ "$DONE" = "0" ] && [ "$(proc_id "$PID")" != "$ID" ]; then
            LAST_ID=""
        fi
    fi

    printf 'daemonPid=%s\ncameraPid=%s\ninjectDone=%s\nts=%s\n' \
        "$$" "$PID" "$DONE" "$(date '+%F %T')" > $BASE/daemon.state

    sleep 0.2
done

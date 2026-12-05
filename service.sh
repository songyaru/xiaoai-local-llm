#!/bin/sh

umask 077
BASE_DIR=/data/local-llm
LOCK_DIR=/tmp/local-llm-supervisor.lock
PID_FILE=$LOCK_DIR/pid
LOG_FILE=/tmp/local-llm.log

is_running() {
    [ -f "$PID_FILE" ] || return 1
    supervisor=$(cat "$PID_FILE")
    case "$supervisor" in
        ''|*[!0-9]*) return 1 ;;
    esac
    kill -0 "$supervisor" 2>/dev/null || return 1
    case "$(tr '\000' ' ' < "/proc/$supervisor/cmdline" 2>/dev/null)" in
        *"$BASE_DIR/service.sh supervise"*) return 0 ;;
        *) return 1 ;;
    esac
}

stop_supervisor() {
    trap '' TERM INT
    if [ -n "$worker" ]; then
        kill "$worker" 2>/dev/null
        wait "$worker" 2>/dev/null
    fi
    rm -f "$PID_FILE"
    rmdir "$LOCK_DIR" 2>/dev/null
    exit 0
}

case "$1" in
    start)
        if is_running; then
            printf 'local-llm already running (PID %s)\n' "$supervisor"
            exit 0
        fi
        (
            trap '' HUP
            exec sh "$BASE_DIR/service.sh" supervise
        ) </dev/null >> "$LOG_FILE" 2>&1 &
        printf 'local-llm starting (PID %s)\n' "$!"
        ;;
    supervise)
        if ! mkdir "$LOCK_DIR" 2>/dev/null; then
            printf 'local-llm supervisor lock already exists\n'
            exit 1
        fi
        printf '%s\n' "$$" > "$PID_FILE"
        worker=
        trap stop_supervisor TERM INT
        while :; do
            if [ "$(wc -c < "$LOG_FILE")" -gt 131072 ]; then
                : > "$LOG_FILE"
            fi
            BRIDGE_LOG_FILE="$LOG_FILE" sh "$BASE_DIR/bridge.sh" watch &
            worker=$!
            wait "$worker"
            result=$?
            printf '%s watcher_exited code=%s; restarting\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$result"
            sleep 5 &
            worker=$!
            wait "$worker"
        done
        ;;
    stop)
        if is_running; then
            kill "$supervisor"
            attempt=0
            while is_running; do
                attempt=$((attempt + 1))
                if [ "$attempt" -ge 100 ]; then
                    printf 'local-llm stop timeout (PID %s)\n' "$supervisor" >&2
                    exit 1
                fi
                sleep 0.1
            done
            printf 'local-llm stopped (PID %s)\n' "$supervisor"
        else
            printf 'local-llm is not running\n'
        fi
        ;;
    status)
        if is_running; then
            printf 'local-llm running (PID %s)\n' "$supervisor"
        else
            printf 'local-llm is not running\n'
            exit 1
        fi
        ;;
    *)
        printf 'Usage: sh service.sh {start|stop|status}\n' >&2
        exit 2
        ;;
esac

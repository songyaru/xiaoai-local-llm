#!/bin/sh

umask 077
BASE_DIR=${BASE_DIR:-/data/local-llm}
. /usr/share/libubox/jshn.sh
. "$BASE_DIR/local-llm.conf"

if [ -z "$TAVILY_API_KEY" ] && [ -r "$TAVILY_KEY_FILE" ]; then
    TAVILY_API_KEY=$(tr -d '\r\n' < "$TAVILY_KEY_FILE")
fi
case "$TAVILY_API_KEY" in
    tvly-*) ;;
    *) TAVILY_API_KEY= ;;
esac

MUSIC_API=${MUSIC_API:-http://192.168.0.113:18080}
MUSIC_TIMEOUT=${MUSIC_TIMEOUT:-240}
MUSIC_PID_FILE=${MUSIC_PID_FILE:-/tmp/local-llm.music.pid}
MUSIC_HISTORY_FILE=${MUSIC_HISTORY_FILE:-/tmp/local-llm.music.history}
# 源轮询顺序（首中即停；yinyueku 慢放最后单独 20s）。local = 本地曲库兜底：
# 服务端扫登记目录按文件名匹配、任务就地 done、file_url=/media/… 零下载。
MUSIC_SOURCES=${MUSIC_SOURCES:-kuwo kugou netease qq yinyueku local}

log() {
    if [ -n "$BRIDGE_LOG_FILE" ] && [ "$(wc -c < "$BRIDGE_LOG_FILE")" -gt 131072 ]; then
        : > "$BRIDGE_LOG_FILE"
    fi
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

extract_request() {
    request_id=
    question=
    while IFS= read -r line; do
        case "$line" in
            *'"RecognizeResult"'*) ;;
            *) continue ;;
        esac
        [ "$(jsonfilter -q -s "$line" -e '@.header.namespace')" = SpeechRecognizer ] || continue
        [ "$(jsonfilter -q -s "$line" -e '@.header.name')" = RecognizeResult ] || continue
        [ "$(jsonfilter -q -s "$line" -e '@.payload.is_final')" = true ] || continue
        text=$(jsonfilter -q -s "$line" -e '@.payload.results[0].text')
        case "$text" in
            "$TRIGGER_WORD"*) ;;
            *) continue ;;
        esac
        dialog=$(jsonfilter -q -s "$line" -e '@.header.dialog_id')
        [ -n "$dialog" ] || continue
        request_id=$dialog
        question=${text#"$TRIGGER_WORD"}
        while :; do
            case "$question" in
                ' '*) question=${question#' '} ;;
                ，*) question=${question#，} ;;
                ,*) question=${question#,} ;;
                ：*) question=${question#：} ;;
                :*) question=${question#:} ;;
                。*) question=${question#。} ;;
                ？*) question=${question#？} ;;
                \?*) question=${question#?} ;;
                *) break ;;
            esac
        done
    done
}

extract_wakeup() {
    wakeup_id=
    while IFS= read -r line; do
        case "$line" in
            *'"Wakeup"'*|*'"Recognize"'*) ;;
            *) continue ;;
        esac
        event_name=$(jsonfilter -q -s "$line" -e '@.header.namespace' -e '@.header.name')
        case "$event_name" in
            "$(printf 'SpeechWakeup\nWakeup')"|"$(printf 'SpeechRecognizer\nRecognize')")
                event_id=$(jsonfilter -q -s "$line" -e '@.header.id')
                [ -n "$event_id" ] && wakeup_id=$event_id
                ;;
        esac
    done
}

history_reset() {
    rm -rf "$HISTORY_DIR"
    mkdir -p "$HISTORY_DIR" || return 1
    printf '1\n' > "$HISTORY_DIR/seq"
    date '+%s' > "$HISTORY_DIR/ts"
    history_first=
    history_last=
}

# Drop history when idle, and expose the surviving turn range to build_request.
history_load() {
    if [ ! -f "$HISTORY_DIR/seq" ]; then
        history_reset
        return 1
    fi
    ts=$(cat "$HISTORY_DIR/ts" 2>/dev/null)
    case "$ts" in
        ''|*[!0-9]*) history_reset; return 1 ;;
    esac
    now=$(date '+%s')
    if [ $((now - ts)) -gt "$HISTORY_TTL" ]; then
        log "history_expired idle=$((now - ts))s" >&2
        history_reset
        return 1
    fi
    seq=$(cat "$HISTORY_DIR/seq" 2>/dev/null)
    case "$seq" in
        ''|*[!0-9]*) history_reset; return 1 ;;
    esac
    history_last=$((seq - 1))
    history_first=$((seq - HISTORY_TURNS))
    [ "$history_first" -ge 1 ] || history_first=1
    [ "$history_first" -le "$history_last" ] || return 1
    return 0
}

history_append() {
    [ -d "$HISTORY_DIR" ] || history_reset || return 1
    seq=$(cat "$HISTORY_DIR/seq" 2>/dev/null)
    case "$seq" in
        ''|*[!0-9]*) seq=1 ;;
    esac
    printf '%s' "$1" > "$HISTORY_DIR/$seq.q" || return 1
    printf '%s' "$2" > "$HISTORY_DIR/$seq.a" || return 1
    next=$((seq + 1))
    printf '%s\n' "$next" > "$HISTORY_DIR/seq"
    stale=1
    oldest=$((next - HISTORY_TURNS))
    [ "$oldest" -ge 1 ] || oldest=1
    while [ "$stale" -lt "$oldest" ]; do
        rm -f "$HISTORY_DIR/$stale.q" "$HISTORY_DIR/$stale.a"
        stale=$((stale + 1))
    done
    date '+%s' > "$HISTORY_DIR/ts"
}

needs_search() {
    case "$1" in
        *查一下*|*查一查*|*查下*|*查查*|*搜一下*|*搜一搜*|*搜下*|*搜搜*|*搜索一下*|*联网查*|*上网查*) return 0 ;;
    esac
    return 1
}

build_search_request() {
    search_topic=general
    search_time_range=
    case "$1" in
        *新闻*|*头条*|*时事*|*最新消息*|*国际动态*|*发生了什么*)
            search_topic=news
            search_time_range=day
            ;;
    esac
    json_init
    json_add_string query "$1"
    json_add_string search_depth basic
    json_add_int max_results "$TAVILY_RESULTS"
    json_add_boolean include_answer 0
    json_add_boolean include_raw_content 0
    json_add_string topic "$search_topic"
    [ -n "$search_time_range" ] && json_add_string time_range "$search_time_range"
    json_dump
    json_cleanup
}

query_search() {
    search_context=
    build_search_request "$1" > "$work/search-request.json"
    if ! run_command curl --fail --silent --show-error --connect-timeout 5 \
        --max-time "$SEARCH_TIMEOUT" --max-filesize 524288 \
        -H 'Content-Type: application/json' \
        -H "Authorization: Bearer $TAVILY_API_KEY" \
        --data-binary "@$work/search-request.json" \
        -o "$work/search-response.json" "$TAVILY_URL"; then
        log 'search_request_failed' >&2
        return 1
    fi
    [ "$(jsonfilter -q -i "$work/search-response.json" -t '@.results')" = array ] || {
        log 'search_invalid_response' >&2
        return 1
    }
    result_index=0
    while [ "$result_index" -lt "$TAVILY_RESULTS" ]; do
        title=$(jsonfilter -q -i "$work/search-response.json" -e "@.results[$result_index].title")
        url=$(jsonfilter -q -i "$work/search-response.json" -e "@.results[$result_index].url")
        snippet=$(jsonfilter -q -i "$work/search-response.json" -e "@.results[$result_index].content")
        [ -n "$title$url$snippet" ] || break
        search_context="$search_context
[$((result_index + 1))] 标题：$title
网址：$url
摘要：$snippet"
        result_index=$((result_index + 1))
    done
    [ -n "$search_context" ] || { log 'search_empty_result' >&2; return 2; }
    log "search_results_received count=$result_index" >&2
    return 0
}

build_request() {
    current_datetime=$(date '+%Y-%m-%d %H:%M:%S')
    current_weekday=$(date '+%u')
    case "$current_weekday" in
        1) weekday=星期一 ;;
        2) weekday=星期二 ;;
        3) weekday=星期三 ;;
        4) weekday=星期四 ;;
        5) weekday=星期五 ;;
        6) weekday=星期六 ;;
        7) weekday=星期日 ;;
        *) weekday= ;;
    esac
    date_context="当前日期时间：$current_datetime（北京时间，UTC+8"
    [ -n "$weekday" ] && date_context="$date_context，$weekday"
    date_context="$date_context）。回答日期、时间、星期相关问题时，请以此为准，不要凭训练记忆猜测。"

    system_content="$SYSTEM_PROMPT

$date_context"
    if [ -n "$2" ]; then
        # Some chat templates (e.g. qwen36) require exactly one system message at the beginning.
        system_content="$system_content

$SEARCH_SYSTEM_PROMPT

$2"
    fi
    if [ -n "$history_first" ]; then
        system_content="$system_content

这是同一个会话的连续对话，已保留最近几轮问答。请结合上文回答，代词和省略要按上下文理解。"
    fi
    json_init
    json_add_string model "$MODEL_NAME"
    json_add_array messages
    json_add_object ''
    json_add_string role system
    json_add_string content "$system_content"
    json_close_object
    turn=$history_first
    while [ -n "$turn" ] && [ "$turn" -le "$history_last" ]; do
        past_question=$(cat "$HISTORY_DIR/$turn.q" 2>/dev/null)
        past_answer=$(cat "$HISTORY_DIR/$turn.a" 2>/dev/null)
        if [ -n "$past_question$past_answer" ]; then
            json_add_object ''
            json_add_string role user
            json_add_string content "$past_question"
            json_close_object
            json_add_object ''
            json_add_string role assistant
            json_add_string content "$past_answer"
            json_close_object
        fi
        turn=$((turn + 1))
    done
    json_add_object ''
    json_add_string role user
    json_add_string content "$1"
    json_close_object
    json_close_array
    json_add_int max_tokens 512
    json_add_double temperature 0.5
    json_add_boolean stream 0
    json_add_string reasoning_effort none
    json_dump
    json_cleanup
}

run_command() {
    "$@" &
    active_pid=$!
    wait "$active_pid"
    command_result=$?
    active_pid=
    return "$command_result"
}

model_base_url() {
    case "$MODEL_URL" in
        */v1/chat/completions) printf '%s\n' "${MODEL_URL%/v1/chat/completions}" ;;
        *) printf '%s\n' "${MODEL_URL%/chat/completions}" ;;
    esac
}

auto_select_model() {
    base_url=$(model_base_url)
    models_url="$base_url/v1/models"
    api_models_url="$base_url/api/v0/models"

    if run_command curl --fail --silent --show-error --connect-timeout 5 \
        --max-time 10 -o "$work/auto-models.json" "$api_models_url"; then
        count=$(jsonfilter -q -i "$work/auto-models.json" -e '@.data[*].id' | wc -l | tr -d ' ')
        index=0
        while [ "$index" -lt "$count" ]; do
            state=$(jsonfilter -q -i "$work/auto-models.json" -e "@.data[$index].state")
            if [ "$state" = loaded ]; then
                candidate=$(jsonfilter -q -i "$work/auto-models.json" -e "@.data[$index].id")
                case "$candidate" in
                    ''|*embedding*) ;;
                    *) MODEL_NAME=$candidate; return 0 ;;
                esac
            fi
            index=$((index + 1))
        done
    fi

    if run_command curl --fail --silent --show-error --connect-timeout 5 \
        --max-time 10 -o "$work/auto-models.json" "$models_url"; then
        candidate=$(jsonfilter -q -i "$work/auto-models.json" -e '@.data[0].id')
        case "$candidate" in
            ''|*embedding*) return 1 ;;
            *) MODEL_NAME=$candidate; return 0 ;;
        esac
    fi
    return 1
}

query_model_once() {
    build_request "$1" "$2" > "$work/request.json"
    if ! run_command curl --fail --silent --show-error --connect-timeout 5 \
        --max-time "$REQUEST_TIMEOUT" --max-filesize 262144 \
        -H 'Content-Type: application/json' \
        --data-binary "@$work/request.json" \
        -o "$work/response.json" "$MODEL_URL"; then
        log 'model_request_failed' >&2
        return 1
    fi
    [ "$(jsonfilter -q -i "$work/response.json" -t '@.choices[0].message.content')" = string ] || return 1
    answer=$(jsonfilter -q -i "$work/response.json" -e '@.choices[0].message.content')
    [ -n "$answer" ] || { log 'model_empty_answer' >&2; return 1; }
}

query_model() {
    query_model_once "$1" "$2"
    status=$?
    [ "$status" -eq 0 ] && return 0
    [ "${MODEL_FALLBACK_ENABLED:-1}" = 1 ] || return "$status"

    old_model=$MODEL_NAME
    if auto_select_model && [ "$MODEL_NAME" != "$old_model" ]; then
        log "model_fallback $old_model -> $MODEL_NAME" >&2
        query_model_once "$1" "$2"
        fallback_status=$?
        [ "$fallback_status" -eq 0 ] || MODEL_NAME=$old_model
        return "$fallback_status"
    fi
    return "$status"
}

speak() {
    json_init
    json_add_string text "$1"
    json_add_int save 1
    tts_request=$(json_dump)
    json_cleanup
    run_command /usr/bin/mphelper pause >/dev/null 2>&1
    audio_path=
    tts_attempt=1
    while [ "$tts_attempt" -le 6 ]; do
        if run_command ubus -t 15 call mibrain text_to_speech "$tts_request" > "$work/tts-result.json"; then
            tts_info=$(jsonfilter -q -i "$work/tts-result.json" -e '@.info')
            audio_path=$(jsonfilter -q -s "$tts_info" -e '@.path')
            case "$audio_path" in
                /tmp/tts/*)
                    [ -f "$audio_path" ] && break
                    log "tts_audio_not_found attempt=$tts_attempt" >&2
                    ;;
                *) log "tts_not_ready attempt=$tts_attempt" >&2 ;;
            esac
        else
            log "tts_request_failed attempt=$tts_attempt" >&2
        fi
        tts_attempt=$((tts_attempt + 1))
        [ "$tts_attempt" -le 6 ] && sleep 1
    done
    if [ -z "$audio_path" ] || [ ! -f "$audio_path" ]; then
        log 'tts_missing_audio'
        return 1
    fi
    log 'tts_playback_started'
    run_command /usr/bin/miplayer -f "$audio_path" >/dev/null 2>&1
    result=$?
    rm -f "$audio_path"
    audio_path=
    [ "$result" -eq 0 ] || return "$result"
    log 'tts_playback_completed'
}

# ==================== Music (lenomusic-api) ====================
# 模型回答里带 ♪MUSIC:<歌名> <歌手> 标记 → 搜索取 ref → 提交下载 → 等 done
# → miplayer 直接播 /music/ 的 URL（音箱流式播放，零落盘）。

# 音箱上没有 od；用 hexdump 的 3 位八进制流 + awk 手算转 %XX。
# 白名单用 index() 不用正则（busybox awk 的正则匹配单字符不稳），
# "/" 必须留字面——服务端不把 %2F 当路径分隔符解码（实测 404）。
music_urlencode() {
    printf '%s' "$1" | hexdump -v -e '1/1 "%03o "' | awk '
    BEGIN { safe = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._~-" "/"; }
    {
        for (i = 1; i <= NF; i++) {
            v = (substr($i,1,1)-0)*64 + (substr($i,2,1)-0)*8 + (substr($i,3,1)-0)
            c = sprintf("%c", v)
            if (index(safe, c) > 0) printf "%s", c
            else printf "%%%02X", v
        }
    }'
}

# 按源轮询（MUSIC_SOURCES 可覆盖顺序）：yinyueku 实测要 13-46s 会拖死全源搜索，
# 所以排最后、单独给 20s；网络源都是秒级，首个命中即停。local 排最末 = 网络源
# 全挂/全空时从本地曲库兜底（服务端扫目录匹配，任务就地 done，file_url=/media/…）。
# 第二参 = artist 模式（歌手电台）：取 songs[0..2] 全部 ref（music_refs 空格分隔），
# song 模式（默认）只取 songs[0]。第三参 = 返回条数上限（默认 3；
# 越界顺延要更多候选，传大一点）。
music_pick() {
    music_query=$1
    for music_src in $MUSIC_SOURCES; do
        if [ "$music_src" = yinyueku ]; then music_mt=20; else music_mt=12; fi
        if run_command curl --fail --silent --show-error --connect-timeout 5 \
            --max-time "$music_mt" --get \
            --data-urlencode "q=$1" --data-urlencode "limit=${3:-3}" \
            --data-urlencode "source=$music_src" \
            -o "$work/music-search.json" "$MUSIC_API/api/search"; then
            if [ "$(jsonfilter -q -i "$work/music-search.json" -t '@.songs')" = array ]; then
                music_ref=$(jsonfilter -q -i "$work/music-search.json" -e '@.songs[0].ref')
                music_title=$(jsonfilter -q -i "$work/music-search.json" -e '@.songs[0].title')
                music_artist=$(jsonfilter -q -i "$work/music-search.json" -e '@.songs[0].artist')
                if [ -n "$music_ref" ]; then
                    if [ "${2:-song}" = artist ]; then
                        music_refs=$(jsonfilter -q -i "$work/music-search.json" -e '@.songs[*].ref')
                        music_titles=$(jsonfilter -q -i "$work/music-search.json" -e '@.songs[*].title')
                        music_artists=$(jsonfilter -q -i "$work/music-search.json" -e '@.songs[*].artist')
                        log "music_selected src=$music_src mode=artist refs=$music_refs" >&2
                    else
                        log "music_selected src=$music_src ref=$music_ref title=$music_title artist=$music_artist" >&2
                    fi
                    return 0
                fi
            fi
        fi
    done
    log 'music_search_failed' >&2
    return 1
}

music_submit() {
    # g_cache 是服务端每 worker 独立的 Dict（闭包不跨线程）——搜索灌进 worker A、
    # submit 落到 worker B 会 404。重试一次（重新搜索灌缓存 + 换 worker 概率）。
    music_attempt=1
    while [ "$music_attempt" -le 2 ]; do
        if run_command curl --fail --silent --show-error --connect-timeout 5 \
            --max-time 20 --data-urlencode "ref=$music_ref" \
            -o "$work/music-task.json" "$MUSIC_API/api/download"; then
            music_task=$(jsonfilter -q -i "$work/music-task.json" -e '@.task.id')
            [ -n "$music_task" ] || { log 'music_submit_bad_json' >&2; return 1; }
            return 0
        fi
        music_attempt=$((music_attempt + 1))
        [ "$music_attempt" -le 2 ] || break
        log "music_submit_retry attempt=$music_attempt ref=$music_ref" >&2
        music_pick "$music_query" || { log 'music_submit_repick_failed' >&2; return 1; }
    done
    log 'music_submit_failed' >&2
    return 1
}

music_wait() {
    [ -n "$music_task" ] || { log 'music_wait_no_task' >&2; return 1; }
    waited=0
    while [ "$waited" -lt "$MUSIC_TIMEOUT" ]; do
        if run_command curl --fail --silent --show-error --connect-timeout 5 \
            --max-time 10 -o "$work/music-poll.json" "$MUSIC_API/api/tasks/$music_task"; then
            music_state=$(jsonfilter -q -i "$work/music-poll.json" -e '@.task.state')
            case "$music_state" in
                done)
                    music_file=$(jsonfilter -q -i "$work/music-poll.json" -e '@.task.file_url')
                    [ -n "$music_file" ] || return 1
                    return 0 ;;
                failed|cancelled)
                    music_err=$(jsonfilter -q -i "$work/music-poll.json" -e '@.task.error')
                    log "music_download_failed state=$music_state err=$music_err" >&2
                    return 1 ;;
            esac
        fi
        sleep 3
        waited=$((waited + 3))
    done
    log 'music_download_timeout' >&2
    return 1
}

music_play() {
    # 第二参数 = 是否循环；第三参数 = 1 时子 shell 脱离（musicplay 子命令用，
    # ssh 会话结束不留孤儿；watch 链路保持 wait 以保留取消语义）。
    # 第四参数 = 1 时跳过入栈（artist 电台播放阶段，下载阶段已 push 过）。
    music_url="$MUSIC_API$(music_urlencode "$music_file")"
    log "music_playback_started url=$music_url loop=${2:-0} detach=${3:-0}" >&2
    [ "${4:-0}" = 1 ] || music_history_push
    # 固件 mediaplayer 的内容列表（故事/推荐）和 miplayer 是两条独立音频管线，
    # 不停固件侧会叠播——起播前 pause 掉（焦点语义同手机音乐 App 抢焦点）。
    ubus -t 5 call mediaplayer player_play_operation \
        '{"action":"pause","media":"common"}' >/dev/null 2>&1
    if [ "${3:-0}" = 1 ]; then
        (
            if [ "${2:-0}" = 1 ]; then
                /usr/bin/miplayer -f "$music_url" --loop >/dev/null 2>&1 </dev/null &
            else
                /usr/bin/miplayer -f "$music_url" >/dev/null 2>&1 </dev/null &
            fi
            printf '%s\n' "$!" > "$MUSIC_PID_FILE"
            wait "$!"
        ) </dev/null >/dev/null 2>&1 &
        return 0
    fi
    if [ "${2:-0}" = 1 ]; then
        /usr/bin/miplayer -f "$music_url" --loop >/dev/null 2>&1 &
    else
        /usr/bin/miplayer -f "$music_url" >/dev/null 2>&1 &
    fi
    music_mplayer=$!
    printf '%s\n' "$music_mplayer" > "$MUSIC_PID_FILE"
    wait "$music_mplayer"
    result=$?
    rm -f "$MUSIC_PID_FILE"
    music_mplayer=
    [ "$result" -eq 0 ] || log "music_playback_failed code=$result" >&2
    log 'music_playback_finished' >&2
    return "$result"
}

# 杀掉在播的音乐（唤醒/新请求/手动 musicstop 都走这）。
# 只认 pidfile + cmdline 里是 miplayer，避免误杀别人的进程。
music_kill() {
    [ -f "$MUSIC_PID_FILE" ] || return 0
    music_pid=$(cat "$MUSIC_PID_FILE" 2>/dev/null)
    case "$music_pid" in ''|*[!0-9]*) rm -f "$MUSIC_PID_FILE"; return 0 ;; esac
    case "$(tr '\000' ' ' < "/proc/$music_pid/cmdline" 2>/dev/null)" in
        *miplayer*)
            kill "$music_pid" 2>/dev/null
            log "music_stopped pid=$music_pid" >&2 ;;
    esac
    rm -f "$MUSIC_PID_FILE"
}

# 点播历史栈：每行一个 music_file（原值），最新在末尾，栈尾 = 当前曲。
# 重播/切回同一首 = 删旧条目挪到队尾（来回切歌不堆重复，光标不会
# 被首次匹配钉在中段）；新点播直接追加队尾。
music_history_push() {
    [ -n "$music_file" ] || return 0
    [ -f "$MUSIC_HISTORY_FILE" ] || : > "$MUSIC_HISTORY_FILE"
    if grep -qxF -- "$music_file" "$MUSIC_HISTORY_FILE" 2>/dev/null; then
        grep -vxF -- "$music_file" "$MUSIC_HISTORY_FILE" > "$MUSIC_HISTORY_FILE.tmp" 2>/dev/null
        mv "$MUSIC_HISTORY_FILE.tmp" "$MUSIC_HISTORY_FILE"
    fi
    printf '%s\n' "$music_file" >> "$MUSIC_HISTORY_FILE"
    log "music_history_push idx=$(( $(wc -l < "$MUSIC_HISTORY_FILE" | tr -d ' ') ))" >&2
}

music_history_index() {
    # $1 = 要找的 music_file；输出 1-based 行号，没有则空。
    music_idx=0
    while IFS= read -r music_line; do
        music_idx=$((music_idx + 1))
        [ "$music_line" = "$1" ] && { printf '%s\n' "$music_idx"; return 0; }
    done < "$MUSIC_HISTORY_FILE" 2>/dev/null
    return 1
}

# 历史栈切歌：next/prev 由 answer_question 的文本匹配调用（「请问 上一首/下一首」），
# pause 由 instruction.log 的 PlaybackController Pause 指令扫描调用（「退出」）。
# prev/next = 栈内移光标；pause = 只杀不切、光标不动。
# 栈空 → 只杀不切（等同停）；越界 → music_more_of_artist 顺延当前歌手的
# 其他歌，没有才停。
music_switch() {
    music_more_tried=
    [ -f "$MUSIC_HISTORY_FILE" ] || { log 'music_switch_no_history' >&2; return 1; }
    music_total=$(wc -l < "$MUSIC_HISTORY_FILE" | tr -d ' ')
    [ "$music_total" -ge 1 ] || { log 'music_switch_empty_history' >&2; return 1; }
    # 当前播放的 URL 从 pidfile 进程的 cmdline 反推不可靠（URL 被编码），
    # 直接用栈尾 = 当前曲（music_history_push 后栈尾必是当前）。
    music_cur=$(tail -n 1 "$MUSIC_HISTORY_FILE")
    music_cur_idx=$(music_history_index "$music_cur")
    [ -n "$music_cur_idx" ] || music_cur_idx=$music_total
    if [ "$1" = pause ]; then
        log "music_switch dir=pause idx=$music_cur_idx (stop only)" >&2
        music_kill
        return 0
    fi
    if [ "$1" = prev ]; then
        music_target_idx=$((music_cur_idx - 1))
    else
        music_target_idx=$((music_cur_idx + 1))
    fi
    if [ "$music_target_idx" -lt 1 ] || [ "$music_target_idx" -gt "$music_total" ]; then
        log "music_switch_out_of_range dir=$1 idx=$music_cur_idx total=$music_total" >&2
        music_kill
        music_more_of_artist && return 0
        return 1
    fi
    music_file=$(sed -n "${music_target_idx}p" "$MUSIC_HISTORY_FILE")
    log "music_switch dir=$1 from=$music_cur_idx to=$music_target_idx file=$music_file" >&2
    music_kill
    music_loop=0
    music_play
}

# 越界顺延：切到头/尾后在当前歌手的库里继续找别的歌，逐个候选跳过
# 栈里已播过的（文件名前缀「曲名 - 」匹配 + 路径精确匹配），找到即起播。
# 歌手从栈尾文件名「曲名 - 歌手.flac」解析，名字里没有「 - 」就放弃。
# music_more_tried = 已经尝试过顺延（决定失败话术是「没有别的歌」还是「到头了」）。
music_more_of_artist() {
    music_more_tried=
    music_more_stem=${music_cur##*/}
    music_more_stem=${music_more_stem%.*}
    case "$music_more_stem" in
        *" - "*) music_more_artist=${music_more_stem##* - } ;;
        *) return 1 ;;
    esac
    [ -n "$music_more_artist" ] || return 1
    music_more_tried=1
    music_pick "$music_more_artist" artist 10 || return 1
    music_more_refs=$music_refs
    music_more_titles=$music_titles
    music_more_n=0
    while [ -n "$music_more_refs" ]; do
        music_more_ref=$(printf '%s\n' "$music_more_refs" | head -n 1)
        music_more_refs=$(printf '%s\n' "$music_more_refs" | sed '1d')
        music_more_n=$((music_more_n + 1))
        music_more_title=$(printf '%s\n' "$music_more_titles" | sed -n "${music_more_n}p")
        # 标题预筛：栈里某条目以「曲名 - 」开头 = 播过，跳过不下载。
        music_more_dup=
        while IFS= read -r music_more_line; do
            music_more_line_stem=${music_more_line##*/}
            music_more_line_stem=${music_more_line_stem%.*}
            case "$music_more_line_stem" in
                "$music_more_title - "*) music_more_dup=1; break ;;
            esac
        done < "$MUSIC_HISTORY_FILE"
        [ -n "$music_more_dup" ] && continue
        music_ref=$music_more_ref
        music_query=$music_more_artist
        music_submit || continue
        music_wait || continue
        # 下载后兜底：同一首歌换源可能路径不同，精确匹配栈再拦一道。
        grep -qxF -- "$music_file" "$MUSIC_HISTORY_FILE" 2>/dev/null && continue
        log "music_more_played title=$music_more_title artist=$music_more_artist" >&2
        music_loop=0
        music_play
        return 0
    done
    return 1
}

# 切歌失败（栈空/越界）时的播报话术。
music_switch_fail() {
    if [ ! -s "$MUSIC_HISTORY_FILE" ]; then
        speak '还没有在放歌。'
    elif [ -n "$music_more_tried" ]; then
        speak '没有其他歌了。'
    elif [ "$1" = prev ]; then
        speak '已经是第一首了。'
    else
        speak '已经是最后一首了。'
    fi
}

# 扫 instruction.log 找 PlaybackController Pause 指令（「退出」停播）。
# 上一首/下一首已改走 answer_question 文本匹配，这里只剩 Pause（只杀不切、幂等）。
# 固件会在新一轮对话时清空/重写日志，行号偏移不可靠——改用指令行的 id 去重：
# music_seen_switch_ids 记录已处理过的指令 id，每行有唯一 id 字段。
# 用法：music_extract_switch "$snapshot" → 置 music_last_switch 为 pause|空
music_extract_switch() {
    music_last_switch=
    while IFS= read -r music_line; do
        case "$music_line" in
            *'"PlaybackController"'*) ;;
            *) continue ;;
        esac
        case "$music_line" in
            *'"Pause"'*) ;;
            *) continue ;;
        esac
        music_instr_id=$(printf '%s' "$music_line" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
        [ -n "$music_instr_id" ] || continue
        case " $music_seen_switch_ids " in
            *" $music_instr_id "*) continue ;;
        esac
        music_seen_switch_ids="$music_seen_switch_ids $music_instr_id"
        music_last_switch=pause
    done <<EOF
$1
EOF
    return 0
}

# 第二个参数 = 是否已在 answer_question 里播过引导语（避免模板二次播报）。
# 第三参 = artist 模式（歌手电台）：先全部下载入栈，再逐首播（非 detach，
# music_play 的 wait 阻塞到播完才推进下一首），全部播完才返回。
music_flow() {
    if [ "${3:-song}" = artist ]; then
        music_pick "$1" artist || { speak '音乐库暂时没找到这位歌手的歌。'; return 1; }
        [ "${2:-0}" = 1 ] || speak "好的，来几首$1的歌。"
        music_refs_left=$music_refs
        music_files=
        while [ -n "$music_refs_left" ]; do
            music_one_ref=$(printf '%s' "$music_refs_left" | head -n 1)
            music_refs_left=$(printf '%s' "$music_refs_left" | sed '1d')
            music_ref=$music_one_ref
            if music_submit && music_wait; then
                music_history_push
                music_files="$music_files
$music_file"
            else
                log "music_artist_download_failed ref=$music_one_ref" >&2
            fi
        done
        # 逐首播：每首设 music_file 后 music_play（wait 阻塞到播完）。
        # 被打断（退出/新歌/唤醒 → music_kill）时 wait 返回非 0 → 停整个电台流。
        music_files=$(printf '%s' "$music_files" | sed '/^$/d')
        [ -n "$music_files" ] || { speak '这几首都下载失败了，回头再试一次。'; return 1; }
        while [ -n "$music_files" ]; do
            music_one_file=$(printf '%s' "$music_files" | head -n 1)
            music_files=$(printf '%s' "$music_files" | sed '1d')
            music_file=$music_one_file
            music_play "" 0 0 1
            [ "$?" -eq 0 ] || { log 'music_artist_interrupted' >&2; break; }
        done
        return 0
    fi
    music_pick "$1" || { speak '音乐库暂时没找到这首歌。'; return 1; }
    [ "${2:-0}" = 1 ] || speak "好的，$music_title，$music_artist，开始播放。"
    music_submit || { speak '下载任务没提交成功。'; return 1; }
    music_wait || { speak '这首歌下载失败了，回头再试一次。'; return 1; }
    music_play
}

answer_question() {
    if [ "$2" = takeover ]; then
        log 'voice_request_accepted'
        # Cancelling midway through restart can leave the native voice service stopped.
        /etc/init.d/mico_aivs_lab restart >/dev/null 2>&1 || { log 'voice_restart_failed'; return 1; }
    fi
    if [ -z "$1" ]; then
        speak '请在请问后面说出你的问题。'
        return
    fi
    case "$1" in
        *重新开始*|*重新聊*|*清空记忆*|*忘掉上面*|*忘掉之前*|*别参考上面*|*新话题*)
            history_reset
            speak '好的，我们重新开始。'
            return
            ;;
        *下一首*)
            music_switch next || music_switch_fail next
            return 0
            ;;
        *上一首*)
            music_switch prev || music_switch_fail prev
            return 0
            ;;
    esac
    history_load
    search_context=
    search_note=
    if needs_search "$1"; then
        log 'search_requested' >&2
        if [ -z "$TAVILY_API_KEY" ]; then
            log 'search_not_configured' >&2
            search_note=$SEARCH_NOT_CONFIGURED_NOTE
        else
            query_search "$1"
            search_status=$?
            case "$search_status" in
                0) ;;
                2) search_note=$SEARCH_EMPTY_NOTE ;;
                *) search_note=$SEARCH_FAILURE_NOTE ;;
            esac
        fi
    fi
    if ! query_model "$1" "$search_context"; then
        speak '暂时连接不上本地模型，请检查模型电脑和网络后再试。'
        return 1
    fi
    log 'model_reply_received'
    history_answer=$answer
    if [ -n "$search_note" ]; then
        answer="$search_note$answer"
    fi
    music_line=$(printf '%s\n' "$answer" | grep -m1 '♪MUSIC:' 2>/dev/null)
    if [ -n "$music_line" ]; then
        music_query=${music_line#*♪MUSIC:}
        while :; do
            case "$music_query" in
                ' '*) music_query=${music_query#' '} ;;
                *) break ;;
            esac
        done
        music_intro=$(printf '%s\n' "$answer" | awk '/♪MUSIC:/{exit} {print}')
        log "music_intent q=$music_query" >&2
        history_append "$1" "$answer"
        # 「播放 X 的歌/歌曲」泛指 → 歌手电台模式（多首入栈依次播）。
        music_mode=song
        case "$music_query" in
            *的歌*|*歌曲*|*的歌儿*) music_mode=artist ;;
        esac
        if [ -n "$music_intro" ]; then
            speak "$music_intro"
            music_flow "$music_query" 1 "$music_mode"
        else
            music_flow "$music_query" 0 "$music_mode"
        fi
        return 0
    fi
    # Only remember turns the user actually heard; an interrupted or
    # filter-blocked playback leaves no trace in the context.
    speak "$answer"
    speak_result=$?
    [ "$speak_result" -eq 0 ] && history_append "$1" "$history_answer"
    return "$speak_result"
}

stop_answer() {
    [ -n "$answer_pid" ] || return 0
    if read -r child_pid child_name child_state child_parent child_rest 2>/dev/null < "/proc/$answer_pid/stat"; then
        if [ "$child_parent" = "$watcher_pid" ]; then
            kill "$answer_pid" 2>/dev/null
            log 'previous_answer_cancelled'
        fi
    fi
    wait "$answer_pid" 2>/dev/null
    answer_pid=
    answer_dialog=
}

start_answer() {
    (
        work=$(mktemp -d /tmp/local-llm.XXXXXX) || exit 1
        answer_pid=
        active_pid=
        audio_path=
        trap cleanup EXIT
        trap 'exit 0' INT TERM
        answer_question "$1" takeover || log 'voice_request_failed'
    ) &
    answer_pid=$!
    answer_dialog=$request_id
}

watch_requests() {
    read -r watcher_pid watcher_stat < /proc/self/stat
    answer_pid=
    answer_dialog=
    music_seen_switch_ids=
    previous=$(cat "$INSTRUCTION_LOG" 2>/dev/null)
    extract_request <<EOF
$previous
EOF
    last_id=$request_id
    previous_events=$(cat "$EVENT_LOG" 2>/dev/null)
    extract_wakeup <<EOF
$previous_events
EOF
    last_wakeup_id=$wakeup_id
    log "watcher_ready trigger=$TRIGGER_WORD model=$MODEL_NAME"
    while :; do
        events=$(cat "$EVENT_LOG" 2>/dev/null)
        if [ "$events" != "$previous_events" ]; then
            previous_events=$events
            extract_wakeup <<EOF
$events
EOF
            if [ -n "$wakeup_id" ] && [ "$wakeup_id" != "$last_wakeup_id" ]; then
                last_wakeup_id=$wakeup_id
                if [ "$wakeup_id" != "$answer_dialog" ]; then
                    stop_answer
                fi
                music_kill
            fi
        fi
        snapshot=$(cat "$INSTRUCTION_LOG" 2>/dev/null)
        if [ "$snapshot" != "$previous" ]; then
            # 固件 PlaybackController Pause（「退出」停播）。
            # 上一首/下一首已改走 answer_question 文本匹配（「请问 上一首」），
            # 裸指令留给固件原生内容列表。指令路径直接调用（不走命令替换，
            # 子 shell 会丢 music_seen_switch_ids 去重集）。
            music_extract_switch "$snapshot"
            music_dir=$music_last_switch
            music_switched=
            if [ -n "$music_dir" ]; then
                log "music_switch_requested dir=$music_dir" >&2
                music_switch "$music_dir" && music_switched=1
            fi
            previous=$snapshot
            extract_request <<EOF
$snapshot
EOF
            # 「请问 退出」：固件也发了 Pause 指令，request 路径同一条也收到——
            # 吞掉避免模型再答一遍。
            if [ -n "$music_switched" ] && [ -n "$request_id" ]; then
                last_id=$request_id
            fi
        fi
        if [ -n "$request_id" ] && [ "$request_id" != "$last_id" ]; then
            if [ -z "$last_wakeup_id" ] || [ "$request_id" = "$last_wakeup_id" ]; then
                last_id=$request_id
                stop_answer
                music_kill
                start_answer "$question"
            fi
        fi
        sleep "$POLL_INTERVAL"
    done
}

cleanup() {
    stop_answer
    if [ -n "$active_pid" ]; then
        read -r owner_pid owner_stat < /proc/self/stat
        if read -r child_pid child_name child_state child_parent child_rest 2>/dev/null < "/proc/$active_pid/stat"; then
            [ "$child_parent" = "$owner_pid" ] && kill "$active_pid" 2>/dev/null
        fi
        wait "$active_pid" 2>/dev/null
    fi
    case "$audio_path" in
        /tmp/tts/*) rm -f "$audio_path" ;;
    esac
    rm -f "$work/request.json" "$work/response.json" "$work/search-request.json" \
        "$work/search-response.json" "$work/tts-result.json" "$work/auto-models.json" \
        "$work/music-search.json" "$work/music-task.json" "$work/music-poll.json"
    rmdir "$work" 2>/dev/null
}

main() {
    work=$(mktemp -d /tmp/local-llm.XXXXXX) || return 1
    trap cleanup EXIT
    trap 'exit 0' INT TERM
    case "${1:-watch}" in
        watch) watch_requests ;;
        ask) answer_question "$2" test ;;
        query) query_model "$2" && printf '%s\n' "$answer" ;;
        search) query_search "$2" && printf '%s\n' "$search_context" ;;
        music) music_pick "$2" && music_submit && music_wait && printf '%s\n' "$music_file" ;;
        musicplay) music_kill; music_pick "$2" && music_submit && music_wait && music_play "" 0 1 ;;
        musicstop) music_kill; printf 'music stopped\n' ;;
        *) printf 'Usage: sh bridge.sh [watch|ask TEXT|query TEXT|search TEXT|music TEXT|musicplay TEXT|musicstop]\n' >&2; return 2 ;;
    esac
}

if [ "${LOCAL_LLM_LIBRARY:-0}" != 1 ]; then
    main "$@"
fi

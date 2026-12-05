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
            fi
        fi
        snapshot=$(cat "$INSTRUCTION_LOG" 2>/dev/null)
        if [ "$snapshot" != "$previous" ]; then
            previous=$snapshot
            extract_request <<EOF
$snapshot
EOF
        fi
        if [ -n "$request_id" ] && [ "$request_id" != "$last_id" ]; then
            if [ -z "$last_wakeup_id" ] || [ "$request_id" = "$last_wakeup_id" ]; then
                last_id=$request_id
                stop_answer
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
        "$work/search-response.json" "$work/tts-result.json" "$work/auto-models.json"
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
        *) printf 'Usage: sh bridge.sh [watch|ask TEXT|query TEXT|search TEXT]\n' >&2; return 2 ;;
    esac
}

if [ "${LOCAL_LLM_LIBRARY:-0}" != 1 ]; then
    main "$@"
fi

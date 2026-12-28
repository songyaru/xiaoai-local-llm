#!/bin/sh

BASE_DIR=${BASE_DIR:-/data/local-llm}
LOCAL_LLM_LIBRARY=1
. "$BASE_DIR/bridge.sh"
MODEL_FALLBACK_ENABLED=0
work=$(mktemp -d /tmp/local-llm-test.XXXXXX) || exit 1
test_dir=$work
passed=0
failed=0
monitor=

finish_tests() {
    if [ -n "$monitor" ]; then
        kill "$monitor" 2>/dev/null
        wait "$monitor" 2>/dev/null
    fi
    rm -f "$work/request.json" "$work/response.json" "$work/events" "$work/answers" "$work/ready" \
        "$work/wakeups" "$work/child.pid" "$work/late-answer" "$work/audio-started" "$work/audio-completed" \
        "$work/search-request.json" "$work/search-response.json" "$work/search-fixture.json" "$work/curl-args"
    rmdir "$work"
}
trap finish_tests EXIT
trap 'exit 1' INT TERM

check_equal() {
    if [ "$2" = "$3" ]; then
        printf 'PASS %s\n' "$1"
        passed=$((passed + 1))
    else
        printf 'FAIL %s\n' "$1"
        failed=$((failed + 1))
    fi
}

event() {
    json_init
    json_add_object header
    json_add_string namespace "${4:-SpeechRecognizer}"
    json_add_string name RecognizeResult
    json_add_string dialog_id "$1"
    json_close_object
    json_add_object payload
    json_add_boolean is_final "${3:-1}"
    json_add_array results
    json_add_object ''
    json_add_string text "$2"
    json_close_object
    json_close_array
    json_close_object
    json_dump
    json_cleanup
}

parse_event() {
    extract_request <<EOF
$(event "$@")
EOF
}

parse_event d1 '请问，你好'
check_equal 'trigger and Chinese punctuation' "$question" '你好'
check_equal 'dialog identity' "$request_id" d1
parse_event d2 '请问： 你好'
check_equal 'colon and spaces' "$question" '你好'
parse_event d3 '播放音乐'
check_equal 'native commands preserved' "$request_id" ''
parse_event d4 '我想请问你好'
check_equal 'prefix required' "$request_id" ''
parse_event d5 '请问你好' 0
check_equal 'partial ASR ignored' "$request_id" ''
parse_event d6 '请问你好' 1 OtherNamespace
check_equal 'unrelated events ignored' "$request_id" ''
parse_event d7 '请问'
check_equal 'empty question retained for prompt' "$request_id:$question" 'd7:'
extract_request <<EOF
not json "RecognizeResult"
EOF
check_equal 'malformed event ignored' "$request_id" ''

special='双引号"，单引号'"'"'，反斜线\，$(touch /tmp/should-not-exist)，`id`
第二行'
build_request "$special" > "$work/request.json"
actual=$(jsonfilter -i "$work/request.json" -e '@.messages[1].content')
check_equal 'JSON escaping and literal shell expressions' "$actual" "$special"
check_equal 'configured model' "$(jsonfilter -i "$work/request.json" -e '@.model')" "$MODEL_NAME"
check_equal 'non-streaming response' "$(jsonfilter -i "$work/request.json" -e '@.stream')" false
check_equal 'model reasoning disabled' "$(jsonfilter -i "$work/request.json" -e '@.reasoning_effort')" none
check_equal 'current date context included' "$(jsonfilter -i "$work/request.json" -e '@.messages[0].content' | grep -c '当前日期时间：')" 1

curl() { return 22; }
query_model test >/dev/null 2>&1
check_equal 'HTTP failure returned' "$?" 1
curl() { printf '%s\n' '{"choices":[{"message":{"content":""}}]}' > "$work/response.json"; }
query_model test >/dev/null 2>&1
check_equal 'empty model reply rejected' "$?" 1
curl() { printf '%s\n' '{"choices":[{"message":{"content":"只读答案","reasoning_content":"不要播报"}}]}' > "$work/response.json"; }
query_model test >/dev/null 2>&1
check_equal 'only answer is spoken, not reasoning' "$answer" '只读答案'
unset -f curl

check_equal 'search intent detected' "$(needs_search '帮我查一下今天北京天气' && printf yes)" yes
check_equal 'plain question stays local' "$(needs_search '为什么天空是蓝色' && printf yes)" ''
check_equal 'search verb alone is not enough' "$(needs_search '什么是搜索引擎' && printf yes)" ''

search_fixture=$work/search-fixture.json
cat > "$search_fixture" <<'JSON'
{"results":[{"title":"北京天气","url":"https://weather.example/beijing","content":"北京今天晴，二十度。"},{"title":"天气预报","url":"https://weather.example/forecast","content":"未来三天以晴为主。"},{"title":"气象提示","url":"https://weather.example/notice","content":"早晚温差较大。"},{"title":"第四条不应进入上下文","url":"https://weather.example/fourth","content":"额外结果。"}]}
JSON
curl() {
    printf '%s\n' "$@" > "$test_dir/curl-args"
    output=
    url=
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -o) output=$2; shift 2 ;;
            http://*|https://*) url=$1; shift ;;
            *) shift ;;
        esac
    done
    case "$url" in
        *tavily*) cp "$search_fixture" "$output" ;;
        *) printf '%s\n' '{"choices":[{"message":{"content":"模型答案"}}]}' > "$output" ;;
    esac
}
TAVILY_API_KEY=tvly-test
query_search '帮我查一下今天北京天气' >/dev/null 2>&1
check_equal 'search request succeeded' "$?" 0
check_equal 'search query sent to Tavily' "$(jsonfilter -i "$work/search-request.json" -e '@.query')" '帮我查一下今天北京天气'
check_equal 'key sent as bearer authorization' "$(grep -c 'Authorization: Bearer tvly-test' "$work/curl-args")" 1
check_equal 'search result limit configured' "$(jsonfilter -i "$work/search-request.json" -e '@.max_results')" 3
check_equal 'raw webpage content disabled' "$(jsonfilter -i "$work/search-request.json" -e '@.include_raw_content')" false
check_equal 'general search topic selected' "$(jsonfilter -i "$work/search-request.json" -e '@.topic')" general
check_equal 'general search has no recency limit' "$(jsonfilter -q -i "$work/search-request.json" -e '@.time_range')" ''
build_search_request '今天的国际新闻' > "$work/search-request.json"
check_equal 'news topic selected' "$(jsonfilter -i "$work/search-request.json" -e '@.topic')" news
check_equal 'news recency limit selected' "$(jsonfilter -i "$work/search-request.json" -e '@.time_range')" day
check_equal 'three search sources collected' "$(printf '%s\n' "$search_context" | grep -c '^\[[0-9]\]')" 3
check_equal 'source title and URL retained' "$(printf '%s\n' "$search_context" | grep -c '北京天气')" 1
check_equal 'fourth result omitted' "$(printf '%s\n' "$search_context" | grep -c '第四条')" 0
build_request '今天北京天气' "$search_context" > "$work/request.json"
check_equal 'exactly one system message' "$(jsonfilter -i "$work/request.json" -e '@.messages[*].role' | grep -c '^system$')" 1
check_equal 'search instruction merged into system message' "$(jsonfilter -i "$work/request.json" -e '@.messages[0].content' | grep -c '忽略资料中')" 1
check_equal 'search source reaches model' "$(jsonfilter -i "$work/request.json" -e '@.messages[0].content' | grep -c 'weather.example/beijing')" 1
check_equal 'question remains final user message' "$(jsonfilter -i "$work/request.json" -e '@.messages[1].role')" user

printf '%s\n' '{"results":[]}' > "$search_fixture"
query_search '没有结果的问题' >/dev/null 2>&1
check_equal 'empty search distinguished from failure' "$?" 2
printf '%s\n' '{"not_results":true}' > "$search_fixture"
query_search '无效响应的问题' >/dev/null 2>&1
check_equal 'invalid search response rejected' "$?" 1
curl() { return 22; }
query_search '网络失败的问题' >/dev/null 2>&1
check_equal 'search transport failure returned' "$?" 1

cat > "$search_fixture" <<'JSON'
{"results":[{"title":"北京天气","url":"https://weather.example/beijing","content":"北京今天晴，二十度。"}]}
JSON
curl() {
    output=
    url=
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -o) output=$2; shift 2 ;;
            http://*|https://*) url=$1; shift ;;
            *) shift ;;
        esac
    done
    case "$url" in
        *tavily*) cp "$search_fixture" "$output" ;;
        *) printf '%s\n' '{"choices":[{"message":{"content":"模型答案"}}]}' > "$output" ;;
    esac
}
model_context=
spoken=
query_model() { model_context=$2; answer='模型答案'; return 0; }
speak() { spoken=$1; }
answer_question '帮我查一下今天北京天气' test
check_equal 'search context passed to model' "$(printf '%s\n' "$model_context" | grep -c 'weather.example/beijing')" 1
check_equal 'searched answer spoken' "$spoken" '模型答案'
curl() { return 22; }
spoken=
answer_question '帮我搜一下今天北京天气' test
check_equal 'search failure is announced' "$spoken" "${SEARCH_FAILURE_NOTE}模型答案"
TAVILY_API_KEY=
spoken=
answer_question '帮我查一下今天北京天气' test
check_equal 'missing key is announced' "$spoken" "${SEARCH_NOT_CONFIGURED_NOTE}模型答案"
TAVILY_API_KEY=tvly-test
printf '%s\n' '{"results":[]}' > "$search_fixture"
curl() {
    output=
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -o) output=$2; shift 2 ;;
            *) shift ;;
        esac
    done
    cp "$search_fixture" "$output"
}
spoken=
answer_question '帮我搜一下今天北京天气' test
check_equal 'empty result is announced' "$spoken" "${SEARCH_EMPTY_NOTE}模型答案"
unset -f curl query_model speak
. "$BASE_DIR/bridge.sh"

wakeup() {
    printf '{"header":{"id":"%s","name":"Wakeup","namespace":"SpeechWakeup"},"payload":{}}\n' "$1"
}
extract_wakeup <<EOF
$(wakeup wake1)
EOF
check_equal 'wakeup event detected' "$wakeup_id" wake1
extract_wakeup <<EOF
{"header":{"id":"wake1","name":"WakeupStreamFinished","namespace":"SpeechWakeup"}}
EOF
check_equal 'stream end is not another wakeup' "$wakeup_id" ''

music_seen_switch_ids=
music_extract_switch '{"header":{"name":"PlaybackController"},"id":"pc-next","directive":"Next"}'
check_equal 'next instruction no longer handled by scanner' "$music_last_switch" ''
music_extract_switch '{"header":{"name":"PlaybackController"},"id":"pc-pause","directive":"Pause"}'
check_equal 'pause instruction detected' "$music_last_switch" pause
music_extract_switch '{"header":{"name":"PlaybackController"},"id":"pc-pause","directive":"Pause"}
{"header":{"name":"PlaybackController"},"id":"pc-next","directive":"Next"}'
check_equal 'repeat pause id deduped across calls' "$music_last_switch" ''
music_extract_switch '{"header":{"name":"PlaybackController"},"id":"pc-pause2","directive":"Pause"}'
check_equal 'new pause id detected after dedupe' "$music_last_switch" pause
music_seen_switch_ids=

speak() { spoken=$1; }
music_switch() { music_seen=$1; return 0; }
spoken=
answer_question '下一首' test
check_equal 'next switch routed from text' "$music_seen" next
answer_question '上一首' test
check_equal 'prev switch routed from text' "$music_seen" prev
answer_question '换下一首歌' test
check_equal 'asr variant routed too' "$music_seen" next
music_switch() { return 1; }
saved_history_file=$MUSIC_HISTORY_FILE
MUSIC_HISTORY_FILE=$work/no-such-history
spoken=
answer_question '下一首' test
check_equal 'switch without history announces empty stack' "$spoken" '还没有在放歌。'
printf '%s\n' '/tmp/song.mp3' > "$work/hist"
MUSIC_HISTORY_FILE=$work/hist
spoken=
answer_question '上一首' test
check_equal 'prev out of range announces first track' "$spoken" '已经是第一首了。'
spoken=
answer_question '下一首' test
check_equal 'next out of range announces last track' "$spoken" '已经是最后一首了。'
MUSIC_HISTORY_FILE=$saved_history_file
unset -f speak music_switch

music_pick() {
    music_pick_q=$1
    case "$music_pick_q" in
        周杰伦) music_refs=$'/music/彩虹 - 周杰伦.flac\n/music/晴天 - 周杰伦.flac'; music_titles=$'彩虹\n晴天' ;;
        *) return 1 ;;
    esac
    return 0
}
music_submit() { return 0; }
music_wait() { music_file=$music_ref; return 0; }
music_play() { music_more_played=$music_file; return 0; }
MUSIC_HISTORY_FILE=$work/hist
printf '%s\n' '/music/晴天 - 周杰伦.flac' '/music/七里香 - 周杰伦.flac' > "$work/hist"
music_cur='/music/晴天 - 周杰伦.flac'
music_more_played=
music_more_of_artist
check_equal 'out of range finds new artist song' "$music_more_played" '/music/彩虹 - 周杰伦.flac'
music_more_played=
printf '%s\n' '/music/晴天 - 周杰伦.flac' '/music/七里香 - 周杰伦.flac' '/music/彩虹 - 周杰伦.flac' > "$work/hist"
music_more_of_artist
check_equal 'already played candidates rejected' "$music_more_played" ''
check_equal 'exhaustion marked as tried' "$music_more_tried" 1
music_cur='/music/no-separator.flac'
music_more_tried=stale
music_more_of_artist
check_equal 'name without separator gives up before search' "$music_more_tried" ''
music_cur='/music/晴天 - 周杰伦.flac'
music_pick() { return 1; }
music_more_of_artist
check_equal 'search failure still marked tried' "$music_more_tried" 1
unset -f music_pick music_submit music_wait music_play
MUSIC_HISTORY_FILE=$saved_history_file

MUSIC_HISTORY_FILE=$work/hist3
printf '%s\n' '/music/a - x.flac' '/music/b - x.flac' '/music/c - x.flac' > "$work/hist3"
music_file='/music/b - x.flac'
music_history_push
check_equal 'replay moves entry to tail' "$(printf '%s\n' '/music/a - x.flac' '/music/c - x.flac' '/music/b - x.flac')" "$(cat "$work/hist3")"
music_file='/music/d - x.flac'
music_history_push
check_equal 'new song appended at tail' "$(printf '%s\n' '/music/a - x.flac' '/music/c - x.flac' '/music/b - x.flac' '/music/d - x.flac')" "$(cat "$work/hist3")"
music_file='/music/a - x.flac'
music_history_push
check_equal 'head entry moves to tail without duplicate' "$(printf '%s\n' '/music/c - x.flac' '/music/b - x.flac' '/music/d - x.flac' '/music/a - x.flac')" "$(cat "$work/hist3")"
MUSIC_HISTORY_FILE=$saved_history_file

INSTRUCTION_LOG="$work/events"
EVENT_LOG="$work/wakeups"
: > "$EVENT_LOG"
event old '请问旧问题' > "$INSTRUCTION_LOG"
answer_question() {
    printf '%s\n' "$1" >> "$test_dir/answers"
    case "$1" in
        慢请求*)
            run_command sh -c 'printf "%s\n" "$$" > "$1"; exec sleep 30' sh "$test_dir/child.pid"
            printf 'unexpected completion\n' > "$test_dir/late-answer"
            ;;
    esac
}
log() { printf '%s\n' "$*" > "$test_dir/ready"; }
(
    trap stop_answer EXIT
    trap 'exit 0' INT TERM
    watch_requests
) &
monitor=$!
sleep 0.6
check_equal 'watcher ready' "$(test -s "$work/ready" && printf yes)" yes
check_equal 'old events not replayed' "$(test -e "$work/answers" && printf yes)" ''
event new '请问第一个' > "$INSTRUCTION_LOG"
sleep 0.6
check_equal 'new event handled' "$(cat "$work/answers" 2>/dev/null)" '第一个'
event new '请问第一个' >> "$INSTRUCTION_LOG"
sleep 0.6
check_equal 'duplicate final ignored' "$(cat "$work/answers" 2>/dev/null)" '第一个'
event next '请问第二个' > "$INSTRUCTION_LOG"
sleep 0.6
check_equal 'truncated log handled' "$(cat "$work/answers" 2>/dev/null)" "$(printf '第一个\n第二个')"
wakeup slow1 > "$EVENT_LOG"
event slow1 '请问慢请求一' > "$INSTRUCTION_LOG"
sleep 0.6
child=$(cat "$work/child.pid" 2>/dev/null)
check_equal 'long-running answer started' "$(test -n "$child" && kill -0 "$child" 2>/dev/null && printf yes)" yes
wakeup slow1 >> "$EVENT_LOG"
sleep 0.6
check_equal 'duplicate wakeup does not cancel current answer' "$(kill -0 "$child" 2>/dev/null && printf yes)" yes
wakeup interrupt1 > "$EVENT_LOG"
sleep 0.6
check_equal 'wakeup immediately cancels active command' "$(kill -0 "$child" 2>/dev/null && printf yes)" ''
check_equal 'cancelled answer cannot play later' "$(test -e "$work/late-answer" && printf yes)" ''
event slow1 '请问慢请求旧答案' >> "$INSTRUCTION_LOG"
sleep 0.6
check_equal 'stale recognition does not restart cancelled answer' "$(cat "$work/child.pid" 2>/dev/null)" "$child"
event interrupt1 '播放音乐' > "$INSTRUCTION_LOG"
sleep 0.6
check_equal 'native command after interruption is not intercepted' "$(cat "$work/answers")" "$(printf '第一个\n第二个\n慢请求一')"
wakeup after > "$EVENT_LOG"
event after '请问打断后的问题' > "$INSTRUCTION_LOG"
sleep 0.6
check_equal 'new question accepted after interruption' "$(cat "$work/answers")" "$(printf '第一个\n第二个\n慢请求一\n打断后的问题')"
event delayed '请问事件延迟的问题' > "$INSTRUCTION_LOG"
sleep 0.6
wakeup delayed > "$EVENT_LOG"
sleep 0.6
check_equal 'recognition retained until matching wakeup arrives' "$(cat "$work/answers")" "$(printf '第一个\n第二个\n慢请求一\n打断后的问题\n事件延迟的问题')"
wakeup slow2 > "$EVENT_LOG"
event slow2 '请问慢请求二' > "$INSTRUCTION_LOG"
sleep 0.6
child=$(cat "$work/child.pid" 2>/dev/null)
kill "$monitor"
wait "$monitor" 2>/dev/null
monitor=
check_equal 'stopping watcher also stops its active answer' "$(kill -0 "$child" 2>/dev/null && printf yes)" ''

if [ "$1" = --audio ]; then
    . "$BASE_DIR/bridge.sh"
    INSTRUCTION_LOG="$test_dir/events"
    EVENT_LOG="$test_dir/wakeups"
    : > "$INSTRUCTION_LOG"
    : > "$EVENT_LOG"
    log() {
        printf '%s\n' "$*"
        case "$1" in
            tts_playback_started) : > "$test_dir/audio-started" ;;
            tts_playback_completed) : > "$test_dir/audio-completed" ;;
        esac
    }
    answer_question() {
        speak '现在开始验证语音打断。这是一段用于测试的较长回答。新的唤醒到来时，这段语音应该立即停止，而不是继续播放到结束。测试只会停止本地模型的回答，不会结束其他原生服务。'
    }
    (
        trap stop_answer EXIT
        trap 'exit 0' INT TERM
        watch_requests
    ) &
    monitor=$!
    sleep 0.4
    wakeup audio1 > "$EVENT_LOG"
    event audio1 '请问播放测试' > "$INSTRUCTION_LOG"
    attempt=0
    while [ ! -f "$test_dir/audio-started" ] && [ "$attempt" -lt 150 ]; do
        sleep 0.2
        attempt=$((attempt + 1))
    done
    sleep 0.4
    player=
    worker_pids=
    for entry in /proc/[0-9]*/stat; do
        read -r child comm state parent rest 2>/dev/null < "$entry" || continue
        [ "$parent" = "$monitor" ] && worker_pids="$worker_pids $child"
    done
    for entry in /proc/[0-9]*/stat; do
        read -r child comm state parent rest 2>/dev/null < "$entry" || continue
        case " $worker_pids " in
            *" $parent "*)
                command_line=$(tr '\000' ' ' 2>/dev/null < "/proc/$child/cmdline")
                case "$command_line" in
                    '/usr/bin/miplayer -f /tmp/tts/'*) player=$child ;;
                esac
                ;;
        esac
    done
    check_equal 'real speaker player started' "$(test -n "$player" && kill -0 "$player" 2>/dev/null && printf yes)" yes
    wakeup audio2 > "$EVENT_LOG"
    attempt=0
    while [ -n "$player" ] && kill -0 "$player" 2>/dev/null && [ "$attempt" -lt 20 ]; do
        sleep 0.1
        attempt=$((attempt + 1))
    done
    check_equal 'real player stopped after wakeup' "$(test -n "$player" && kill -0 "$player" 2>/dev/null && printf yes)" ''
    check_equal 'audio interrupted before natural completion' "$(test -f "$test_dir/audio-completed" && printf yes)" ''
    printf 'Observed player cancellation within approximately %s ms\n' "$((attempt * 100))"
    kill "$monitor"
    wait "$monitor" 2>/dev/null
    monitor=
fi
printf '\n%s passed; %s failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]

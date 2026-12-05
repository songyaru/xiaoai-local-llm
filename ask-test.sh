#!/bin/sh
# Inject one voice turn through the real wake -> recognize -> bridge pipeline.
# Usage: sh ask-test.sh "请问..."   (sleep between calls to let TTS finish)
TEXT="$1"
EVENT_LOG=/tmp/mico_aivs_lab/event.log
INSTRUCTION_LOG=/tmp/mico_aivs_lab/instruction.log

uid=$(cat /proc/sys/kernel/random/uuid)

printf '{"header":{"id":"%s","name":"Wakeup","namespace":"SpeechWakeup"},"payload":{"wakeup_info":{"type":"wakeup_real","vendor":"xiaomi","word":"小爱同学"}}}\n' "$uid" >> "$EVENT_LOG"

printf '{"header":{"dialog_id":"%s","id":"%s","name":"RecognizeResult","namespace":"SpeechRecognizer"},"payload":{"is_final":true,"is_vad_begin":true,"results":[{"origin_text":"%s","text":"%s"}]}}\n' "$uid" "$uid" "$TEXT" "$TEXT" >> "$INSTRUCTION_LOG"

echo "injected uid=$uid text=$TEXT"

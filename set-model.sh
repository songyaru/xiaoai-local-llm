#!/bin/sh

# Change the local model used by the Xiaoai bridge.
# Usage:
#   sh set-model.sh                 # interactive
#   sh set-model.sh --list          # list models
#   sh set-model.sh --auto          # auto-detect current served model
#   sh set-model.sh MODEL_ID        # change and test
#   sh set-model.sh --no-test MODEL_ID
#   sh set-model.sh --force MODEL_ID

set -u
BASE_DIR=$(cd "$(dirname "$0")" && pwd)
CONF="$BASE_DIR/local-llm.conf"
SERVICE="$BASE_DIR/service.sh"
BRIDGE="$BASE_DIR/bridge.sh"
BACKUP_DIR="$BASE_DIR/backups"
ids_file=
tmp=

usage() {
    cat <<EOF
用法:
  sh $0                 交互选择模型
  sh $0 --list          列出当前可用模型
  sh $0 --auto          自动检测当前服务端模型并切换
  sh $0 MODEL_ID        切换模型并测试
  sh $0 --no-test MODEL_ID
  sh $0 --force MODEL_ID

示例:
  sh $0 --auto
  sh $0 qwen36
EOF
}

cleanup() {
    [ -n "$ids_file" ] && rm -f "$ids_file" "$ids_file.ids"
    [ -n "$tmp" ] && rm -f "$tmp"
}
trap cleanup EXIT INT TERM

print_loaded_models() {
    case "$MODEL_URL" in
        */v1/chat/completions) base_url=${MODEL_URL%/v1/chat/completions} ;;
        *) base_url=${MODEL_URL%/chat/completions} ;;
    esac
    api_models_url="$base_url/api/v0/models"
    loaded_tmp=$(mktemp /tmp/xiaoai-loaded.XXXXXX) || return 0
    if curl --fail --silent --connect-timeout 5 --max-time 10 \
        -o "$loaded_tmp" "$api_models_url"; then
        count=$(jsonfilter -q -i "$loaded_tmp" -e '@.data[*].id' | wc -l | tr -d ' ')
        index=0
        while [ "$index" -lt "$count" ]; do
            state=$(jsonfilter -q -i "$loaded_tmp" -e "@.data[$index].state")
            if [ "$state" = loaded ]; then
                loaded_id=$(jsonfilter -q -i "$loaded_tmp" -e "@.data[$index].id")
                printf '  [loaded] %s\n' "$loaded_id"
            fi
            index=$((index + 1))
        done
    else
        printf '  （当前服务端不提供 /api/v0/models，跳过加载状态）\n'
    fi
    rm -f "$loaded_tmp"
}

detect_auto_model() {
    case "$MODEL_URL" in
        */v1/chat/completions) base_url=${MODEL_URL%/v1/chat/completions} ;;
        *) base_url=${MODEL_URL%/chat/completions} ;;
    esac
    api_models_url="$base_url/api/v0/models"
    loaded_tmp=$(mktemp /tmp/xiaoai-auto.XXXXXX) || return 1
    if curl --fail --silent --connect-timeout 5 --max-time 10 \
        -o "$loaded_tmp" "$api_models_url"; then
        count=$(jsonfilter -q -i "$loaded_tmp" -e '@.data[*].id' | wc -l | tr -d ' ')
        index=0
        while [ "$index" -lt "$count" ]; do
            state=$(jsonfilter -q -i "$loaded_tmp" -e "@.data[$index].state")
            if [ "$state" = loaded ]; then
                loaded_id=$(jsonfilter -q -i "$loaded_tmp" -e "@.data[$index].id")
                if [ -n "$loaded_id" ]; then
                    printf '%s\n' "$loaded_id"
                    rm -f "$loaded_tmp"
                    return 0
                fi
            fi
            index=$((index + 1))
        done
    fi
    rm -f "$loaded_tmp"
    # Splash reports its served model name first in /v1/models.
    sed -n '1p' "$ids_file"
}

[ "$(id -u)" -eq 0 ] || {
    echo "请用 root 运行（配置和服务都在 /data/local-llm）" >&2
    exit 1
}
[ -r "$CONF" ] || {
    echo "找不到配置: $CONF" >&2
    exit 1
}

. "$CONF"
[ -n "${MODEL_URL:-}" ] || {
    echo "配置缺少 MODEL_URL" >&2
    exit 1
}

case "$MODEL_URL" in
    */chat/completions) MODELS_URL=${MODEL_URL%/chat/completions}/models ;;
    *) MODELS_URL=$MODEL_URL ;;
esac

list=0
auto=0
force=0
test_after=1
model=

while [ "$#" -gt 0 ]; do
    case "$1" in
        --list) list=1 ;;
        --auto) auto=1 ;;
        --force) force=1 ;;
        --no-test) test_after=0 ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "未知参数: $1" >&2; usage; exit 2 ;;
        *) model=$1 ;;
    esac
    shift
done

if [ "$auto" -eq 1 ] && [ -n "$model" ]; then
    echo "--auto 不能同时指定模型 ID。" >&2
    exit 2
fi
if [ "$auto" -eq 1 ] && [ "$list" -eq 1 ]; then
    echo "--auto 与 --list 不能同时使用。" >&2
    exit 2
fi

printf '当前模型: %s\n' "${MODEL_NAME:-<未配置>}"
printf '模型接口: %s\n' "$MODELS_URL"

ids_file=$(mktemp /tmp/xiaoai-models.XXXXXX) || exit 1
if ! curl --fail --silent --show-error --connect-timeout 5 --max-time 15 \
    -o "$ids_file" "$MODELS_URL"; then
    echo "读取模型列表失败，请检查模型机是否在线。" >&2
    exit 1
fi

# Keep each ID on its own line for numbered selection.
jsonfilter -q -i "$ids_file" -e '@.data[*].id' > "$ids_file.ids" || {
    echo "模型列表解析失败。" >&2
    rm -f "$ids_file.ids"
    exit 1
}
mv -f "$ids_file.ids" "$ids_file"

if [ ! -s "$ids_file" ]; then
    echo "模型列表为空，请先在 LM Studio 加载模型。" >&2
    exit 1
fi

if [ "$list" -eq 1 ]; then
    printf '\n可用模型:\n'
    number=1
    while IFS= read -r id; do
        printf '  %2s) %s\n' "$number" "$id"
        number=$((number + 1))
    done < "$ids_file"
    printf '\n服务端已加载模型（LM Studio API）:\n'
    print_loaded_models
    printf '\n提示: 模型加载由服务端管理；若目标模型未加载，先加载再切换，避免 400。\n'
    exit 0
fi

if [ "$auto" -eq 1 ]; then
    # `auto` is a server-side routing alias: the cluster already follows the
    # served model, and it is absent from /v1/models, so detection must not
    # replace it with a concrete id.
    if [ "$MODEL_NAME" = auto ]; then
        printf '\n当前模型名 auto 由服务端路由，跳过自动检测。\n'
        exit 0
    fi
    model=$(detect_auto_model)
    [ -n "$model" ] || {
        echo "自动检测失败：没有找到可用模型。" >&2
        exit 1
    }
    printf '\n自动检测到当前模型: %s\n' "$model"
    force=1
fi

if [ -z "$model" ]; then
    printf '\n可用模型:\n'
    number=1
    while IFS= read -r id; do
        printf '  %2s) %s\n' "$number" "$id"
        number=$((number + 1))
    done < "$ids_file"
    printf '\n服务端已加载模型（LM Studio API）:\n'
    print_loaded_models
    printf '\n提示: 模型加载由服务端管理；若目标模型未加载，先加载再切换，避免 400。\n'
    printf '\n输入序号，或直接输入模型 ID: '
    IFS= read -r choice || exit 1
    case "$choice" in
        '') echo "未选择模型。" >&2; exit 1 ;;
        *[!0-9]*) model=$choice ;;
        *)
            model=$(sed -n "${choice}p" "$ids_file")
            [ -n "$model" ] || { echo "序号超出范围。" >&2; exit 1; }
            ;;
    esac
fi

case "$model" in
    *[!A-Za-z0-9._:/-]*)
        echo "模型 ID 含不支持字符，只允许字母、数字和 . _ : / -" >&2
        exit 1
        ;;
esac

found=0
# `auto` is the cluster routing alias: the server follows the served model by itself
# and the alias is deliberately absent from /v1/models, so skip the list check.
if [ "$model" = auto ]; then
    printf '\n模型名 auto 由服务端路由，跳过模型列表校验。\n'
    found=1
fi
while IFS= read -r id; do
    [ "$id" = "$model" ] && found=1
done < "$ids_file"

if [ "$found" -eq 0 ]; then
    if [ "$force" -eq 0 ]; then
        printf '\n模型 "%s" 不在当前模型列表中。\n' "$model" >&2
        printf '可用模型:\n' >&2
        while IFS= read -r id; do
            printf '  - %s\n' "$id" >&2
        done < "$ids_file"
        printf '\n确认模型 ID 无误后可加 --force 强制写入。\n' >&2
        exit 1
    fi
    printf '警告: 模型 "%s" 不在列表中，按 --force 写入。\n' "$model" >&2
fi

old_model=${MODEL_NAME:-}
if [ "$model" = "$old_model" ]; then
    printf '\n模型已经是 "%s"，无需修改。\n' "$model"
    exit 0
fi

mkdir -p "$BACKUP_DIR" || exit 1
backup="$BACKUP_DIR/local-llm.conf.$(date +%Y%m%d-%H%M%S)"
cp -p "$CONF" "$backup" || {
    echo "备份配置失败。" >&2
    exit 1
}

tmp="$CONF.tmp.$$"
awk -v model="$model" '
    BEGIN { replaced = 0 }
    /^MODEL_NAME=/ {
        printf "MODEL_NAME=%c%s%c\n", 39, model, 39
        replaced = 1
        next
    }
    { print }
    END {
        if (!replaced)
            printf "MODEL_NAME=%c%s%c\n", 39, model, 39
    }
' "$CONF" > "$tmp" || {
    echo "写入临时配置失败。" >&2
    exit 1
}

chmod 644 "$tmp"
if ! ( . "$tmp" >/dev/null 2>&1; [ "$MODEL_NAME" = "$model" ] ); then
    echo "新配置校验失败，未修改。" >&2
    exit 1
fi
mv -f "$tmp" "$CONF"
tmp=

# Keep the latest 10 config backups.
ls -1t "$BACKUP_DIR"/local-llm.conf.* 2>/dev/null | tail -n +11 | while IFS= read -r old; do
    rm -f "$old"
done

printf '\n已切换: %s -> %s\n' "$old_model" "$model"
printf '备份: %s\n' "$backup"

old_status=$(sh "$SERVICE" status 2>/dev/null || true)
old_pid=$(printf '%s\n' "$old_status" | sed -n 's/.*PID \([0-9][0-9]*\).*/\1/p')

sh "$SERVICE" stop >/dev/null 2>&1 || true
attempt=0
while sh "$SERVICE" status >/dev/null 2>&1; do
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 100 ]; then
        echo "旧服务未能在 10 秒内停止，未启动新模型。" >&2
        cp -p "$backup" "$CONF"
        exit 1
    fi
    sleep 0.1
done

sh "$SERVICE" start >/dev/null 2>&1 || true
new_status=
new_pid=
last_watcher=
attempt=0
while [ "$attempt" -lt 25 ]; do
    new_status=$(sh "$SERVICE" status 2>/dev/null || true)
    new_pid=$(printf '%s\n' "$new_status" | sed -n 's/.*PID \([0-9][0-9]*\).*/\1/p')
    last_watcher=$(grep 'watcher_ready' /tmp/local-llm.log 2>/dev/null | tail -n 1)
    case "$last_watcher" in
        *"model=$model"*)
            [ -n "$new_pid" ] && break
            ;;
    esac
    attempt=$((attempt + 1))
    sleep 0.2
done

if [ -z "$new_pid" ] || { [ -n "$old_pid" ] && [ "$new_pid" = "$old_pid" ]; } || \
   ! printf '%s\n' "$last_watcher" | grep -Fq "model=$model"; then
    echo "新服务未确认加载模型 \"$model\"，恢复备份..." >&2
    printf '最后 watcher: %s\n' "${last_watcher:-<none>}" >&2
    cp -p "$backup" "$CONF"
    sh "$SERVICE" stop >/dev/null 2>&1 || true
    sh "$SERVICE" start >/dev/null 2>&1 || true
    echo "已恢复原配置。" >&2
    exit 1
fi

printf '服务已重启，当前模型: %s（PID %s）\n' "$model" "$new_pid"

if [ "$test_after" -eq 1 ]; then
    printf '测试模型...\n'
    if sh "$BRIDGE" query '只回答：模型切换成功。'; then
        printf '\n切换完成。\n'
    else
        printf '\n配置已写入，但模型测试失败。\n' >&2
        printf '常见原因: 目标模型未加载，或服务端内存不足（400 / Failed to load model）。\n' >&2
        printf '请先在模型服务端加载目标模型、释放内存，再重试。\n' >&2
        printf '请检查 /tmp/local-llm.log；回滚命令:\n' >&2
        printf '  cp -p %s %s\n' "$backup" "$CONF" >&2
        printf '  sh %s stop && sh %s start\n' "$SERVICE" "$SERVICE" >&2
        exit 1
    fi
else
    printf '切换完成（未测试）。\n'
fi

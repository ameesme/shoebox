#!/bin/sh
# Forward allowed Telegram messages to main and send replies back.
set -eu
TELEGRAM_BOT_TOKEN=${TELEGRAM_CHAT_BOT_TOKEN:-${TELEGRAM_BOT_TOKEN:-}}
: "${TELEGRAM_BOT_TOKEN:?Set TELEGRAM_BOT_TOKEN}"
allowed=$(printf '%s' "${TELEGRAM_CHAT_IDS:-}" | tr -d '[:space:]')
state=/data/.telegram
mkdir -p "$state"
offset=0

telegram() {
    telegram_response=$(curl -fsS --max-time "${3:-70}" "https://api.telegram.org/bot$TELEGRAM_BOT_TOKEN/$1" \
        -H 'content-type: application/json' --data "$2") || return 1
    printf '%s' "$telegram_response" | jq -ce 'select(.ok == true)'
}

send() {
    # Escape HTML and format basic Markdown in 2000-character chunks.
    send_payloads=$(jq -cn --arg chat "$1" --arg text "$2" '
        range(0; $text | length; 2000) as $start |
        $text[$start:($start+2000)] as $plain |
        ($plain | @html | gsub(
            "```(?:[^\\n`]*\\n)?(?<pre>[\\s\\S]*?)```|`(?<code>[^`\\n]+)`|\\*\\*(?<bold>[^\\n]+?)\\*\\*|\\*(?<italic>[^*\\n]+)\\*|\\[(?<label>[^]\\n]+)\\]\\((?<url>https?://[^)\\s]+)\\)|(?m)^#{1,6} (?<heading>[^\\n]+)$";
            if .pre != null then "<pre>" + .pre + "</pre>"
            elif .code != null then "<code>" + .code + "</code>"
            elif .bold != null then "<b>" + .bold + "</b>"
            elif .italic != null then "<i>" + .italic + "</i>"
            elif .label != null then "<a href=\"" + .url + "\">" + .label + "</a>"
            else "<b>" + .heading + "</b>" end)) as $html |
        {chat_id:$chat, text:$html, parse_mode:"HTML",
         link_preview_options:{is_disabled:true}, plain:$plain}
    ') || return 1
    printf '%s\n' "$send_payloads" | while IFS= read -r send_payload; do
        [ -n "$send_payload" ] || continue
        formatted=$(printf '%s' "$send_payload" | jq 'del(.plain)')
        if ! telegram sendMessage "$formatted" >/dev/null; then
            # A formatting rejection must not lose the reply.
            plain=$(printf '%s' "$send_payload" | jq '.text = .plain | del(.plain, .parse_mode)')
            telegram sendMessage "$plain" >/dev/null || exit 1
        fi
    done
}

fetch() {
    fetch_path=$(telegram getFile "$(jq -cn --arg id "$1" '{file_id:$id}')" 30 | jq -er '.result.file_path') &&
        curl -fsS --max-time 60 --max-filesize 20000000 \
            "https://api.telegram.org/file/bot$TELEGRAM_BOT_TOKEN/$fetch_path" -o "$2" 2>/dev/null
}

# Save a sent file where main and its agents can read it, and print its path.
save() (
    size=$(printf '%s' "$1" | jq '.file_size // 0')
    [ "$size" -le 20000000 ] || { echo 'Please send a file under 20 MB.'; exit 1; }
    folder=/data/shared/files/telegram
    mkdir -p "$folder"
    partial=$folder/.$2.part
    if ! fetch "$(printf '%s' "$1" | jq -r '.file_id')" "$partial"; then
        rm -f "$partial"
        echo 'Could not download that file. Please try again.'; exit 1
    fi
    name=$(printf '%s' "$1" | jq -r --arg path "$fetch_path" '.file_name // ($path | split("/") | last) | gsub("[[:cntrl:]/\\\\]"; "_")')
    mv "$partial" "$folder/$2-$name"
    printf '%s\n' "$folder/$2-$name"
)

send_file() {
    send_file_path=$2
    case "$send_file_path" in
        /agent/home/*) send_file_path=/data/agents/main/home/${send_file_path#/agent/home/} ;;
    esac
    send_file_path=$(realpath "$send_file_path" 2>/dev/null) && [ -f "$send_file_path" ] || return 1
    case "$send_file_path" in /data/*) ;; *) return 1 ;; esac
    [ "$(wc -c < "$send_file_path")" -le 50000000 ] || return 1
    curl -fsS --max-time 300 "https://api.telegram.org/bot$TELEGRAM_BOT_TOKEN/sendDocument" \
        --form-string "chat_id=$1" -F "document=@\"$send_file_path\"" >/dev/null
}

# Send a reply, then each "attach: /path" line in it as a document.
deliver() {
    send "$1" "$(printf '%s\n' "$2" | grep -v '^attach: ')" || return 1
    printf '%s\n' "$2" | sed -n 's/^attach: *`*\([^`]*[^` ]\)`* *$/\1/p' | while IFS= read -r attachment; do
        send_file "$1" "$attachment" || send "$1" "Could not send ${attachment##*/}" || true
    done
}

transcribe() (
    key=${TELEGRAM_TRANSCRIPTION_API_KEY:-${OPENAI_API_KEY:-}}
    if [ -z "$key" ]; then
        for credentials in /data/shared/.env /data/agents/main/.env; do
            [ -f "$credentials" ] || continue
            value=$(awk '/^OPENAI_API_KEY=/ {sub(/^OPENAI_API_KEY=/, ""); key=$0} END {print key}' "$credentials")
            [ -z "$value" ] || key=$value
        done
    fi
    [ -n "$key" ] || { echo 'Voice notes need OPENAI_API_KEY or TELEGRAM_TRANSCRIPTION_API_KEY configured.'; exit 1; }
    size=$(printf '%s' "$1" | jq '.message | (.voice // .audio).file_size // 0')
    [ "$size" -le 20000000 ] || { echo 'Please send a recording under 20 MB.'; exit 1; }
    temporary=$(mktemp -d)
    trap 'rm -rf "$temporary"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    file=$(printf '%s' "$1" | jq -r '.message | (.voice // .audio).file_id')
    fetch "$file" "$temporary/audio" || { echo 'Could not download that recording. Please try again.'; exit 1; }
    extension=${fetch_path##*.}
    case "$extension" in
        oga) extension=ogg ;;
        flac|mp3|mp4|mpeg|mpga|m4a|ogg|wav|webm) ;;
        *) echo 'Please send a voice note or an OGG, MP3, M4A, WAV, FLAC, MP4 or WebM recording.'; exit 1 ;;
    esac
    mv "$temporary/audio" "$temporary/audio.$extension"
    if result=$(curl -fsS --max-time 120 https://api.openai.com/v1/audio/transcriptions \
        -H "Authorization: Bearer $key" \
        --form-string "model=${TELEGRAM_TRANSCRIPTION_MODEL:-gpt-transcribe}" \
        -F "file=@$temporary/audio.$extension" 2>/dev/null) && \
        transcript=$(printf '%s' "$result" | jq -er '.text | select(type == "string" and test("\\S"))'); then
        printf '%s\n' "$transcript"
    else
        echo 'Could not transcribe that recording. Please try again or send text.'; exit 1
    fi
)

# Point a chat at a new conversation.
fresh() {
    printf '%s\n' "$(($(cat "$state/$1.reset" 2>/dev/null || printf 0) + 1))" > "$state/$1.reset"
}

# Start every chat fresh once a day, on the first poll after 04:00.
reset_daily() {
    today=$(date +%F)
    [ "$(date +%H)" -ge 4 ] && [ "$(cat "$state/reset-day" 2>/dev/null)" != "$today" ] || return 0
    for reset_chat in $(printf '%s' "$allowed" | tr ',' ' '); do
        fresh "$reset_chat"
    done
    printf '%s\n' "$today" > "$state/reset-day"
}

typing_pid=
stop_typing() {
    [ -n "$typing_pid" ] || return 0
    kill "$typing_pid" 2>/dev/null || true
    wait "$typing_pid" 2>/dev/null || true
    typing_pid=
}
trap 'stop_typing' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

start_typing() {
    typing_payload=$(jq -cn --arg chat "$1" '{chat_id:$chat, action:"typing"}')
    (
        typing_child=
        trap '[ -z "$typing_child" ] || { kill "$typing_child" 2>/dev/null || true; wait "$typing_child" 2>/dev/null || true; }' EXIT
        trap 'exit 0' INT TERM
        while :; do
            telegram sendChatAction "$typing_payload" 5 &
            typing_child=$!
            wait "$typing_child" || true
            # Telegram clears chat actions after five seconds or on a reply.
            sleep 4 &
            typing_child=$!
            wait "$typing_child" || true
        done
    ) >/dev/null 2>&1 &
    typing_pid=$!
}

show_tool_calls() {
    session=/data/agents/main/home/.pi/channel-sessions/$2.jsonl
    seen=0
    [ ! -f "$session" ] || seen=$(wc -l < "$session")
    status_id=
    shown=
    while kill -0 "$3" 2>/dev/null; do
        sleep 2
        [ -f "$session" ] || continue
        calls=$(tail -n "+$((seen + 1))" "$session" | jq -Rr 'fromjson? | select(.type == "message" and .message.role == "assistant")
            | .message.content[]? | select(.type == "toolCall")
            | ((.arguments // {}) | .command // .path // tojson | tostring | gsub("\\s+"; " ")) as $call
            | (if ($call | length) > 80 then $call[0:80] + "…" else $call end) as $short
            | @html "→ \(.name) <code>\($short)</code>" | gsub("&apos;"; "&#39;")' | tail -n 30)
        [ -n "$calls" ] && [ "$calls" != "$shown" ] || continue
        if [ -z "$status_id" ]; then
            status_id=$(telegram sendMessage "$(jq -cn --arg chat "$1" --arg text "$calls" \
                '{chat_id:$chat, text:$text, parse_mode:"HTML", link_preview_options:{is_disabled:true}}')" | jq -r '.result.message_id // empty')
        else
            telegram editMessageText "$(jq -cn --arg chat "$1" --argjson id "$status_id" --arg text "$calls" \
                '{chat_id:$chat, message_id:$id, text:$text, parse_mode:"HTML", link_preview_options:{is_disabled:true}}')" >/dev/null || true
        fi
        shown=$calls
    done
}

echo 'telegram channel up; only allowlisted chats can send work'
commands='{"commands":[{"command":"start","description":"Show how to chat with main"},{"command":"help","description":"Show commands and voice note help"},{"command":"new","description":"Start a fresh conversation"},{"command":"reset","description":"Reset the current conversation"}]}'
telegram setMyCommands "$commands" >/dev/null || echo 'telegram: could not register commands' >&2
bot_username=$(telegram getMe '{}' | jq -r '.result.username // empty') || bot_username=
help='Send a message, voice note or file to chat with main. Audio recordings are transcribed using OpenAI and handled in this conversation. Files up to 20 MB are saved for main and its agents, and main can send files back. Replies support **bold**, *italics*, links and code.

/new — start a fresh conversation
/reset — same as /new
/help — show this help
/start — show this help

Voice notes need an OpenAI API key configured on the server.'
while :; do
    reset_daily
    poll=$(printf '{"offset":%s,"timeout":5}' "$offset")
    if ! updates=$(telegram getUpdates "$poll"); then
        sleep 5
        continue
    fi
    for encoded in $(printf '%s' "$updates" | jq -r '.result[]? | @base64'); do
        update=$(printf '%s' "$encoded" | base64 -d)
        offset=$(printf '%s' "$update" | jq '.update_id + 1')
        chat=$(printf '%s' "$update" | jq -r '.message.chat.id // empty')
        text=$(printf '%s' "$update" | jq -r '.message.text // empty')
        [ -n "$chat" ] || continue
        case ",$allowed," in
            *,$chat,*) ;;
            *) echo "telegram: ignored chat $chat; add it to TELEGRAM_CHAT_IDS"; continue ;;
        esac
        command=${text%% *}
        case "$command" in
            /*@*)
                [ "${command#*@}" = "$bot_username" ] || continue
                command=${command%@*} ;;
        esac
        reset=$(cat "$state/$chat.reset" 2>/dev/null || printf 0)
        case "$command" in
            /start|/help)
                send "$chat" "$help" || true
                continue ;;
            /reset|/new)
                fresh "$chat"
                send "$chat" 'fresh conversation' || true
                continue ;;
            /*)
                send "$chat" 'Unknown command. Use /help to see available commands.' || true
                continue ;;
        esac
        audio=$(printf '%s' "$update" | jq -r '.message | (.voice // .audio // {}).file_id // empty')
        if [ -n "$audio" ]; then
            start_typing "$chat"
            if transcript=$(transcribe "$update"); then
                send "$chat" "💬 *“${transcript}”*" || true
                caption=$(printf '%s' "$update" | jq -r '.message.caption // empty')
                text=$transcript
                if [ -n "$caption" ]; then
                    text="$caption

$transcript"
                fi
            else
                stop_typing
                send "$chat" "$transcript" || true
                continue
            fi
            stop_typing
        fi
        attachment=$(printf '%s' "$update" | jq -c '.message | (.document // .video // .video_note // .photo[-1]) // empty')
        if [ -n "$attachment" ]; then
            if ! saved=$(save "$attachment" "$((offset - 1))"); then
                send "$chat" "$saved" || true
                continue
            fi
            text="The user sent a file, saved at $saved (agents see /shared/files/${saved#/data/shared/files/})."
            caption=$(printf '%s' "$update" | jq -r '.message.caption // empty')
            if [ -n "$caption" ]; then
                text="$text

$caption"
            fi
        fi
        [ -n "$text" ] || continue
        start_typing "$chat"
        reply=$(mktemp)
        printf '%s' "$text" | chat-main "telegram-$chat-$reset" > "$reply" &
        worker=$!
        show_tool_calls "$chat" "telegram-$chat-$reset" "$worker"
        if wait "$worker"; then
            stop_typing
            deliver "$chat" "$(cat "$reply")" || true
        else
            stop_typing
            send "$chat" 'main unreachable' || true
        fi
        rm -f "$reply"
    done
    for message in /run/shoebox/outbox/telegram-*/*.txt; do
        [ -f "$message" ] || continue
        conversation=${message%/*}
        conversation=${conversation##*/}
        chat=${conversation#telegram-}
        chat=${chat%-*}
        case ",$allowed," in
            *,$chat,*) ;;
            *) continue ;;
        esac
        if deliver "$chat" "$(cat "$message")"; then
            rm "$message"
        fi
    done
done

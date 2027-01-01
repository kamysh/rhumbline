#!/usr/bin/env bash
set -euo pipefail
if [[ $# == 1 ]]; then
  bash "$0" "$1" tcp
  bash "$0" "$1" https
  exec bash "$0" "$1" unix
fi
tmp=$(mktemp -d)
server=
contender_pid=
cleanup() {
  for pid in "$server" "$contender_pid"; do
    if [[ -n $pid ]]; then kill "$pid" 2>/dev/null || true; fi
  done
  rm -rf "$tmp"
}
trap cleanup EXIT
echo "#!$BASH" > "$tmp/claude"
cat >> "$tmp/claude" <<'CLI'
set -eu
[[ -z ${RHUMBLINE_TOKEN-} ]]
if [[ $6 == --input-format ]]; then
  [[ $7 == stream-json && $CLAUDE_CODE_MAX_OUTPUT_TOKENS == 128 ]]
  [[ $* == *"--permission-prompt-tool stdio"* && $* == *"--strict-mcp-config"* ]]
  tools=no
  while IFS= read -r input; do
  if [[ $input == *sdkMcpServers* ]]; then tools=yes; continue; fi
  [[ $(jq -r '.message.role' <<<"$input") == user ]]
  if [[ $input == *pool-hang* ]]; then exec sleep 30; fi
  if [[ $input == *pool-progress* ]]; then
    for i in 1 2 3 4; do
      sleep 0.4
      echo '{"type":"system","subtype":"status"}'
    done
  fi
  frame() { printf '{"type":"stream_event","event":%s}\n' "$1"; }
  echo '{"type":"system","subtype":"init","cwd":"private"}'
  if [[ $input == *pool-first* ]]; then
    frame '{"type":"message_start","message":{"type":"message","id":"msg_test","role":"assistant","content":[],"usage":{"input_tokens":100,"cache_read_input_tokens":400,"cache_creation_input_tokens":500,"cache_creation":{"ephemeral_5m_input_tokens":100,"ephemeral_1h_input_tokens":400},"output_tokens":0}}}'
  else
  frame '{"type":"message_start","message":{"type":"message","id":"msg_test","role":"assistant","content":[],"usage":{"input_tokens":4,"cache_read_input_tokens":12000,"cache_creation_input_tokens":500,"output_tokens":0}}}'
  fi
  if [[ $input == *truncate* ]]; then exit 1; fi
  if [[ $tools == yes ]]; then
    frame '{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"call1","name":"mcp__rhumbline__lookup","input":{}}}'
    frame '{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"n\":"}}'
    frame '{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"42}"}}'
    reason=tool_use
  elif [[ $input == *pool-* ]]; then
    if [[ $input == *pool-block* ]]; then
      echo "$$" >> "${0%/*}/waiting"
      while [[ ! -e ${0%/*}/release ]]; do sleep 0.02; done
    fi
    frame '{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}'
    frame "$(jq -nc --arg text "$$" '{type:"content_block_delta",index:0,delta:{type:"text_delta",text:$text}}')"
    reason=end_turn
  else
    [[ $input == *hello* && $input == *prior* && $input == *answer* ]]
    frame '{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}'
    frame '{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"hello"}}'
    reason=end_turn
  fi
  frame '{"type":"content_block_stop","index":0}'
  frame '{"type":"message_delta","delta":{"stop_reason":"'"$reason"'","stop_sequence":null},"usage":{"output_tokens":2}}'
  frame '{"type":"message_stop"}'
  if [[ $tools == yes ]]; then break; fi
  echo '{"type":"result","subtype":"success","is_error":false}'
  done
  exit 0
fi
[[ $# == 7 ]]
[[ "${*:1:5}" == "-p --verbose --output-format stream-json --include-partial-messages" ]]
[[ $7 =~ ^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$ ]]
history="${0%/*}/$7"
case "$6" in
  --session-id) [[ ! -e $history ]] ;;
  --resume) [[ -f $history ]] ;;
  *) exit 2 ;;
esac
prompt=$(cat)
case "$prompt" in
  recall) cat "$history" ;;
  fail) exit 1 ;;
  stall) echo "$$"; exec sleep 30 ;;
  large) head -c 1048576 /dev/zero ;;
  overflow) head -c 8388609 /dev/zero ;;
  truncate) echo partial; exit 1 ;;
  *) printf '%s' "$prompt" | tee "$history" ;;
esac
CLI
chmod +x "$tmp/claude"
unset RHUMBLINE_IDLE_SECONDS
export XDG_CONFIG_HOME="$tmp/config"
mkdir -p "$XDG_CONFIG_HOME/rhumbline"
cfg=$XDG_CONFIG_HOME/rhumbline/config.toml
if [[ $2 == unix ]]; then
  unset RHUMBLINE_TOKEN
  export HOME=$tmp/home
  mkdir "$HOME"
  default_socket=$HOME/.local/run/rhumbline/agent.sock
  mkdir "$tmp/skip" "$tmp/bin dir"
  touch "$tmp/skip/claude"
  ln -s "$tmp/claude" "$tmp/bin dir/claude"
  for mode in absent timeouts unix override; do
    args=()
    search="$tmp/skip:$tmp/bin dir:$PATH"
    case $mode in
      timeouts) printf '[timeouts]\nidle = 1\n' > "$cfg" ;;
      unix)
        printf 'claude = "%s"\n[unix]\n' "$tmp/bin dir/claude" > "$cfg"
        search=$PATH
        args=(--config "$cfg")
        ;;
      override)
        printf 'claude = "%s"\n' "$tmp/missing" > "$cfg"
        args=("$tmp/claude")
        ;;
    esac
    PATH="$search" "$1" "${args[@]}" > "$tmp/default" &
    server=$!
    for attempt in {1..150}; do
      if grep -q '^Listening on ' "$tmp/default"; then break; fi
      kill -0 "$server"
      sleep 0.02
    done
    [[ $(cat "$tmp/default") == "Listening on unix:$default_socket" ]]
    [[ -n $(find "${default_socket%/*}" -type d -perm 0700) ]]
    [[ -S $default_socket && -n $(find "$default_socket" -perm 0600) ]]
    [[ $(curl -q --noproxy '*' -fsS --max-time 5 --unix-socket "$default_socket" \
      http://localhost/turn -d hello) == hello ]]
    kill "$server"
    wait "$server"
    server=
    [[ ! -e $default_socket ]]
  done
  # The override case left a missing configured path. Never fall back to PATH.
  code=0
  PATH="$tmp:$PATH" "$1" 2>"$tmp/error" || code=$?
  [[ $code == 2 ]]
  grep -Fq "$tmp/missing" "$tmp/error"
  code=0
  : > "$cfg"
  PATH="$tmp/skip" "$1" 2>"$tmp/error" || code=$?
  [[ $code == 2 ]]
  grep -q 'Cannot find claude on PATH' "$tmp/error"
fi
cat > "$cfg" <<'TOML'
max_workers = 8
[timeouts]
idle = "2s"
request = 1
tool = "1m"
read = "1s"
TOML
for bad in 'claude = "relative"' 'max_workers = 0' 'timeouts.read = "10ms"' 'timeouts.request = 0' 'http.port = 65536' 'http.port = -1' 'unix.path = "relative"' 'https.port = 443' 'oops = true' '[invalid'; do
  echo "$bad" > "$tmp/bad.toml"
  code=0
  "$1" --config "$tmp/bad.toml" "$tmp/claude" --socket "$tmp/rejected" 2>"$tmp/error" || code=$?
  [[ $code == 2 ]]
  grep -q 'bad.toml' "$tmp/error"
done
if [[ $2 == unix ]]; then
  unset RHUMBLINE_TOKEN
  socket=$tmp/bridge.sock
  mkfifo "$tmp/ready"
  expect_bind_failure() {
    local line code=0
    "$1" "$tmp/claude" --socket "$socket" > "$tmp/ready" 2>&1 &
    contender_pid=$!
    read -r line < "$tmp/ready"
    [[ $line == "Cannot bind $socket."* ]]
    wait "$contender_pid" || code=$?
    contender_pid=
    [[ $code == 1 ]]
  }
  mkdir -m 755 "$tmp/shared"
  if "$1" "$tmp/claude" --socket "$tmp/shared/private.sock" 2>/dev/null; then exit 1; fi
  echo keep > "$socket"
  expect_bind_failure "$1"
  [[ $(cat "$socket") == keep ]]
  rm "$socket"
  ln -s "$tmp/missing" "$socket"
  expect_bind_failure "$1"
  [[ -L $socket && $(readlink "$socket") == "$tmp/missing" ]]
  rm "$socket"
  printf '\n[unix]\npath = "%s"\n' "$socket" >> "$cfg"
  "$1" "$tmp/claude" > "$tmp/listen" &
elif [[ $2 == https ]]; then
  cert=$tmp/cert.pem
  key=$tmp/key.pem
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -days 1 -subj /CN=localhost -addext subjectAltName=IP:127.0.0.1 \
    -keyout "$key" -out "$cert" 2>"$tmp/openssl.log"
  openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$tmp/wrong.pem"
  if RHUMBLINE_TOKEN=test-only "$1" "$tmp/claude" --https "$cert" "$tmp/wrong.pem" 0 2>/dev/null; then exit 1; fi
  if RHUMBLINE_TOKEN='' "$1" "$tmp/claude" --https "$cert" "$key" 0 2>/dev/null; then exit 1; fi
  PATH="$tmp:$PATH" RHUMBLINE_TOKEN=test-only "$1" --https "$cert" "$key" 0 > "$tmp/listen" &
else
  PATH="$tmp:$PATH" RHUMBLINE_TOKEN=test-only "$1" --config "$cfg" 0 > "$tmp/listen" &
fi
server=$!
for attempt in {1..150}; do
  if grep -q '^Listening on ' "$tmp/listen"; then break; fi
  kill -0 "$server"
  sleep 0.02
done
client=(curl -q --noproxy '*' -sS --max-time 8 -N)
if [[ $2 == unix ]]; then
  [[ -S $socket && $(find "$socket" -perm 0600) == "$socket" ]]
  expect_bind_failure "$1"
  client+=(--unix-socket "$socket" http://localhost/turn)
else
  url=$(awk '/^Listening on / {print $3}' "$tmp/listen")
  if [[ $2 == https ]]; then
    [[ $url == https://127.0.0.1:* ]]
    # A plain HTTP request must fail before reaching the authenticated route.
    if "${client[@]}" "${url/https:/http:}/turn" -d test 2>/dev/null; then exit 1; fi
    if "${client[@]}" --cacert "$cert" --tls-max 1.1 "$url/turn" -d test 2>/dev/null; then exit 1; fi
    code=0
    "${client[@]}" "$url/turn" -d test 2>/dev/null || code=$?
    [[ $code == 60 ]]
    client+=(--cacert "$cert")
  else
    [[ $url == http://127.0.0.1:* ]]
  fi
  client+=("$url/turn")
fi
api=("${client[@]/%\/turn/\/v1\/messages?beta=true}")
stats=("${client[@]/%\/turn/\/v1\/cache\/stats}")
body='{"model":"sonnet","max_tokens":128,"messages":[{"role":"user","content":"hello"}],"tools":[{"name":"lookup","input_schema":{"type":"object"}}]}'
if [[ $2 != unix ]]; then
  [[ $("${api[@]}" -d "$body" -w '%{http_code}' -o /dev/null) == 401 ]]
  api+=(-H 'x-api-key: test-only')
  [[ $("${stats[@]}" -w "%{http_code}" -o /dev/null) == 401 ]]
  stats+=(-H "x-api-key: test-only")
fi
 "${stats[@]}" -f | jq -e '.completed_messages == 0 and .cache_hit_ratio == null' >/dev/null
"${api[@]}" -f -d "$body" | jq -e '
  .content[0] == {type:"tool_use",id:"call1",name:"lookup",input:{n:42}}
  and .stop_reason == "tool_use" and .usage.cache_read_input_tokens == 12000
  and .usage.cache_creation_input_tokens == 500 and .usage.output_tokens == 2' >/dev/null
history='{"model":"sonnet","max_tokens":128,"messages":[{"role":"user","content":"hello"},{"role":"assistant","content":[{"type":"tool_use","id":"prior","name":"lookup","input":{}}]},{"role":"user","content":[{"type":"tool_result","tool_use_id":"prior","content":"answer"}]}]}'
"${api[@]}" -f -H 'Expect: 100-continue' -d "$history" |
  jq -e '.content[0].text == "hello" and .stop_reason == "end_turn"' >/dev/null
[[ $("${api[@]}" -d "${history/prior/bad}" -w '%{http_code}' -o /dev/null) == 400 ]]
stream() {
  "${api[@]}" -f -d "$(jq '.stream=true' <<<"$1")" > "$tmp/sse"
  ! grep -qE 'mcp__|private|stream_event' "$tmp/sse" || exit 1
}
stream "$body"
grep -q '"name":"lookup"' "$tmp/sse"
stream "$history"
sed -n "s/^data: //p" "$tmp/sse" | jq -es '
  map(select(.type == "message_delta"))[0].usage ==
  {input_tokens:4,cache_read_input_tokens:12000,cache_creation_input_tokens:500,output_tokens:2}' >/dev/null
[[ $(awk '/^event:/ { print $2 }' "$tmp/sse" | paste -sd ' ' -) == 'message_start content_block_start content_block_delta content_block_stop message_delta message_stop' ]]
stream "${body/hello/truncate}"
grep -q '^event: error' "$tmp/sse"
 "${stats[@]}" -f | jq -e '.scope == "server" and .completed_messages == 4 and
  .cache_read_input_tokens == 48000 and .cache_creation.unknown_ttl_input_tokens == 2000' >/dev/null

# The mock replies with its PID. Reuse requires matching history, settings
# and conversation ID, even when the client switches HTTP connections.
pool_request() {
  "${api[@]}" -f -H "Rhumbline-Conversation: $1" -d "$2" | jq -er '.content[0].text'
}
first='{"model":"sonnet","max_tokens":128,"messages":[{"role":"user","content":"pool-first"}]}'
pid=$(pool_request chatA "$first")
second=$(jq --arg reply "$pid" '.messages += [
  {role:"assistant",content:[{type:"text",text:$reply}]},
  {role:"user",content:"pool-next"}]' <<<"$first")
[[ $(pool_request chatB "$second") != "$pid" ]]
[[ $(pool_request chatA "${second/sonnet/opus}") != "$pid" ]]
[[ $(pool_request chatA "${second/pool-first/pool-edited}") != "$pid" ]]
[[ $(pool_request chatA "$second") == "$pid" ]]
third=$(jq --arg reply "$pid" '.messages += [
  {role:"assistant",content:$reply},{role:"user",content:"pool-block"}]' <<<"$second")
pool_request chatA "$third" > "$tmp/one" &
one=$!
pool_request chatA "$third" > "$tmp/two" &
two=$!
for attempt in {1..150}; do
  if [[ -f $tmp/waiting && $(wc -l < "$tmp/waiting") -eq 2 ]]; then break; fi
  sleep 0.02
done
touch "$tmp/release"
wait "$one" "$two"
[[ $(cat "$tmp/one") != "$(cat "$tmp/two")" ]]
grep -qx "$pid" "$tmp/waiting"
for attempt in {1..200}; do
  if ! kill -0 "$pid" 2>/dev/null; then break; fi
  sleep 0.02
done
if kill -0 "$pid" 2>/dev/null; then echo 'Idle worker survived expiry' >&2; exit 1; fi
 "${stats[@]}" -f -H "Rhumbline-Conversation: chatA" | jq -e '
  .scope == "conversation" and .completed_messages == 6 and
  .cache_creation.ephemeral_5m_input_tokens == 300 and
  .cache_creation.ephemeral_1h_input_tokens == 1200 and
  .cache_creation_input_tokens == 3000 and .cache_read_input_tokens == 37200 and
  .total_input_tokens == 40512 and ((.cache_hit_ratio - 37200/40512) | fabs < 0.000001)' >/dev/null
 "${stats[@]}" -f -H "Rhumbline-Conversation: chatB" | jq -e '.completed_messages == 1' >/dev/null

[[ $("${api[@]}" -d "${first/pool-first/pool-hang}" -w '%{http_code}' -o /dev/null) == 504 ]]
pool_request progress "${first/pool-first/pool-progress}" >/dev/null
request() {
  "${client[@]}" "$@"
}
status() {
  local expected=$1
  shift
  local result
  result=$(request -o /dev/null -w '%{http_code}' "$@")
  if [[ $result != "$expected" ]]; then
    echo "Expected HTTP $expected, got $result" >&2
    exit 1
  fi
}
if [[ $2 != unix ]]; then
  status 401 -d fail
  status 401 -H 'Authorization: Bearer wrong' -d fail
  client+=(-H 'Authorization: Bearer test-only')
  if [[ $2 == https ]]; then
    status 200 --tlsv1.2 --tls-max 1.2 -d version
    status 200 --tlsv1.3 -d version
  fi
fi
status 400 -d ''
status 502 -d fail
head -c 65537 /dev/zero > "$tmp/oversize"
status 413 --data-binary "@$tmp/oversize"
request -d large > "$tmp/large"
[[ $(wc -c < "$tmp/large") -eq 1048576 ]]
status 400 -H 'Rhumbline-Session: --continue' -d fail
case "$2" in tcp) digit=8 ;; https) digit=9 ;; unix) digit=a ;; esac
status 502 -H "Rhumbline-Session: 12345678-1234-4000-${digit}000-123456789abc" -d recall

new_session() {
  request -D "$tmp/headers" -o "$tmp/response" -d "$1"
  [[ $(cat "$tmp/response") == "$1" ]]
  awk '/^Rhumbline-Session:/ {sub(/\r$/, ""); print $2}' "$tmp/headers"
}
first=$(new_session alpha)
second=$(new_session beta)
[[ -n $first && -n $second && $first != "$second" ]]
resume="Rhumbline-Session: $first"
other="Rhumbline-Session: $second"
status 400 -H "$resume" -H "$other" -d recall
status 502 -H "$resume" -d fail
[[ $(request -H "$resume" -d recall) == alpha ]]

# The first stream remains open while a second turn finishes.
"${client[@]}" -H "$resume" -d stall > "$tmp/pid" &
reader=$!
for attempt in {1..150}; do
  if [[ -s $tmp/pid ]]; then break; fi
  sleep 0.02
done
read -r child < "$tmp/pid"
kill -0 "$child"
status 409 -H "$resume" -d recall
[[ $(request -H "$other" -d recall) == beta ]]
prompt=$'a test\n--help 🌍'
[[ $(request --data-binary "$prompt") == "$prompt" ]]
kill "$reader"
wait "$reader" || true
for attempt in {1..150}; do
  if ! kill -0 "$child" 2>/dev/null; then break; fi
  sleep 0.02
done
if kill -0 "$child" 2>/dev/null; then
  echo 'CLI survived disconnect' >&2
  exit 1
fi

[[ $(request -H "$resume" -d recall) == alpha ]]

for body in truncate overflow; do
  code=0
  request -d "$body" > "$tmp/body" 2>"$tmp/error" || code=$?
  if [[ $code -ne 18 || ! -s $tmp/body ]]; then
    cat "$tmp/error" >&2
    echo "Expected an incomplete stream for $body, got curl exit $code" >&2
    exit 1
  fi
  [[ $(wc -c < "$tmp/body") -le 8388608 ]]
done

if [[ $2 == unix ]]; then
  kill "$server"
  wait "$server"
  server=
  [[ ! -e $socket ]]

  # SIGKILL leaves the socket behind. The next start must recover it
  # without an operator removing the path or a supervisor restarting it.
  "$1" "$tmp/claude" --socket "$socket" > "$tmp/ready" &
  server=$!
  read -r line < "$tmp/ready"
  [[ $line == "Listening on unix:$socket" ]]
  kill -KILL "$server"
  code=0
  wait "$server" || code=$?
  server=
  [[ $code == 137 && -S $socket ]]
  "$1" "$tmp/claude" --socket "$socket" > "$tmp/ready" &
  server=$!
  read -r line < "$tmp/ready"
  [[ $line == "Listening on unix:$socket" ]]
  [[ $("${client[@]}" -d recovered) == recovered ]]
  kill -KILL "$server"
  code=0
  wait "$server" || code=$?
  server=
  [[ $code == 137 && -S $socket ]]

  # Even a refused connection cannot authorize removing a non-private
  # socket or an inode that has another name.
  chmod 0666 "$socket"
  expect_bind_failure "$1"
  [[ -S $socket ]]
  chmod 0600 "$socket"
  ln "$socket" "$tmp/alias"
  expect_bind_failure "$1"
  [[ $socket -ef $tmp/alias ]]
  rm "$tmp/alias"

  # Release two contenders together. Read each startup outcome directly,
  # including when both incorrectly report success.
  mkfifo "$tmp/go1" "$tmp/go2" "$tmp/first" "$tmp/second"
  contender() {
    read -r < "$2"
    exec "$1" "$tmp/claude" --socket "$socket"
  }
  contender "$1" "$tmp/go1" > "$tmp/first" 2>&1 &
  server=$!
  contender "$1" "$tmp/go2" > "$tmp/second" 2>&1 &
  contender_pid=$!
  exec 7< "$tmp/first" 8< "$tmp/second"
  exec 5> "$tmp/go1" 6> "$tmp/go2"
  echo >&5
  echo >&6
  exec 5>&- 6>&-
  read -r first <&7
  read -r second <&8
  exec 7<&- 8<&-
  if [[ $second == "Listening on unix:$socket" ]]; then
    loser=$server
    server=$contender_pid
    contender_pid=$loser
    failure=$first
  else
    [[ $first == "Listening on unix:$socket" ]]
    failure=$second
  fi
  [[ $failure == "Cannot bind $socket."* ]]
  code=0
  wait "$contender_pid" || code=$?
  contender_pid=
  [[ $code == 1 ]]
  [[ $("${client[@]}" -d winner) == winner ]]

  # Shutdown must leave a replacement at the same path alone.
  [[ -S $socket ]]
  mv "$socket" "$tmp/old.sock"
  echo keep > "$socket"
  kill -INT "$server"
  wait "$server"
  server=
  [[ $(cat "$socket") == keep ]]
fi

if [[ $2 == https ]]; then
  # One instance, three independent session and cache registries.
  first='{"model":"sonnet","max_tokens":128,"messages":[{"role":"user","content":"pool-first"}]}'
  kill "$server"
  wait "$server"
  server=
  socket=$tmp/mixed.sock
  cat >> "$cfg" <<TOML

[http]
port = 0
[https]
port = ${url##*:}
cert = "$cert"
key = "$key"
[unix]
path = "$socket"
TOML
  if RHUMBLINE_TOKEN='' "$1" "$tmp/claude" 2>/dev/null; then exit 1; fi
  RHUMBLINE_TOKEN=test-only "$1" "$tmp/claude" > "$tmp/mixed" &
  server=$!
  for attempt in {1..150}; do
    if [[ $(grep -c '^Listening on ' "$tmp/mixed") == 3 ]]; then break; fi
    kill -0 "$server"
    sleep 0.02
  done
  http=$(awk '/^Listening on http:/ {print $3}' "$tmp/mixed")
  [[ $http == http://127.0.0.1:* && -S $socket ]]
  grep -Fxq "Listening on $url" "$tmp/mixed"
  fetch=(curl -q --noproxy '*' -sS --max-time 5 --cacert "$cert")
  for base in "$url" "$http"; do
    [[ $("${fetch[@]}" -o /dev/null -w '%{http_code}' "$base/v1/cache/stats") == 401 ]]
    [[ $("${fetch[@]}" -o /dev/null -w '%{http_code}' "$base/turn" -d hello) == 401 ]]
  done

  via() {
    local origin=$1 endpoint=$2
    shift 2
    if [[ $origin == unix ]]; then
      "${fetch[@]}" --unix-socket "$socket" "http://localhost/$endpoint" "$@"
    else
      "${fetch[@]}" -H 'Authorization: Bearer test-only' "$origin/$endpoint" "$@"
    fi
  }
  for origin in unix "$url" "$http"; do
    via "$origin" turn -f -D "$tmp/h" -d original >/dev/null
    id=$(awk '/^Rhumbline-Session:/ {sub(/\r$/, ""); print $2}' "$tmp/h")
    header="Rhumbline-Conversation: $id"
    pid=$(via "$origin" v1/messages -f -H "$header" -d "$first" | jq -er '.content[0].text')
    second=$(jq --arg reply "$pid" '.messages += [
      {role:"assistant",content:$reply},{role:"user",content:"pool-next"}]' <<<"$first")
    for other in unix "$url" "$http"; do
      if [[ $origin == "$other" ]]; then continue; fi
      [[ $(via "$other" turn -H "Rhumbline-Session: $id" -o /dev/null -w '%{http_code}' -d recall) == 404 ]]
      via "$other" v1/cache/stats -f -H "$header" | jq -e '.completed_messages == 0' >/dev/null
      [[ $(via "$other" v1/messages -f -H "$header" -d "$second" | jq -er '.content[0].text') != "$pid" ]]
    done
    [[ $(via "$origin" turn -f -H "Rhumbline-Session: $id" -d recall) == original ]]
    [[ $(via "$origin" v1/messages -f -H "$header" -d "$second" | jq -er '.content[0].text') == "$pid" ]]
    via "$origin" v1/cache/stats -f -H "$header" | jq -e '.completed_messages == 2' >/dev/null
  done
  # Occupied HTTPS port must also shut down the other two listeners.
  sed "s|mixed.sock|failed.sock|" "$cfg" > "$tmp/conflict.toml"
  if RHUMBLINE_TOKEN=test-only "$1" --config "$tmp/conflict.toml" "$tmp/claude" 2>/dev/null; then exit 1; fi
  [[ ! -e $tmp/failed.sock ]]
  kill "$server"
  wait "$server"
  server=
  [[ ! -e $socket ]]
fi

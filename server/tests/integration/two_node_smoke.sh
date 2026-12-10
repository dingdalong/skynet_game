#!/bin/sh
set -eu

tests_dir=$(CDPATH= cd -P "$(dirname "$0")/.." && pwd)
server_dir=$(CDPATH= cd -P "$tests_dir/.." && pwd)
temp_dir=$(mktemp -d)
game_pid=
gate_pid=
game_log="$temp_dir/game.log"
gate_log="$temp_dir/gate.log"
password_file="$temp_dir/mongo.password"

cleanup() {
    result=$?
    if [ "$result" -ne 0 ]; then
        for log in "$game_log" "$gate_log"; do
            if [ -f "$log" ]; then cat "$log" >&2; fi
        done
    fi
    for pid in "$gate_pid" "$game_pid"; do
        if [ -n "$pid" ]; then
            kill -KILL "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
        fi
    done
    rm -rf "$temp_dir"
}
trap cleanup EXIT INT TERM

wait_ready() {
    target_pid=$1
    ready_file=$2
    attempt=0
    until [ -f "$ready_file" ]; do
        attempt=$((attempt + 1))
        if [ "$attempt" -ge 150 ] || ! kill -0 "$target_pid" 2>/dev/null; then
            printf '等待节点就绪超时: %s\n' "$ready_file" >&2
            exit 1
        fi
        sleep 0.1
    done
}

mkdir -p "$temp_dir/ctrl-game" "$temp_dir/ctrl-gate"
umask 077
printf '%s\n' "${MONGO_ROOT_PASSWORD:?缺少 MONGO_ROOT_PASSWORD}" >"$password_file"

(
    cd "$server_dir/game"
    NODE_CONTROL_DIR="$temp_dir/ctrl-game" \
    MONGO_HOST="${MONGO_HOST:-127.0.0.1}" \
    MONGO_PORT="${MONGO_PORT:-27017}" \
    MONGO_ROOT_PASSWORD_FILE="$password_file" \
    CLUSTER_BIND_HOST="127.0.0.1" \
    GAME_CLUSTER_PORT="19002" \
        ../skynet_base/3rd/skynet/skynet etc/config
) >"$game_log" 2>&1 &
game_pid=$!
wait_ready "$game_pid" "$temp_dir/ctrl-game/skynet-ready"

(
    cd "$server_dir/gate"
    NODE_CONTROL_DIR="$temp_dir/ctrl-gate" \
    CLUSTER_BIND_HOST="127.0.0.1" \
    GATE_CLUSTER_PORT="19001" \
    GAME_ADDR="127.0.0.1:19002" \
    GATE_WS_HOST="127.0.0.1" \
    GATE_WS_PORT="19100" \
    GATE_WS_PATH="/ws" \
        ../skynet_base/3rd/skynet/skynet etc/config
) >"$gate_log" 2>&1 &
gate_pid=$!
wait_ready "$gate_pid" "$temp_dir/ctrl-gate/skynet-ready"

output=$(
    cd "$tests_dir"
    TEST_GATE_WS_URL="ws://127.0.0.1:19100/ws" \
        ../skynet_base/3rd/skynet/skynet integration/two_node_probe.config 2>&1
) || {
    printf '%s\n' "$output" >&2
    exit 1
}
printf '%s\n' "$output" | grep -q TWO_NODE_SMOKE_OK || {
    printf '%s\n' "$output" >&2
    exit 1
}

touch "$temp_dir/ctrl-gate/skynet-stop"
gate_status=0
wait "$gate_pid" || gate_status=$?
gate_pid=

touch "$temp_dir/ctrl-game/skynet-stop"
game_status=0
wait "$game_pid" || game_status=$?
game_pid=

if [ "$gate_status" -ne 0 ] || [ "$game_status" -ne 0 ]; then
    printf '双节点关服退出码异常: gate=%s game=%s\n' "$gate_status" "$game_status" >&2
    exit 1
fi
printf '%s\n' '双节点集成冒烟通过（WebSocket + Protobuf → gate → cluster.auth=none → game → MongoDB players 持久化）'

#!/bin/sh
set -eu

tests_dir=$(CDPATH= cd -P "$(dirname "$0")/.." && pwd)
server_dir=$(CDPATH= cd -P "$tests_dir/.." && pwd)
repo_dir=$(CDPATH= cd -P "$server_dir/.." && pwd)
temp_dir=$(mktemp -d)
data_dir="$temp_dir/data"
game_pid=
gate_pid=
game_log_1="$temp_dir/game-1.log"
gate_log_1="$temp_dir/gate-1.log"
game_log_2="$temp_dir/game-2.log"
gate_log_2="$temp_dir/gate-2.log"
password_file="$temp_dir/mongo.password"
auth_secret_file="$temp_dir/auth.secret"
admin_secret_file="$temp_dir/admin.secret"
state_file="$temp_dir/smoke-state.json"
auth_secret="stage3-smoke-hmac-secret-0123456789abcdef"
admin_secret="stage3-smoke-admin-secret-0123456789abcdef"

cleanup() {
    result=$?
    if [ "$result" -ne 0 ]; then
        for log in "$game_log_1" "$gate_log_1" "$game_log_2" "$gate_log_2"; do
            if [ -f "$log" ]; then
                printf '===== %s =====\n' "$(basename "$log")" >&2
                cat "$log" >&2
            fi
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

start_nodes() {
    ctrl_game=$1
    ctrl_gate=$2
    game_log=$3
    gate_log=$4
    mkdir -p "$ctrl_game" "$ctrl_gate"

    (
        cd "$server_dir/game"
        export GAME_ENV="dev"
        export NODE_CONTROL_DIR="$ctrl_game"
        export DATA_DIR="$data_dir"
        export MONGO_HOST="${MONGO_HOST:-127.0.0.1}"
        export MONGO_PORT="${MONGO_PORT:-27017}"
        export MONGO_ROOT_PASSWORD_FILE="$password_file"
        export REDIS_HOST="${REDIS_HOST:-127.0.0.1}"
        export REDIS_PORT="${REDIS_PORT:-6379}"
        export AUTH_MODE="hmac"
        export AUTH_SECRET_FILE="$auth_secret_file"
        export ADMIN_SECRET_FILE="$admin_secret_file"
        export GAME_ADMIN_PORT="19202"
        export CLUSTER_BIND_HOST="127.0.0.1"
        export GAME_CLUSTER_PORT="19002"
        export GATE_ADDR="127.0.0.1:19001"
        exec ../skynet_base/3rd/skynet/skynet etc/config
    ) >"$game_log" 2>&1 &
    game_pid=$!
    wait_ready "$game_pid" "$ctrl_game/skynet-ready"

    (
        cd "$server_dir/gate"
        export GAME_ENV="dev"
        export NODE_CONTROL_DIR="$ctrl_gate"
        export ADMIN_SECRET_FILE="$admin_secret_file"
        export GATE_ADMIN_PORT="19201"
        export CLUSTER_BIND_HOST="127.0.0.1"
        export GATE_CLUSTER_PORT="19001"
        export GAME_ADDR="127.0.0.1:19002"
        export GATE_WS_HOST="127.0.0.1"
        export GATE_WS_PORT="19100"
        export GATE_WS_PATH="/ws"
        exec ../skynet_base/3rd/skynet/skynet etc/config
    ) >"$gate_log" 2>&1 &
    gate_pid=$!
    wait_ready "$gate_pid" "$ctrl_gate/skynet-ready"
}

stop_nodes() {
    ctrl_game=$1
    ctrl_gate=$2
    phase_label=$3

    touch "$ctrl_gate/skynet-stop"
    gate_status=0
    wait "$gate_pid" || gate_status=$?
    gate_pid=

    touch "$ctrl_game/skynet-stop"
    game_status=0
    wait "$game_pid" || game_status=$?
    game_pid=

    if [ "$gate_status" -ne 0 ] || [ "$game_status" -ne 0 ]; then
        printf '双节点%s关服退出码异常: gate=%s game=%s\n' "$phase_label" "$gate_status" "$game_status" >&2
        exit 1
    fi
}

run_probe() {
    phase=$1
    marker=$2
    output=$(
        cd "$tests_dir"
        TEST_SMOKE_PHASE="$phase" \
        TEST_GATE_WS_URL="ws://127.0.0.1:19100/ws" \
        TEST_AUTH_SECRET="$auth_secret" \
        TEST_ADMIN_SECRET="$admin_secret" \
        TEST_DATA_DIR="$data_dir" \
        TEST_GATE_ADMIN_HOST="127.0.0.1:19201" \
        TEST_GAME_ADMIN_HOST="127.0.0.1:19202" \
        TEST_STATE_FILE="$state_file" \
            ../skynet_base/3rd/skynet/skynet integration/two_node_probe.config 2>&1
    ) || {
        printf '%s\n' "$output" >&2
        exit 1
    }
    printf '%s\n' "$output" | grep -q "$marker" || {
        printf '%s\n' "$output" >&2
        exit 1
    }
}

reset_data_dir() {
    rm -rf "$data_dir"
    cp -R "$repo_dir/data" "$data_dir"
}

umask 077
printf '%s\n' "${MONGO_ROOT_PASSWORD:?缺少 MONGO_ROOT_PASSWORD}" >"$password_file"
printf '%s\n' "$auth_secret" >"$auth_secret_file"
printf '%s\n' "$admin_secret" >"$admin_secret_file"

# Segment 1: 实时协议、鉴权、sharetable 配表、跨玩家推送、宽限重连补帧、顶号踢出、全量签名 GM、配表热重载回滚与指标校验
reset_data_dir
start_nodes "$temp_dir/ctrl-game-1" "$temp_dir/ctrl-gate-1" "$game_log_1" "$gate_log_1"
run_probe 1 TWO_NODE_SMOKE_PHASE1_OK
stop_nodes "$temp_dir/ctrl-game-1" "$temp_dir/ctrl-gate-1" "阶段 1"

# Segment 2: 优雅停机落盘 + 同 MongoDB 重启加载持久化与离线收件箱校验
reset_data_dir
start_nodes "$temp_dir/ctrl-game-2" "$temp_dir/ctrl-gate-2" "$game_log_2" "$gate_log_2"
run_probe 2 TWO_NODE_SMOKE_PHASE2_OK
stop_nodes "$temp_dir/ctrl-game-2" "$temp_dir/ctrl-gate-2" "阶段 2"

printf '%s\n' '双节点两段式集成冒烟通过（协议鉴权 + sharetable 热重载回滚 + 签名 GM 全流程 + 跨玩家推送 + 断线重连补帧 + 顶号/封禁/维护 + 离线收件箱 + 跨天时钟偏移 + /healthz & /metrics + 停机落盘重启持久化）'

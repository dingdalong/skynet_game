#!/bin/sh
set -eu

tests_dir=$(CDPATH= cd -P "$(dirname "$0")/.." && pwd)
server_dir=$(CDPATH= cd -P "$tests_dir/.." && pwd)
repo_dir=$(CDPATH= cd -P "$server_dir/.." && pwd)
temp_dir=$(mktemp -d)
data_dir="$temp_dir/data"
game_pid=
gate_pid=
game2_pid=
gate2_pid=
game_log_1="$temp_dir/game-1.log"
gate_log_1="$temp_dir/gate-1.log"
game_log_2="$temp_dir/game-2.log"
gate_log_2="$temp_dir/gate-2.log"
game_log_3a="$temp_dir/game-3a.log"
gate_log_3a="$temp_dir/gate-3a.log"
game_log_3b="$temp_dir/game-3b.log"
gate_log_3b="$temp_dir/gate-3b.log"
password_file="$temp_dir/mongo.password"
auth_secret_file="$temp_dir/auth.secret"
admin_secret_file="$temp_dir/admin.secret"
state_file="$temp_dir/smoke-state.json"
auth_secret="stage3-smoke-hmac-secret-0123456789abcdef"
admin_secret="stage3-smoke-admin-secret-0123456789abcdef"

cleanup() {
    result=$?
    if [ "$result" -ne 0 ]; then
        for log in "$game_log_1" "$gate_log_1" "$game_log_2" "$gate_log_2" \
            "$game_log_3a" "$gate_log_3a" "$game_log_3b" "$gate_log_3b"; do
            if [ -f "$log" ]; then
                printf '===== %s =====\n' "$(basename "$log")" >&2
                cat "$log" >&2
            fi
        done
    fi
    for pid in "$gate_pid" "$game_pid" "$gate2_pid" "$game2_pid"; do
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
    area_id=${5:-99}
    server_id=${6:-1}
    game_cluster_port=${7:-19002}
    gate_cluster_port=${8:-19001}
    game_admin_port=${9:-19202}
    gate_admin_port=${10:-19201}
    gate_ws_port=${11:-19100}
    slot=${12:-1}
    game_console_port=${13:-}
    gate_console_port=${14:-}
    mkdir -p "$ctrl_game" "$ctrl_gate"

    cat >"$ctrl_game/override.lua" <<EOF
return {
    runtime = { env = "dev" },
    auth = { mode = "hmac" },
    data = { dir = "$data_dir" },
    admin = { host = "127.0.0.1", port = $game_admin_port },
    cluster = {
        bind_host = "127.0.0.1",
        port = $game_cluster_port,
        peers = { gate = "127.0.0.1:$gate_cluster_port" },
    },
}
EOF

    (
        cd "$server_dir/game"
        export SKYNET_CFG_OVERRIDE="$ctrl_game/override.lua"
        export AREA_ID="$area_id"
        export SERVER_ID="$server_id"
        export NODE_CONTROL_DIR="$ctrl_game"
        export MONGO_HOST="${MONGO_HOST:-127.0.0.1}"
        export MONGO_PORT="${MONGO_PORT:-27017}"
        export MONGO_ROOT_PASSWORD_FILE="$password_file"
        export REDIS_HOST="${REDIS_HOST:-127.0.0.1}"
        export REDIS_PORT="${REDIS_PORT:-6379}"
        export AUTH_SECRET_FILE="$auth_secret_file"
        export ADMIN_SECRET_FILE="$admin_secret_file"
        if [ -n "$game_console_port" ]; then
            export SKYNET_DEBUG_CONSOLE_PORT="$game_console_port"
        fi
        exec ../skynet_base/3rd/skynet/skynet etc/config
    ) >"$game_log" 2>&1 &
    if [ "$slot" = "2" ]; then
        game2_pid=$!
        wait_ready "$game2_pid" "$ctrl_game/skynet-ready"
    else
        game_pid=$!
        wait_ready "$game_pid" "$ctrl_game/skynet-ready"
    fi

    cat >"$ctrl_gate/override.lua" <<EOF
return {
    runtime = { env = "dev" },
    admin = { host = "127.0.0.1", port = $gate_admin_port },
    cluster = {
        bind_host = "127.0.0.1",
        port = $gate_cluster_port,
        peers = { game = "127.0.0.1:$game_cluster_port" },
    },
    gate = {
        ws = { host = "127.0.0.1", port = $gate_ws_port, path = "/ws" },
    },
}
EOF

    (
        cd "$server_dir/gate"
        export SKYNET_CFG_OVERRIDE="$ctrl_gate/override.lua"
        export AREA_ID="$area_id"
        export SERVER_ID="$server_id"
        export NODE_CONTROL_DIR="$ctrl_gate"
        if [ -n "$gate_console_port" ]; then
            export SKYNET_DEBUG_CONSOLE_PORT="$gate_console_port"
        fi
        exec ../skynet_base/3rd/skynet/skynet etc/config
    ) >"$gate_log" 2>&1 &
    if [ "$slot" = "2" ]; then
        gate2_pid=$!
        wait_ready "$gate2_pid" "$ctrl_gate/skynet-ready"
    else
        gate_pid=$!
        wait_ready "$gate_pid" "$ctrl_gate/skynet-ready"
    fi
}

stop_nodes() {
    ctrl_game=$1
    ctrl_gate=$2
    phase_label=$3
    slot=${4:-1}

    if [ "$slot" = "2" ]; then
        touch "$ctrl_gate/skynet-stop"
        gate_status=0
        wait "$gate2_pid" || gate_status=$?
        gate2_pid=

        touch "$ctrl_game/skynet-stop"
        game_status=0
        wait "$game2_pid" || game_status=$?
        game2_pid=
    else
        touch "$ctrl_gate/skynet-stop"
        gate_status=0
        wait "$gate_pid" || gate_status=$?
        gate_pid=

        touch "$ctrl_game/skynet-stop"
        game_status=0
        wait "$game_pid" || game_status=$?
        game_pid=
    fi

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
        TEST_AREA_ID="${TEST_AREA_ID:-99}" \
        TEST_PREV_AREA_ID="${TEST_PREV_AREA_ID:-99}" \
        TEST_GATE_WS_URL="${TEST_GATE_WS_URL:-ws://127.0.0.1:19100/ws}" \
        TEST_GATE2_WS_URL="${TEST_GATE2_WS_URL:-}" \
        TEST_AUTH_SECRET="$auth_secret" \
        TEST_ADMIN_SECRET="$admin_secret" \
        TEST_DATA_DIR="$data_dir" \
        TEST_GATE_ADMIN_HOST="${TEST_GATE_ADMIN_HOST:-127.0.0.1:19201}" \
        TEST_GAME_ADMIN_HOST="${TEST_GAME_ADMIN_HOST:-127.0.0.1:19202}" \
        TEST_GAME2_ADMIN_HOST="${TEST_GAME2_ADMIN_HOST:-}" \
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

verify_preload_alert_hooks() {
    game_console_port=$1
    gate_console_port=$2
    game_log=$3
    gate_log=$4
    console_bin="$server_dir/skynet_base/3rd/skynet-console/bin/skynet-console"
    probe_fail="$temp_dir/preload_probe_fail.lua"
    probe_sys="$temp_dir/preload_probe_sys.lua"
    probe_alert="$temp_dir/preload_probe_alert.lua"

    cat >"$probe_fail" <<'EOF'
local action = assert(...)
require("log").failure("preload_probe", action, "synthetic_alert_" .. action)
print("OK:" .. action)
EOF
    cat >"$probe_sys" <<'EOF'
assert(package.loaded["game.alert"] == nil, "system service must not load game.alert")
assert(package.loaded["log"] == nil, "system service must not load log")
print("SYS_CLEAN")
EOF
    cat >"$probe_alert" <<'EOF'
assert(require("log").get_alert_hook() == nil, ".alert must not install alert hook on itself")
print("ALERT_CLEAN")
EOF

    # 1. 验证 game 节点 .main / .mail / .redis 的 log.failure 均自动到达 .alert
    for svc in .main .mail .redis; do
        tag="game_${svc#.}"
        out=$("$console_bin" -p "$game_console_port" "inject $svc $probe_fail $tag")
        printf '%s\n' "$out" | grep -q "OK:$tag"
    done
    # 2. 验证 gate 节点 .main / .ws_gate 的 log.failure 均自动到达 .alert
    for svc in .main .ws_gate; do
        tag="gate_${svc#.}"
        out=$("$console_bin" -p "$gate_console_port" "inject $svc $probe_fail $tag")
        printf '%s\n' "$out" | grep -q "OK:$tag"
    done

    # 等待异步 skynet.send 到达 .alert 并写出 [alert] 日志
    for pair in \
        "$game_log:game_main" \
        "$game_log:game_mail" \
        "$game_log:game_redis" \
        "$gate_log:gate_main" \
        "$gate_log:gate_ws_gate"; do
        target_log=${pair%%:*}
        target_tag=${pair#*:}
        attempt=0
        until grep -q "\[alert\].*\"action\":\"$target_tag\"" "$target_log" 2>/dev/null; do
            attempt=$((attempt + 1))
            if [ "$attempt" -ge 50 ]; then
                printf '未收到 preload 自动告警: %s (%s)\n' "$target_tag" "$target_log" >&2
                exit 1
            fi
            sleep 0.05
        done
    done

    # 3. 验证系统服务（.launcher / datacenterd）未加载 game.alert / log，且 .alert 自身未安装告警钩子
    for port in "$game_console_port" "$gate_console_port"; do
        out_launcher=$("$console_bin" -p "$port" "inject .launcher $probe_sys")
        printf '%s\n' "$out_launcher" | grep -q "SYS_CLEAN"
        dc_addr=$("$console_bin" -p "$port" "list" | awk '/datacenterd/{print $1; exit}')
        if [ -z "$dc_addr" ]; then
            printf '未在 console list 中找到 datacenterd 服务 (port=%s)\n' "$port" >&2
            exit 1
        fi
        out_dc=$("$console_bin" -p "$port" "inject $dc_addr $probe_sys")
        printf '%s\n' "$out_dc" | grep -q "SYS_CLEAN"
        out_alert=$("$console_bin" -p "$port" "inject .alert $probe_alert")
        printf '%s\n' "$out_alert" | grep -q "ALERT_CLEAN"
    done
}

umask 077
printf '%s\n' "${MONGO_ROOT_PASSWORD:?缺少 MONGO_ROOT_PASSWORD}" >"$password_file"
printf '%s\n' "$auth_secret" >"$auth_secret_file"
printf '%s\n' "$admin_secret" >"$admin_secret_file"

# Segment 1: 实时协议、鉴权、sharetable 配表、跨玩家推送、宽限重连补帧、顶号踢出、全量签名 GM、配表热重载回滚、preload 告警钩子与指标校验
reset_data_dir
start_nodes "$temp_dir/ctrl-game-1" "$temp_dir/ctrl-gate-1" "$game_log_1" "$gate_log_1" \
    99 1 19002 19001 19202 19201 19100 1 19292 19291
run_probe 1 TWO_NODE_SMOKE_PHASE1_OK
verify_preload_alert_hooks 19292 19291 "$game_log_1" "$gate_log_1"
stop_nodes "$temp_dir/ctrl-game-1" "$temp_dir/ctrl-gate-1" "阶段 1"

# Segment 2: 优雅停机落盘 + 同 MongoDB 重启加载持久化与离线收件箱校验
reset_data_dir
start_nodes "$temp_dir/ctrl-game-2" "$temp_dir/ctrl-gate-2" "$game_log_2" "$gate_log_2"
run_probe 2 TWO_NODE_SMOKE_PHASE2_OK
stop_nodes "$temp_dir/ctrl-game-2" "$temp_dir/ctrl-gate-2" "阶段 2"

# Segment 3: 同大区双服隔离校验（独立角色、独立开服时间、独立封角色、独立 UUID 节点编号与大区库隔离）
reset_data_dir
start_nodes "$temp_dir/ctrl-game-3a" "$temp_dir/ctrl-gate-3a" "$game_log_3a" "$gate_log_3a" \
    77 1 19012 19011 19212 19211 19110 1
start_nodes "$temp_dir/ctrl-game-3b" "$temp_dir/ctrl-gate-3b" "$game_log_3b" "$gate_log_3b" \
    77 2 19022 19021 19222 19221 19120 2
TEST_AREA_ID=77 \
TEST_PREV_AREA_ID=99 \
TEST_GATE_WS_URL="ws://127.0.0.1:19110/ws" \
TEST_GATE2_WS_URL="ws://127.0.0.1:19120/ws" \
TEST_GATE_ADMIN_HOST="127.0.0.1:19211" \
TEST_GAME_ADMIN_HOST="127.0.0.1:19212" \
TEST_GAME2_ADMIN_HOST="127.0.0.1:19222" \
    run_probe 3 DUAL_SERVER_SMOKE_OK
stop_nodes "$temp_dir/ctrl-game-3b" "$temp_dir/ctrl-gate-3b" "双服-2" 2
stop_nodes "$temp_dir/ctrl-game-3a" "$temp_dir/ctrl-gate-3a" "双服-1" 1

printf '%s\n' '双节点两段式与同大区双服集成冒烟通过（协议鉴权 + sharetable 热重载回滚 + 签名 GM 全流程 + 跨玩家推送 + 断线重连补帧 + 顶号/封禁/维护 + 离线收件箱 + 跨天时钟偏移 + /healthz & /metrics + 停机落盘重启持久化 + 同大区双服独立角色/开服时间/封号/UUID 节点编号）'

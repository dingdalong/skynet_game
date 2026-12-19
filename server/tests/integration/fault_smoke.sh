#!/bin/sh
set -eu

tests_dir=$(CDPATH= cd -P "$(dirname "$0")/.." && pwd)
server_dir=$(CDPATH= cd -P "$tests_dir/.." && pwd)
repo_dir=$(CDPATH= cd -P "$server_dir/.." && pwd)
temp_dir=$(mktemp -d)
data_dir="$temp_dir/data"
barrier_dir="$temp_dir/barriers"
game_pid=
gate_pid=
probe_pid=
proxy_pid=
password_file="$temp_dir/mongo.password"
auth_secret_file="$temp_dir/auth.secret"
admin_secret_file="$temp_dir/admin.secret"
auth_secret="stage4-fault-hmac-secret-0123456789abcdef"
admin_secret="stage4-fault-admin-secret-0123456789abcdef"
log_dir="$temp_dir/logs"

cleanup() {
    result=$?
    if [ "$result" -ne 0 ] && [ -d "$log_dir" ]; then
        for log in "$log_dir"/*.log; do
            if [ -f "$log" ]; then
                printf '===== %s =====\n' "$(basename "$log")" >&2
                cat "$log" >&2
            fi
        done
    fi
    for pid in "$probe_pid" "$gate_pid" "$game_pid" "$proxy_pid"; do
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
    max_tenths=${3:-150}
    attempt=0
    until [ -f "$ready_file" ]; do
        attempt=$((attempt + 1))
        if [ "$attempt" -ge "$max_tenths" ] || ! kill -0 "$target_pid" 2>/dev/null; then
            printf '等待节点就绪超时: %s\n' "$ready_file" >&2
            exit 1
        fi
        sleep 0.1
    done
}

wait_barrier() {
    target_pid=$1
    barrier_file=$2
    attempt=0
    until [ -f "$barrier_file" ]; do
        attempt=$((attempt + 1))
        if [ "$attempt" -ge 200 ] || ! kill -0 "$target_pid" 2>/dev/null; then
            printf '等待探针同步信号超时或探针提前退出: %s\n' "$barrier_file" >&2
            exit 1
        fi
        sleep 0.1
    done
}

wait_log_pattern() {
    target_pid=$1
    log_file=$2
    pattern=$3
    attempt=0
    until [ -f "$log_file" ] && grep -q "$pattern" "$log_file" 2>/dev/null; do
        attempt=$((attempt + 1))
        if [ "$attempt" -ge 150 ] || ! kill -0 "$target_pid" 2>/dev/null; then
            printf '等待日志模式超时: %s (%s)\n' "$pattern" "$log_file" >&2
            exit 1
        fi
        sleep 0.1
    done
}

start_game() {
    ctrl_game=$1
    game_log=$2
    session_timeout_sec=${3:-30}
    ring_size=${4:-128}
    mongo_port_override=${5:-${MONGO_PORT:-27017}}
    debug_console_port=${6:-}
    save_interval_override=${7:-}
    ready_tenths=${8:-150}
    mkdir -p "$ctrl_game"

    {
        cat <<EOF
return {
    runtime = { env = "dev" },
    auth = { mode = "hmac" },
    data = { dir = "$data_dir" },
    admin = { host = "127.0.0.1", port = 19202 },
    cluster = {
        bind_host = "127.0.0.1",
        port = 19002,
        peers = { gate = "127.0.0.1:19001" },
    },
    game = {
        session_timeout_sec = $session_timeout_sec,
        replay_ring_size = $ring_size,
EOF
        if [ -n "$save_interval_override" ]; then
            printf '        save_interval_sec = %s,\n' "$save_interval_override"
        fi
        cat <<'EOF'
    },
}
EOF
    } >"$ctrl_game/override.lua"

    (
        cd "$server_dir/game"
        export SKYNET_CFG_OVERRIDE="$ctrl_game/override.lua"
        export AREA_ID="99"
        export SERVER_ID="1"
        export NODE_CONTROL_DIR="$ctrl_game"
        export MONGO_HOST="${MONGO_HOST:-127.0.0.1}"
        export MONGO_PORT="$mongo_port_override"
        export MONGO_ROOT_PASSWORD_FILE="$password_file"
        export REDIS_HOST="${REDIS_HOST:-127.0.0.1}"
        export REDIS_PORT="${REDIS_PORT:-6379}"
        export AUTH_SECRET_FILE="$auth_secret_file"
        export ADMIN_SECRET_FILE="$admin_secret_file"
        if [ -n "$debug_console_port" ]; then
            export SKYNET_DEBUG_CONSOLE_PORT="$debug_console_port"
        fi
        exec ../skynet_base/3rd/skynet/skynet etc/config
    ) >"$game_log" 2>&1 &
    game_pid=$!
    wait_ready "$game_pid" "$ctrl_game/skynet-ready" "$ready_tenths"
}

start_gate() {
    ctrl_gate=$1
    gate_log=$2
    ping_interval=${3:-5}
    fail_threshold=${4:-3}
    max_conns=${5:-4096}
    max_frame=${6:-65536}
    rate_cap=${7:-30}
    rate_sec=${8:-15}
    login_timeout=${9:-10}
    mkdir -p "$ctrl_gate"

    cat >"$ctrl_gate/override.lua" <<EOF
return {
    runtime = { env = "dev" },
    admin = { host = "127.0.0.1", port = 19201 },
    cluster = {
        bind_host = "127.0.0.1",
        port = 19001,
        peers = { game = "127.0.0.1:19002" },
    },
    gate = {
        ws = {
            host = "127.0.0.1",
            port = 19100,
            path = "/ws",
            max_connections = $max_conns,
            max_frame_bytes = $max_frame,
            rate_capacity = $rate_cap,
            rate_per_sec = $rate_sec,
            login_timeout_sec = $login_timeout,
        },
        liveness = {
            ping_interval_sec = $ping_interval,
            fail_threshold = $fail_threshold,
        },
    },
}
EOF

    (
        cd "$server_dir/gate"
        export SKYNET_CFG_OVERRIDE="$ctrl_gate/override.lua"
        export AREA_ID="99"
        export SERVER_ID="1"
        export NODE_CONTROL_DIR="$ctrl_gate"
        exec ../skynet_base/3rd/skynet/skynet etc/config
    ) >"$gate_log" 2>&1 &
    gate_pid=$!
    wait_ready "$gate_pid" "$ctrl_gate/skynet-ready"
}

wait_exit() {
    target_pid=$1
    timeout_tenths=${2:-150}
    label=$3
    attempt=0
    while kill -0 "$target_pid" 2>/dev/null; do
        attempt=$((attempt + 1))
        if [ "$attempt" -ge "$timeout_tenths" ]; then
            printf '等待进程退出超时: %s (pid=%s)\n' "$label" "$target_pid" >&2
            kill -KILL "$target_pid" 2>/dev/null || true
            wait "$target_pid" 2>/dev/null || true
            return 124
        fi
        sleep 0.1
    done
    status=0
    wait "$target_pid" || status=$?
    return "$status"
}

stop_nodes() {
    ctrl_game=$1
    ctrl_gate=$2
    phase_label=$3

    gate_status=0
    if [ -n "$gate_pid" ]; then
        touch "$ctrl_gate/skynet-stop"
        wait_exit "$gate_pid" 150 "gate($phase_label)" || gate_status=$?
        gate_pid=
    fi

    game_status=0
    if [ -n "$game_pid" ]; then
        touch "$ctrl_game/skynet-stop"
        wait_exit "$game_pid" 150 "game($phase_label)" || game_status=$?
        game_pid=
    fi

    if [ "$gate_status" -ne 0 ] || [ "$game_status" -ne 0 ]; then
        printf '故障演练%s关服退出码异常: gate=%s game=%s\n' "$phase_label" "$gate_status" "$game_status" >&2
        exit 1
    fi
}

run_probe_sync() {
    suite=$1
    marker=$2
    probe_log=$3
    (
        cd "$tests_dir"
        export TEST_FAULT_SUITE="$suite"
        export TEST_GATE_WS_URL="ws://127.0.0.1:19100/ws"
        export TEST_AUTH_SECRET="$auth_secret"
        export TEST_ADMIN_SECRET="$admin_secret"
        export TEST_GAME_ADMIN_HOST="127.0.0.1:19202"
        export TEST_BARRIER_DIR="$barrier_dir"
        exec ../skynet_base/3rd/skynet/skynet integration/fault_probe.config
    ) >"$probe_log" 2>&1 &
    probe_pid=$!
    probe_status=0
    wait "$probe_pid" || probe_status=$?
    probe_pid=
    if [ "$probe_status" -ne 0 ] || ! grep -q "$marker" "$probe_log"; then
        cat "$probe_log" >&2
        exit 1
    fi
}

umask 077
mkdir -p "$log_dir" "$barrier_dir"
cp -R "$repo_dir/data" "$data_dir"
printf '%s\n' "${MONGO_ROOT_PASSWORD:?缺少 MONGO_ROOT_PASSWORD}" >"$password_file"
printf '%s\n' "$auth_secret" >"$auth_secret_file"
printf '%s\n' "$admin_secret" >"$admin_secret_file"

# Suite 1: 场景 1（gate 硬杀重启 + SB-002 重连 + gate_boot 隔离 + 租约接管重连）与场景 2（game 硬杀重启 + SERVER_RESTARTED 踢出）
start_game "$temp_dir/ctrl-game-1a" "$log_dir/game-1a.log" 30 128
start_gate "$temp_dir/ctrl-gate-1a" "$log_dir/gate-1a.log" 1 2

(
    cd "$tests_dir"
    export TEST_FAULT_SUITE="crash_drills"
    export TEST_GATE_WS_URL="ws://127.0.0.1:19100/ws"
    export TEST_AUTH_SECRET="$auth_secret"
    export TEST_ADMIN_SECRET="$admin_secret"
    export TEST_GAME_ADMIN_HOST="127.0.0.1:19202"
    export TEST_BARRIER_DIR="$barrier_dir"
    exec ../skynet_base/3rd/skynet/skynet integration/fault_probe.config
) >"$log_dir/probe-crash.log" 2>&1 &
probe_pid=$!

# 场景 1：硬杀 gate（NO skynet-stop）并立即拉起新 gate，等待 game 感知 gate_boot 变更并刷新集群连接
wait_barrier "$probe_pid" "$barrier_dir/s1_kill_gate"
kill -KILL "$gate_pid"
wait "$gate_pid" 2>/dev/null || true
gate_pid=

start_gate "$temp_dir/ctrl-gate-1b" "$log_dir/gate-1b.log" 1 2
wait_log_pattern "$game_pid" "$log_dir/game-1a.log" "检测到网关重启"
printf 'ready\n' >"$barrier_dir/s1_gate_restarted.tmp"
mv "$barrier_dir/s1_gate_restarted.tmp" "$barrier_dir/s1_gate_restarted"

# 场景 2：硬杀 game（NO skynet-stop）并立即拉起新 game，验证启动锁等待旧锁过期后自动接管、gate 探活踢出在线客户端并可重新登录
wait_barrier "$probe_pid" "$barrier_dir/s2_kill_game"
kill -KILL "$game_pid"
wait "$game_pid" 2>/dev/null || true
game_pid=

start_game "$temp_dir/ctrl-game-1b" "$log_dir/game-1b.log" 30 128 "${MONGO_PORT:-27017}" "" "" 450
grep -q '启动锁被占用，等待重试' "$log_dir/game-1b.log"
grep -q '节点启动锁已获取' "$log_dir/game-1b.log"
printf 'ready\n' >"$barrier_dir/s2_game_restarted.tmp"
mv "$barrier_dir/s2_game_restarted.tmp" "$barrier_dir/s2_game_restarted"

probe_status=0
wait "$probe_pid" || probe_status=$?
probe_pid=
if [ "$probe_status" -ne 0 ] || ! grep -q "FAULT_SUITE_CRASH_OK" "$log_dir/probe-crash.log"; then
    cat "$log_dir/probe-crash.log" >&2
    exit 1
fi
stop_nodes "$temp_dir/ctrl-game-1b" "$temp_dir/ctrl-gate-1b" "崩溃重启演练"

# Suite 2: 场景 3（租约到期 on_logout + 存盘 + 卸载 + 静默超期自动回收 + SESSION_EXPIRED）与场景 6（真实 MongoDB 并发首次登录竞态 + BUSY 重试）
start_game "$temp_dir/ctrl-game-2" "$log_dir/game-2.log" 2 128
start_gate "$temp_dir/ctrl-gate-2" "$log_dir/gate-2.log" 5 3
run_probe_sync "grace_and_race" "FAULT_SUITE_GRACE_RACE_OK" "$log_dir/probe-grace-race.log"
stop_nodes "$temp_dir/ctrl-game-2" "$temp_dir/ctrl-gate-2" "租约超时与并发建号演练"

# Suite 3: 场景 4（replay_ring_size=3 淘汰断档、伪造 last_sid、错误与已轮换 resume_token）
start_game "$temp_dir/ctrl-game-3" "$log_dir/game-3.log" 15 3
start_gate "$temp_dir/ctrl-gate-3" "$log_dir/gate-3.log" 5 3
run_probe_sync "replay_ring" "FAULT_SUITE_REPLAY_OK" "$log_dir/probe-replay.log"
stop_nodes "$temp_dir/ctrl-game-3" "$temp_dir/ctrl-gate-3" "回放环边界演练"

# Suite 4: 场景 5（gate 实时防护：max_connections=4、超长帧 413、突发限流 429、login_timeout_sec=2）
start_game "$temp_dir/ctrl-game-4" "$log_dir/game-4.log" 30 128
start_gate "$temp_dir/ctrl-gate-4" "$log_dir/gate-4.log" 5 3 4 256 3 0 2
run_probe_sync "gate_protections" "FAULT_SUITE_GATE_PROTECT_OK" "$log_dir/probe-gate-protect.log"
stop_nodes "$temp_dir/ctrl-game-4" "$temp_dir/ctrl-gate-4" "网关实时防护演练"

# Suite 5: 场景 7（真实 MongoDB 故障演练：运行期断库下线交接+重登 BUSY+恢复落库 + 关服断库 Database 暂停排空与恢复自动退出）
proxy_block="$barrier_dir/s5_block_mongo"
proxy_ready="$barrier_dir/s5_proxy_ready"
python3 "$tests_dir/integration/mongo_fault_proxy.py" 27018 "${MONGO_PORT:-27017}" "$proxy_block" "$proxy_ready" \
    >"$log_dir/mongo-proxy.log" 2>&1 &
proxy_pid=$!
wait_ready "$proxy_pid" "$proxy_ready"

start_game "$temp_dir/ctrl-game-5a" "$log_dir/game-5a.log" 3 128 27018 19212 300
start_gate "$temp_dir/ctrl-gate-5" "$log_dir/gate-5.log" 1 2

(
    cd "$tests_dir"
    export TEST_FAULT_SUITE="shutdown_save_recover"
    export TEST_GATE_WS_URL="ws://127.0.0.1:19100/ws"
    export TEST_AUTH_SECRET="$auth_secret"
    export TEST_ADMIN_SECRET="$admin_secret"
    export TEST_GAME_ADMIN_HOST="127.0.0.1:19202"
    export TEST_BARRIER_DIR="$barrier_dir"
    exec ../skynet_base/3rd/skynet/skynet integration/fault_probe.config
) >"$log_dir/probe-shutdown-recover.log" 2>&1 &
probe_pid=$!

# Part A：运行期切断 MongoDB -> 玩家下线交接释放 -> 等待进入 3s 退避窗口后恢复连通 -> 探针校验重登 BUSY 与排空续接
wait_barrier "$probe_pid" "$barrier_dir/s5_block_runtime"
touch "$proxy_block"
sleep 0.2
printf 'ready\n' >"$barrier_dir/s5_runtime_blocked.tmp"
mv "$barrier_dir/s5_runtime_blocked.tmp" "$barrier_dir/s5_runtime_blocked"

wait_barrier "$probe_pid" "$barrier_dir/s5_wait_backoff_and_unblock"
wait_log_pattern "$game_pid" "$log_dir/game-5a.log" "save_player_retry.*attempts=5"
rm -f "$proxy_block"
printf 'ready\n' >"$barrier_dir/s5_runtime_unblocked.tmp"
mv "$barrier_dir/s5_runtime_unblocked.tmp" "$barrier_dir/s5_runtime_unblocked"

# Part B：关服期间切断 MongoDB -> Agent 下线交接后关闭 -> Database 暂停退出并持续告警（.alert 保持 ready）-> 恢复后自动排空退出
wait_barrier "$probe_pid" "$barrier_dir/s5_trigger_fault_shutdown"
touch "$proxy_block"
sleep 0.2
touch "$temp_dir/ctrl-game-5a/skynet-stop"

wait_log_pattern "$game_pid" "$log_dir/game-5a.log" "shutdown_drain_waiting"

if [ -f "$temp_dir/ctrl-game-5a/skynet-ready" ]; then
    printf 'Suite 5 关服开始后未删除 skynet-ready\n' >&2
    exit 1
fi
if ! kill -0 "$game_pid" 2>/dev/null; then
    printf 'Suite 5 数据库故障关服时 game 进程提前退出，未暂停等待排空\n' >&2
    exit 1
fi

"$server_dir/skynet_base/3rd/skynet-console/bin/skynet-console" -p 19212 'call .main "status"' >"$log_dir/game-5a-status.log"
grep -q '\.admin .* closed' "$log_dir/game-5a-status.log"
grep -q '\.login .* closed' "$log_dir/game-5a-status.log"
grep -q '\.agent_[0-9]* .* closed' "$log_dir/game-5a-status.log"
grep -q '\.database .* closing' "$log_dir/game-5a-status.log"
grep -q '\.boot_lock .* ready' "$log_dir/game-5a-status.log"
grep -q '\.redis .* ready' "$log_dir/game-5a-status.log"
grep -q '\.alert .* ready' "$log_dir/game-5a-status.log"

# 确认 .database 尚未排空期间，Redis 启动锁仍被本进程持有（绝不提前释放放行新进程）
lock_during_drain=$("$server_dir/skynet_base/3rd/skynet-console/bin/skynet-console" -p 19212 'call .redis "get", "lock:boot:1:game"')
if ! printf '%s\n' "$lock_during_drain" | grep -Eq '[0-9a-f]{32}'; then
    printf 'Suite 5 关服排空期间启动锁未保持持有: %s\n' "$lock_during_drain" >&2
    exit 1
fi

# 恢复 MongoDB 连通性，无需二次触发 skynet-stop，Database 自动按序排空 -> boot_lock 删锁 -> 正常以 0 退出。
rm -f "$proxy_block"
game_drain_status=0
wait_exit "$game_pid" 150 "game(Suite 5 恢复后自动排空关服)" || game_drain_status=$?
game_pid=
if [ "$game_drain_status" -ne 0 ]; then
    printf 'Suite 5 恢复后排空关服退出码异常: %s\n' "$game_drain_status" >&2
    exit 1
fi
grep -q '关服释放启动锁完成 key=lock:boot:1:game.*released=true' "$log_dir/game-5a.log"
grep -q '清理完成 succeeded=true' "$log_dir/game-5a.log"

kill -TERM "$proxy_pid" 2>/dev/null || true
wait "$proxy_pid" 2>/dev/null || true
proxy_pid=

# 重启 game 直连真实 MongoDB，通知探针重新登录核对脏档完整持久化。
start_game "$temp_dir/ctrl-game-5b" "$log_dir/game-5b.log" 30 128
printf 'ready\n' >"$barrier_dir/s5_game_restarted.tmp"
mv "$barrier_dir/s5_game_restarted.tmp" "$barrier_dir/s5_game_restarted"

probe_status=0
wait "$probe_pid" || probe_status=$?
probe_pid=
if [ "$probe_status" -ne 0 ] || ! grep -q "FAULT_SUITE_SHUTDOWN_RECOVER_OK" "$log_dir/probe-shutdown-recover.log"; then
    cat "$log_dir/probe-shutdown-recover.log" >&2
    exit 1
fi
stop_nodes "$temp_dir/ctrl-game-5b" "$temp_dir/ctrl-gate-5" "数据库故障恢复与关服排空演练"

printf '%s\n' '双节点故障与边界演练通过（gate/game 硬杀重启隔离接管 + 租约到期与静默超时卸载落盘 + 回放环断档与令牌轮换 + 网关超长帧/限流/超时/连接上限 + 真实 MongoDB 并发建号竞态 + Database 运行期断库交接/重登 BUSY/恢复落库与关服排空保活退出）'

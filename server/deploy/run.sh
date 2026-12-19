#!/bin/sh
# 部署唯一入口：run.sh <环境> <up|check|console|hotfix|reset-db|任意 docker compose 子命令> [参数...]
set -eu
cd "$(dirname "$0")"

# 同类的服共用一张清单：prod-8-1 用 prod.env，自己的值只写在 prod-8-1.local.env。
env=${1:-}
manifest=
local_env=
case "$env" in
    ''|*.local|*[!A-Za-z0-9_-]*) ;;
    *)
        manifest="envs/${env%%-[0-9]*}.env"
        local_env="envs/$env.local.env"
        ;;
esac
if [ $# -lt 2 ] || [ -z "$manifest" ] || [ ! -f "$manifest" ]; then
    printf '用法: run.sh <环境> <up|check|console|hotfix|reset-db|任意 docker compose 子命令> [参数...]\n可选环境: %s\n' \
        "$(ls envs | sed -n '/\.local\.env$/d; s/\.env$//p' | tr '\n' ' ')" >&2
    exit 1
fi
cmd=$2
shift 2

# 清掉清单写死变量与 local.env 已声明变量，防止宿主机 shell 环境变量盖掉配置导致连错库或误开 GM。
while IFS='=' read -r key val || [ -n "$key" ]; do
    case "$key" in ''|'#'*|*[!A-Za-z0-9_]*) continue ;; esac
    case "$val" in *"\${$key"*) ;; *) unset "$key" ;; esac
done < "$manifest"
if [ -f "$local_env" ]; then
    while IFS='=' read -r key _ || [ -n "$key" ]; do
        case "$key" in ''|'#'*|*[!A-Za-z0-9_]*) continue ;; esac
        unset "$key"
    done < "$local_env"
fi

check_port_fix() {
    case "$1" in
        [0-9][0-9]) return 0 ;;
        *) printf 'PORT_FIX 必须是两位数字（00～99），当前值: %s\n' "$1" >&2; exit 1 ;;
    esac
}
[ -z "${PORT_FIX:-}" ] || check_port_fix "$PORT_FIX"

# 先读本机的值，再读清单：清单写死的改不了，写成 ${名字:-默认值} 的才能在 local.env 里改。
compose() {
    if [ -f "$local_env" ]; then
        docker compose --project-directory . --env-file "$local_env" --env-file "$manifest" "$@"
    else
        docker compose --project-directory . --env-file "$manifest" "$@"
    fi
}

check() {
    rendered=$(compose config)
    missing=0
    for file in $(printf '%s\n' "$rendered" | sed -n '/^secrets:$/,/^[^ ]/s/^ *file: //p'); do
        if [ ! -f "$file" ] || [ ! -s "$file" ]; then
            printf '缺少密码文件: %s\n' "$file" >&2
            missing=1
        fi
    done
    [ "$missing" -eq 0 ] || exit 1
    pf=$(printf '%s\n' "$rendered" | sed -n 's/^ *skynet\.port_fix: "\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' | head -n 1)
    [ -z "$pf" ] || check_port_fix "$pf"
    printf '环境 %s 配置齐全\n' "$env"
}

# 检查是否已声明 PORT_FIX（环境变量 / 清单 / local.env），已声明则校验并返回 0。
has_port_fix() {
    if [ -n "${PORT_FIX:-}" ]; then
        check_port_fix "$PORT_FIX"
        return 0
    fi
    for f in "$manifest" "$local_env"; do
        if [ -f "$f" ] && grep -q '^PORT_FIX=' "$f"; then
            check_port_fix "$(sed -n 's/^PORT_FIX=//p' "$f" | tail -n 1)"
            return 0
        fi
    done
    return 1
}

# 拉镜像放到端口锁外面，避免慢速网络拉取长时间占锁；传入 --pull never 或无私仓前缀时跳过。
pull_missing_images_if_needed() {
    skip_pull=0
    prev_arg=
    for a in "$@"; do
        case "$a" in
            --pull=never) skip_pull=1 ;;
            never) [ "$prev_arg" != "--pull" ] || skip_pull=1 ;;
        esac
        prev_arg=$a
    done
    [ "$skip_pull" -eq 0 ] || return 0
    img_prefix=$(compose config --environment 2>/dev/null | sed -n 's/^IMAGE_PREFIX=//p' | tail -n 1)
    if [ -z "$img_prefix" ]; then
        for f in "$local_env" "$manifest"; do
            if [ -f "$f" ] && grep -q '^IMAGE_PREFIX=' "$f"; then
                img_prefix=$(sed -n 's/^IMAGE_PREFIX=//p' "$f" | tail -n 1)
                break
            fi
        done
    fi
    if [ -z "$img_prefix" ]; then
        img_prefix=${IMAGE_PREFIX:-}
    fi
    [ -n "$img_prefix" ] || return 0
    missing_img=0
    for img in $(compose config --images); do
        if ! docker image inspect "$img" >/dev/null 2>&1; then
            missing_img=1
            break
        fi
    done
    [ "$missing_img" -eq 0 ] || compose pull
}

# 锁内临界区：复查 local.env、选最大号 + 1、带 PORT_FIX 仅 create（不启动不拉镜像），成功后再写入 local.env。
assign_port_locked() {
    ! has_port_fix || return 0
    ports=$(docker ps -a --filter label=skynet.port_fix --format '{{.Label "skynet.port_fix"}}')
    last=$(printf '%s\n' "$ports" | awk '/^[0-9]+$/ { sub(/^0+/, ""); if ($0 + 0 > m) m = $0 + 0 } END { print m + 0 }')
    next=$((last + 1))
    if [ "$next" -gt 99 ]; then
        printf '本机 01～99 的端口修正已用完，请在 %s 中手动指定空闲的两位数 PORT_FIX\n' "$local_env" >&2
        exit 1
    fi
    next_pf=$(printf '%02d' "$next")
    PORT_FIX="$next_pf" compose create --pull never
    if [ -s "$local_env" ] && [ -n "$(tail -c 1 "$local_env")" ]; then
        printf '\n' >> "$local_env"
    fi
    printf 'PORT_FIX=%s\n' "$next_pf" >> "$local_env"
}

dir_mtime() {
    stat -f %m "$1" 2>/dev/null || stat -c %Y "$1" 2>/dev/null || printf '0\n'
}

# 一机多开并发安全端口分配：有 flock 用 flock（Linux 部署机，进程任意退出自动放锁）；
# 无 flock 用 mkdir 锁（macOS 开发机）：抢到锁后才设 trap，且锁目录存在满 60 秒且持锁进程不在才当残留清理。
assign_port() {
    ! has_port_fix || return 0
    pull_missing_images_if_needed "$@"
    lock_file="${SKYNET_PORT_LOCK_FILE:-/tmp/skynet-port-fix.lock}"
    if command -v flock >/dev/null 2>&1; then
        [ -e "$lock_file" ] || ( umask 0022; : > "$lock_file" ) 2>/dev/null || true
        (
            flock -x 9
            assign_port_locked
        ) 9<"$lock_file"
        return 0
    fi
    lock_dir="${lock_file}.d"
    waited=0
    while ! mkdir "$lock_dir" 2>/dev/null; do
        now_ts=$(date +%s)
        mtime=$(dir_mtime "$lock_dir")
        if [ "$mtime" -gt 0 ] && [ $((now_ts - mtime)) -ge 60 ]; then
            holder_pid=$(cat "$lock_dir/pid" 2>/dev/null || true)
            if [ -z "$holder_pid" ] || ! ps -p "$holder_pid" >/dev/null 2>&1; then
                if mv "$lock_dir" "${lock_dir}.stale.$$" 2>/dev/null; then
                    rm -rf "${lock_dir}.stale.$$"
                    continue
                fi
            fi
        fi
        waited=$((waited + 1))
        if [ "$waited" -ge 300 ]; then
            printf '等待端口分配锁超时: %s\n' "$lock_dir" >&2
            exit 1
        fi
        sleep 0.2 2>/dev/null || sleep 1
    done
    (
        trap 'rm -rf "$lock_dir"' EXIT
        trap 'rm -rf "$lock_dir"; trap - EXIT INT; exit 130' INT
        trap 'rm -rf "$lock_dir"; trap - EXIT TERM; exit 143' TERM
        printf '%s\n' "$$" > "$lock_dir/pid.tmp"
        mv "$lock_dir/pid.tmp" "$lock_dir/pid"
        assign_port_locked
    )
}

# 在容器里执行：先对暂存目录内的补丁做 Lua 语法检查，全部通过才覆盖正式路径并按底座约定发起热修。
# 本节点的文件写 src/...，公共层写 ../game_sdk/src/...
# shellcheck disable=SC2016
HOTFIX_REQUEST='
node=$1; stage_dir=$2; shift 2
trap '\''rm -rf "$stage_dir"'\'' EXIT
for file in "$@"; do
    f=${file#./}
    HOTFIX_CHECK_FILE="$stage_dir/$f" ../skynet_base/bin/lua -e '\''
        local p = assert(os.getenv("HOTFIX_CHECK_FILE"))
        local fn, err = loadfile(p, "t")
        if not fn then
            io.stderr:write("热修语法检查失败: " .. tostring(err) .. "\n")
            os.exit(1)
        end
    '\''
done
for file in "$@"; do
    f=${file#./}
    [ -f "$stage_dir/$f" ] || continue
    dst="/opt/skynet/server/$f"
    mkdir -p "$(dirname "$dst")"
    mv -f "$stage_dir/$f" "$dst"
done
cd "${NODE_CONTROL_DIR:-/tmp}"; token=$(date +%s)-$$
{
    printf "%s\n" "$token"
    for file in "$@"; do
        file=${file#./}
        case "$file" in "$node"/*) printf "%s\n" "${file#"$node"/}" ;; *) printf "../%s\n" "$file" ;; esac
    done
} > skynet-hotfix.tmp
mv skynet-hotfix.tmp skynet-hotfix
for _ in $(seq 30); do
    sleep 1
    [ "$(sed -n 1p skynet-hotfix-result 2>/dev/null)" = "$token" ] || continue
    sed 1d skynet-hotfix-result
    [ "$(sed -n 2p skynet-hotfix-result)" != ok ] || exit 0
    break
done
echo "热修没有成功（语法检查已通过，容器里已是新文件），请尽快改好再执行一次，或换回原文件再执行一次" >&2; exit 1
'

case "$cmd" in
    check) check ;;
    up)
        check
        ! grep -Eq '^COMPOSE_FILE=.*stacks/game\.yaml' "$manifest" || assign_port "$@"
        compose up -d --remove-orphans "$@"
        ;;
    console)
        node=${1:?缺少节点名，例如: run.sh all-in-one console game top}
        shift
        if [ -t 0 ] && [ -t 1 ]; then
            compose exec "$node" ../skynet_base/3rd/skynet-console/bin/skynet-console "$@"
        else
            compose exec -T "$node" ../skynet_base/3rd/skynet-console/bin/skynet-console "$@"
        fi
        ;;
    hotfix)
        # 不停服修 bug：hotfix <节点> <文件...>，文件写相对 server/ 的路径，如 game/src/service/login/init.lua
        node=${1:?缺少节点名，例如: run.sh prod-8-1 hotfix game game/src/service/login/init.lua}
        shift
        [ $# -gt 0 ] || { echo '请至少提供一个要热修的文件路径（相对 server/）' >&2; exit 1; }
        for file in "$@"; do
            f=${file#./}
            case "$f" in
                ''|/*|..|../*|*/..|*/../*)
                    printf '非法待热修路径（必须相对 server/ 且不含 ..）: %s\n' "$file" >&2
                    exit 1
                    ;;
            esac
            [ -f "../$f" ] || { printf '找不到待热修文件: ../%s\n' "$f" >&2; exit 1; }
        done
        stage_dir=$(compose exec -T "$node" sh -euc '
            d=$(mktemp -d /tmp/skynet-hotfix.XXXXXX)
            for file in "$@"; do
                f=${file#./}
                mkdir -p "$d/$(dirname "$f")"
            done
            printf "%s\n" "$d"
        ' hotfix-stage "$@")
        trap 'compose exec -T "$node" rm -rf "$stage_dir" >/dev/null 2>&1 || true' EXIT
        trap 'compose exec -T "$node" rm -rf "$stage_dir" >/dev/null 2>&1 || true; trap - EXIT INT; exit 130' INT
        trap 'compose exec -T "$node" rm -rf "$stage_dir" >/dev/null 2>&1 || true; trap - EXIT TERM; exit 143' TERM
        for file in "$@"; do
            f=${file#./}
            compose cp "../$f" "$node:$stage_dir/$f"
        done
        compose exec -T "$node" sh -euc "$HOTFIX_REQUEST" hotfix "$node" "$stage_dir" "$@"
        ;;
    reset-db)
        # 清库：reset-db <大区 ID>。只有清单里带了 reset-db.yaml 的开发环境能用，正式服没有。
        grep -Eq '^COMPOSE_FILE=.*stacks/reset-db\.yaml' "$manifest" || { echo '只有开发环境能清库' >&2; exit 1; }
        area=$(compose config --environment | sed -n 's/^AREA_ID=//p' | tail -n 1)
        case "$area" in
            ''|0*|*[!0-9]*) printf 'AREA_ID 必须是十进制正整数，当前值: %s\n' "$area" >&2; exit 1 ;;
        esac
        [ "${1:-}" = "$area" ] || {
            printf '请写上大区 ID 来确认: run.sh %s reset-db %s\n' "$env" "$area" >&2
            exit 1
        }
        compose stop gate game
        compose run --rm reset-mongo
        compose run --rm reset-redis
        printf '大区 %s 已清空，执行 up 重新启动\n' "$area"
        ;;
    *) compose "$cmd" "$@" ;;
esac

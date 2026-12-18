#!/bin/sh
# 部署唯一入口：run.sh <环境> <up|check|console|hotfix|reset-db|任意 docker compose 子命令> [参数...]
set -eu
cd "$(dirname "$0")"

# 同类的服共用一张清单：prod-8-1 用 prod.env，自己的值只写在 prod-8-1.local.env。
env=${1:-}
manifest="envs/${env%%-[0-9]*}.env"
local_env="envs/$env.local.env"
if [ $# -lt 2 ] || [ ! -f "$manifest" ]; then
    printf '用法: run.sh <环境> <up|check|console|hotfix|reset-db|任意 docker compose 子命令> [参数...]\n可选环境: %s\n' \
        "$(ls envs | sed -n '/\.local\.env$/d; s/\.env$//p' | tr '\n' ' ')" >&2
    exit 1
fi
cmd=$2
shift 2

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
    for file in $(printf '%s\n' "$rendered" | sed -n 's/^ *file: //p'); do
        [ -s "$file" ] || {
            printf '缺少密码文件: %s\n' "$file" >&2
            missing=1
        }
    done
    [ "$missing" -eq 0 ] || exit 1
    printf '环境 %s 配置齐全\n' "$env"
}

# 一机多开：对外端口是 191NN 和 193NN。没有 NN 就取本机最大的号加 1，写进 local.env，以后不再变。
assign_port() {
    if grep -q '^PORT_FIX=' "$manifest" || { [ -f "$local_env" ] && grep -q '^PORT_FIX=' "$local_env"; }; then
        return 0
    fi
    last=$(docker ps -a --filter label=skynet.port_fix --format '{{.Label "skynet.port_fix"}}' \
        | sort -n | tail -n 1 | sed 's/^0*//')
    next=$((${last:-0} + 1))
    if [ "$next" -gt 99 ]; then
        printf '本机 01～99 的端口修正已用完，请在 %s 中手动指定空闲的两位数 PORT_FIX\n' "$local_env" >&2
        exit 1
    fi
    if [ -s "$local_env" ] && [ -n "$(tail -c 1 "$local_env")" ]; then
        printf '\n' >> "$local_env"
    fi
    printf 'PORT_FIX=%02d\n' "$next" >> "$local_env"
}

# 在容器里执行：按底座约定写热修请求，等结果。本节点的文件写 src/...，公共层写 ../game_sdk/src/...
# shellcheck disable=SC2016
HOTFIX_REQUEST='
node=$1; shift
cd "${NODE_CONTROL_DIR:-/tmp}"; token=$(date +%s)-$$
{
    echo "$token"
    for file in "$@"; do
        case "$file" in "$node"/*) echo "${file#"$node"/}" ;; *) echo "../$file" ;; esac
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
echo "热修没有成功。容器里已经是新文件，请尽快改好再执行一次，或换回原文件再执行一次" >&2; exit 1
'

case "$cmd" in
    check) check ;;
    up)
        check
        ! grep -q 'stacks/game\.yaml' "$manifest" || assign_port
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
        for file in "$@"; do compose cp "../$file" "$node:/opt/skynet/server/$file"; done
        compose exec -T "$node" sh -euc "$HOTFIX_REQUEST" hotfix "$node" "$@"
        ;;
    reset-db)
        # 清库：reset-db <大区 ID>。只有清单里带了 reset-db.yaml 的开发环境能用，正式服没有。
        grep -q 'stacks/reset-db\.yaml' "$manifest" || { echo '只有开发环境能清库' >&2; exit 1; }
        area=$(compose config --environment | sed -n 's/^AREA_ID=//p' | tail -n 1)
        [ -n "$area" ] && [ "${1:-}" = "$area" ] || {
            printf '请写上大区 ID 来确认: run.sh %s reset-db %s\n' "$env" "${area:-<AREA_ID>}" >&2
            exit 1
        }
        compose stop gate game
        compose run --rm reset-mongo
        compose run --rm reset-redis
        printf '大区 %s 已清空，执行 up 重新启动\n' "$area"
        ;;
    *) compose "$cmd" "$@" ;;
esac

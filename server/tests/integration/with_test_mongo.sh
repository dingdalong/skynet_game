#!/bin/sh
set -eu
cd "$(dirname "$0")/../../.."

# 启动独立测试 MongoDB 与 Redis 容器并共享同一网络命名空间，保证 127.0.0.1 回环完全隔离、无端口冲突。
is_truthy() {
    case "${1:-}" in
        1|true|TRUE|yes|YES) return 0 ;;
        *) return 1 ;;
    esac
}

random_hex() {
    od -An -N "$1" -tx1 /dev/urandom | tr -d ' \n'
}
mongo_image="${MONGO_TEST_IMAGE:-mongo:8.0}"
redis_image="${REDIS_TEST_IMAGE:-redis:7.2}"
pull_policy="missing"
if is_truthy "${OFFLINE:-0}"; then
    pull_policy="never"
    for req_img in "$mongo_image" "$redis_image"; do
        if ! docker image inspect "$req_img" >/dev/null 2>&1; then
            printf '缺少离线测试依赖镜像：%s\n' "$req_img" >&2
            printf '%s\n' "请在有网环境执行 make -C server export-env 导出，再在本机执行 make -C server import-env 导入。" >&2
            exit 1
        fi
    done
fi

project="skynet-game-test-mongo-$(random_hex 8)"
container="${project}-mongodb"
redis_container="${project}-redis"
runner="${project}-runner"
export MONGO_HOST=127.0.0.1
export MONGO_PORT=27017
export REDIS_HOST=127.0.0.1
export REDIS_PORT=6379
MONGO_ROOT_PASSWORD=$(random_hex 24)
export MONGO_ROOT_PASSWORD

cleanup() {
    result=$?
    trap - EXIT
    docker rm -fv "$runner" >/dev/null 2>&1 || true
    if [ "$result" -ne 0 ]; then
        docker logs --tail 20 "$container" >&2 || :
        docker logs --tail 20 "$redis_container" >&2 || :
    fi
    docker rm -fv "$redis_container" >/dev/null 2>&1 || true
    docker rm -fv "$container" >/dev/null 2>&1 || { [ "$result" -ne 0 ] || result=1; }
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

docker run -d \
    --pull="$pull_policy" \
    --name "$container" \
    --network none \
    --label "io.skynet.test-project=$project" \
    -e MONGO_INITDB_ROOT_USERNAME=root \
    -e "MONGO_INITDB_ROOT_PASSWORD=$MONGO_ROOT_PASSWORD" \
    "$mongo_image" >/dev/null

docker run -d \
    --pull="$pull_policy" \
    --name "$redis_container" \
    --network "container:$container" \
    --label "io.skynet.test-project=$project" \
    "$redis_image" redis-server --save "" --appendonly no >/dev/null

attempt=0
ready=0
while [ "$attempt" -lt 90 ]; do
    if docker exec "$container" sh -c 'test "$(cat /proc/1/comm)" = mongod && mongosh --quiet --eval "quit(db.runCommand({ping:1}).ok ? 0 : 1)"' >/dev/null 2>&1; then
        ready=1
        break
    fi
    attempt=$((attempt + 1))
    sleep 0.5
done
if [ "$ready" -ne 1 ]; then
    echo "测试 MongoDB 容器未在预期时间内就绪" >&2
    exit 1
fi

attempt=0
redis_ready=0
while [ "$attempt" -lt 60 ]; do
    if docker exec "$redis_container" redis-cli ping >/dev/null 2>&1; then
        redis_ready=1
        break
    fi
    attempt=$((attempt + 1))
    sleep 0.2
done
if [ "$redis_ready" -ne 1 ]; then
    echo "测试 Redis 容器未在预期时间内就绪" >&2
    exit 1
fi

docker run --rm --init \
    --pull="$pull_policy" \
    --name "$runner" \
    --network "container:$container" \
    --label "io.skynet.test-project=$project" \
    -e MONGO_HOST -e MONGO_PORT -e MONGO_ROOT_PASSWORD \
    -e REDIS_HOST -e REDIS_PORT \
    "$@"

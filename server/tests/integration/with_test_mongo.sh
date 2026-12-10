#!/bin/sh
set -eu
cd "$(dirname "$0")/../../.."

# 启动独立测试 MongoDB 容器并共享其网络命名空间，保证 127.0.0.1 回环完全隔离、无端口冲突。
random_hex() {
    od -An -N "$1" -tx1 /dev/urandom | tr -d ' \n'
}
project="skynet-game-test-mongo-$(random_hex 8)"
container="${project}-mongodb"
runner="${project}-runner"
export MONGO_HOST=127.0.0.1
export MONGO_PORT=27017
MONGO_ROOT_PASSWORD=$(random_hex 24)
export MONGO_ROOT_PASSWORD

cleanup() {
    result=$?
    trap - EXIT
    docker rm -fv "$runner" >/dev/null 2>&1 || true
    if [ "$result" -ne 0 ]; then docker logs --tail 20 "$container" >&2 || :; fi
    docker rm -fv "$container" >/dev/null 2>&1 || { [ "$result" -ne 0 ] || result=1; }
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

docker run -d \
    --name "$container" \
    --network none \
    --label "io.skynet.test-project=$project" \
    -e MONGO_INITDB_ROOT_USERNAME=root \
    -e "MONGO_INITDB_ROOT_PASSWORD=$MONGO_ROOT_PASSWORD" \
    mongo:8.0 >/dev/null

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

docker run --rm --init \
    --name "$runner" \
    --network "container:$container" \
    --label "io.skynet.test-project=$project" \
    -e MONGO_HOST -e MONGO_PORT -e MONGO_ROOT_PASSWORD \
    "$@"

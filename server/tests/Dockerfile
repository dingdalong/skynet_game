ARG GAME_SDK_DEV_IMAGE=skynet-game-sdk-dev:local
ARG GATE_DEV_IMAGE=skynet-gate-dev:local
ARG GAME_DEV_IMAGE=skynet-game-dev:local

FROM ${GATE_DEV_IMAGE} AS gate-dev
FROM ${GAME_DEV_IMAGE} AS game-dev

FROM ${GAME_SDK_DEV_IMAGE} AS server-test
COPY --from=gate-dev /opt/skynet/server/gate /opt/skynet/server/gate
COPY --from=game-dev /opt/skynet/server/game /opt/skynet/server/game
COPY proto /opt/skynet/proto
COPY data /opt/skynet/data
COPY server/tests /opt/skynet/server/tests
WORKDIR /opt/skynet/server/tests

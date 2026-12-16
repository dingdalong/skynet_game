ARG GAME_SDK_RUNTIME_IMAGE=skynet-game-sdk-runtime:local
ARG GAME_SDK_DEV_IMAGE=skynet-game-sdk-dev:local

FROM ${GAME_SDK_RUNTIME_IMAGE} AS gate
WORKDIR /opt/skynet/server/gate
COPY server/gate/etc ./etc
COPY server/gate/src ./src
COPY server/VERSION ./VERSION
ARG APP_VERSION=
RUN if [ -n "$APP_VERSION" ]; then printf '%s\n' "$APP_VERSION" > ./VERSION; fi \
    && ../skynet_base/bin/lua ../skynet_base/deploy/check_modules.lua \
    && sh ../skynet_base/deploy/stamp-version.sh VERSION
CMD ["etc/config"]

FROM ${GAME_SDK_DEV_IMAGE} AS dev
WORKDIR /opt/skynet/server/gate
COPY server/gate/etc ./etc
COPY server/gate/src ./src
COPY server/gate/tests ./tests
COPY server/VERSION ./VERSION

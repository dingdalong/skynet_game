ARG BASE_RUNTIME_IMAGE=skynet-base-runtime:local
ARG BASE_DEV_IMAGE=skynet-base-dev:local

FROM ${BASE_RUNTIME_IMAGE} AS runtime
WORKDIR /opt/skynet/server/game_sdk
COPY proto ../../proto
COPY data ../../data
COPY server/game_sdk/3rd/mongodb-orm/orm ./3rd/mongodb-orm/orm
COPY server/game_sdk/3rd/mongodb-orm/tools ./3rd/mongodb-orm/tools
COPY server/game_sdk/etc ./etc
COPY server/game_sdk/src ./src
COPY server/deploy/config ../deploy/config

FROM ${BASE_DEV_IMAGE} AS dev
WORKDIR /opt/skynet/server/game_sdk
COPY proto ../../proto
COPY data ../../data
COPY server/game_sdk/3rd/mongodb-orm/orm ./3rd/mongodb-orm/orm
COPY server/game_sdk/3rd/mongodb-orm/tools ./3rd/mongodb-orm/tools
COPY server/game_sdk/etc ./etc
COPY server/game_sdk/src ./src
COPY server/deploy/config ../deploy/config
COPY server/game_sdk/tests ./tests

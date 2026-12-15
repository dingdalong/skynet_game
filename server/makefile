SHELL := /bin/sh
.DEFAULT_GOAL := help

export BASE_IMAGE_MODE BASE_IMAGE_REGISTRY BASE_IMAGE_TAG BASE_IMAGE_PULL_ALWAYS OFFLINE BUILD_NETWORK BUILD_PLATFORM EXPORT_PLATFORM

REPOSITORY := $(abspath ..)
GIT_COMMON_DIR := $(shell dir="$$(git -C "$(REPOSITORY)" rev-parse --git-common-dir 2>/dev/null || true)"; if [ -n "$$dir" ]; then cd "$(REPOSITORY)" && cd "$$dir" 2>/dev/null && pwd -P; fi)
EXTRA_GIT_MOUNT := $(if $(GIT_COMMON_DIR),$(if $(filter $(REPOSITORY) $(REPOSITORY)/%,$(GIT_COMMON_DIR)),,--mount "type=bind,src=$(GIT_COMMON_DIR),dst=$(GIT_COMMON_DIR),readonly"))
ENV_IMAGE_ENV := BASE_IMAGE_MODE="$(BASE_IMAGE_MODE)" BASE_IMAGE_REGISTRY="$(BASE_IMAGE_REGISTRY)" BASE_IMAGE_TAG="$(BASE_IMAGE_TAG)" BASE_IMAGE_PULL_ALWAYS="$(BASE_IMAGE_PULL_ALWAYS)" OFFLINE="$(OFFLINE)" BUILD_PLATFORM="$(BUILD_PLATFORM)" EXPORT_PLATFORM="$(EXPORT_PLATFORM)"
ENV_IMAGES := $(ENV_IMAGE_ENV) sh skynet_base/deploy/env-images.sh
BASE_TAG := $(shell $(ENV_IMAGES) tag)
FORMAT_IMAGE := $(shell $(ENV_IMAGES) image formatter)
DOCKER_BUILD := BUILD_NETWORK=none sh server/skynet_base/deploy/docker-build.sh
DEV_IMAGE := skynet-game-server-dev:local
ENV_ARCHIVE ?= $(REPOSITORY)/build/skynet-game-env-$(BASE_TAG).tar.gz
MONGO_TEST_IMAGE ?= mongo:8.0
REDIS_TEST_IMAGE ?= redis:7.2
export MONGO_TEST_IMAGE REDIS_TEST_IMAGE
DEV_RUN := docker run --rm --init
SCOPE ?= changed
FORMAT_READONLY :=
FORMAT_RUN = $(DEV_RUN) --network none --user "$$(id -u):$$(id -g)" -e HOME=/tmp \
	-e GIT_CONFIG_COUNT=1 -e GIT_CONFIG_KEY_0=safe.directory -e 'GIT_CONFIG_VALUE_0=*' \
	--mount "type=bind,src=$(REPOSITORY),dst=$(REPOSITORY)$(FORMAT_READONLY)" \
	$(EXTRA_GIT_MOUNT) \
	--workdir "$(REPOSITORY)/server/skynet_base" "$(FORMAT_IMAGE)"
DEV_IMAGE_DEP ?= dev-image

.NOTPARALLEL:
.PHONY: help base-images game-sdk-images build dev-image formatter-image \
	export-env import-env dev-shell \
	test test-two-node test-fault test-integration check-basic check \
	format format-changed check-format

help:
	@printf '%s\n' \
		'  make build             构建底座、游戏公共层及 gate / game 运行镜像（业务层零联网）' \
		'  make check-basic       格式检查、SDK 自检与全部离线单元测试' \
		'  make test-integration  运行双节点 WS + Protobuf + MongoDB 功能冒烟与故障演练' \
		'  make check             完整门禁（基础检查 + 集成冒烟，与 GitHub Actions CI 一致）' \
		'  make export-env        导出预制环境与测试 MongoDB 离线包（供无网内网开发）' \
		'  make import-env        在无网内网导入预制环境离线包' \
		'  make dev-shell         以离线 dev 容器打开交互式开发终端' \
		'  make format            格式化自有 Lua 与 proto 文件'

base-images:
	@$(MAKE) -C skynet_base runtime-image

game-sdk-images: base-images
	@$(MAKE) -C game_sdk BASE_IMAGE_DEP= images

build: game-sdk-images
	@cd "$(REPOSITORY)" && $(DOCKER_BUILD) --load -f server/gate/Dockerfile --target gate -t skynet-game-gate:local .
	@cd "$(REPOSITORY)" && $(DOCKER_BUILD) --load -f server/game/Dockerfile --target game -t skynet-game-game:local .

dev-image:
	@$(MAKE) -C skynet_base dev-image
	@$(MAKE) -C game_sdk BASE_DEV_DEP= dev-image
	@$(MAKE) -C gate DEV_IMAGE_DEPS= dev-image
	@$(MAKE) -C game DEV_IMAGE_DEPS= dev-image
	@cd "$(REPOSITORY)" && $(DOCKER_BUILD) --load -f server/tests/Dockerfile -t "$(DEV_IMAGE)" .

formatter-image:
	@$(MAKE) -C skynet_base formatter-image

export-env:
	@$(ENV_IMAGES) export "$(ENV_ARCHIVE)" "$(MONGO_TEST_IMAGE)" "$(REDIS_TEST_IMAGE)"

import-env:
	@$(ENV_IMAGES) import "$(ENV_ARCHIVE)"

dev-shell:
	@$(MAKE) -C game_sdk dev-image
	@tty_flags="-i"; if [ -t 0 ] && [ -t 1 ]; then tty_flags="-it"; fi; \
	$(DEV_RUN) $$tty_flags --network none --user "$$(id -u):$$(id -g)" -e HOME=/tmp \
		--mount "type=bind,src=$(REPOSITORY),dst=$(REPOSITORY)" \
		$(EXTRA_GIT_MOUNT) \
		--workdir "$(REPOSITORY)/server" skynet-game-sdk-dev:local /bin/bash

test: $(DEV_IMAGE_DEP)
	@$(MAKE) -C game_sdk DEV_IMAGE_DEP= test
	@$(MAKE) -C gate TEST_DEV_IMAGE_DEP= test
	@$(MAKE) -C game TEST_DEV_IMAGE_DEP= test

test-two-node: $(DEV_IMAGE_DEP)
	@sh tests/integration/with_test_mongo.sh "$(DEV_IMAGE)" sh integration/two_node_smoke.sh

test-fault: $(DEV_IMAGE_DEP)
	@sh tests/integration/with_test_mongo.sh "$(DEV_IMAGE)" sh integration/fault_smoke.sh

test-integration: dev-image
	@$(MAKE) DEV_IMAGE_DEP= test-two-node
	@$(MAKE) DEV_IMAGE_DEP= test-fault

check-basic: format-changed check-format
	@python3 "$(REPOSITORY)/server/skynet_base/.agents/skills/skynet-base/scripts/check_base_sdk.py"
	@python3 -B "$(REPOSITORY)/.agents/skills/game-sdk/scripts/test_check_game_sdk.py"
	@python3 "$(REPOSITORY)/.agents/skills/game-sdk/scripts/check_game_sdk.py"
	@$(MAKE) test

check: check-basic
	@$(MAKE) DEV_IMAGE_DEP= test-two-node
	@$(MAKE) DEV_IMAGE_DEP= test-fault

format: formatter-image
	@$(FORMAT_RUN) lua tools/format_sources.lua --root "$(REPOSITORY)" --scope "$(SCOPE)"

format-changed: formatter-image
	@$(FORMAT_RUN) lua tools/format_sources.lua --root "$(REPOSITORY)" --scope changed

check-format: FORMAT_READONLY := ,readonly
check-format: formatter-image
	@$(FORMAT_RUN) bash tools/check_format.sh --root "$(REPOSITORY)" --git-root "$(REPOSITORY)" \
		--exclude-dir "$(REPOSITORY)/server/skynet_base"

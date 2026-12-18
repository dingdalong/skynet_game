SHELL := /bin/sh
.DEFAULT_GOAL := help

export BASE_IMAGE_MODE BASE_IMAGE_REGISTRY BASE_IMAGE_TAG BASE_IMAGE_PULL_ALWAYS OFFLINE BUILD_NETWORK BUILD_PLATFORM

REPOSITORY := $(abspath ../..)
BASE_DIR := $(abspath ../skynet_base)
ENV_IMAGE_ENV := BASE_IMAGE_MODE="$(BASE_IMAGE_MODE)" BASE_IMAGE_REGISTRY="$(BASE_IMAGE_REGISTRY)" BASE_IMAGE_TAG="$(BASE_IMAGE_TAG)" BASE_IMAGE_PULL_ALWAYS="$(BASE_IMAGE_PULL_ALWAYS)" OFFLINE="$(OFFLINE)" BUILD_PLATFORM="$(BUILD_PLATFORM)"
BASE_RUNTIME_IMAGE := $(shell $(ENV_IMAGE_ENV) sh "$(BASE_DIR)/deploy/env-images.sh" image runtime)
BASE_DEV_IMAGE := $(shell $(ENV_IMAGE_ENV) sh "$(BASE_DIR)/deploy/env-images.sh" image dev)
IMAGE_TAG ?= local
RUNTIME_IMAGE := skynet-game-sdk-runtime:$(IMAGE_TAG)
DEV_IMAGE := skynet-game-sdk-dev:local
DEV_RUN := docker run --rm --init
DOCKER_BUILD := BUILD_NETWORK=none sh server/skynet_base/deploy/docker-build.sh --load -f server/game_sdk/Dockerfile
BASE_IMAGE_DEP ?= base-images
BASE_DEV_DEP ?= base-dev-image
DEV_IMAGE_DEP ?= dev-image

.NOTPARALLEL:
.PHONY: help base-images base-dev-image runtime-image images dev-image test

help:
	@printf '%s\n' \
		"  make images     构建游戏公共层 runtime 叠加镜像" \
		"  make dev-image  构建游戏公共层开发测试镜像" \
		"  make test       运行游戏公共层离线 Busted 单元测试"

base-images:
	@$(MAKE) -C "$(BASE_DIR)" runtime-image

base-dev-image:
	@$(MAKE) -C "$(BASE_DIR)" dev-image

runtime-image: $(BASE_IMAGE_DEP)
	@cd "$(REPOSITORY)" && $(DOCKER_BUILD) --build-arg BASE_RUNTIME_IMAGE="$(BASE_RUNTIME_IMAGE)" --target runtime -t "$(RUNTIME_IMAGE)" .

images: runtime-image

dev-image: $(BASE_DEV_DEP)
	@cd "$(REPOSITORY)" && $(DOCKER_BUILD) --build-arg BASE_DEV_IMAGE="$(BASE_DEV_IMAGE)" --target dev -t "$(DEV_IMAGE)" .

test: $(DEV_IMAGE_DEP)
	@$(DEV_RUN) "$(DEV_IMAGE)" sh -eu -c ' \
		lpath="$$(../skynet_base/bin/lua ../skynet_base/etc/export_path.lua etc/config.path lua_path);./tests/?.lua;./tests/?/init.lua;../skynet_base/tests/?.lua;../skynet_base/tests/?/init.lua"; \
		cpath="$$(../skynet_base/bin/lua ../skynet_base/etc/export_path.lua etc/config.path lua_cpath)"; \
		busted --lpath="$$lpath" --cpath="$$cpath" \
			--helper=../skynet_base/src/lualib/base/preload.lua tests/unit \
	'

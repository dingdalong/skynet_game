SHELL := /bin/sh
.DEFAULT_GOAL := help

export BASE_IMAGE_MODE BASE_IMAGE_REGISTRY BASE_IMAGE_TAG BASE_IMAGE_PULL_ALWAYS OFFLINE BUILD_NETWORK BUILD_PLATFORM EXPORT_PLATFORM ENV_INCLUDE_MONITORING

REPOSITORY := $(abspath ..)
GIT_COMMON_DIR := $(shell dir="$$(git -C "$(REPOSITORY)" rev-parse --git-common-dir 2>/dev/null || true)"; if [ -n "$$dir" ]; then cd "$(REPOSITORY)" && cd "$$dir" 2>/dev/null && pwd -P; fi)
EXTRA_GIT_MOUNT := $(if $(GIT_COMMON_DIR),$(if $(filter $(REPOSITORY) $(REPOSITORY)/%,$(GIT_COMMON_DIR)),,--mount "type=bind,src=$(GIT_COMMON_DIR),dst=$(GIT_COMMON_DIR),readonly"))
ENV_IMAGE_ENV := BASE_IMAGE_MODE="$(BASE_IMAGE_MODE)" BASE_IMAGE_REGISTRY="$(BASE_IMAGE_REGISTRY)" BASE_IMAGE_TAG="$(BASE_IMAGE_TAG)" BASE_IMAGE_PULL_ALWAYS="$(BASE_IMAGE_PULL_ALWAYS)" OFFLINE="$(OFFLINE)" BUILD_PLATFORM="$(BUILD_PLATFORM)" EXPORT_PLATFORM="$(EXPORT_PLATFORM)" ENV_INCLUDE_MONITORING="$(ENV_INCLUDE_MONITORING)"
ENV_IMAGES := $(ENV_IMAGE_ENV) sh skynet_base/deploy/env-images.sh
BASE_TAG := $(shell $(ENV_IMAGES) tag)
FORMAT_IMAGE := $(shell $(ENV_IMAGES) image formatter)
DOCKER_BUILD := BUILD_NETWORK=none sh server/skynet_base/deploy/docker-build.sh
DEV_IMAGE := skynet-game-server-dev:local
APP_VERSION ?=
IMAGE_TAG ?= $(if $(APP_VERSION),$(APP_VERSION),local)
APP_VERSION_BUILD_ARG := $(if $(APP_VERSION),--build-arg APP_VERSION="$(APP_VERSION)",)
GAME_SDK_RUNTIME_IMAGE := skynet-game-sdk-runtime:$(IMAGE_TAG)
GATE_IMAGE := skynet-game-gate:$(IMAGE_TAG)
GAME_IMAGE := skynet-game-game:$(IMAGE_TAG)
ENV_ARCHIVE ?= $(REPOSITORY)/build/skynet-game-env-$(BASE_TAG).tar.gz
RELEASE_ARCHIVE ?= $(REPOSITORY)/build/skynet-game-release-$(APP_VERSION).tar.gz
DEPLOY_ARCHIVE ?= $(REPOSITORY)/build/skynet-game-deploy-$(APP_VERSION).tar.gz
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
.PHONY: help check-app-version base-images game-sdk-images build dev-image formatter-image \
	export-env import-env export-release dev-shell \
	up down monitor-check deploy-check console \
	test test-two-node test-fault test-integration check-basic check release-check \
	format format-changed check-format

help:
	@printf '%s\n' \
		'  make build [APP_VERSION=X.Y.Z]           构建底座、游戏公共层及 gate / game 运行镜像（业务层零联网）' \
		'  make check-basic                         格式检查、SDK 自检与全部离线单元测试' \
		'  make test-integration                    运行双节点 WS + Protobuf + MongoDB 功能冒烟与故障演练' \
		'  make check                               完整门禁（基础检查 + 监控与部署清单校验 + 集成冒烟，与 GitHub Actions CI 一致）' \
		'  make release-check APP_VERSION=X.Y.Z     发版总门禁（防漏快照校验 + 全量 check + 构建并核验版本镜像）' \
		'  make export-release APP_VERSION=X.Y.Z    构建并导出离线发版镜像包、无源码部署包与清单' \
		'  make export-env                          导出预制环境、测试 MongoDB/Redis 与监控镜像离线包（供无网内网开发）' \
		'  make import-env                          在无网内网导入预制环境离线包' \
		'  make up [ENV=all-in-one]                 按 server/deploy 清单构建对应镜像并启动（默认本机全套 all-in-one）' \
		'  make down [ENV=all-in-one]               按 server/deploy 清单优雅停服并移除容器' \
		'  make monitor-check                       离线校验底座与游戏监控配置、告警规则单测及看板 JSON' \
		'  make deploy-check                        校验 server/deploy/envs 下全部部署清单配置完整合法' \
		'  make console [ENV=all-in-one] [NODE=game] [OPTS="-w 2"] [CMD="top"] 连接运行中节点执行诊断命令或进入 REPL' \
		'  make dev-shell                           以离线 dev 容器打开交互式开发终端' \
		'  make format                              格式化自有 Lua 与 proto 文件'

check-app-version:
	@if [ -n "$(APP_VERSION)" ] && ! printf '%s\n' "$(APP_VERSION)" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$$'; then \
		printf 'APP_VERSION 必须是 X.Y.Z 三段式数字版本号，当前值: %s\n' "$(APP_VERSION)" >&2; \
		exit 1; \
	fi

base-images:
	@$(MAKE) -C skynet_base runtime-image

game-sdk-images: base-images
	@$(MAKE) -C game_sdk BASE_IMAGE_DEP= IMAGE_TAG="$(IMAGE_TAG)" images

build: check-app-version game-sdk-images
	@cd "$(REPOSITORY)" && $(DOCKER_BUILD) --load $(APP_VERSION_BUILD_ARG) \
		--build-arg GAME_SDK_RUNTIME_IMAGE="$(GAME_SDK_RUNTIME_IMAGE)" \
		-f server/gate/Dockerfile --target gate -t "$(GATE_IMAGE)" .
	@cd "$(REPOSITORY)" && $(DOCKER_BUILD) --load $(APP_VERSION_BUILD_ARG) \
		--build-arg GAME_SDK_RUNTIME_IMAGE="$(GAME_SDK_RUNTIME_IMAGE)" \
		-f server/game/Dockerfile --target game -t "$(GAME_IMAGE)" .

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

export-release:
	@if ! printf '%s\n' "$(APP_VERSION)" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$$'; then \
		printf '用法: make -C server export-release APP_VERSION=<X.Y.Z>\n' >&2; \
		exit 1; \
	fi
	@if ! git -C "$(REPOSITORY)" diff --quiet HEAD -- server/deploy data; then \
		printf '工作区 server/deploy 或 data 存在未提交改动，请先提交再执行 export-release（避免镜像与部署包版本不一致）\n' >&2; \
		exit 1; \
	fi
	@$(MAKE) build APP_VERSION="$(APP_VERSION)"
	@mkdir -p "$$(dirname "$(RELEASE_ARCHIVE)")" "$$(dirname "$(DEPLOY_ARCHIVE)")"
	@set -eu; \
		tmp_tar="$(RELEASE_ARCHIVE).tar.tmp.$$$$"; \
		tmp_gz="$(RELEASE_ARCHIVE).gz.tmp.$$$$"; \
		trap 'rm -f "$$tmp_tar" "$$tmp_gz"' EXIT INT TERM; \
		docker save -o "$$tmp_tar" "$(GATE_IMAGE)" "$(GAME_IMAGE)"; \
		gzip -c "$$tmp_tar" > "$$tmp_gz"; \
		rm -f "$$tmp_tar"; \
		mv -f "$$tmp_gz" "$(RELEASE_ARCHIVE)"
	@set -eu; \
		tmp_dir="$(DEPLOY_ARCHIVE).dir.tmp.$$$$"; \
		tmp_main_tar="$(DEPLOY_ARCHIVE).main.tar.tmp.$$$$"; \
		tmp_base_tar="$(DEPLOY_ARCHIVE).base.tar.tmp.$$$$"; \
		tmp_tgz="$(DEPLOY_ARCHIVE).tgz.tmp.$$$$"; \
		trap 'rm -rf "$$tmp_dir" "$$tmp_main_tar" "$$tmp_base_tar" "$$tmp_tgz"' EXIT INT TERM; \
		mkdir -p "$$tmp_dir"; \
		git -C "$(REPOSITORY)" archive -o "$$tmp_main_tar" HEAD -- server/deploy data ':!server/deploy/secrets'; \
		git -C "$(REPOSITORY)/server/skynet_base" archive -o "$$tmp_base_tar" --prefix=server/skynet_base/ HEAD -- deploy/monitoring; \
		tar -xf "$$tmp_main_tar" -C "$$tmp_dir"; \
		tar -xf "$$tmp_base_tar" -C "$$tmp_dir"; \
		COPYFILE_DISABLE=1 tar -czf "$$tmp_tgz" -C "$$tmp_dir" data server; \
		rm -rf "$$tmp_dir" "$$tmp_main_tar" "$$tmp_base_tar"; \
		mv -f "$$tmp_tgz" "$(DEPLOY_ARCHIVE)"
	@set -eu; \
		manifest="$(RELEASE_ARCHIVE).manifest.txt"; \
		tmp_manifest="$$manifest.tmp.$$$$"; \
		trap 'rm -f "$$tmp_manifest"' EXIT INT TERM; \
		{ \
			printf 'created_at=%s\n' "$$(date -u '+%Y-%m-%dT%H:%M:%SZ')"; \
			printf 'app_version=%s\n' "$(APP_VERSION)"; \
			printf 'deploy_archive=%s\n' "$$(basename "$(DEPLOY_ARCHIVE)")"; \
			for img in "$(GATE_IMAGE)" "$(GAME_IMAGE)"; do \
				ver="$$(docker run --rm $(if $(BUILD_PLATFORM),--platform "$(BUILD_PLATFORM)",) --network none --entrypoint cat "$$img" VERSION)"; \
				plat="$$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$$img")"; \
				id="$$(docker image inspect --format '{{.Id}}' "$$img")"; \
				printf 'image=%s version=%s platform=%s id=%s\n' "$$img" "$$ver" "$$plat" "$$id"; \
			done; \
		} > "$$tmp_manifest"; \
		mv -f "$$tmp_manifest" "$$manifest"; \
		printf '已导出离线发版镜像包: %s\n部署包: %s\n清单文件: %s\n' "$(RELEASE_ARCHIVE)" "$(DEPLOY_ARCHIVE)" "$$manifest"

ENV := all-in-one
NODE ?= game
OPTS ?=
CMD ?=

up:
	@set -eu; \
		env_dump="$$(sh deploy/run.sh "$(ENV)" config --environment)"; \
		tag="$$(printf '%s\n' "$$env_dump" | sed -n 's/^IMAGE_TAG=//p' | tail -n 1)"; \
		if [ -n "$$tag" ]; then \
			$(MAKE) build IMAGE_TAG="$$tag"; \
		fi; \
		pull_flag=""; \
		case "$(OFFLINE)" in 1|true|TRUE|yes|YES) pull_flag="--pull never" ;; esac; \
		sh deploy/run.sh "$(ENV)" up $$pull_flag
	@if [ "$(ENV)" = "all-in-one" ]; then \
		printf '%s\n' \
			'本地全套服务与监控栈已启动（all-in-one）：' \
			'  Grafana（统一看板/告警/日志入口）: http://127.0.0.1:3000  (admin / skynet-dev)' \
			'  Prometheus（排障/规则引擎）:       http://127.0.0.1:9090/alerts' \
			'  Alertmanager（静默辅助）:          http://127.0.0.1:9093' \
			'  Loki（无网页界面，查日志走 Grafana）: http://127.0.0.1:3100/ready' \
			'  Gate WS:                           ws://127.0.0.1:19100/ws' \
			'  控制台示例:                        make -C server console NODE=game CMD="top"'; \
	fi

down:
	@sh deploy/run.sh "$(ENV)" down

monitor-check:
	@sh skynet_base/deploy/monitoring/check.sh deploy/monitoring

deploy-check:
	@set -eu; \
		checker="$(REPOSITORY)/.agents/skills/game-sdk/scripts/check_game_sdk.py"; \
		for f in deploy/envs/*.env; do \
			base="$$(basename "$$f" .env)"; \
			case "$$base" in *.local) continue ;; esac; \
			case "$$base" in \
				all-in-one|dev-shared) \
					sh deploy/run.sh "$$base-99999" check >/dev/null; \
					sh deploy/run.sh "$$base-99999" config --format json | python3 "$$checker" --check-compose-json "$$base" ;; \
				dev) \
					AREA_ID=101 SERVER_ID=101 sh deploy/run.sh "$$base-99999" check >/dev/null; \
					AREA_ID=101 SERVER_ID=101 sh deploy/run.sh "$$base-99999" config --format json | python3 "$$checker" --check-compose-json "$$base" ;; \
				prod) \
					AREA_ID=8 SERVER_ID=1 IMAGE_TAG=1.0.0 MONGO_HOST=10.0.0.2 MONGO_USERNAME=game \
						REDIS_HOST=10.0.0.3 REDIS_CLUSTER_NODES= GATE_WS_BIND_HOST=10.0.0.4 GM_BIND_HOST=10.0.0.4 \
						sh deploy/run.sh "$$base-99999-1" config --format json | python3 "$$checker" --check-compose-json "$$base(redis-standalone)"; \
					AREA_ID=8 SERVER_ID=1 IMAGE_TAG=1.0.0 MONGO_HOST=10.0.0.2 MONGO_USERNAME=game \
						REDIS_HOST= REDIS_CLUSTER_NODES=10.0.0.3:6379 GATE_WS_BIND_HOST=10.0.0.4 GM_BIND_HOST=10.0.0.4 \
						sh deploy/run.sh "$$base-99999-1" config --format json | python3 "$$checker" --check-compose-json "$$base(redis-cluster)" ;; \
				*) \
					AREA_ID=8 SERVER_ID=1 IMAGE_TAG=1.0.0 MONGO_HOST=10.0.0.2 MONGO_USERNAME=game \
						REDIS_HOST=10.0.0.3 REDIS_CLUSTER_NODES= GATE_WS_BIND_HOST=10.0.0.4 GM_BIND_HOST=10.0.0.4 \
						CENTER_BIND_HOST=10.0.0.5 GRAFANA_ADMIN_PASSWORD=check-pw \
						PROMETHEUS_REMOTE_WRITE_URL=http://10.0.0.5:9090/api/v1/write \
						LOKI_PUSH_URL=http://10.0.0.5:3100/loki/api/v1/push \
						ALLOY_HOST_INSTANCE=check-host \
						sh deploy/run.sh "$$base-99999" config --format json | python3 "$$checker" --check-compose-json "$$base" ;; \
			esac; \
		done; \
		printf '%s\n' '部署清单 deploy-check 校验通过'

console:
	@ENV='$(subst ','\'',$(ENV))' NODE='$(subst ','\'',$(NODE))' OPTS='$(subst ','\'',$(OPTS))' CMD='$(subst ','\'',$(CMD))' \
		sh -eu -c ' \
		if [ -n "$$CMD" ] && [ -z "$$OPTS" ]; then \
			exec sh deploy/run.sh "$$ENV" console "$$NODE" "$$CMD"; \
		elif [ -n "$$CMD" ]; then \
			exec sh deploy/run.sh "$$ENV" console "$$NODE" $$OPTS -- "$$CMD"; \
		else \
			exec sh deploy/run.sh "$$ENV" console "$$NODE" $$OPTS; \
		fi'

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

check: check-basic monitor-check deploy-check
	@$(MAKE) DEV_IMAGE_DEP= test-two-node
	@$(MAKE) DEV_IMAGE_DEP= test-fault

release-check:
	@if ! printf '%s\n' "$(APP_VERSION)" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$$'; then \
		printf '用法: make -C server release-check APP_VERSION=<X.Y.Z>\n' >&2; \
		exit 1; \
	fi
	@$(MAKE) -C game schema-release-check APP_VERSION="$(APP_VERSION)"
	@$(MAKE) check
	@$(MAKE) build APP_VERSION="$(APP_VERSION)"
	@set -eu; \
		for img in "$(GATE_IMAGE)" "$(GAME_IMAGE)"; do \
			ver="$$(docker run --rm $(if $(BUILD_PLATFORM),--platform "$(BUILD_PLATFORM)",) --network none --entrypoint cat "$$img" VERSION)"; \
			case "$$ver" in \
				"$(APP_VERSION)+"[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) \
					printf '版本校验通过: %s -> %s\n' "$$img" "$$ver" ;; \
				*) \
					printf '版本校验失败: %s 镜像内 VERSION=%s，期望 %s+<12位摘要>\n' "$$img" "$$ver" "$(APP_VERSION)" >&2; \
					exit 1 ;; \
			esac; \
		done

format: formatter-image
	@$(FORMAT_RUN) lua tools/format_sources.lua --root "$(REPOSITORY)" --scope "$(SCOPE)"

format-changed: formatter-image
	@$(FORMAT_RUN) lua tools/format_sources.lua --root "$(REPOSITORY)" --scope changed

check-format: FORMAT_READONLY := ,readonly
check-format: formatter-image
	@$(FORMAT_RUN) bash tools/check_format.sh --root "$(REPOSITORY)" --git-root "$(REPOSITORY)" \
		--exclude-dir "$(REPOSITORY)/server/skynet_base"

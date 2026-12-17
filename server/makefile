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
GATE_IMAGE := skynet-game-gate:$(IMAGE_TAG)
GAME_IMAGE := skynet-game-game:$(IMAGE_TAG)
ENV_ARCHIVE ?= $(REPOSITORY)/build/skynet-game-env-$(BASE_TAG).tar.gz
RELEASE_ARCHIVE ?= $(REPOSITORY)/build/skynet-game-release-$(APP_VERSION).tar.gz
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
	export-env import-env export-release dev-shell \
	monitor-up monitor-down monitor-check console \
	test test-two-node test-fault test-integration check-basic check release-check \
	format format-changed check-format

help:
	@printf '%s\n' \
		'  make build [APP_VERSION=X.Y.Z]           构建底座、游戏公共层及 gate / game 运行镜像（业务层零联网）' \
		'  make check-basic                         格式检查、SDK 自检与全部离线单元测试' \
		'  make test-integration                    运行双节点 WS + Protobuf + MongoDB 功能冒烟与故障演练' \
		'  make check                               完整门禁（基础检查 + 监控配置/规则单测 + 集成冒烟，与 GitHub Actions CI 一致）' \
		'  make release-check APP_VERSION=X.Y.Z     发版总门禁（防漏快照校验 + 全量 check + 构建并核验版本镜像）' \
		'  make export-release APP_VERSION=X.Y.Z    构建并导出离线发版镜像归档（gate + game + 清单）' \
		'  make export-env                          导出预制环境、测试 MongoDB/Redis 与监控镜像离线包（供无网内网开发）' \
		'  make import-env                          在无网内网导入预制环境离线包' \
		'  make monitor-up                          构建镜像并拉起本地监控栈与 gate/game/mongo/redis' \
		'  make monitor-down                        停止并移除本地监控栈与游戏节点容器' \
		'  make monitor-check                       离线校验底座与游戏监控配置、告警规则单测及看板 JSON' \
		'  make console [NODE=game] [OPTS="-w 2"] [CMD="top"] 通过 skynet-console 连接本地节点执行诊断命令或进入 REPL' \
		'  make dev-shell                           以离线 dev 容器打开交互式开发终端' \
		'  make format                              格式化自有 Lua 与 proto 文件'

base-images:
	@$(MAKE) -C skynet_base runtime-image

game-sdk-images: base-images
	@$(MAKE) -C game_sdk BASE_IMAGE_DEP= images

build: game-sdk-images
	@if [ -n "$(APP_VERSION)" ] && ! printf '%s\n' "$(APP_VERSION)" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$$'; then \
		printf 'APP_VERSION 必须是 X.Y.Z 三段式数字版本号，当前值: %s\n' "$(APP_VERSION)" >&2; \
		exit 1; \
	fi
	@cd "$(REPOSITORY)" && $(DOCKER_BUILD) --load $(APP_VERSION_BUILD_ARG) -f server/gate/Dockerfile --target gate -t "$(GATE_IMAGE)" .
	@cd "$(REPOSITORY)" && $(DOCKER_BUILD) --load $(APP_VERSION_BUILD_ARG) -f server/game/Dockerfile --target game -t "$(GAME_IMAGE)" .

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
	@$(MAKE) build APP_VERSION="$(APP_VERSION)"
	@mkdir -p "$$(dirname "$(RELEASE_ARCHIVE)")"
	@set -eu; \
		tmp_tar="$(RELEASE_ARCHIVE).tar.tmp.$$$$"; \
		tmp_gz="$(RELEASE_ARCHIVE).gz.tmp.$$$$"; \
		trap 'rm -f "$$tmp_tar" "$$tmp_gz"' EXIT INT TERM; \
		docker save -o "$$tmp_tar" "$(GATE_IMAGE)" "$(GAME_IMAGE)"; \
		gzip -c "$$tmp_tar" > "$$tmp_gz"; \
		rm -f "$$tmp_tar"; \
		mv -f "$$tmp_gz" "$(RELEASE_ARCHIVE)"
	@set -eu; \
		manifest="$(RELEASE_ARCHIVE).manifest.txt"; \
		tmp_manifest="$$manifest.tmp.$$$$"; \
		trap 'rm -f "$$tmp_manifest"' EXIT INT TERM; \
		{ \
			printf 'created_at=%s\n' "$$(date -u '+%Y-%m-%dT%H:%M:%SZ')"; \
			printf 'app_version=%s\n' "$(APP_VERSION)"; \
			for img in "$(GATE_IMAGE)" "$(GAME_IMAGE)"; do \
				ver="$$(docker run --rm --network none --entrypoint cat "$$img" VERSION)"; \
				plat="$$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$$img")"; \
				id="$$(docker image inspect --format '{{.Id}}' "$$img")"; \
				printf 'image=%s version=%s platform=%s id=%s\n' "$$img" "$$ver" "$$plat" "$$id"; \
			done; \
		} > "$$tmp_manifest"; \
		mv -f "$$tmp_manifest" "$$manifest"; \
		printf '已导出离线发版镜像包: %s\n清单文件: %s\n' "$(RELEASE_ARCHIVE)" "$$manifest"

MONITOR_SECRETS_DIR := $(REPOSITORY)/build/monitoring
NODE ?= game
OPTS ?=
CMD ?=

monitor-up: build
	@mkdir -p "$(MONITOR_SECRETS_DIR)"
	@set -eu; \
		for f in mongo.password auth.secret admin.secret grafana.password; do \
			target="$(MONITOR_SECRETS_DIR)/$$f"; \
			if [ ! -s "$$target" ]; then \
				od -An -N 24 -tx1 /dev/urandom | tr -d ' \n' > "$$target"; \
				printf '\n' >> "$$target"; \
				if [ "$$f" = "mongo.password" ]; then \
					chmod 644 "$$target"; \
				else \
					chmod 600 "$$target"; \
				fi; \
			fi; \
		done
	@pull_flag=""; \
		case "${OFFLINE:-0}" in 1|true|TRUE|yes|YES) pull_flag="--pull never" ;; esac; \
		grafana_pw="$${GRAFANA_ADMIN_PASSWORD:-$$(tr -d '\r\n' < "$(MONITOR_SECRETS_DIR)/grafana.password")}"; \
		GRAFANA_ADMIN_PASSWORD="$$grafana_pw" GATE_IMAGE="$(GATE_IMAGE)" GAME_IMAGE="$(GAME_IMAGE)" \
			docker compose -f monitoring/compose.yaml up -d $$pull_flag
	@printf '%s\n' \
		'监控栈与游戏节点已启动：' \
		'  Grafana（统一看板/告警/日志入口）: http://127.0.0.1:3000  (admin / 见 build/monitoring/grafana.password；旧卷口令不匹配时可删卷 docker volume rm monitoring_grafana_data 重建)' \
		'  Prometheus（排障/规则引擎）:       http://127.0.0.1:9090/alerts' \
		'  Alertmanager（静默辅助）:          http://127.0.0.1:9093' \
		'  Loki（无网页界面，查日志走 Grafana）: http://127.0.0.1:3100/ready' \
		'  Gate WS:                           ws://127.0.0.1:19100/ws' \
		'  控制台示例:                        make -C server console NODE=game CMD="top"'

monitor-down:
	@GRAFANA_ADMIN_PASSWORD="$${GRAFANA_ADMIN_PASSWORD:-unused}" \
		docker compose -f monitoring/compose.yaml down

monitor-check:
	@sh skynet_base/deploy/monitoring/check.sh monitoring

console:
	@NODE='$(subst ','\'',$(NODE))' OPTS='$(subst ','\'',$(OPTS))' CMD='$(subst ','\'',$(CMD))' \
		GRAFANA_ADMIN_PASSWORD="$${GRAFANA_ADMIN_PASSWORD:-unused}" sh -eu -c ' \
		if [ -n "$$CMD" ] && [ -z "$$OPTS" ]; then \
			exec docker compose -f monitoring/compose.yaml exec -T "$$NODE" \
				../skynet_base/3rd/skynet-console/bin/skynet-console "$$CMD"; \
		elif [ -n "$$CMD" ]; then \
			tty_flags="-T"; if [ -t 0 ] && [ -t 1 ]; then tty_flags="-it"; fi; \
			exec docker compose -f monitoring/compose.yaml exec $$tty_flags "$$NODE" \
				../skynet_base/3rd/skynet-console/bin/skynet-console $$OPTS -- "$$CMD"; \
		else \
			tty_flags="-i"; if [ -t 0 ] && [ -t 1 ]; then tty_flags="-it"; fi; \
			exec docker compose -f monitoring/compose.yaml exec $$tty_flags "$$NODE" \
				../skynet_base/3rd/skynet-console/bin/skynet-console $$OPTS; \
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

check: check-basic monitor-check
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
			ver="$$(docker run --rm --network none --entrypoint cat "$$img" VERSION)"; \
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

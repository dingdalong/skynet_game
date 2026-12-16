include ../game_sdk/project.mk

RELEASES_DIR := $(CURDIR)/tests/schema_releases
SCHEMA_DEV_IMAGE_DEP ?= dev-image

.PHONY: schema-release schema-release-check
schema-release: $(SCHEMA_DEV_IMAGE_DEP)
	@if ! printf '%s\n' "$(VERSION)" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$$'; then \
		printf '用法: make -C server/game schema-release VERSION=<X.Y.Z>（不要带 v 前缀）\n' >&2; \
		exit 1; \
	fi
	@mkdir -p "$(RELEASES_DIR)"
	@$(DEV_RUN) --network none --user "$$(id -u):$$(id -g)" -e HOME=/tmp \
		--mount "type=bind,src=$(RELEASES_DIR),dst=/out" \
		"$(DEV_IMAGE)" sh -eu -c ' \
			lpath="$$(../skynet_base/bin/lua ../skynet_base/etc/export_path.lua etc/config lua_path)"; \
			cpath="$$(../skynet_base/bin/lua ../skynet_base/etc/export_path.lua etc/config lua_cpath)"; \
			LUA_PATH="$$lpath" LUA_CPATH="$$cpath" \
				../skynet_base/bin/lua tools/export_schema_release.lua "$$1" schema /out \
		' -- "$(VERSION)"

schema-release-check: $(SCHEMA_DEV_IMAGE_DEP)
	@$(DEV_RUN) --network none --user "$$(id -u):$$(id -g)" -e HOME=/tmp \
		"$(DEV_IMAGE)" sh -eu -c ' \
			lpath="$$(../skynet_base/bin/lua ../skynet_base/etc/export_path.lua etc/config lua_path)"; \
			cpath="$$(../skynet_base/bin/lua ../skynet_base/etc/export_path.lua etc/config lua_cpath)"; \
			LUA_PATH="$$lpath" LUA_CPATH="$$cpath" \
				../skynet_base/bin/lua tools/export_schema_release.lua --check schema tests/schema_releases "$$1" \
		' -- "$(APP_VERSION)"

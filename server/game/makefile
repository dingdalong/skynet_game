include ../game_sdk/project.mk

RELEASES_DIR := $(CURDIR)/tests/schema_releases

.PHONY: schema-release
schema-release: dev-image
	@if [ -z "$(VERSION)" ]; then \
		printf '用法: make -C server/game schema-release VERSION=<版本号>\n' >&2; \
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

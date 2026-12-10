GAME_SDK_DIR := $(abspath ../game_sdk)
DEV_IMAGE_DEPS ?= game-sdk-dev-image
DEV_BUILD_ARGS ?=
EXTRA_TEST_PATHS := ../game_sdk/tests/?.lua;../game_sdk/tests/?/init.lua;

include ../skynet_base/project.mk

.PHONY: game-sdk-images game-sdk-dev-image

game-sdk-images:
	@$(MAKE) -C "$(GAME_SDK_DIR)" images

game-sdk-dev-image:
	@$(MAKE) -C "$(GAME_SDK_DIR)" dev-image

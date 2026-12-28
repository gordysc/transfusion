SECTIONS := app docker check test
SERVICES := sftp rustfs

# $(call section,<ansi color code>,<title>): print a colored section header with dividers
define section
	@printf '\n\033[1;$(1)m%s\033[0m\n' '────────────────────────────────────────────────────'
	@printf '\033[1;$(1)m $(2)\033[0m\n'
	@printf '\033[1;$(1)m%s\033[0m\n' '────────────────────────────────────────────────────'
endef

# $(call print_targets,<prefix>): print matching ## descriptions with target names in cyan
define print_targets
	@sed -n 's/^## //p' $(MAKEFILE_LIST) | grep '^$(1)' | grep -Ev '$(if $(WGPU),^(app/workspace|app/bundle|app/dmg|app/install|test/dmg|test/workspace|test/workspace-build):,^$$)' | awk -F': ' '{ printf "  \033[36m%-18s\033[0m %s\n", $$1, $$2 }'
endef

# ==================================================================================== #
# HELPERS
# ==================================================================================== #

## help: show this help message
.PHONY: help
help:
	$(call section,33,📖 HELP)
	$(call print_targets,help)
	$(call section,36,🩸 APPLICATION)
	$(call print_targets,app/)
	$(call section,34,🐳 DOCKER)
	$(call print_targets,docker/)
	$(call section,34,📦 SERVICES)
	@printf ' \033[2m%s\033[0m\n' '$(SERVICES)'
	$(call print_targets,<service>/)
	$(call section,35,🔎 CHECKS)
	$(call print_targets,check/)
	$(call section,32,🧪 TESTS)
	$(call print_targets,test/)

.PHONY: $(SECTIONS:%=%/help)
$(SECTIONS:%=%/help): %/help:
	@echo 'Usage:'
	$(call print_targets,$*/)

.PHONY: $(SERVICES:%=%/help)
$(SERVICES:%=%/help):
	@echo 'Usage:'
	$(call print_targets,<service>/)

.DEFAULT_GOAL := help

# ==================================================================================== #
# APPLICATION
# ==================================================================================== #

## app/help: show the help for the application section

## app/deps: fetch locked Blood packages and verify their provenance
.PHONY: app/deps
app/deps:
	blood pkg fetch

ifeq ($(shell uname -s),Linux)
WGPU := .dev/wgpu-29.0.1.1
$(WGPU):
	sh linux/fetch-wgpu.sh $@

BLOOD := sh linux/blood.sh
APP_DEPS := $(WGPU)
OPEN_TARGET := app/release
# A remote coding shell may lack the active Omarchy session's display variables.
ifeq ($(WAYLAND_DISPLAY)$(DISPLAY),)
OPEN := systemd-run --user --collect --quiet --same-dir "$(CURDIR)/transfusion"
else
OPEN := ./transfusion
endif
OPEN_SERVER := $(OPEN)
else
BLOOD := blood
APP_DEPS := app/workspace
OPEN_TARGET := app/bundle
OPEN := open ./Transfusion.app
OPEN_SERVER := open -n ./Transfusion.app --args
WORKSPACE_TEST := test/workspace
WORKSPACE_TEST_BUILD := test/workspace-build

## app/workspace: build the native multi-connection window
.PHONY: app/workspace
app/workspace:
	sh macos/workspace/build.sh
endif

## app/build: build ./transfusion
.PHONY: app/build
app/build: app/deps $(APP_DEPS)
	$(BLOOD) build

## app/release: build an optimized ./transfusion
.PHONY: app/release
app/release: app/deps $(APP_DEPS)
	$(BLOOD) build --release

ifndef WGPU
## app/bundle: build a double-clickable Transfusion.app for macOS
.PHONY: app/bundle
app/bundle: app/release
	sh macos/bundle.sh

INSTALL_DIR ?= /Applications

## app/dmg: build and verify a universal macOS disk image in dist/
.PHONY: app/dmg
app/dmg: app/deps
	sh macos/dmg.sh

## app/install: build and install Transfusion.app on macOS (INSTALL_DIR defaults to /Applications)
.PHONY: app/install
app/install: app/bundle
	mkdir -p "$(INSTALL_DIR)"
	test ! -L "$(INSTALL_DIR)/Transfusion.app"
	rsync -a --checksum --delete ./Transfusion.app/ "$(INSTALL_DIR)/Transfusion.app/"
endif

## app/open: build and open Transfusion
.PHONY: app/open
app/open: $(OPEN_TARGET)
	$(OPEN)

## app/run: launch the GUI or pass CLI arguments (ARGS='ls sftp://my-server')
.PHONY: app/run
app/run: app/build
	./transfusion $(ARGS)

## app/clean: remove the compiled client
.PHONY: app/clean
app/clean:
	rm -f ./transfusion ./transfusion-ui ./transfusion-ui-test
	rm -rf ./Transfusion.app ./Workspace.app

# ==================================================================================== #
# DOCKER
# ==================================================================================== #

## docker/help: show the help for the docker section

## docker/up: start the local SFTP and S3 servers
.PHONY: docker/up
docker/up: $(SERVICES:%=%/up)

## docker/kill: force-stop both servers immediately (SIGKILL, containers stay)
.PHONY: docker/kill
docker/kill:
	docker compose kill

## docker/down: stop both servers and preserve data and host keys
.PHONY: docker/down
docker/down:
	docker compose down

## docker/reset: destroy the volumes and start fresh
.PHONY: docker/reset
docker/reset:
	docker compose down -v
	$(MAKE) docker/up

## docker/nuke: remove the containers, volumes, local images, and orphans (no restart)
.PHONY: docker/nuke
docker/nuke:
	docker compose down -v --rmi local --remove-orphans

## docker/logs: follow the logs of both servers
.PHONY: docker/logs
docker/logs:
	docker compose logs -f

## docker/status: show the status of both servers
.PHONY: docker/status
docker/status:
	docker compose ps

## docker/ps: alias for docker/status
.PHONY: docker/ps
docker/ps: docker/status

# ==================================================================================== #
# SERVICES
# ==================================================================================== #

## <service>/help: show the help for the services section
## <service>/up: start one server and prepare its keys or bucket
## <service>/open: start one server and open a connected Transfusion window
## <service>/kill: force-stop one server immediately (SIGKILL, container stays)
## <service>/down: stop one server and preserve its data
## <service>/reset: destroy one server's volume and start fresh
## <service>/nuke: remove one server's container and volume (no restart)
## <service>/logs: follow the logs of one server
## <service>/status: show the status of one server

.PHONY: sftp/up
sftp/up:
	docker compose up -d --build --wait sftp
	@sh docker/setup-sftp.sh

.PHONY: rustfs/up
rustfs/up:
	docker compose up -d --wait rustfs
	@sh docker/setup-rustfs.sh

.PHONY: sftp/open
sftp/open: sftp/up $(OPEN_TARGET)
	$(OPEN_SERVER) --docker

.PHONY: rustfs/open
rustfs/open: rustfs/up $(OPEN_TARGET)
	$(OPEN_SERVER) --rustfs

.PHONY: $(SERVICES:%=%/kill)
$(SERVICES:%=%/kill): %/kill:
	docker compose kill $*

.PHONY: $(SERVICES:%=%/down)
$(SERVICES:%=%/down): %/down:
	docker compose down $*

.PHONY: $(SERVICES:%=%/reset)
$(SERVICES:%=%/reset): %/reset:
	docker compose down -v $*
	$(MAKE) $*/up

.PHONY: $(SERVICES:%=%/nuke)
$(SERVICES:%=%/nuke): %/nuke:
	docker compose down -v $*

.PHONY: $(SERVICES:%=%/logs)
$(SERVICES:%=%/logs): %/logs:
	docker compose logs -f $*

.PHONY: $(SERVICES:%=%/status)
$(SERVICES:%=%/status): %/status:
	docker compose ps $*

# ==================================================================================== #
# CHECKS
# ==================================================================================== #

## check/help: show the help for the checks section

## check/types: check types and ownership
.PHONY: check/types
check/types: app/deps
	blood check

## check/lint: run the Blood linter
.PHONY: check/lint
check/lint: app/deps
	blood lint

## check/all: run type checks, lint, unit, workspace and SFTP integration tests
.PHONY: check/all
check/all: check/types check/lint test/all

# ==================================================================================== #
# TESTS
# ==================================================================================== #

## test/help: show the help for the tests section

## test/unit: run Blood unit tests
.PHONY: test/unit
test/unit: app/deps $(WGPU)
	$(BLOOD) test

## test/integration: build and test against a temporary local SFTP server (requires uv)
.PHONY: test/integration
test/integration: app/build
	uv run --script tests/sftp.py

ifdef WORKSPACE_TEST
## test/dmg: mount the existing disk image and test packaged SFTP and WebDAV (requires uv)
.PHONY: test/dmg
test/dmg: app/deps
	sh tests/dmg.sh

## test/workspace-click: check macOS file selection in a temporary window
.PHONY: test/workspace-click
test/workspace-click:
	@set -eu; dir=$$(mktemp -d); trap 'rm -rf "$$dir"' EXIT; \
	swiftc -swift-version 5 -parse-as-library $(filter-out macos/workspace/App.swift,$(wildcard macos/workspace/*.swift)) tests/workspace-click.swift -o "$$dir/click"; \
	"$$dir/click" "$$dir/queue"

## test/workspace: exercise local sync, conflict handling and transfer recovery without Docker
.PHONY: test/workspace
test/workspace: test/workspace-build
	./transfusion-ui-test

## test/workspace-build: build the workspace checks as ./transfusion-ui-test
.PHONY: test/workspace-build
test/workspace-build:
	sh macos/workspace/build.sh test
endif

## test/all: run unit, workspace and integration tests
.PHONY: test/all
test/all: test/unit $(WORKSPACE_TEST) test/integration

## test/docker: test every storage provider and the workspace against Docker servers
.PHONY: test/docker
test/docker: docker/up $(OPEN_TARGET) $(WORKSPACE_TEST_BUILD)
	sh docker/test-sftp.sh
	sh docker/test-rustfs.sh
	sh docker/test-management.sh
ifdef WORKSPACE_TEST
	TF_TEST_SERVERS=1 ./transfusion-ui-test
endif
	sh docker/classic/test.sh
	sh docker/test-objects.sh

## test/drives: exercise cloud drive accounts and transfers locally with rclone
.PHONY: test/drives
test/drives: app/build
	/usr/bin/python3 tests/drives.py

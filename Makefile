SECTIONS := app docker check test

# $(call section,<ansi color code>,<title>): print a colored section header with dividers
define section
	@printf '\n\033[1;$(1)m%s\033[0m\n' '────────────────────────────────────────────────────'
	@printf '\033[1;$(1)m $(2)\033[0m\n'
	@printf '\033[1;$(1)m%s\033[0m\n' '────────────────────────────────────────────────────'
endef

# $(call print_targets,<prefix>): print matching ## descriptions with target names in cyan
define print_targets
	@sed -n 's/^## //p' $(MAKEFILE_LIST) | grep '^$(1)' | awk -F': ' '{ printf "  \033[36m%-18s\033[0m %s\n", $$1, $$2 }'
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
	$(call section,35,🔎 CHECKS)
	$(call print_targets,check/)
	$(call section,32,🧪 TESTS)
	$(call print_targets,test/)

.PHONY: $(SECTIONS:%=%/help)
$(SECTIONS:%=%/help): %/help:
	@echo 'Usage:'
	$(call print_targets,$*/)

.DEFAULT_GOAL := help

# ==================================================================================== #
# APPLICATION
# ==================================================================================== #

## app/help: show the help for the application section

## app/deps: fetch locked Blood packages and verify their provenance
.PHONY: app/deps
app/deps:
	blood pkg fetch

## app/workspace: build the native multi-connection window
.PHONY: app/workspace
app/workspace:
	sh macos/workspace/build.sh

## app/build: build ./transfusion
.PHONY: app/build
app/build: app/deps app/workspace
	blood build

## app/release: build an optimized ./transfusion
.PHONY: app/release
app/release: app/deps app/workspace
	blood build --release

## app/bundle: build a double-clickable Transfusion.app for macOS
.PHONY: app/bundle
app/bundle: app/release
	sh macos/bundle.sh

## app/open: build and open Transfusion.app in Finder
.PHONY: app/open
app/open: app/bundle
	open ./Transfusion.app

## app/run: launch the GUI or pass CLI arguments (ARGS='ls sftp://my-server')
.PHONY: app/run
app/run: app/build
	./transfusion $(ARGS)

## app/clean: remove the compiled client
.PHONY: app/clean
app/clean:
	rm -f ./transfusion
	rm -rf ./Transfusion.app ./Workspace.app

# ==================================================================================== #
# DOCKER
# ==================================================================================== #

## docker/help: show help for the local SFTP and RustFS servers

## docker/up: start the local SFTP server and prepare development SSH keys
.PHONY: docker/up
docker/up:
	docker compose up -d --build --wait sftp
	@sh docker/setup-sftp.sh

## docker/open: start Docker and open a connected Transfusion window
.PHONY: docker/open
docker/open: docker/up app/bundle
	open -n ./Transfusion.app --args --docker

## docker/test: verify the GUI connection to Docker with SSH keys and password
.PHONY: docker/test
docker/test: docker/up app/bundle
	sh docker/test-sftp.sh

## docker/rustfs-up: start RustFS and prepare the local S3 bucket
.PHONY: docker/rustfs-up
docker/rustfs-up:
	docker compose up -d --wait rustfs
	@sh docker/setup-rustfs.sh

## docker/rustfs-open: open the app connected to the local S3 bucket
.PHONY: docker/rustfs-open
docker/rustfs-open: docker/rustfs-up app/bundle
	open -n ./Transfusion.app --args --rustfs

## docker/rustfs-test: exercise the S3 adapter against RustFS
.PHONY: docker/rustfs-test
docker/rustfs-test: docker/rustfs-up app/build
	sh docker/test-rustfs.sh

## docker/manage-test: test file actions against both local servers
.PHONY: docker/manage-test
docker/manage-test: docker/up docker/rustfs-up app/build
	sh docker/test-management.sh

## docker/workspace-test: check sync, transfers, editing and recovery on both servers
.PHONY: docker/workspace-test
docker/workspace-test: docker/up docker/rustfs-up app/build
	TF_TEST_SERVERS=1 Workspace.app/Contents/MacOS/workspace --test-workspace

## docker/down: stop both servers and preserve data and host keys
.PHONY: docker/down
docker/down:
	docker compose down

## docker/status: show the server status and published port
.PHONY: docker/status
docker/status:
	docker compose ps

## docker/logs: follow the SFTP server logs
.PHONY: docker/logs
docker/logs:
	docker compose logs -f sftp

## docker/ls: list the running server's files with Transfusion
.PHONY: docker/ls
docker/ls: app/build
	./transfusion -i .dev/sftp/id_ed25519 --known-hosts .dev/sftp/known_hosts ls "sftp://dev@$$(docker compose port sftp 22)"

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
test/unit: app/deps
	blood test

## test/integration: build and test against a temporary local SFTP server (requires uv)
.PHONY: test/integration
test/integration: app/build
	uv run --script tests/sftp.py

## test/workspace: exercise local sync, conflict handling and transfer recovery without Docker
.PHONY: test/workspace
test/workspace: app/workspace
	Workspace.app/Contents/MacOS/workspace --test-workspace

## test/all: run unit, workspace and integration tests
.PHONY: test/all
test/all: test/unit test/workspace test/integration

## docker/classic-test: test FTP, both FTPS modes and WebDAV over HTTP and HTTPS
.PHONY: docker/classic-test
docker/classic-test: app/deps
	blood build
	sh docker/classic/test.sh

## docker/objects-test: exercise all object providers with RustFS, Azurite and a Swift fixture
.PHONY: docker/objects-test
docker/objects-test: docker/rustfs-up app/build
	sh docker/test-objects.sh

## test/drives: exercise cloud drive accounts and transfers locally with rclone
.PHONY: test/drives
test/drives: app/build
	/usr/bin/python3 tests/drives.py

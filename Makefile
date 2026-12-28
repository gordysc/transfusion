SECTIONS := app check test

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

## app/build: build ./transfusion
.PHONY: app/build
app/build: app/deps
	blood build

## app/release: build an optimized ./transfusion
.PHONY: app/release
app/release: app/deps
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
	rm -rf ./Transfusion.app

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

## check/all: run type checks, lint, unit tests and SFTP integration tests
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

## test/all: run unit and integration tests
.PHONY: test/all
test/all: test/unit test/integration

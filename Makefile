# kotlp - portable OpenTelemetry process wrapper
#
# Builds a single Actually Portable Executable (APE) with the Cosmopolitan
# toolchain. The resulting binary runs natively on Linux, macOS, Windows,
# FreeBSD, OpenBSD and NetBSD across amd64 and arm64.

NAME            := kotlp
# On a bump, re-check the apelink args in the $(BIN) recipe against the new cosmocc.
COSMOCC_VERSION := 4.0.2
COSMOCC_SHA256  := 85b8c37a406d862e656ad4ec14be9f6ce474c1b436b9615e91a55208aced3f44
COSMOCC_DIR     := build/cosmocc
# GitHub release first: cosmo.zip has been unreachable from CI runners.
COSMOCC_URLS    := https://github.com/jart/cosmopolitan/releases/download/$(COSMOCC_VERSION)/cosmocc-$(COSMOCC_VERSION).zip \
                   https://cosmo.zip/pub/cosmocc/cosmocc-$(COSMOCC_VERSION).zip
SHA256SUM       := $(shell command -v sha256sum 2>/dev/null || echo shasum -a 256)
BIN             := build/$(NAME)

SRC := $(wildcard src/*.c)
OBJ := $(SRC:src/%.c=build/obj/%.o)

# Unit tests link against the project objects (minus main.o, which the test
# runner replaces with its own main()).
TEST_SRC  := $(wildcard tests/*.c)
TEST_OBJ  := $(TEST_SRC:tests/%.c=build/obj/tests/%.o)
LIB_OBJ   := $(filter-out build/obj/main.o,$(OBJ))
TEST_BIN  := build/test-unit

# Prefer a cosmocc already on PATH; otherwise use the toolchain we download
# into build/cosmocc (see the toolchain target).
COSMOCC := $(shell command -v cosmocc 2>/dev/null)
ifeq ($(COSMOCC),)
COSMOCC := $(abspath $(COSMOCC_DIR))/bin/cosmocc
# When relying on the bundled toolchain, make the objects order-only depend on
# its presence so it is fetched once and never triggers a rebuild afterwards.
TOOLCHAIN_DEP := $(COSMOCC_DIR)/bin/cosmocc
endif

# Release builds pass VERSION=<tag> (see .github/workflows/release.yml) so the
# binary reports exactly the git tag it was released under. Local/dev builds
# fall back to `git describe`, or "dev" outside a git checkout.
VERSION := $(shell git describe --tags --dirty --always 2>/dev/null || echo dev)

CFLAGS  := -O2 -g -std=c11 -D_GNU_SOURCE -DKOTLP_VERSION=\"$(VERSION)\" -Wall -Wextra -Iinclude -pthread
LDFLAGS := -pthread

.DELETE_ON_ERROR:

.PHONY: all clean distclean toolchain test test-unit check run install help

all: $(BIN)

# -S shim: BusyBox 1.38 `command -v` finds nothing for a non-executable file, so
# the stock APE prologue breaks at mode 644 (kestra-io/kotlp#15).
APE_SHIM := case $$0 in */*) [ -f "$$0" ] && command() { printf '\''%s\n'\'' "$$0"; };; esac

ifneq ($(COSMOCC),$(abspath $(COSMOCC_DIR))/bin/cosmocc)
APE_RELINK_WARN := @echo "warning: $(COSMOCC) is not the bundled cosmocc $(COSMOCC_VERSION); the apelink relink is only checked against it" >&2
endif

# Second prologue line (apelink keeps only the last -S, so it shares the value):
# HOME unwritable and TMPDIR unset (non-root pod) made the loader fail with
# "can't create //.ape-1.10.N" (kestra-io/kotlp#17). Re-check on a COSMOCC_VERSION bump.
# Every candidate must be owned by the user: the stock prologue runs any executable
# $$TMPDIR/.ape-1.10 it finds, so a shared dir (kotlp in /tmp) would run a planted one.
APE_FALLBACK := if [ -z "$${TMPDIR:-}" ] && ! [ -w "$${HOME:-.}" ]; then for d in "/tmp/kotlp-$$(id -u 2>/dev/null)" "$${0%/*}"; do case $$d in /tmp/kotlp-*) mkdir -m 700 "$$d" 2>/dev/null; { [ -O "$$d" ] && ! [ -L "$$d" ] && chmod 700 "$$d"; } || continue;; *) [ -O "$$d" ] || continue;; esac; f="$$d/.kotlp-probe.$$$$"; if [ -d "$$d" ] && [ -w "$$d" ] && printf '\''\#!/bin/sh\n'\'' >"$$f" 2>/dev/null && chmod 700 "$$f" && "$$f" 2>/dev/null; then rm -f "$$f"; unset TMPDIR; TMPDIR=$$d; break; fi; rm -f "$$f" 2>/dev/null; done; [ -n "$${TMPDIR:-}" ] || { echo "kotlp: cannot unpack the APE loader: \$$HOME ($${HOME:-unset}) is not writable and no writable, executable directory of your own was found; set TMPDIR to one" >&2; exit 1; }; fi

$(BIN): $(OBJ) Makefile
	@mkdir -p $(dir $@)
	$(COSMOCC) $(LDFLAGS) -o $@ $(OBJ)
	$(APE_RELINK_WARN)
	@tc="$(dir $(COSMOCC))"; \
	"$$tc/apelink" -V -1 -l "$$tc/ape-x86_64.elf" -l "$$tc/ape-aarch64.elf" \
		-M "$$tc/ape-m1.c" -S "$$(printf '%s\n%s' '$(APE_SHIM)' '$(APE_FALLBACK)')" -o $@ $@.com.dbg $@.aarch64.elf && \
	"$$tc/pecheck" $@
	@echo "built $@ (APE: runs on Linux/macOS/Windows/BSD, amd64+arm64)"

build/obj/%.o: src/%.c | $(TOOLCHAIN_DEP)
	@mkdir -p $(dir $@)
	$(COSMOCC) $(CFLAGS) -c -o $@ $<

build/obj/tests/%.o: tests/%.c | $(TOOLCHAIN_DEP)
	@mkdir -p $(dir $@)
	$(COSMOCC) $(CFLAGS) -Itests -c -o $@ $<

# Download and unpack the Cosmopolitan toolchain locally.
toolchain: $(COSMOCC_DIR)/bin/cosmocc
$(COSMOCC_DIR)/bin/cosmocc:
	@echo "downloading cosmocc $(COSMOCC_VERSION)..."
	@mkdir -p $(COSMOCC_DIR)
	@for url in $(COSMOCC_URLS); do \
		curl -fsSL --retry 3 --connect-timeout 20 -o build/cosmocc.zip "$$url" && break; \
		echo "failed to download $$url" >&2; rm -f build/cosmocc.zip; \
	done; test -f build/cosmocc.zip
	@echo "$(COSMOCC_SHA256)  build/cosmocc.zip" | $(SHA256SUM) -c -
	@unzip -q -o build/cosmocc.zip -d $(COSMOCC_DIR)
	@rm -f build/cosmocc.zip
	@chmod +x $(COSMOCC_DIR)/bin/* 2>/dev/null || true
	@echo "toolchain ready: $(COSMOCC_DIR)/bin/cosmocc"

# Unit tests (fast, pure-function level).
$(TEST_BIN): $(TEST_OBJ) $(LIB_OBJ)
	@mkdir -p $(dir $@)
	$(COSMOCC) $(LDFLAGS) -o $@ $(TEST_OBJ) $(LIB_OBJ)

test-unit: $(TEST_BIN)
	@$(TEST_BIN)

# Integration smoke test (runs the real APE end-to-end).
test: $(BIN)
	@scripts/smoke_test.sh $(abspath $(BIN))

# Everything: unit tests then the end-to-end smoke test.
check: test-unit test

run: $(BIN)
	@$(BIN) -- sh -c 'echo hello from child; sleep 1; echo done >&2'

install: $(BIN)
	install -d $(DESTDIR)/usr/local/bin
	install -m 0755 $(BIN) $(DESTDIR)/usr/local/bin/$(NAME)

clean:
	# cosmocc emits .aarch64.elf/.com.dbg sidecars next to each binary.
	rm -rf build/obj $(BIN) $(TEST_BIN)
	rm -f $(BIN).aarch64.elf $(BIN).com.dbg \
	      $(TEST_BIN).aarch64.elf $(TEST_BIN).com.dbg

distclean:
	rm -rf build

help:
	@echo "targets: all (default), toolchain, test-unit, test, check, run, install, clean, distclean"

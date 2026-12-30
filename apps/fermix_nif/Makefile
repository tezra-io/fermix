# Makefile for the fermix_nif C NIF, driven by elixir_make.
#
# elixir_make exports MIX_APP_PATH and ERTS_INCLUDE_DIR. The shared object is
# written to $(MIX_APP_PATH)/priv so the source tree keeps no priv/ directory
# (elixir_make guideline for :build_embedded correctness).

CC ?= cc
CFLAGS ?= -O2
# ci.yml's disclaim-shim job compiles fermix_nif.c with zig for every release
# target under these flags plus -Wextra -Werror; keep its flags a superset.
CFLAGS += -Wall -std=c99 -I"$(ERTS_INCLUDE_DIR)"

PREFIX = $(MIX_APP_PATH)/priv
LIB_NAME = $(PREFIX)/fermix_nif.so

SRC = c_src/fermix_nif.c

KERNEL_NAME := $(shell uname -s)

ifeq ($(KERNEL_NAME), Darwin)
	CFLAGS += -fPIC
	LDFLAGS += -dynamiclib -undefined dynamic_lookup
else
	CFLAGS += -fPIC
	LDFLAGS += -shared
endif

all: $(LIB_NAME)

$(LIB_NAME): $(SRC)
	mkdir -p $(PREFIX)
	$(CC) $(CFLAGS) $(SRC) $(LDFLAGS) -o $(LIB_NAME)

# The disclaim exec shim (macOS only) is a standalone EXECUTABLE, so it must
# not be built with $(CC): Burrito's cross-build sets CC to a `zig cc` string
# with `-shared` baked in, which would emit a dylib. Cross-builds for macOS
# targets pass DISCLAIM_TARGET (a zig triplet, from the burrito target's
# nif_env qualifier in the umbrella mix.exs); local macOS builds use cc.
# Keep DISCLAIM_CFLAGS in lockstep with the ci.yml disclaim_shim job so a
# strict-zig-only compile error can never first appear at release time.
DISCLAIM_SRC = c_src/fermix_disclaim.c
DISCLAIM_BIN = $(PREFIX)/disclaim
DISCLAIM_CFLAGS = -std=c99 -O2 -Wall -Wextra -Werror

# The accessory link's serial port helper (macOS only, M91 stage E2), built the
# same way and for the same reason: a port EXECUTABLE that cross-builds take
# through DISCLAIM_TARGET with zig, and local macOS builds with cc. It loads
# IOKit and CoreFoundation with dlopen and links no framework, since zig has no
# Apple frameworks when the release cross-builds macOS on Linux. Keep
# SERIAL_CFLAGS in lockstep with the ci.yml disclaim-shim job's serial step.
SERIAL_SRC = c_src/fermix_serial.c
SERIAL_BIN = $(PREFIX)/fermix_serial
SERIAL_CFLAGS = -std=c99 -O2 -Wall -Wextra -Werror

# The Apple Maps helper (macOS only), one place search per process for
# place_search's apple_maps backend (M72 section 14): a Swift EXECUTABLE built
# with swiftc from the Command Line Tools, so only a native Darwin build makes
# it. A cross-build (DISCLAIM_TARGET set, on Linux) has no Swift toolchain for
# macOS and carries no helper. The deployment target is the app's floor: an API
# newer than macOS 15 is a compile error here instead of a crash on an older
# Mac, and a deprecation in a newer SDK stays a warning that cannot fire.
# Keep MAPS_SWIFTFLAGS in lockstep with the ci.yml check job's "Apple Maps
# helper (macOS)" step, which compiles it again with its own copy of the flags.
MAPS_SRC = swift_src/fermix_maps.swift
MAPS_BIN = $(PREFIX)/fermix-maps
MAPS_ARCH := $(shell uname -m)
MAPS_SWIFTFLAGS = -O -swift-version 5 -warnings-as-errors -target $(MAPS_ARCH)-apple-macos15.0

# The Landlock exec shim (Linux only) that runs each command the agent starts
# under the sandbox (OS_SANDBOX_ENFORCEMENT stage B). Like disclaim it is an
# EXECUTABLE, never built with Burrito's `-shared` $(CC): every Linux release
# target is a cross-build (Burrito recompiles NIFs for any Linux target) and
# passes LANDLOCK_TARGET (a zig musl triplet, from the burrito target's nif_env
# in the umbrella mix.exs), which also gives a static binary whose missing
# interpreter the packaged-interpreter rewrite leaves alone. A native Linux
# build (dev, the CI legs) uses cc. Keep LANDLOCK_CFLAGS in lockstep with the
# ci.yml disclaim-shim job and apps/fermix_nif/test/landlock_proof.sh.
LANDLOCK_SRC = c_src/fermix_landlock.c
LANDLOCK_BIN = $(PREFIX)/fermix_landlock
LANDLOCK_CFLAGS = -std=c99 -O2 -Wall -Wextra -Werror

# The session directory listener, one program per system under one name:
# inotify on Linux, FSEvents on macOS, each through the cross target of the
# helpers beside it. The macOS one loads Apple's frameworks with dlopen, as the
# serial helper does, and so links none. The release and CI compile both for
# size and strip them; keep WATCH_CFLAGS in lockstep with the ci.yml
# disclaim-shim job. Apple's own linker calls -s obsolete, so a native macOS
# build strips nothing.
WATCH_SRC = c_src/fermix_watch.c
WATCH_MAC_SRC = c_src/fermix_watch_mac.c
WATCH_BIN = $(PREFIX)/fermix_watch
WATCH_CFLAGS = -std=c99 -Os -Wall -Wextra -Werror

ifdef DISCLAIM_TARGET
all: $(DISCLAIM_BIN) $(SERIAL_BIN) $(WATCH_BIN)

$(DISCLAIM_BIN): $(DISCLAIM_SRC)
	mkdir -p $(PREFIX)
	zig cc -target $(DISCLAIM_TARGET) $(DISCLAIM_CFLAGS) $(DISCLAIM_SRC) -o $(DISCLAIM_BIN)

$(SERIAL_BIN): $(SERIAL_SRC)
	mkdir -p $(PREFIX)
	zig cc -target $(DISCLAIM_TARGET) $(SERIAL_CFLAGS) $(SERIAL_SRC) -o $(SERIAL_BIN)

$(WATCH_BIN): $(WATCH_MAC_SRC)
	mkdir -p $(PREFIX)
	zig cc -target $(DISCLAIM_TARGET) $(WATCH_CFLAGS) -s $(WATCH_MAC_SRC) -o $(WATCH_BIN)
else ifdef LANDLOCK_TARGET
all: $(LANDLOCK_BIN) $(WATCH_BIN)

$(LANDLOCK_BIN): $(LANDLOCK_SRC)
	mkdir -p $(PREFIX)
	zig cc -target $(LANDLOCK_TARGET) $(LANDLOCK_CFLAGS) $(LANDLOCK_SRC) -o $(LANDLOCK_BIN)

$(WATCH_BIN): $(WATCH_SRC)
	mkdir -p $(PREFIX)
	zig cc -target $(LANDLOCK_TARGET) $(WATCH_CFLAGS) -s $(WATCH_SRC) -o $(WATCH_BIN)
else ifeq ($(KERNEL_NAME), Darwin)
all: $(DISCLAIM_BIN) $(SERIAL_BIN) $(WATCH_BIN) $(MAPS_BIN)

$(DISCLAIM_BIN): $(DISCLAIM_SRC)
	mkdir -p $(PREFIX)
	cc $(DISCLAIM_CFLAGS) $(DISCLAIM_SRC) -o $(DISCLAIM_BIN)

$(SERIAL_BIN): $(SERIAL_SRC)
	mkdir -p $(PREFIX)
	cc $(SERIAL_CFLAGS) $(SERIAL_SRC) -o $(SERIAL_BIN)

$(WATCH_BIN): $(WATCH_MAC_SRC)
	mkdir -p $(PREFIX)
	cc $(WATCH_CFLAGS) $(WATCH_MAC_SRC) -o $(WATCH_BIN)

$(MAPS_BIN): $(MAPS_SRC)
	mkdir -p $(PREFIX)
	swiftc $(MAPS_SWIFTFLAGS) $(MAPS_SRC) -o $(MAPS_BIN)
else ifeq ($(KERNEL_NAME), Linux)
all: $(LANDLOCK_BIN) $(WATCH_BIN)

$(LANDLOCK_BIN): $(LANDLOCK_SRC)
	mkdir -p $(PREFIX)
	cc $(LANDLOCK_CFLAGS) $(LANDLOCK_SRC) -o $(LANDLOCK_BIN)

$(WATCH_BIN): $(WATCH_SRC)
	mkdir -p $(PREFIX)
	cc $(WATCH_CFLAGS) -s $(WATCH_SRC) -o $(WATCH_BIN)
endif

clean:
	$(RM) $(LIB_NAME) $(DISCLAIM_BIN) $(SERIAL_BIN) $(MAPS_BIN) $(LANDLOCK_BIN) $(WATCH_BIN)

.PHONY: all clean

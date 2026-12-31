# magenta-player root Makefile
# ============================
# Orchestrates the shared MRT2 build and all player sub-projects.
#
# Quick start (Swift player):
#   make setup
#   make build-mrt2
#   make run-swift
#
# Full build (all players):
#   make all
#
# Targets:
#   setup         — Set up Python/MLX environment and clone magenta-realtime
#   build-mrt2    — Build shared libmagentart_core.a + libmagentart_all.a + headers into mrt2-build/
#   build-swift   — Build the Swift player (release binary)
#   run-swift     — Build (incremental) and launch the Swift player
#   build-rust    — Build the Rust player CLI
#   test          — Run Swift and Rust unit test suites
#   all           — setup → build-mrt2 → build-swift build-rust
#   clean         — Remove all build artifacts (mrt2 library + all players)
#   clean-mrt2    — Remove only the shared MRT2 library and cloned source
#   clean-swift   — Remove only Swift build artifacts
#   clean-rust    — Remove only Rust build artifacts
#   help          — Show this message

.PHONY: help setup build-mrt2 ensure-mrt2 build-swift run-swift build-rust build-riff test test-swift test-rust test-riff all \
        mrt-init mrt-download \
        install dmg \
        clean clean-mrt2 clean-swift clean-rust clean-riff

# --------------------------------------------------------------------------- #
# Sub-project directories                                                       #
# --------------------------------------------------------------------------- #

MRT2_DIR  := mrt2-build
SWIFT_DIR := swift-player
RUST_DIR  := rust-player
RIFF_DIR  := riff-cli

# Expose the shared library location to sub-project Makefiles
export MRT2_BUILD_DIR := $(abspath $(MRT2_DIR))

# --------------------------------------------------------------------------- #
# help                                                                          #
# --------------------------------------------------------------------------- #

help:
	@echo "=== Magenta Players — Root Build ==="
	@echo ""
	@echo "Shared engine:"
	@echo "  setup              Set up Python/MLX env and clone magenta-realtime"
	@echo "  build-mrt2         Build libmagentart_all.a into mrt2-build/"
	@echo ""
	@echo "Model management (run once after setup):"
	@echo "  mrt-init           Download shared codec assets (musiccoca, spectrostream)"
	@echo "  mrt-download       Download a model weights file"
	@echo "                     Usage: make mrt-download MODEL=mrt2_small"
	@echo ""
	@echo "Swift player:"
	@echo "  build-swift        Release build → swift-player/.build/release/magenta-player"
	@echo "  run-swift          Incremental build + launch"
	@echo "  install            Compile and install to /Applications/MagentaPlayer.app"
	@echo "  dmg                Build release MagentaPlayer.app (+ embedded magenta-riff) and package .dmg"
	@echo ""
	@echo "Rust player:"
	@echo "  build-rust         cargo build → rust-player/target/release/magenta-rust-player"
	@echo ""
	@echo "Go Riff CLI (Gemini + Magenta RT3 A2A):"
	@echo "  build-riff         go build → riff-cli/bin/magenta-riff"
	@echo ""
	@echo "Aggregate:"
	@echo "  test               Run Swift, Rust, and Go unit test suites"
	@echo "  all                setup → build-mrt2 → build-swift + build-rust + build-riff"
	@echo "  clean              Remove all build artifacts"

# --------------------------------------------------------------------------- #
# Shared engine                                                                 #
# --------------------------------------------------------------------------- #

setup:
	$(MAKE) -C $(MRT2_DIR) setup

build-mrt2: setup
	$(MAKE) -C $(MRT2_DIR) build-mrt2

# Only build the shared C++ core if the merged archive or headers are missing.
# Run `make build-mrt2` explicitly to force a C++ rebuild.
ensure-mrt2:
	@if [ ! -f "$(MRT2_BUILD_DIR)/libmagentart_all.a" ] || [ ! -f "$(MRT2_BUILD_DIR)/include/magentart/realtime_runner.h" ]; then \
		$(MAKE) build-mrt2; \
	fi

# --------------------------------------------------------------------------- #
# Model management                                                              #
# --------------------------------------------------------------------------- #

mrt-init:
	$(MAKE) -C $(MRT2_DIR) mrt-init

mrt-download:
	$(MAKE) -C $(MRT2_DIR) mrt-download MODEL=$(MODEL)

# --------------------------------------------------------------------------- #
# Swift player                                                                  #
# --------------------------------------------------------------------------- #

build-swift: ensure-mrt2
	$(MAKE) -C $(SWIFT_DIR) build-swift

run-swift: ensure-mrt2
	$(MAKE) -C $(SWIFT_DIR) run-swift

install: ensure-mrt2 build-riff
	$(MAKE) -C $(SWIFT_DIR) install

dmg: ensure-mrt2 build-riff
	$(MAKE) -C $(SWIFT_DIR) dmg

# --------------------------------------------------------------------------- #
# Rust player                                                                   #
# --------------------------------------------------------------------------- #

build-rust: ensure-mrt2
	$(MAKE) -C $(RUST_DIR) build

# --------------------------------------------------------------------------- #
# Go Riff CLI                                                                   #
# --------------------------------------------------------------------------- #

build-riff:
	$(MAKE) -C $(RIFF_DIR) build

# --------------------------------------------------------------------------- #
# Tests                                                                         #
# --------------------------------------------------------------------------- #

test-swift:
	$(MAKE) -C $(SWIFT_DIR) test

test-rust:
	$(MAKE) -C $(RUST_DIR) test

test-riff:
	$(MAKE) -C $(RIFF_DIR) test

test: test-swift test-rust test-riff

# --------------------------------------------------------------------------- #
# Aggregate                                                                     #
# --------------------------------------------------------------------------- #

all: build-mrt2 build-swift build-rust build-riff

# --------------------------------------------------------------------------- #
# Clean                                                                         #
# --------------------------------------------------------------------------- #

clean: clean-mrt2 clean-swift clean-rust clean-riff

clean-mrt2:
	$(MAKE) -C $(MRT2_DIR) clean

clean-swift:
	$(MAKE) -C $(SWIFT_DIR) clean

clean-rust:
	@if command -v cargo >/dev/null 2>&1; then \
		cargo clean --manifest-path $(RUST_DIR)/Cargo.toml; \
	else \
		rm -rf $(RUST_DIR)/target && echo "Removed rust-player/target/"; \
	fi

clean-riff:
	$(MAKE) -C $(RIFF_DIR) clean

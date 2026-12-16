# Makefile for Magenta Rust Player Project
# ==========================================
#
# This Makefile provides targets to:
# 1. Delegate MRT2 shared core setup to ../mrt2-build
# 2. Build the Rust player using cargo against shared MRT2 build artifacts
# 3. Run tests and linting
# 4. Manage development workflows
#
# The Rust player uses cxx to link against the shared mrt2-build/ static library.

.PHONY: help setup build test lint clean dev run

MRT2_BUILD_DIR ?= $(abspath ../mrt2-build)

# Show available targets
help:
	@echo "=== Magenta Rust Player Build Targets ==="
	@echo ""
	@echo "Available targets:"
	@echo "  help              - Show this help message"
	@echo "  setup             - Delegate to ../mrt2-build setup"
	@echo "  build             - Build the Rust player using cargo (requires mrt2-build/)"
	@echo "  test              - Run Rust unit tests"
	@echo "  lint              - Run Rust formatting and clippy checks"
	@echo "  dev               - Run in development mode (watch for changes)"
	@echo "  run               - Build and run the Rust player CLI"
	@echo "  clean             - Clean Rust target/ build artifacts"
	@echo ""
	@echo "Quick Start:"
	@echo "  1. Run 'make -C .. build-mrt2' to compile the shared C++ engine"
	@echo "  2. Run 'make build' to build magenta-rust-player"
	@echo "  3. Run 'make run' to launch the CLI"

# Delegate shared engine setup to mrt2-build/
setup:
	@echo "=== Delegating setup to shared mrt2-build ==="
	$(MAKE) -C "$(MRT2_BUILD_DIR)" setup

# Build the Rust player using cargo
build:
	@echo "=== Building Rust player (requires mrt2-build/ artifacts) ==="
	@if [ ! -f "$(MRT2_BUILD_DIR)/libmagentart_all.a" ] && [ ! -f "$(MRT2_BUILD_DIR)/libmagentart_core.a" ]; then \
		echo "ERROR: Shared MRT2 library not found in $(MRT2_BUILD_DIR)."; \
		echo "       Run 'make -C .. build-mrt2' first."; \
		exit 1; \
	fi
	@echo "Compiling Rust code with cxx bridge..."
	MRT2_BUILD_DIR="$(MRT2_BUILD_DIR)" cargo build --release

# Run Rust unit tests
test:
	@echo "=== Running Rust unit tests ==="
	MRT2_BUILD_DIR="$(MRT2_BUILD_DIR)" cargo test

# Run Rust formatting and linting checks
lint:
	@echo "=== Running Rust formatting and linting checks ==="
	cargo fmt --check
	MRT2_BUILD_DIR="$(MRT2_BUILD_DIR)" cargo clippy --all-targets -- -D warnings

# Run in development mode (watch for changes)
dev:
	@echo "=== Running in development mode (requires 'cargo-watch') ==="
	@if command -v cargo-watch >/dev/null 2>&1; then \
		MRT2_BUILD_DIR="$(MRT2_BUILD_DIR)" cargo watch -x "test" -x "clippy --all-targets"; \
	else \
		echo "cargo-watch not installed. Run 'cargo install cargo-watch' or use 'make build && make run'"; \
		$(MAKE) build && $(MAKE) run; \
	fi

# Build and run the Rust player CLI
run: build
	@echo "=== Running Rust player CLI ==="
	./target/release/magenta-rust-player play \
		--prompt "ambient lofi chords with acoustic guitar" \
		--resources ~/Documents/Magenta/magenta-rt-v3/resources

# Clean build artifacts (preserves tracked Cargo.lock)
clean:
	@echo "=== Cleaning Rust player build artifacts ==="
	@if [ -d "target" ]; then \
		rm -rf target; \
		echo "Cargo target directory cleaned"; \
	fi
	@echo "Clean complete"

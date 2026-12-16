# mrt2-build/Makefile
# ===================
# Builds the shared MRT2 C++ inference library used by all players in this
# monorepo. Outputs into this directory:
#
#   libmagentart_core.a   — core static library
#   libmagentart_all.a    — merged fat static library (core + transitive deps)
#   include/magentart/    — public C++ headers
#
# Can be invoked directly or via the root Makefile:
#   make -C mrt2-build [target]
#   make build-mrt2          (from repo root)
#
# Targets:
#   setup        Clone magenta-realtime & install Python/MLX dependencies
#   build-mrt2   Compile libmagentart_core.a, merge libmagentart_all.a, and copy headers
#   clean        Remove cloned source and build artifacts
#   help         Show this message

.PHONY: help setup build-mrt2 mrt-init mrt-download clean

# --------------------------------------------------------------------------- #
# Paths — all absolute so the Makefile is safe to invoke from any CWD         #
# --------------------------------------------------------------------------- #

# Absolute path to this Makefile's own directory (mrt2-build/)
SELF_DIR := $(patsubst %/,%,$(dir $(abspath $(lastword $(MAKEFILE_LIST)))))

# Source: magenta-realtime is cloned inside mrt2-build/ (git-ignored)
MAGENTA_REALTIME_DIR ?= $(SELF_DIR)/magenta-realtime
GITHUB_REPO          ?= https://github.com/magenta/magenta-realtime.git
MRT_REF              ?= v3.0.0

# CMake build directory (inside the cloned source tree)
CMAKE_BUILD_DIR := $(MAGENTA_REALTIME_DIR)/build

# Output directories (inside mrt2-build/ itself)
OUT_LIB_DIR     := $(SELF_DIR)
OUT_INCLUDE_DIR := $(SELF_DIR)/include

# Python venv for model management (mrt CLI)
PYTHON_VENV := $(SELF_DIR)/.venv

# --------------------------------------------------------------------------- #
# Parallelism                                                                   #
# --------------------------------------------------------------------------- #

UNAME_S := $(shell uname -s)
ifeq ($(UNAME_S),Darwin)
    NPROC := $(shell sysctl -n hw.ncpu)
else
    NPROC := $(shell nproc 2>/dev/null || echo 4)
endif

# --------------------------------------------------------------------------- #
# help                                                                          #
# --------------------------------------------------------------------------- #

help:
	@echo "=== MRT2 Shared Build System ==="
	@echo ""
	@echo "Build targets:"
	@echo "  setup            — Clone magenta-realtime & install Python/MLX deps"
	@echo "  build-mrt2       — Build libmagentart_all.a and copy headers"
	@echo "  clean            — Remove cloned source and all build artifacts"
	@echo ""
	@echo "Model management (via uv run — no venv activation needed):"
	@echo "  mrt-init         — Download shared codec assets (musiccoca, spectrostream)"
	@echo "  mrt-download     — Download a model  (MODEL=mrt2_small or mrt2_base)"
	@echo ""
	@echo "Examples:"
	@echo "  make mrt-init"
	@echo "  make mrt-download MODEL=mrt2_small"
	@echo ""
	@echo "Output:"
	@echo "  $(OUT_LIB_DIR)/libmagentart_all.a"
	@echo "  $(OUT_INCLUDE_DIR)/magentart/"
	@echo ""
	@echo "Override source location:"
	@echo "  make build-mrt2 MAGENTA_REALTIME_DIR=/path/to/magenta-realtime"

# --------------------------------------------------------------------------- #
# setup                                                                         #
# --------------------------------------------------------------------------- #

setup:
	@echo "=== Setting up MRT2 build environment ==="
	@if ! command -v uv >/dev/null 2>&1; then \
		echo "ERROR: 'uv' is required. Install it with:"; \
		echo "  curl -LsSf https://astral.sh/uv/install.sh | sh"; \
		exit 1; \
	fi
	@if [ ! -d "$(PYTHON_VENV)" ]; then \
		echo "Creating Python 3.12 venv at $(PYTHON_VENV)..."; \
		uv venv --python 3.12 "$(PYTHON_VENV)"; \
	fi
	@if ! command -v git >/dev/null 2>&1; then \
		echo "ERROR: 'git' is required to clone magenta-realtime."; \
		exit 1; \
	fi
	@if [ ! -d "$(MAGENTA_REALTIME_DIR)" ]; then \
		echo "Cloning magenta-realtime ($(MRT_REF)) into $(MAGENTA_REALTIME_DIR)..."; \
		git clone --recursive "$(GITHUB_REPO)" "$(MAGENTA_REALTIME_DIR)"; \
		git -C "$(MAGENTA_REALTIME_DIR)" checkout "$(MRT_REF)"; \
	else \
		echo "magenta-realtime already present at $(MAGENTA_REALTIME_DIR)."; \
		if [ -z "$(MRT_NO_CHECKOUT)" ]; then \
			echo "Ensuring upstream ref $(MRT_REF)..."; \
			git -C "$(MAGENTA_REALTIME_DIR)" fetch --tags origin >/dev/null 2>&1 || true; \
			git -C "$(MAGENTA_REALTIME_DIR)" checkout "$(MRT_REF)"; \
		fi; \
	fi
	@echo "Installing Python/MLX dependencies..."
	@uv pip install --python "$(PYTHON_VENV)/bin/python" \
		-e "$(MAGENTA_REALTIME_DIR)[mlx]"
	@echo "Setup complete (ref: $(MRT_REF))."

# --------------------------------------------------------------------------- #
# build-mrt2                                                                    #
# --------------------------------------------------------------------------- #
# Uses cmake -S/-B syntax so there are no fragile nested 'cd' calls.

build-mrt2: setup
	@echo "=== Building libmagentart_core.a and libmagentart_all.a ==="
	@if [ ! -d "$(MAGENTA_REALTIME_DIR)" ]; then \
		echo "ERROR: source not found at $(MAGENTA_REALTIME_DIR)."; \
		echo "       Run 'make setup' first."; \
		exit 1; \
	fi
	@if ! xcrun -sdk macosx metal --version >/dev/null 2>&1; then \
		echo "ERROR: Apple Metal Toolchain is missing (required to compile MLX kernels)."; \
		echo "       Install it with:  xcodebuild -downloadComponent MetalToolchain"; \
		exit 1; \
	fi
	cmake -S "$(MAGENTA_REALTIME_DIR)" \
	      -B "$(CMAKE_BUILD_DIR)" \
	      -DMAGENTART_BUILD_TESTS=OFF \
	      -DCMAKE_BUILD_TYPE=Release \
	      -DCMAKE_POLICY_VERSION_MINIMUM=3.5
	cmake --build "$(CMAKE_BUILD_DIR)" \
	      --target hello_mrt2 \
	      --parallel $(NPROC)
	@echo "Copying headers to $(OUT_INCLUDE_DIR)/magentart/ ..."
	@mkdir -p \
		"$(OUT_INCLUDE_DIR)/magentart" \
		"$(OUT_INCLUDE_DIR)/magentart/core" \
		"$(OUT_INCLUDE_DIR)/magentart/detail"
	@cp "$(MAGENTA_REALTIME_DIR)/core/include/magentart/"*.h \
	    "$(OUT_INCLUDE_DIR)/magentart/" 2>/dev/null || true
	@cp "$(MAGENTA_REALTIME_DIR)/core/include/magentart/core/"*.h \
	    "$(OUT_INCLUDE_DIR)/magentart/core/" 2>/dev/null || true
	@cp "$(MAGENTA_REALTIME_DIR)/core/include/magentart/detail/"*.h \
	    "$(OUT_INCLUDE_DIR)/magentart/detail/" 2>/dev/null || true
	@# cmake may place the library in the root or in a core/ subdirectory
	@# cmake names the library libmagentart_core.a (underscore)
	@if [ -f "$(CMAKE_BUILD_DIR)/core/libmagentart_core.a" ]; then \
		cp "$(CMAKE_BUILD_DIR)/core/libmagentart_core.a" "$(OUT_LIB_DIR)/libmagentart_core.a"; \
	elif [ -f "$(CMAKE_BUILD_DIR)/libmagentart_core.a" ]; then \
		cp "$(CMAKE_BUILD_DIR)/libmagentart_core.a" "$(OUT_LIB_DIR)/libmagentart_core.a"; \
	else \
		echo "ERROR: libmagentart_core.a not found after build."; \
		exit 1; \
	fi
	@echo "Merging transitive dependencies into libmagentart_all.a ..."
	@# Extract all .a paths from hello_mrt2's link.txt (which links magentart::core
	@# and all transitive deps: MLX, TFLite + XNNPACK, SentencePiece, abseil, ruy, …)
	@# and merge with libtool into a single fat archive for SwiftPM & Cargo.
	@LINK_TXT="$(CMAKE_BUILD_DIR)/examples/hello_mrt2/CMakeFiles/hello_mrt2.dir/link.txt"; \
	if [ -f "$$LINK_TXT" ]; then \
		TMP_LIBS="$$(mktemp)"; \
		tr ' ' '\n' < "$$LINK_TXT" \
			| grep '\.a$$' \
			| sed "s|^\.\./\.\./|$(CMAKE_BUILD_DIR)/|g" \
			| awk '!seen[$$0]++' \
			> "$$TMP_LIBS"; \
		xargs libtool -static -o "$(OUT_LIB_DIR)/libmagentart_all.a" < "$$TMP_LIBS"; \
		rm -f "$$TMP_LIBS"; \
		echo "  merged  : $(OUT_LIB_DIR)/libmagentart_all.a ($$(du -sh $(OUT_LIB_DIR)/libmagentart_all.a | cut -f1))"; \
	else \
		echo "ERROR: $$LINK_TXT not found — libmagentart_all.a not created."; \
		exit 1; \
	fi
	@echo ""
	@echo "Build complete:"
	@echo "  library : $(OUT_LIB_DIR)/libmagentart_core.a"
	@echo "  merged  : $(OUT_LIB_DIR)/libmagentart_all.a"
	@echo "  headers : $(OUT_INCLUDE_DIR)/magentart/"

# --------------------------------------------------------------------------- #
# mrt convenience targets                                                       #
# --------------------------------------------------------------------------- #
# Uses `uv run --directory` so no venv activation is required.
# The magenta-realtime checkout has pyproject.toml + uv.lock, making it a
# self-contained uv project that uv can resolve without touching the system.

MRT := uv run --directory "$(MAGENTA_REALTIME_DIR)" mrt

mrt-init: setup
	@echo "=== Downloading shared codec assets (musiccoca, spectrostream) ==="
	$(MRT) models init
	@echo ""
	@echo "Assets written to ~/Documents/Magenta/magenta-rt-v3/resources/"

mrt-download: setup
	@if [ -z "$(MODEL)" ]; then \
		echo "Usage: make mrt-download MODEL=mrt2_small"; \
		echo "       make mrt-download MODEL=mrt2_base"; \
		exit 1; \
	fi
	@echo "=== Downloading model: $(MODEL) ==="
	$(MRT) models download "$(MODEL)"

# --------------------------------------------------------------------------- #
# clean                                                                         #
# --------------------------------------------------------------------------- #

clean:
	@echo "=== Cleaning MRT2 build artifacts ==="
	@rm -rf "$(MAGENTA_REALTIME_DIR)" && echo "Removed cloned source."       || true
	@rm -f  "$(OUT_LIB_DIR)/libmagentart_core.a" "$(OUT_LIB_DIR)/libmagentart_all.a" "$(OUT_LIB_DIR)/build.log" && echo "Removed libraries and build log." || true
	@rm -rf "$(OUT_INCLUDE_DIR)/magentart"        && echo "Removed headers." || true
	@rm -rf "$(PYTHON_VENV)"                       && echo "Removed venv."   || true
	@echo "Clean complete."

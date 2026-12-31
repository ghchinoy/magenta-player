# Magenta Players Monorepo

Native macOS (Apple Silicon) desktop and command-line players for [Magenta RealTime 2 (MRT2)](https://magenta.withgoogle.com/mrt2), built around a single shared C++/MLX static inference core (`magentart::core::RealtimeRunner`, linked against upstream `magenta-realtime v3.0.0`).

> **Note on Magenta RT3 (A2A):** Both players use upstream `v3.0.0` for MRT2 text/MIDI synthesis (unlocking MLX `0.32.1` and TFLite XNNPACK 10–150× faster prompt encoding). Native MRT3 audio-to-audio accompaniment (`mrt3_base`) is tracked separately for when upstream extracts A2A inference into `magentart::core`.

<img width="1072" height="672" alt="image" src="https://github.com/user-attachments/assets/83bffc71-dd20-4184-a911-ac1ecebbad9f" alt="Magenta Swift Player native macOS interface showing style prompt, guidance sliders, stereo waveform, and real-time performance metrics" />

<img width="1113" height="649" alt="Magenta Rust Player interactive terminal dashboard showing transformer latency sparkline and live PCM oscilloscope" src="https://github.com/user-attachments/assets/f1f011cc-dbb1-47d0-8e21-9009ba83fc22" />

## Monorepo Layout

- **[`mrt2-build/`](mrt2-build/)**: Shared C++ build system and artifact directory. Compiles `libmagentart_core.a`, merges all transitive dependencies into `libmagentart_all.a`, and exports C++ headers so neither player recompiles the engine independently.
- **[`swift-player/`](swift-player/)**: Native SwiftUI macOS application (`macOS 14.0+`) with an Objective-C++ C bridge (`MagentaBridge`), in-app HuggingFace model downloader, lock-free 48 kHz `AVAudioSourceNode`, live waveform, and latency telemetry.
- **[`rust-player/`](rust-player/)**: Native Rust CLI & interactive `ratatui` TUI player (`cxx` FFI + `cpal` real-time audio with lock-free linear resampling, XDG `config.toml`, live parameter steering, oscilloscope, and `--record` WAV capture).
- **[`riff-cli/`](riff-cli/) (`magenta-riff`)**: Go CLI for local-first Audio-to-MIDI/ABC/MusicXML transcription using the published [`GH/gemma-4-e4b-music-theory-mlx`](https://huggingface.co/GH/gemma-4-e4b-music-theory-mlx) MLX LoRA (`21 MB`), calibrated Gemini escalation, and Magenta RT3 (`mrt3_base`) accompaniment stem mixing.
- **[`docs/`](docs/)**: [Musician-Creator Quickstart & DAW Routing Guide](docs/musician-creator-quickstart.md), plus architecture deep-dives on [build-system.md](docs/build-system.md), [cpp-swift-ffi.md](docs/cpp-swift-ffi.md), [mrt2-integration.md](docs/mrt2-integration.md), [mrt2-prompt-and-drift.md](docs/mrt2-prompt-and-drift.md), and [realtime-audio.md](docs/realtime-audio.md).

## Prerequisites

- **Hardware**: Apple Silicon Mac (M1 or later)
- **OS**: macOS 14.0 (Sonoma) or newer
- **Xcode + Metal Toolchain**:
  ```bash
  xcode-select --install
  xcodebuild -downloadComponent MetalToolchain
  ```
- **Build tools**: `git`, `cmake` (3.5+), [`uv`](https://docs.astral.sh/uv/) (`curl -LsSf https://astral.sh/uv/install.sh | sh`), and Rust `1.85+` (for `rust-player/`)

## Quick Start

```bash
# 1. Clone the repository
git clone https://github.com/ghchinoy/magenta-player.git
cd magenta-player

# 2. Set up Python/MLX env, clone magenta-realtime (v3.0.0, MLX 0.32.1 + XNNPACK), and build libmagentart_all.a
make setup
make build-mrt2

# 3. Download shared codec/text-encoder resources (one-time, ~1.4 GB)
make mrt-init

# 4. Download a model (start with mrt2_small)
make mrt-download MODEL=mrt2_small
```

Shared resources download to `~/Documents/Magenta/magenta-rt-v3/resources/`, and models download to `~/Documents/Magenta/magenta-rt-v3/models/<model>/<model>.mlxfn` (existing `magenta-rt-v2/resources` are detected automatically as a fallback; `.mlxfn` models must match MLX `0.32.1` from the `mrt2-2.1.0` tag). (In the Swift app, you can also skip steps 3–4 and use **File → Download Model…** `⇧⌘D`.)

### Available Models

| Model | Parameters | Minimum Hardware for Real-Time (25 Hz) |
| :--- | :--- | :--- |
| `mrt2_small` | 230 M | Any Apple Silicon (M1 Air and up) |
| `mrt2_base` | 2.4 B | M2 Max / M3 Pro / M4 Pro / M5 Max (M1 Pro / M2 Pro / M1 Max are offline-only) |

## Usage

### Swift Player (macOS App)

```bash
make run-swift
```

Press `⌘O` (**File → Load Model…**) to select an `.mlxfn` file or folder, type a style prompt, and press `⌘P` (or `Space` when the prompt field is unfocused) to start/pause generation.

### `magenta-riff` CLI (Homebrew & Local-First Transcription)

```bash
# Install via Homebrew (includes ffmpeg + shell completions)
brew tap ghchinoy/magenta-player https://github.com/ghchinoy/magenta-player
brew install --HEAD magenta-riff

# Fetch the 21 MB Gemma 4 E4B Music Theory MLX LoRA from Hugging Face & check environment
magenta-riff setup --adapter-only --yes
magenta-riff doctor
```

See the [Musician-Creator Quickstart & DAW Routing Guide](docs/musician-creator-quickstart.md) for Voice Memo → MIDI/MusicXML workflows and Logic Pro / Ableton Live / GarageBand CoreMIDI setup.

### Rust Player (CLI & TUI)

```bash
# Build the release binary
make build-rust

# Launch interactive playback with the TUI dashboard
./rust-player/target/release/magenta-rust-player play \
  --model ~/Documents/Magenta/magenta-rt-v3/models/mrt2_small/mrt2_small.mlxfn \
  --prompt "ambient lofi chords with acoustic guitar"

# Or capture a 10-second 48 kHz stereo WAV clip and exit
./rust-player/target/release/magenta-rust-player play --record --record-seconds 10
```

See [`rust-player/README.md`](rust-player/README.md) for XDG `config.toml` setup, TUI keybindings, and CLI flags.

## Local Development, Testing & Installation

```bash
make all                  # setup → build-mrt2 → build-swift + build-rust
make test                 # Run both Swift (swift test) and Rust (cargo test) unit suites
make -C rust-player lint  # cargo fmt --check + cargo clippy --all-targets -- -D warnings
make install              # Build and install /Applications/MagentaPlayer.app
```

**Distribution:** Binaries are currently source-built (no pre-built GitHub Releases yet); run `make install` to install `/Applications/MagentaPlayer.app`, and see [`CHANGELOG.md`](CHANGELOG.md) for release notes and upgrade guidance.

**Environment overrides:**
- `MRT2_BUILD_DIR` — path to shared C++ artifacts (default: `<repo>/mrt2-build`)
- `MAGENTA_REALTIME_DIR` — path to an existing `magenta-realtime` checkout (skips cloning)
- `MRT_REF` — upstream `magenta-realtime` git tag/ref to build (default: `v3.0.0`)
- `MAGENTA_HOME` — override the default `~/Documents/Magenta/magenta-rt-v3` data folder

> **Troubleshooting:** If you hear clicks or pitch drift on 44.1 kHz Bluetooth/AirPlay devices, `rust-player` automatically applies a lock-free linear resampler; for pristine native-rate playback, set your output device to **48,000 Hz** in macOS Audio MIDI Setup.

## Contributing

Issues and pull requests are welcome. Before opening a PR:
1. Run `make test` and `make -C rust-player lint` (and `swiftlint` in `swift-player/` if installed).
2. Review [`AGENTS.md`](AGENTS.md) for monorepo directory ownership and Beads (`bd`) issue-tracking conventions.

## Reference Material

- **Inference Engine & Core**: [github.com/magenta/magenta-realtime](https://github.com/magenta/magenta-realtime)
- **Official Website**: [magenta.withgoogle.com/mrt2](https://magenta.withgoogle.com/mrt2)
- **DeepMind MRT2 Documentation**: [magenta.github.io/magenta-realtime/](https://magenta.github.io/magenta-realtime/)

## License

Licensed under the [Apache License 2.0](LICENSE).

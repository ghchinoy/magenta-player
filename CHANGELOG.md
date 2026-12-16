# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/)
and [Common Changelog](https://common-changelog.org/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Added a native macOS Dock menu (`AppDelegate.applicationDockMenu`) in `swift-player` for Play/Pause/Resume, Stop, and Mute/Unmute control.
- Added an inline model-loading spinner (`isLoadingModel`) and `"Loading assets & compiling MLX graph…"` status indicator in `swift-player`.

### Changed

- Upgraded `swift-player` to **Swift 6 language mode** (`swift-tools-version: 6.0`, `.macOS(.v14)`), migrated `PlayerManager`, `TelemetryStore`, and `ModelDownloader` from `ObservableObject` to `@Observable`, replaced `WindowGroup` + Combine `NotificationCenter` bridging with a single-instance macOS `Window` scene and dynamically validated Menu Bar commands, switched to native `import MagentaBridge` (removing `-import-objc-header` unsafe flags), and split `PlayerView.swift` into modular view files (`TransportControlsView`, `GuidanceControlsView`, `WaveformView`, `SheetsView`).
- Upgraded `rust-player` dependencies across all major versions (`cpal 0.15 → 0.18` with pure-Rust `objc2-core-audio` removing `bindgen`/`libclang`, `ratatui 0.29 → 0.30`, `crossterm 0.28 → 0.29`, `ringbuf 0.5 → 0.6`, `toml 0.8 → 1.2`, `dirs 5 → 7`, `indicatif 0.17 → 0.18`, `env_logger 0.10 → 0.11`), and replaced unmaintained `chrono` with `jiff 0.2`.

### Fixed

- Tightened `swift-player` `resolveResourcesDir` to validate that required MRT2 assets (`musiccoca/music_encoder.tflite`, `spectrostream/decoder.safetensors`) exist before accepting a candidate directory.
- Skipped redundant C++ `build-mrt2` rebuilds in Makefiles (`ensure-mrt2`) when `libmagentart_all.a` and headers are already present.

### Security

- Eliminated all remaining `cargo-audit` warnings (**0 vulnerabilities, 0 warnings** across 288 crates) by upgrading `ratatui` (`lru 0.12.5 → 0.18.5`), `env_logger` (dropping `humantime`), `indicatif` (dropping `number_prefix`), `cpal` (dropping `paste`), and replacing `chrono` with `jiff`.

## [0.2.0] - 2026-12-15

_Upgrading from 0.1.0: this release upgrades the shared C++ core to `magenta-realtime v3.0.0` (MLX `0.32.1`) and defaults to `~/Documents/Magenta/magenta-rt-v3/`; re-download `.mlxfn` model weights via `make mrt-download MODEL=mrt2_small` or **File → Download Model…** (`⇧⌘D`) while existing `magenta-rt-v2/resources/` continue to work as a fallback._

### Added

- Added unit test suites across both players (`make test`: 9 Rust unit tests covering linear resampling, XDG config handling, and CLI parsing; 8 restored Swift XCTest cases) and project SwiftLint rules (`swift-player/.swiftlint.yml`).
- Added `~/Documents/Magenta/magenta-rt-v3/` default data directory support (honoring `MAGENTA_HOME`) with automatic fallback to existing `magenta-rt-v2/resources/` in both players (`magenta-player-b7j.2`, `magenta-player-b7j.3`).
- Added Swift Menu Bar commands for **File → Download Model…** (`⇧⌘D`) and **Player → Mute / Unmute** (`⇧⌘M`), plus VoiceOver accessibility labels/values and Reduced Motion support across SwiftUI controls.
- Added an Apple Metal Toolchain preflight check in `mrt2-build/Makefile` and an Apache-2.0 `LICENSE` file at the repository root.

### Changed

- **Breaking:** Pinned `mrt2-build/` to upstream `magenta-realtime v3.0.0` (`MRT_REF ?= v3.0.0`, MLX `0.32.1`) and switched `libmagentart_all.a` archive merging to `hello_mrt2`'s `link.txt`, removing any `npm`/React build dependency (`magenta-player-b7j.1`).
- **Breaking:** Pinned `swift-player` HuggingFace downloads to `google/magenta-realtime-2` revision `mrt2-2.1.0` (MLX `0.32.1` exports) and bumped the saved-model preference key to `LastLoadedModelPath_mlx321` so incompatible MLX `0.31.1` exports are not auto-restored (`magenta-player-b7j.2`).
- **Performance:** Enabled TFLite XNNPACK via the `v3.0.0` core (10–150× faster MusicCoCa prompt encoding), moved Swift engine initialization, `AVAudioEngine` startup, and `FileManager` scans off `@MainActor`, paused `WaveformView` when idle, isolated telemetry updates into `TelemetryStore`, debounced live text prompt encoding, and added targeted CFG setters so slider drags no longer trigger prompt re-encoding.
- Updated `rust-player` MSRV (`rust-version = "1.85"`), updated 91 packages in `Cargo.lock`, switched `build.rs` to prefer deterministic `libmagentart_all.a` linking with macOS framework target gating, and updated package author metadata.
- Replaced Swift's global bare-Space menu shortcut with `⌘P` (plus unfocused `.onKeyPress(.space)`), wrapped `PlayerView` in a `ScrollView` (`minHeight: 620`), and upgraded root and subproject READMEs.

### Removed

- Removed unused `MIDIManager` stub from `swift-player`, unused `NSMicrophoneUsageDescription` from `Info.plist`, and unused direct `log` dependency from `rust-player/Cargo.toml`.

### Fixed

- Fixed an out-of-bounds panic on >48 kHz audio devices in the `rust-player` linear resampler, eliminated per-callback heap allocations inside the real-time CPAL audio thread, and added mono/multichannel and `f32` format safety checks.
- Fixed C++/Swift use-after-free hazards by strongly retaining `EngineHandle` across audio, loading, and metrics closures; wrapped `magentart_bridge.mm` in `try/catch (...)`, `@autoreleasepool`, bounds clamping, and a per-engine lifecycle mutex; replaced unsynchronized `@unchecked Sendable` metering and waveform buffers with lock-free atomics.
- Fixed `rust-player` FFI stereo slice-length validation, panic-safe terminal restoration via an RAII `TerminalGuard`, and destructive `config.toml` overwrites on parse errors or read-only CLI commands (`--help`, `config path`, `config list`).
- Fixed invisible download failures in `DownloadModelSheet`, `NSCursor.pointingHand` stack leaks, broken `swift test` module imports, and broken `mrt2-build/Makefile` and `rust-player/Makefile` targets.

### Security

- Patched 4 Rust advisories (`ringbuf` `RUSTSEC-2026-0293` via `0.4.8 → 0.5.3`; `serde_json` `RUSTSEC-2026-0649`, `RUSTSEC-2026-0650`, and `RUSTSEC-2026-0659` via `1.0.150 → 1.0.157`), resolved `cxx` soundness advisory `RUSTSEC-2026-0202` (`1.0.194 → 1.0.206`), and replaced yanked `pin-project-lite 0.2.17`.

## [0.1.0] - 2026-07-02

_Initial release._

### Added

- Shared C++ core build system (`mrt2-build/`) compiling `magentart::core` once for all players (`magenta-player-15l`, `magenta-player-fe6`).
- Native macOS SwiftUI player (`swift-player/`) with Objective-C++ `MagentaBridge`, lock-free 48 kHz `AVAudioSourceNode`, play/pause/resume/stop/reset transport, text style prompt and CFG controls, rolling stereo waveform visualizer, performance telemetry, in-app HuggingFace downloader, last-model persistence, and `make install` `.app` bundle (`magenta-player-bz1`, `magenta-player-v0f`, `magenta-player-rdt`, `magenta-player-bks`, `magenta-player-tdz`, `magenta-player-77c`).
- Native Rust CLI and interactive `ratatui` TUI player (`rust-player/`) with `cxx` FFI, CPAL real-time audio and linear resampler, XDG `config.toml`, `play`/`config` subcommands, `--record` 48 kHz stereo WAV capture, live parameter steering, prompt editing modal, latency sparkline, and live PCM oscilloscope (`magenta-player-7oq`, `magenta-player-3vy.3`, `magenta-player-3vy.5`, `magenta-player-iii.5`, `magenta-player-iii.20`).

### Fixed

- Fixed missing `init_assets()` call in `rust-player`, increased ring buffer capacity to 8192 samples for `mrt2_base` Metal jitter headroom, and silenced stray C++ engine stdout writes during TUI sessions (`magenta-player-iii.3`, `magenta-player-iii.6`, `magenta-player-iii.21`).

[Unreleased]: https://github.com/ghchinoy/magenta-player/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/ghchinoy/magenta-player/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/ghchinoy/magenta-player/releases/tag/v0.1.0

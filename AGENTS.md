# AI Agent Workspace Instructions & Roles

This workspace is a monorepo containing high-performance players, wrappers, and local-first AI transcription tooling around Google DeepMind's **Magenta RealTime 2 (MRT2)** and **Magenta RT3 (MRT3)** inference engines.

> **Sister Repository & Cross-Repo Contract:** Local Audio-to-MIDI transcription (`Ear v3` + Gemma 4 `E4B` `Path A v4` MLX LoRA) lives in `~/projects/music-specializer`. See [`~/projects/music-specializer/docs/experiment-playbook.md`](../music-specializer/docs/experiment-playbook.md) (Section C) for the stable JSON/CLI contract shared with `riff-cli/`.

---

## 🎯 Monorepo Goal

Provide native, low-latency players and local-first accompaniment workflows around the shared Magenta RealTime stack:
1. **Shared Core (`mrt2-build/`)**: Unified compilation artifact directory containing the compiled C++ static library (`libmagentart-core.a`) and matching headers so heavy C++ builds happen once across Swift and Rust players.
2. **Swift Player (`swift-player/`)**: Native macOS SwiftUI dashboard with parameter tuning, audio monitoring, and MIDI visualization.
3. **Rust Player (`rust-player/`)**: Native, zero-GC CLI player for deterministic audio processing, prompt watch daemons, and WebSocket control over TCP.
4. **Riff CLI (`riff-cli/` → `magenta-riff`)**: Go Cobra/Viper dual-mode (`DX`/`AX`) CLI that runs local-first transcription via `music-specializer` (`--prefilter auto` + `Path A v4` LoRA), escalates low-confidence clips to Gemini (`--escalate-threshold 0.78`), exports MRT2-ready `.mid`/`.abc`/`.musicxml`, and renders LUFS-balanced MRT3 accompaniment stems/mixes.

---

## 👥 Agent Roles & Ownership

### 🦀 Rust Player Implementor
- **BEADS_ACTOR Name**: `magenta-rust-implementor`
- **Responsibilities**:
  - Rust FFI bridging (`cxx`), CLI parser ergonomics (`clap`), real-time thread safety, MIDI routing, prompt/file watcher daemons, and `build.rs` linking against `mrt2-build/`.
- **Target Directories**: `rust-player/`

### 🍏 Swift Player Implementor
- **BEADS_ACTOR Name**: `magenta-swift-implementor`
- **Responsibilities**:
  - SwiftUI interface, audio engines, CoreMIDI managers, C bridge wrapping C++ classes, and `Package.swift` linking against `mrt2-build/`.
- **Target Directories**: `swift-player/`

### 🎸 Riff CLI & Local-First Worker Implementor
- **BEADS_ACTOR Name**: `magenta-riff-implementor`
- **Responsibilities**:
  - Go CLI ergonomics (`agent-aware-cli` DX/AX parity: `--json`, `--dry-run`, `doctor`, actionable errors) and Google Go readability (`go-readability`, `go vet`, `go test -race ./...`).
  - Maintaining the `internal/analyzer/local.go` subprocess bridge, confidence escalation router (`--backend auto|local|gemini`, `--prefilter auto|hpss|none`), and MRT2/MRT3 export pipeline in lockstep with `~/projects/music-specializer/workers/transcribe_local.py`.
- **Target Directories**: `riff-cli/`

---

## 🛡️ Repository Hygiene & Output Boundaries

- **Never commit** raw copyrighted audio/video downloads, YouTube clips, multi-GB model weights, secrets, or personal names.
- **Protected local drafts:** Leave `docs/posts/` untouched unless explicitly asked by the user.
- **Apple Silicon Single-Owner Lock:** Never run `mrt3_base`, `mlx-vlm` inference/training, and heavy local LLM servers concurrently on the same Mac.
- **Git push boundary:** Commit locally only when requested; **never run `git push`** unless explicitly instructed by the user.

---

## 📊 Issue Tracking (Beads Workflow)

This project uses **bd (beads)** for distributed issue tracking. Run `bd prime` at the start of your session to load dynamic workflow context.

### Quick Reference
* **Find unblocked work**: `bd ready`
* **List open issues**: `bd list --status=open`
* **Claim/Start a task**: `bd update <id> --status=in_progress`
* **Complete/Close tasks**: `bd close <id1> <id2>`
* **Add new task**: `bd create --title="Title" --description="Why/What" --type=task|bug|feature --priority=1-4` (0=highest)

> **Important**: Do *NOT* use `bd edit` as it opens an interactive terminal. Always use `bd update` with CLI flags to modify issues.

---

## 🚨 Session Close Protocol

Before concluding your session, you **must** verify:
- [ ] Run quality gates (`go vet ./... && go test -race ./...` / `cargo test` / `swift test` as applicable).
- [ ] Run `bd ready` and `bd close <id1> <id2> ...` to close all completed tasks in batch.
- [ ] Ensure zero incomplete tasks remain in `in_progress` unless actively blocked.

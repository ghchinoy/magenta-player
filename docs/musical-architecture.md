# Overall Musical Architecture (Assistive Ear + Gemma 4 LoRA + Magenta RT2/RT3)

This document summarizes how **`magenta-player`** (`riff-cli`, `rust-player`, `swift-player`, and `mrt2-build`) connects with the sister **`music-specializer`** stack (40 ms Assistive Ear + promoted Gemma 4 `E4B` Path A MLX LoRA) and cloud Gemini escalation (`gemini-helium` / `gemini-4-neon`).

Diagrams are authored in semantic Graphviz DOT and rendered via [Lustrous Graphviz](https://github.com/ghchinoy/graphviz-style) (`theme/lustrous.gvpr`) in light and dark WebP.

## Local-First Pipeline & Real-Time Performance Handoff

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="diagrams/musical-architecture-dark.webp">
  <img alt="Musical Architecture: local-first Assistive Ear, Gemma 4 Path A LoRA, Gemini escalation, and Magenta RT2/RT3 playback" src="diagrams/musical-architecture-light.webp">
</picture>

## Four-Rung Offline Specialization & Zero-LLM Verification Loop

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="diagrams/four-rung-specializer-dark.webp">
  <img alt="Four-Rung Specializer: Corpus v2, Go Control Plane, MLX LoRA Trainer, Zero-LLM Auditors, and 2,000-draw Paired Bootstrap Gate" src="diagrams/four-rung-specializer-light.webp">
</picture>

## Key Integration Entry Points in `magenta-player`

| Workflow | Command | What It Connects |
| :--- | :--- | :--- |
| **Verify local + cloud stack** | `./riff-cli/bin/magenta-riff doctor` | Checks `ffmpeg`, `mrt`, `mrt3_base.mlxfn`, SpectroStream encoder, GenAI auth, `music-specializer`, and promoted Path A LoRA adapter (`path_a_symbolic_2ep`). |
| **Local-first transcribe + export** | `./riff-cli/bin/magenta-riff transcribe clip.wav --backend auto --out-dir ./out --json` | Runs 40 ms Assistive Ear + Gemma 4 `E4B` Path A LoRA (`0.954` blind test), auto-escalates `< 0.78` confidence to Gemini, and exports `.mid`, `.abc`, `.musicxml`, and MRT3 `RiffPlan` JSON. |
| **Condition live MRT2 playback** | `./rust-player/target/release/magenta-rust-player --midi ./out/clip.mid --prompt "warm modal accompaniment"` | Feeds the exported Format 0 PPQN-480 `.mid` (or live CoreMIDI from `ear.ws_bridge`) directly into `magentart::core::RealtimeRunner`. |
| **Generate MRT3 stems & mix** | `./riff-cli/bin/magenta-riff riff clip.wav --plan ./out/clip-plan.json --pick 1 --worker --auto-lufs` | Runs warm `MagentaRTA2AMlxfn` stem generation + 40 ms SpectroStream alignment + 2400 Hz lead-pocket mixing. |

See [`../riff-cli/README.md`](../riff-cli/README.md) and [`mrt2-integration.md`](mrt2-integration.md) for CLI and engine deep-dives.

# `magenta-riff` (`riff-cli/`)

Go CLI orchestrating **Google GenAI SDK** (`google.golang.org/genai`) multimodal music analysis with **Magenta RealTime 3** (`mrt3_base`) audio-to-audio accompaniment, warm Python `MagentaRTA2AMlxfn` section scheduling, FFmpeg 40 ms-aligned EBU R128 LUFS / spectral-pocket mixing, closed-loop Gemini mix QC, and Gemini Omni visual FX prep/stitching.

## Quick Start

```bash
# Install via Homebrew (macOS / Linux)
brew tap ghchinoy/magenta-player https://github.com/ghchinoy/magenta-player
brew install --HEAD magenta-riff

# Or build from monorepo root
make build-riff

# Download & SHA-256 verify the 21 MB Path A v4 MLX LoRA from Hugging Face Hub (+ XDG config)
magenta-riff setup --adapter-only --yes

# Check ffmpeg, Path A LoRA cache, Magenta RT3 weights, and GenAI credentials
magenta-riff doctor

# Bootstrap missing Magenta RT3 codec assets, mrt3_base weights, and XDG config
magenta-riff setup --yes

# Transcribe locally with Assistive Ear + promoted Gemma 4 E4B Path A MLX LoRA
# Exports MRT2-playable .mid, .abc, .musicxml, and MRT3 RiffPlan JSON (with auto Gemini escalation)
./riff-cli/bin/magenta-riff transcribe hum.wav --out-dir ./out --json
./rust-player/target/release/magenta-rust-player --midi ./out/hum.mid --prompt "warm modal accompaniment"

# Analyze an input clip (defaults to --backend auto: local-first + Gemini confidence escalation)
export GEMINI_API_KEY=...   # or export GOOGLE_CLOUD_PROJECT=... for Vertex AI ADC
./riff-cli/bin/magenta-riff analyze input.wav --backend auto --genai-model gemini-helium --limit 3 --out plan.json

# End-to-end single-stem or section-scheduled riff (warm worker + auto-LUFS + closed-loop Gemini mix QC)
./riff-cli/bin/magenta-riff riff clip.mp4 --plan plan.json --pick 1 --worker --auto-lufs --auto-qc

# Multi-stem single-role stacking via one warm worker (e.g. bass throughout + strings swelling at Pass 2)
./riff-cli/bin/magenta-riff stack clip.mp4 --plan plan.json --roles bass,other --auto-pass2 --auto-lufs

# Standalone 40 ms-aligned mixer with EBU R128 LUFS calibration and closed-loop Gemini QC
./riff-cli/bin/magenta-riff mix --original input.wav --stem stem.wav --role bass+other --auto-lufs --auto-qc --out mix.wav

# Prepare upright <=15s chunks for Gemini Omni visual FX and stitch them back with pristine 48 kHz audio
./riff-cli/bin/magenta-riff visual prep clip.mp4 --segment-seconds 13 --out-dir ./visual_work
./riff-cli/bin/magenta-riff visual stitch --segments s1.mp4,s2.mp4,s3.mp4,s4.mp4 --audio mix.wav --out final-fx.mp4
```

## Commands

| Group | Command | Purpose |
| --- | --- | --- |
| Workflow | `transcribe` | Local-first Assistive Ear + Gemma 4 Path A LoRA → MRT2 `.mid`, `.abc`, `.musicxml`, and MRT3 `RiffPlan` (auto Gemini escalation) |
| Workflow | `analyze` | Musical analysis (`--backend auto\|local\|gemini`) emitting `tempo`, `meter`, `key/mode`, `sections[]`, and MRT3 `proposals[]` |
| Workflow | `riff` | End-to-end audio/video riffing (`mrt` CLI or warm embedded Python worker + `--schedule`) |
| Workflow | `stack` | Multi-stem single-role generation (`bass`, `drums`, `other`) via one warm worker + Pass-2 swell fades |
| Workflow | `mix` | 40 ms SpectroStream alignment + midrange EQ lead pocket + `--auto-lufs` + `--auto-qc` |
| Workflow | `visual prep` / `stitch` | Rotation-normalized `<=15s` chunking & lossless-audio remuxing for Gemini Omni visual FX |
| Diagnostics | `doctor` | Preflight checks for `ffmpeg`, `ffprobe`, `mrt`, `mrt3_base.mlxfn`, SpectroStream encoder, and GenAI auth |
| Diagnostics | `setup` | Standalone bootstrap downloading the Hugging Face Path A LoRA (`--adapter-only`), Magenta RT3 assets, and secret-free XDG config |
| Diagnostics | `version` | Print version, commit, build date, and Go runtime metadata (`--json` supported) |

## Configuration

Follows XDG Base Directory priority: `CLI Flag > Env Var (MAGENTA_RIFF_*) > ~/.config/magenta-riff/config.yaml > Defaults`.

| Setting | Env Var | Default |
| --- | --- | --- |
| HF LoRA Adapter Repo | `MAGENTA_RIFF_ADAPTER_REPO` | `GH/gemma-4-e4b-music-theory-mlx` (cached in `~/.cache/magenta-riff/adapters/`) |
| Analysis Backend | `MAGENTA_RIFF_ANALYZE_BACKEND` | `auto` (`local`, `gemini`) |
| Ear Prefilter | `MAGENTA_RIFF_EAR_PREFILTER` | `auto` (`hpss`, `none`) |
| GenAI Model | `MAGENTA_RIFF_GENAI_MODEL` | `gemini-helium` (`gemini-4-neon`, `gemini-4-hydrogen`, `gemini-4-carbon`) |
| GenAI Backend | `MAGENTA_RIFF_GENAI_BACKEND` | `auto` (`gemini-api` or `vertex`) |
| MRT3 Binary | `MAGENTA_RIFF_MRT_BINARY` | Auto-detected `mrt2-build/.venv/bin/mrt` |
| MRT3 Model | `MAGENTA_RIFF_MRT_MODEL` | `mrt3_base` |
| Output Format | `--output json` / `--json` | `text` |
| Disable ANSI | `NO_COLOR` / `MAGENTA_RIFF_NO_TUI` | `false` |

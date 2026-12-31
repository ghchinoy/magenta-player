# Musician-Creator Quickstart & DAW Routing Guide

Turn Voice Memos, hummed melodies, and live studio takes into playable MIDI, sheet music (MusicXML / ABC), and LUFS-balanced Magenta RT3 accompaniment stems on Apple Silicon.

This guide pairs **`magenta-riff`** with the open **21 MB** [`GH/gemma-4-e4b-music-theory-mlx`](https://huggingface.co/GH/gemma-4-e4b-music-theory-mlx) MLX LoRA adapter, `magenta-rust-player`, and **Magenta Swift Player**.

---

## 1. Install `magenta-riff` (macOS / Apple Silicon)

### Via Homebrew

```bash
brew tap ghchinoy/magenta-player https://github.com/ghchinoy/magenta-player
brew install --HEAD magenta-riff
```

Homebrew automatically installs `ffmpeg` and shell completions (`zsh`, `bash`, `fish`).

### Or Build From Source

```bash
git clone https://github.com/ghchinoy/magenta-player.git
cd magenta-player
make build-riff
```

### Bootstrap Config & Download the 21 MB Music Theory LoRA

Fetch and SHA-256 verify [`GH/gemma-4-e4b-music-theory-mlx`](https://huggingface.co/GH/gemma-4-e4b-music-theory-mlx) into `~/.cache/magenta-riff/adapters/` and initialize `~/.config/magenta-riff/config.yaml`:

```bash
magenta-riff setup --adapter-only --yes
magenta-riff doctor
```

> **Optional cloud escalation & MRT3 audio-to-audio stems:**
> - Set `export GEMINI_API_KEY=<your-key>` (or `GOOGLE_CLOUD_PROJECT=<gcp-project>` for Vertex AI) to let `--backend auto` escalate dense polyphonic mixes when local confidence drops below `0.78`.
> - Run `magenta-riff setup --yes` once the upstream Magenta RT3 `mrt` CLI is installed (`make setup`) to download `mrt3_base` accompaniment weights (~`2.5 GB`).

---

## 2. Workflow A: Voice Memo to MIDI, Sheet Music, and Jam Stem

Record a riff, oud/sitar phrase, vocal hook, or guitar motif on your phone (`.m4a`, `.wav`, or `.mp4` video) and run:

```bash
magenta-riff transcribe voice-memo.m4a --out-dir ./session
```

`magenta-riff` outputs four ready-to-use files in `./session/`:

| File | Where to Drop It |
| :--- | :--- |
| **`voice-memo.mid`** | Drag directly onto any MIDI / Software Instrument track in **Logic Pro**, **Ableton Live**, **GarageBand**, or **Reaper**, or feed straight into Magenta RealTime 2 (`--midi`). |
| **`voice-memo.musicxml`** | Open in **MuseScore Studio**, **Dorico**, **Sibelius**, or **Finale** for printable lead sheets with key signature, time signature, and tempo. |
| **`voice-memo.abc`** | Paste into any ABC notation viewer or share in plain text. |
| **`voice-memo-plan.json`** | Structured tonic, mode, meter, chord progression, confidence score, and three tailored Magenta RT3 accompaniment recipes. |

### Turn the Recording Into an Accompaniment Mix

```bash
# Option 1: Feed the extracted MIDI into real-time Magenta RT2 synthesis
./rust-player/target/release/magenta-rust-player play \
  --model ~/Documents/Magenta/magenta-rt-v3/models/mrt2_small/mrt2_small.mlxfn \
  --midi ./session/voice-memo.mid \
  --prompt "warm acoustic upright bass and modal strings"

# Option 2: Generate a 40 ms-aligned, LUFS-balanced Magenta RT3 accompaniment mix
magenta-riff riff voice-memo.m4a \
  --plan ./session/voice-memo-plan.json \
  --pick 1 --worker --auto-lufs
```

### Useful Flags for Musicians

- **`--prefilter auto` (default):** Inspects percussive energy in ~`15 ms` and runs Harmonic-Percussive Source Separation (HPSS) automatically when drums or hand percussion sit behind your melody, while leaving solo acoustic/vocal takes untouched. Override with `--prefilter hpss` or `--prefilter none`.
- **`--backend local`:** Strictly offline local inference with zero cloud calls.
- **`--backend local --no-llm`:** ~`6 ms` deterministic pitch-to-MIDI export when you only want fast note capture.
- **`--escalate-threshold 0.78`:** Raises or lowers the confidence floor for automatic Gemini escalation (e.g. `0.86` for stricter polyphonic routing).

---

## 3. Workflow B: Live 40 ms Mic/Instrument Jamming Into Your DAW or Magenta Players

When streaming live audio through a `40 ms` WebSocket + CoreMIDI bridge (`ws://127.0.0.1:8765`, CoreMIDI virtual port **`Music Specializer Ear`**), you can play any acoustic instrument or sing directly into software synths or real-time Magenta synthesis.

### Connecting to Magenta Players

- **Rust CLI / TUI (`magenta-rust-player`):**
  ```bash
  ./rust-player/target/release/magenta-rust-player play \
    --model ~/Documents/Magenta/magenta-rt-v3/models/mrt2_small/mrt2_small.mlxfn \
    --midi-ws ws://127.0.0.1:8765 \
    --prompt "lush analog synth pads and deep sub bass"
  ```
  The TUI displays a live **`Ear WS`** row showing connection state, received MIDI events, and active notes. Disconnecting automatically sends All-Notes-Off (`CC 123`) so no synth notes hang.
- **Native macOS App (`Magenta Swift Player`, zero Terminal):**
  1. Launch `make run-swift` (or install via `make dmg` / `/Applications/MagentaPlayer.app`).
  2. Click **`Start Mic → MIDI`** (or `⇧⌘L`, or the **`Magenta Ear`** icon in the macOS top menu bar) to publish live 40 ms YIN-tracked MIDI directly to the virtual CoreMIDI source **`Music Specializer Ear`** with zero Python or Terminal required.
  3. Drag and drop any Voice Memo (`.m4a`, `.wav`, `.mp3`) onto the **`Voice Memo → MIDI & Sheet Music`** card (`⇧⌘T`), then drag the generated **`.mid`** or **`.musicxml`** chips straight into Logic Pro, Ableton Live, GarageBand, or MuseScore.
  4. For an external Python bridge, toggle **`Ear Bridge (ws://127.0.0.1:8765)`** in the same window.

### Routing Into macOS DAWs (CoreMIDI)

Once the bridge publishes the virtual CoreMIDI source **`Music Specializer Ear`**, macOS exposes it system-wide with zero IAC Driver setup:

- **Logic Pro:**
  1. Create a **Software Instrument** track and load any synth, piano, or sampler.
  2. In the Track Inspector under **Track → MIDI In Port**, select **`Music Specializer Ear`** (or leave on `All` and record-enable the track).
  3. Click **R** (Record Enable) to hear and record quantized MIDI notes in real time.
- **Ableton Live:**
  1. Open **Settings → Link, Tempo & MIDI**.
  2. Under **MIDI Ports**, enable **Track** next to **`Input: Music Specializer Ear`**.
  3. Create a MIDI track, set **MIDI From** to **`Music Specializer Ear`**, set Monitor to **In** (or arm the track), and drop in any instrument.
- **GarageBand:**
  1. Create a **Software Instrument** track. GarageBand listens to all active CoreMIDI inputs automatically, so notes from **`Music Specializer Ear`** play immediately when the track is selected.
- **MuseScore Studio:**
  1. Open **Preferences → I/O → MIDI Input** and select **`Music Specializer Ear`** for live step-time or real-time note entry.

> **Audio setup tip:** Use headphones while singing or playing into a microphone so playback does not bleed back into the pitch tracker. Set your macOS output device to **48,000 Hz** in **Audio MIDI Setup** for cleanest low-latency playback.

---

## 4. Running the Hugging Face LoRA Standalone

If you want to run the `21 MB` symbolic music-theory specialist directly from Python on Apple Silicon (outside `magenta-riff`), pull and execute the standalone script bundled on Hugging Face:

```bash
uv run --with mlx-vlm --with huggingface_hub python -c '
from huggingface_hub import snapshot_download
print(snapshot_download("GH/gemma-4-e4b-music-theory-mlx"))
'
```

See the full Model Card, `schema.json`, and standalone `example_inference.py` at [huggingface.co/GH/gemma-4-e4b-music-theory-mlx](https://huggingface.co/GH/gemma-4-e4b-music-theory-mlx).

---

## 5. Current Scope & Practical Tips

- **Supported modes (12):** `major`, `minor`, `dorian`, `phrygian`, `lydian`, `mixolydian`, `harmonic_minor`, `hijaz`, `double_harmonic`, `kurd`, `nahawand`, and `bayati` (microtonal neutral-second detection).
- **Supported meters (4):** `4/4`, `6/8`, `3/4`, and `7/8`. Compound asymmetric grooves (`9/8`, `10/8`, `11/8`) and free rubato (Hindustani Alap, solo Taqsim) naturally emit lower confidence so `--backend auto` flags or escalates them.
- **Bass-anchored polyphony:** On busy West African ostinatos (kora, balafon) or jazz standards with moving basslines, monophonic lead tracking recovers the exact parent pitch collection (`89–97%` scale adherence) while occasionally rotating the tonic to a relative mode (e.g., `D Minor` vs. `F Major`). Keep `--backend auto` enabled on dense full-band tracks until dual-stream bass-root tracking lands in `v5`.

"""Warm local JSON-lines worker wrapping MagentaRTSystemA2AMlxfn.

Keeps mrt3_base.mlxfn and SpectroStream encoder warm in unified memory across
multiple generation requests and supports time-varying section schedules via
carried A2AStreamState.

Protocol:
  stdout: newline-delimited JSON responses only (ready banner + per-request results)
  stderr: logging / progress output
  stdin:  newline-delimited JSON requests
"""

from __future__ import annotations

import argparse
import json
import logging
import sys
import time
import traceback
from pathlib import Path

import numpy as np

from magenta_rt import MagentaRTA2AMlxfn, audio
from magenta_rt.mlx.spectrostream.encode import SAMPLE_RATE, load_audio


logging.basicConfig(stream=sys.stderr, level=logging.INFO, force=True)
logger = logging.getLogger("mrt3_worker")


def _emit(payload: dict) -> None:
  sys.stdout.write(json.dumps(payload) + "\n")
  sys.stdout.flush()


def _normalize_schedule(
    total_seconds: float,
    default_role: str | None,
    default_prompt: str,
    schedule: list[dict] | None,
) -> list[dict]:
  """Builds contiguous [start_seconds, end_seconds) segments covering total_seconds."""
  if not schedule:
    return [{
        "start_seconds": 0.0,
        "end_seconds": total_seconds,
        "role": default_role,
        "prompt": default_prompt,
    }]

  ordered = sorted(schedule, key=lambda item: float(item.get("start_seconds", 0.0)))
  segments: list[dict] = []
  cursor = 0.0
  for item in ordered:
    start = max(cursor, float(item.get("start_seconds", cursor)))
    end = min(total_seconds, float(item.get("end_seconds", total_seconds)))
    if start > cursor + 1e-3:
      segments.append({
          "start_seconds": cursor,
          "end_seconds": start,
          "role": default_role,
          "prompt": default_prompt,
      })
    if end > start + 1e-3:
      segments.append({
          "start_seconds": start,
          "end_seconds": end,
          "role": item.get("role", default_role),
          "prompt": item.get("prompt", default_prompt),
      })
      cursor = end
  if cursor < total_seconds - 1e-3:
    segments.append({
        "start_seconds": cursor,
        "end_seconds": total_seconds,
        "role": default_role,
        "prompt": default_prompt,
    })
  return segments


def _handle_generate(mrt: MagentaRTA2AMlxfn, req: dict) -> dict:
  input_audio = req["input_audio"]
  output_audio = req["output_audio"]
  default_role = req.get("role") or None
  default_prompt = req.get("prompt", "")
  temperature = float(req.get("temperature") or 1.0)
  top_k = int(req.get("top_k") or 30)
  cfg_scales = {
      "musiccoca": float(req.get("cfg_musiccoca") or 1.5),
      "audio": float(req.get("cfg_audio") or 0.8),
      "role": float(req.get("cfg_role") or 3.6),
  }
  duration = req.get("duration")

  wav_in = audio.Waveform(load_audio(input_audio), SAMPLE_RATE)
  if duration is not None and float(duration) > 0:
    wav_in = wav_in[: int(float(duration) * SAMPLE_RATE)]

  total_samples = len(wav_in.samples)
  total_seconds = total_samples / float(SAMPLE_RATE)
  segments = _normalize_schedule(
      total_seconds=total_seconds,
      default_role=default_role,
      default_prompt=default_prompt,
      schedule=req.get("schedule"),
  )

  # Cache MusicCoCa embeddings per unique prompt in this request.
  style_cache: dict[str, object] = {}
  for seg in segments:
    seg_prompt = seg.get("prompt", "")
    if seg_prompt and seg_prompt not in style_cache:
      style_cache[seg_prompt] = mrt.embed_style(seg_prompt, use_mapper=True)

  start_time = time.time()
  state = None
  out_chunks: list[np.ndarray] = []

  for seg in segments:
    start_idx = max(0, int(round(seg["start_seconds"] * SAMPLE_RATE)))
    end_idx = min(total_samples, int(round(seg["end_seconds"] * SAMPLE_RATE)))
    if end_idx <= start_idx:
      continue
    chunk = audio.Waveform(wav_in.samples[start_idx:end_idx], SAMPLE_RATE)
    seg_prompt = seg.get("prompt", "")
    seg_role = seg.get("role") or None
    seg_style = style_cache.get(seg_prompt) if seg_prompt else None

    wav_out, state = mrt.generate(
        chunk,
        style=seg_style,
        role=seg_role,
        cfg_scales=cfg_scales,
        temperature=temperature,
        top_k=top_k,
        state=state,
    )
    if len(wav_out.samples) > 0:
      out_chunks.append(wav_out.samples)

  elapsed = time.time() - start_time
  frames = state.frames_generated if state is not None else 0
  ms_per_step = (elapsed / frames) * 1000.0 if frames > 0 else 0.0

  if out_chunks:
    full_samples = np.concatenate(out_chunks, axis=0)
  else:
    full_samples = np.zeros((0, 2), dtype=np.float32)

  out_path = Path(output_audio)
  out_path.parent.mkdir(parents=True, exist_ok=True)
  audio.Waveform(full_samples, SAMPLE_RATE).write(str(out_path))

  return {
      "ok": True,
      "output_audio": str(out_path),
      "frames": frames,
      "elapsed_seconds": round(elapsed, 3),
      "ms_per_step": round(ms_per_step, 2),
      "segments_rendered": len(segments),
  }


def main() -> None:
  parser = argparse.ArgumentParser(description="Warm Magenta RT3 A2A JSON-lines worker")
  parser.add_argument("--model", default="mrt3_base", help="MRT3 model variant name")
  parser.add_argument("--mlxfn-name", default=None, help="Optional mlxfn directory name override")
  args = parser.parse_args()

  load_start = time.time()
  mrt = MagentaRTA2AMlxfn(
      size=args.model,
      mlxfn_name=args.mlxfn_name,
      temperature=1.0,
      top_k=30,
      cfg_scales={"musiccoca": 1.5, "audio": 0.8, "role": 3.6},
  )
  warmup_sec = round(time.time() - load_start, 3)
  _emit({
      "status": "ready",
      "model": args.model,
      "warmup_seconds": warmup_sec,
  })

  for raw_line in sys.stdin:
    line = raw_line.strip()
    if not line:
      continue
    try:
      req = json.loads(line)
      cmd = req.get("cmd", "generate")
      if cmd == "quit":
        _emit({"ok": True, "status": "bye"})
        break
      if cmd == "ping":
        _emit({"ok": True, "status": "pong"})
        continue
      if cmd != "generate":
        _emit({"ok": False, "error": f"unknown command: {cmd}"})
        continue
      _emit(_handle_generate(mrt, req))
    except Exception as exc:  # noqa: BLE001
      logger.error("Request failed: %s\n%s", exc, traceback.format_exc())
      _emit({"ok": False, "error": str(exc)})


if __name__ == "__main__":
  main()

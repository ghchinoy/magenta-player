//! Zero-dependency Standard MIDI File (SMF Format 0 & 1) parser and real-time
//! note scheduler for Magenta RealTime 2 note conditioning (`set_note_on` / `set_note_off`).
//!
//! Designed to feed `.mid` files (from DAWs, example motifs, or `music-specializer`)
//! directly into `magentart::core::RealtimeRunner` on a dedicated background thread,
//! with lock-free active-note tracking for the TUI and guaranteed note-off cleanup on stop.

use crate::ffi::ffi::RealtimeRunnerBridge;
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

/// Standard default MIDI tempo: 120 BPM = 500,000 microseconds per quarter note.
const DEFAULT_US_PER_QUARTER: u32 = 500_000;

/// Options controlling how a Standard MIDI File is interpreted during playback.
#[derive(Debug, Clone)]
pub struct MidiLoadOptions {
    /// Transpose all pitches by this many semitones (notes outside 0..=127 are dropped).
    pub transpose: i8,
    /// Tempo multiplier (1.0 = file tempo, 0.5 = half speed, 2.0 = double speed).
    pub tempo_scale: f64,
    /// Optional 1-indexed MIDI channel filter (1..=16). When `None`, all melodic
    /// channels are included and GM percussion channel 10 is skipped unless it is
    /// the only channel present in the file.
    pub channel: Option<u8>,
}

impl Default for MidiLoadOptions {
    fn default() -> Self {
        Self {
            transpose: 0,
            tempo_scale: 1.0,
            channel: None,
        }
    }
}

/// Whether a scheduled MIDI event starts or releases a note.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NoteEventKind {
    Off,
    On,
}

/// A single timestamped note event in playback time (microseconds from sequence start).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ScheduledNoteEvent {
    pub time_us: u64,
    pub note: u8,
    pub kind: NoteEventKind,
}

/// Parsed, tempo-integrated, playback-ready MIDI note sequence.
#[derive(Debug, Clone)]
pub struct MidiSequence {
    pub display_name: String,
    pub initial_bpm: f64,
    pub duration_us: u64,
    pub note_on_count: usize,
    pub events: Vec<ScheduledNoteEvent>,
}

impl MidiSequence {
    /// Duration of the sequence in seconds.
    pub fn duration_secs(&self) -> f64 {
        self.duration_us as f64 / 1_000_000.0
    }
}

/// Lock-free live playback state shared between the MIDI scheduler thread and the TUI.
pub struct MidiLiveState {
    pub display_name: String,
    pub looping: bool,
    /// Two 64-bit bitmasks representing currently held MIDI notes 0..64 and 64..128.
    held_low: AtomicU64,
    held_high: AtomicU64,
    loop_count: AtomicU32,
    finished: AtomicBool,
}

impl MidiLiveState {
    fn new(display_name: String, looping: bool) -> Self {
        Self {
            display_name,
            looping,
            held_low: AtomicU64::new(0),
            held_high: AtomicU64::new(0),
            loop_count: AtomicU32::new(1),
            finished: AtomicBool::new(false),
        }
    }

    fn set_held(&self, note: u8, on: bool) {
        if note < 64 {
            let bit = 1u64 << note;
            if on {
                self.held_low.fetch_or(bit, Ordering::Relaxed);
            } else {
                self.held_low.fetch_and(!bit, Ordering::Relaxed);
            }
        } else if note < 128 {
            let bit = 1u64 << (note - 64);
            if on {
                self.held_high.fetch_or(bit, Ordering::Relaxed);
            } else {
                self.held_high.fetch_and(!bit, Ordering::Relaxed);
            }
        }
    }

    fn clear_all(&self) {
        self.held_low.store(0, Ordering::Relaxed);
        self.held_high.store(0, Ordering::Relaxed);
    }

    /// Returns a sorted list of currently held MIDI note numbers.
    pub fn active_notes(&self) -> Vec<u8> {
        let low = self.held_low.load(Ordering::Relaxed);
        let high = self.held_high.load(Ordering::Relaxed);
        let mut notes = Vec::new();
        for i in 0..64u8 {
            if (low & (1u64 << i)) != 0 {
                notes.push(i);
            }
        }
        for i in 0..64u8 {
            if (high & (1u64 << i)) != 0 {
                notes.push(i + 64);
            }
        }
        notes
    }

    /// Current 1-based loop iteration number.
    pub fn loop_number(&self) -> u32 {
        self.loop_count.load(Ordering::Relaxed)
    }

    /// Whether a non-looping MIDI sequence has finished playing.
    pub fn is_finished(&self) -> bool {
        self.finished.load(Ordering::Relaxed)
    }

    /// Formats currently held notes as compact pitch names (e.g. "D4 F#4 A4").
    pub fn active_notes_display(&self) -> String {
        let notes = self.active_notes();
        if notes.is_empty() {
            return if self.is_finished() {
                "done".to_string()
            } else {
                "(rest)".to_string()
            };
        }
        notes
            .into_iter()
            .take(8)
            .map(midi_note_name)
            .collect::<Vec<_>>()
            .join(" ")
    }
}

/// Converts a MIDI note number (0..=127) to standard scientific pitch notation (C4 = 60).
pub fn midi_note_name(note: u8) -> String {
    const NAMES: [&str; 12] = [
        "C", "C#", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B",
    ];
    let pc = (note % 12) as usize;
    let octave = (note as i32 / 12) - 1;
    format!("{}{}", NAMES[pc], octave)
}

/// Handle to a running MIDI scheduler thread. Dropping the handle stops the
/// thread and releases every held note in the C++ engine.
pub struct MidiPlayerHandle {
    stop_flag: Arc<AtomicBool>,
    restart_flag: Arc<AtomicBool>,
    live_state: Arc<MidiLiveState>,
    join_handle: Option<JoinHandle<()>>,
}

impl MidiPlayerHandle {
    /// Returns the shared lock-free live state for TUI display.
    pub fn live_state(&self) -> Arc<MidiLiveState> {
        Arc::clone(&self.live_state)
    }

    /// Signals the scheduler to release active notes and restart from t = 0.
    pub fn restart(&self) {
        self.restart_flag.store(true, Ordering::Release);
    }

    /// Stops playback cleanly and waits for the scheduler thread to release all notes.
    pub fn stop(mut self) {
        self.stop_inner();
    }

    fn stop_inner(&mut self) {
        self.stop_flag.store(true, Ordering::Release);
        if let Some(handle) = self.join_handle.take() {
            let _ = handle.join();
        }
    }
}

impl Drop for MidiPlayerHandle {
    fn drop(&mut self) {
        self.stop_inner();
    }
}

/// Loads and parses a Standard MIDI File (`.mid`) from disk.
pub fn load_midi_file(path: &Path, opts: &MidiLoadOptions) -> Result<MidiSequence, String> {
    let bytes = std::fs::read(path)
        .map_err(|e| format!("Failed to read MIDI file '{}': {}", path.display(), e))?;
    let display_name = path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("midi")
        .to_string();
    parse_smf(&bytes, display_name, opts)
}

/// Raw tick-based note event prior to tempo integration.
#[derive(Debug, Clone, Copy)]
struct RawNoteEvent {
    tick: u64,
    channel: u8, // 0..=15
    note: u8,
    kind: NoteEventKind,
}

/// Tempo change event at an absolute tick position.
#[derive(Debug, Clone, Copy)]
struct TempoChange {
    tick: u64,
    us_per_quarter: u32,
}

/// Parses raw SMF Format 0 or Format 1 bytes into a playback-ready `MidiSequence`.
pub fn parse_smf(
    data: &[u8],
    display_name: String,
    opts: &MidiLoadOptions,
) -> Result<MidiSequence, String> {
    if !(opts.tempo_scale.is_finite() && opts.tempo_scale > 0.0) {
        return Err(format!(
            "Invalid --midi-tempo value ({}): must be a finite positive number",
            opts.tempo_scale
        ));
    }
    if let Some(ch) = opts.channel {
        if !(1..=16).contains(&ch) {
            return Err(format!(
                "Invalid --midi-channel value ({}): must be between 1 and 16",
                ch
            ));
        }
    }

    if data.len() < 14 || &data[0..4] != b"MThd" {
        return Err("Not a valid Standard MIDI File (missing MThd header)".to_string());
    }
    let header_len = read_be_u32(&data[4..8]) as usize;
    if header_len < 6 || 8 + header_len > data.len() {
        return Err("Truncated or invalid MThd header length".to_string());
    }

    let format = read_be_u16(&data[8..10]);
    let num_tracks = read_be_u16(&data[10..12]);
    let division = read_be_u16(&data[12..14]);

    if format > 1 {
        return Err(format!(
            "Unsupported SMF format {} (only Format 0 and Format 1 are supported)",
            format
        ));
    }
    if (division & 0x8000) != 0 {
        return Err("SMPTE timecode MIDI division is not supported (expected PPQN)".to_string());
    }
    let ppqn = division as u64;
    if ppqn == 0 {
        return Err("Invalid MIDI header: ticks per quarter note (PPQN) is 0".to_string());
    }

    let mut pos = 8 + header_len;
    let mut tracks_parsed = 0u16;
    let mut raw_notes: Vec<RawNoteEvent> = Vec::new();
    let mut tempo_changes: Vec<TempoChange> = Vec::new();
    let mut max_tick: u64 = 0;

    while pos + 8 <= data.len() && tracks_parsed < num_tracks {
        let chunk_id = &data[pos..pos + 4];
        let chunk_len = read_be_u32(&data[pos + 4..pos + 8]) as usize;
        pos += 8;
        if pos + chunk_len > data.len() {
            return Err(format!(
                "Truncated MIDI chunk {:?} (expected {} bytes, {} remaining)",
                String::from_utf8_lossy(chunk_id),
                chunk_len,
                data.len().saturating_sub(pos)
            ));
        }
        let chunk = &data[pos..pos + chunk_len];
        pos += chunk_len;

        if chunk_id == b"MTrk" {
            let track_end = parse_track(chunk, &mut raw_notes, &mut tempo_changes)?;
            max_tick = max_tick.max(track_end);
            tracks_parsed += 1;
        }
    }

    // Channel filtering:
    // - Explicit --midi-channel selects only that 1-indexed channel.
    // - Otherwise, skip GM percussion channel 10 (0-indexed 9) if melodic channels exist.
    let has_non_percussion = raw_notes.iter().any(|e| e.channel != 9);
    let filtered_notes: Vec<RawNoteEvent> = raw_notes
        .into_iter()
        .filter(|e| match opts.channel {
            Some(ch) => e.channel == ch - 1,
            None => !has_non_percussion || e.channel != 9,
        })
        .collect();

    // Build sorted, deduplicated tempo map starting at tick 0.
    tempo_changes.sort_by_key(|t| t.tick);
    let mut tempo_map: Vec<TempoChange> = Vec::new();
    for tc in tempo_changes {
        if tc.us_per_quarter == 0 {
            continue;
        }
        if let Some(last) = tempo_map.last_mut() {
            if last.tick == tc.tick {
                last.us_per_quarter = tc.us_per_quarter;
                continue;
            }
        }
        tempo_map.push(tc);
    }
    if tempo_map.first().map(|t| t.tick != 0).unwrap_or(true) {
        tempo_map.insert(
            0,
            TempoChange {
                tick: 0,
                us_per_quarter: DEFAULT_US_PER_QUARTER,
            },
        );
    }

    let initial_bpm = (60_000_000.0 / tempo_map[0].us_per_quarter as f64) * opts.tempo_scale;

    let mut events: Vec<ScheduledNoteEvent> = Vec::with_capacity(filtered_notes.len());
    let mut note_on_count = 0usize;

    for raw in filtered_notes {
        let shifted = raw.note as i16 + opts.transpose as i16;
        if !(0..=127).contains(&shifted) {
            continue;
        }
        let time_us = ticks_to_us(raw.tick, ppqn, &tempo_map, opts.tempo_scale);
        if raw.kind == NoteEventKind::On {
            note_on_count += 1;
        }
        events.push(ScheduledNoteEvent {
            time_us,
            note: shifted as u8,
            kind: raw.kind,
        });
    }

    // Sort chronologically; when Note Off and Note On share a timestamp, emit Off
    // first so repeated/legato notes re-trigger cleanly.
    events.sort_by_key(|e| (e.time_us, matches!(e.kind, NoteEventKind::On), e.note));

    let duration_us = ticks_to_us(max_tick, ppqn, &tempo_map, opts.tempo_scale)
        .max(events.last().map(|e| e.time_us).unwrap_or(0));

    if note_on_count == 0 {
        return Err("MIDI file contains no playable note events after filtering".to_string());
    }

    Ok(MidiSequence {
        display_name,
        initial_bpm,
        duration_us,
        note_on_count,
        events,
    })
}

fn parse_track(
    track: &[u8],
    raw_notes: &mut Vec<RawNoteEvent>,
    tempo_changes: &mut Vec<TempoChange>,
) -> Result<u64, String> {
    let mut idx = 0usize;
    let mut abs_tick = 0u64;
    let mut running_status: Option<u8> = None;

    while idx < track.len() {
        let delta = read_vlq(track, &mut idx)?;
        abs_tick = abs_tick.saturating_add(delta as u64);

        if idx >= track.len() {
            break;
        }

        let byte = track[idx];
        let status = if (byte & 0x80) != 0 {
            idx += 1;
            if byte < 0xF0 {
                running_status = Some(byte);
            } else if byte == 0xF0 || byte == 0xF7 {
                running_status = None;
            }
            byte
        } else {
            running_status.ok_or_else(|| {
                format!(
                    "MIDI data byte 0x{:02X} without prior running status at offset {}",
                    byte, idx
                )
            })?
        };

        match status & 0xF0 {
            0x80 => {
                // Note Off: 2 data bytes (note, velocity)
                let note = read_byte(track, &mut idx)? & 0x7F;
                let _vel = read_byte(track, &mut idx)?;
                raw_notes.push(RawNoteEvent {
                    tick: abs_tick,
                    channel: status & 0x0F,
                    note,
                    kind: NoteEventKind::Off,
                });
            }
            0x90 => {
                // Note On: velocity == 0 is treated as Note Off per SMF spec.
                let note = read_byte(track, &mut idx)? & 0x7F;
                let vel = read_byte(track, &mut idx)? & 0x7F;
                raw_notes.push(RawNoteEvent {
                    tick: abs_tick,
                    channel: status & 0x0F,
                    note,
                    kind: if vel == 0 {
                        NoteEventKind::Off
                    } else {
                        NoteEventKind::On
                    },
                });
            }
            0xA0 | 0xB0 | 0xE0 => {
                // Poly pressure, Control Change, Pitch Bend: 2 data bytes
                let _ = read_byte(track, &mut idx)?;
                let _ = read_byte(track, &mut idx)?;
            }
            0xC0 | 0xD0 => {
                // Program Change, Channel Pressure: 1 data byte
                let _ = read_byte(track, &mut idx)?;
            }
            0xF0 => match status {
                0xF0 | 0xF7 => {
                    let sysex_len = read_vlq(track, &mut idx)? as usize;
                    if idx + sysex_len > track.len() {
                        return Err("Truncated SysEx event in MIDI track".to_string());
                    }
                    idx += sysex_len;
                }
                0xFF => {
                    let meta_type = read_byte(track, &mut idx)?;
                    let meta_len = read_vlq(track, &mut idx)? as usize;
                    if idx + meta_len > track.len() {
                        return Err("Truncated Meta event in MIDI track".to_string());
                    }
                    let meta_data = &track[idx..idx + meta_len];
                    idx += meta_len;

                    if meta_type == 0x51 && meta_len == 3 {
                        let us = ((meta_data[0] as u32) << 16)
                            | ((meta_data[1] as u32) << 8)
                            | (meta_data[2] as u32);
                        tempo_changes.push(TempoChange {
                            tick: abs_tick,
                            us_per_quarter: us,
                        });
                    } else if meta_type == 0x2F {
                        // End of Track
                        break;
                    }
                }
                _ => {
                    return Err(format!(
                        "Unsupported MIDI system status byte 0x{:02X}",
                        status
                    ));
                }
            },
            _ => unreachable!(),
        }
    }

    Ok(abs_tick)
}

fn ticks_to_us(target_tick: u64, ppqn: u64, tempo_map: &[TempoChange], tempo_scale: f64) -> u64 {
    let mut total_us = 0.0f64;
    let mut prev_tick = 0u64;
    let mut current_us_per_q = tempo_map[0].us_per_quarter as f64;

    for tc in tempo_map.iter().skip(1) {
        if tc.tick >= target_tick {
            break;
        }
        let delta = (tc.tick - prev_tick) as f64;
        total_us += (delta / ppqn as f64) * current_us_per_q;
        prev_tick = tc.tick;
        current_us_per_q = tc.us_per_quarter as f64;
    }

    let rem = (target_tick.saturating_sub(prev_tick)) as f64;
    total_us += (rem / ppqn as f64) * current_us_per_q;

    (total_us / tempo_scale).round().max(0.0) as u64
}

fn read_be_u16(bytes: &[u8]) -> u16 {
    u16::from_be_bytes([bytes[0], bytes[1]])
}

fn read_be_u32(bytes: &[u8]) -> u32 {
    u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]])
}

fn read_byte(data: &[u8], idx: &mut usize) -> Result<u8, String> {
    if *idx >= data.len() {
        return Err("Unexpected end of MIDI track data".to_string());
    }
    let b = data[*idx];
    *idx += 1;
    Ok(b)
}

fn read_vlq(data: &[u8], idx: &mut usize) -> Result<u32, String> {
    let mut val = 0u32;
    for _ in 0..4 {
        let b = read_byte(data, idx)?;
        val = (val << 7) | (b & 0x7F) as u32;
        if (b & 0x80) == 0 {
            return Ok(val);
        }
    }
    Err("Invalid MIDI variable-length quantity (exceeds 4 bytes)".to_string())
}

/// Spawns the background MIDI playback thread that drives `set_note_on` and
/// `set_note_off` on `runner` in real time.
pub fn spawn_midi_player(
    runner: Arc<cxx::UniquePtr<RealtimeRunnerBridge>>,
    sequence: MidiSequence,
    looping: bool,
) -> MidiPlayerHandle {
    let stop_flag = Arc::new(AtomicBool::new(false));
    let restart_flag = Arc::new(AtomicBool::new(false));
    let live_state = Arc::new(MidiLiveState::new(sequence.display_name.clone(), looping));

    let stop_clone = Arc::clone(&stop_flag);
    let restart_clone = Arc::clone(&restart_flag);
    let state_clone = Arc::clone(&live_state);

    let join_handle = thread::Builder::new()
        .name("mrt2-midi-scheduler".to_string())
        .spawn(move || {
            run_scheduler_loop(
                &runner,
                &sequence,
                looping,
                &stop_clone,
                &restart_clone,
                &state_clone,
            );
        })
        .expect("Failed to spawn MIDI scheduler thread");

    MidiPlayerHandle {
        stop_flag,
        restart_flag,
        live_state,
        join_handle: Some(join_handle),
    }
}

fn release_all_held(
    runner: &cxx::UniquePtr<RealtimeRunnerBridge>,
    held: &mut [u16; 128],
    live_state: &MidiLiveState,
) {
    for (note, count) in held.iter_mut().enumerate() {
        if *count > 0 {
            runner.set_note_off(note as u8);
            *count = 0;
        }
    }
    live_state.clear_all();
}

fn wait_until_or_interrupt(
    target: Instant,
    stop_flag: &AtomicBool,
    restart_flag: &AtomicBool,
) -> bool {
    loop {
        if stop_flag.load(Ordering::Acquire) || restart_flag.load(Ordering::Acquire) {
            return false;
        }
        let now = Instant::now();
        if now >= target {
            return true;
        }
        let remaining = target - now;
        thread::sleep(remaining.min(Duration::from_millis(5)));
    }
}

fn run_scheduler_loop(
    runner: &cxx::UniquePtr<RealtimeRunnerBridge>,
    sequence: &MidiSequence,
    looping: bool,
    stop_flag: &AtomicBool,
    restart_flag: &AtomicBool,
    live_state: &MidiLiveState,
) {
    let mut held = [0u16; 128];
    let mut loop_num = 1u32;

    'outer: loop {
        if stop_flag.load(Ordering::Acquire) {
            break;
        }
        restart_flag.store(false, Ordering::Release);
        live_state.loop_count.store(loop_num, Ordering::Relaxed);
        let loop_start = Instant::now();

        for ev in &sequence.events {
            let target = loop_start + Duration::from_micros(ev.time_us);
            if !wait_until_or_interrupt(target, stop_flag, restart_flag) {
                release_all_held(runner, &mut held, live_state);
                if stop_flag.load(Ordering::Acquire) {
                    break 'outer;
                }
                // Restart requested: begin fresh from loop 1.
                loop_num = 1;
                continue 'outer;
            }

            let idx = ev.note as usize;
            match ev.kind {
                NoteEventKind::On => {
                    held[idx] = held[idx].saturating_add(1);
                    runner.set_note_on(ev.note);
                    live_state.set_held(ev.note, true);
                }
                NoteEventKind::Off => {
                    if held[idx] > 0 {
                        held[idx] -= 1;
                    }
                    if held[idx] == 0 {
                        runner.set_note_off(ev.note);
                        live_state.set_held(ev.note, false);
                    }
                }
            }
        }

        // Wait until the full declared track duration finishes before looping or ending.
        let end_target = loop_start + Duration::from_micros(sequence.duration_us);
        if !wait_until_or_interrupt(end_target, stop_flag, restart_flag) {
            release_all_held(runner, &mut held, live_state);
            if stop_flag.load(Ordering::Acquire) {
                break 'outer;
            }
            loop_num = 1;
            continue 'outer;
        }

        release_all_held(runner, &mut held, live_state);

        if !looping {
            live_state.finished.store(true, Ordering::Release);
            // Keep waiting so a TUI reset (`r`) can still replay the file if desired.
            while !stop_flag.load(Ordering::Acquire) {
                if restart_flag.swap(false, Ordering::AcqRel) {
                    live_state.finished.store(false, Ordering::Release);
                    loop_num = 1;
                    continue 'outer;
                }
                thread::sleep(Duration::from_millis(20));
            }
            break;
        }

        loop_num = loop_num.saturating_add(1);
    }

    release_all_held(runner, &mut held, live_state);
}

#[cfg(test)]
mod tests {
    use super::*;

    fn push_vlq(buf: &mut Vec<u8>, mut val: u32) {
        let mut bytes = [0u8; 4];
        let mut count = 0usize;
        bytes[count] = (val & 0x7F) as u8;
        count += 1;
        val >>= 7;
        while val > 0 {
            bytes[count] = ((val & 0x7F) as u8) | 0x80;
            count += 1;
            val >>= 7;
        }
        for i in (0..count).rev() {
            buf.push(bytes[i]);
        }
    }

    fn build_smf(format: u16, ppqn: u16, tracks: &[Vec<u8>]) -> Vec<u8> {
        let mut out = Vec::new();
        out.extend_from_slice(b"MThd");
        out.extend_from_slice(&6u32.to_be_bytes());
        out.extend_from_slice(&format.to_be_bytes());
        out.extend_from_slice(&(tracks.len() as u16).to_be_bytes());
        out.extend_from_slice(&ppqn.to_be_bytes());
        for t in tracks {
            out.extend_from_slice(b"MTrk");
            out.extend_from_slice(&(t.len() as u32).to_be_bytes());
            out.extend_from_slice(t);
        }
        out
    }

    #[test]
    fn parses_format0_with_running_status_and_velocity_zero_off() {
        // 480 PPQN, default 120 BPM (500,000 us per quarter note).
        let mut trk = Vec::new();
        // t=0: Note On C4 (60) vel 100
        push_vlq(&mut trk, 0);
        trk.extend_from_slice(&[0x90, 60, 100]);
        // t=480 (0.5s): running status velocity 0 -> Note Off C4
        push_vlq(&mut trk, 480);
        trk.extend_from_slice(&[60, 0]);
        // t=480 (0.5s): running status Note On E4 (64) vel 90
        push_vlq(&mut trk, 0);
        trk.extend_from_slice(&[64, 90]);
        // t=960 (1.0s): explicit Note Off E4
        push_vlq(&mut trk, 480);
        trk.extend_from_slice(&[0x80, 64, 0]);
        // End of track
        push_vlq(&mut trk, 0);
        trk.extend_from_slice(&[0xFF, 0x2F, 0x00]);

        let bytes = build_smf(0, 480, &[trk]);
        let seq = parse_smf(&bytes, "test.mid".to_string(), &MidiLoadOptions::default())
            .expect("should parse Format 0 SMF");

        assert_eq!(seq.note_on_count, 2);
        assert!((seq.initial_bpm - 120.0).abs() < 0.01);
        assert_eq!(seq.duration_us, 1_000_000);
        assert_eq!(seq.events.len(), 4);
        assert_eq!(
            seq.events[0],
            ScheduledNoteEvent {
                time_us: 0,
                note: 60,
                kind: NoteEventKind::On
            }
        );
        // Off comes before On at the same timestamp (500,000 us)
        assert_eq!(
            seq.events[1],
            ScheduledNoteEvent {
                time_us: 500_000,
                note: 60,
                kind: NoteEventKind::Off
            }
        );
        assert_eq!(
            seq.events[2],
            ScheduledNoteEvent {
                time_us: 500_000,
                note: 64,
                kind: NoteEventKind::On
            }
        );
        assert_eq!(
            seq.events[3],
            ScheduledNoteEvent {
                time_us: 1_000_000,
                note: 64,
                kind: NoteEventKind::Off
            }
        );
    }

    #[test]
    fn parses_format1_tempo_change_transpose_and_drum_channel_filter() {
        // Track 0: tempo 60 BPM (1,000,000 us/q) at t=0, then 120 BPM (500,000 us/q) at t=480.
        let mut t0 = Vec::new();
        push_vlq(&mut t0, 0);
        t0.extend_from_slice(&[0xFF, 0x51, 0x03, 0x0F, 0x42, 0x40]); // 1,000,000 us
        push_vlq(&mut t0, 480);
        t0.extend_from_slice(&[0xFF, 0x51, 0x03, 0x07, 0xA1, 0x20]); // 500,000 us
        push_vlq(&mut t0, 0);
        t0.extend_from_slice(&[0xFF, 0x2F, 0x00]);

        // Track 1: melodic note on ch 1 (status 0x90) at t=0..960
        let mut t1 = Vec::new();
        push_vlq(&mut t1, 0);
        t1.extend_from_slice(&[0x90, 62, 100]); // D4
        push_vlq(&mut t1, 960); // 1.0s + 0.5s = 1.5s
        t1.extend_from_slice(&[0x80, 62, 0]);
        push_vlq(&mut t1, 0);
        t1.extend_from_slice(&[0xFF, 0x2F, 0x00]);

        // Track 2: GM drum track on ch 10 (status 0x99) — should be skipped automatically
        let mut t2 = Vec::new();
        push_vlq(&mut t2, 0);
        t2.extend_from_slice(&[0x99, 36, 110]);
        push_vlq(&mut t2, 240);
        t2.extend_from_slice(&[0x89, 36, 0]);
        push_vlq(&mut t2, 0);
        t2.extend_from_slice(&[0xFF, 0x2F, 0x00]);

        let bytes = build_smf(1, 480, &[t0, t1, t2]);
        let opts = MidiLoadOptions {
            transpose: 2,     // D4 (62) -> E4 (64)
            tempo_scale: 2.0, // double speed -> 1.5s becomes 0.75s
            channel: None,
        };
        let seq =
            parse_smf(&bytes, "multi.mid".to_string(), &opts).expect("should parse Format 1 SMF");

        assert_eq!(seq.note_on_count, 1);
        assert!((seq.initial_bpm - 120.0).abs() < 0.01); // 60 BPM * 2.0
        assert_eq!(seq.events[0].note, 64);
        assert_eq!(seq.events[1].time_us, 750_000);
    }

    #[test]
    fn rejects_invalid_header() {
        let err = parse_smf(
            b"NOT_MIDI_DATA_AT_ALL",
            "bad.mid".to_string(),
            &MidiLoadOptions::default(),
        )
        .unwrap_err();
        assert!(err.contains("MThd"));
    }

    #[test]
    fn formats_midi_note_names() {
        assert_eq!(midi_note_name(60), "C4");
        assert_eq!(midi_note_name(62), "D4");
        assert_eq!(midi_note_name(63), "Eb4");
        assert_eq!(midi_note_name(66), "F#4");
    }

    #[test]
    fn parses_bundled_example_midi_files() {
        let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("examples/midi");
        for name in ["d-hijaz-carol.mid", "jazz-ii-v-i.mid"] {
            let seq = load_midi_file(&dir.join(name), &MidiLoadOptions::default())
                .unwrap_or_else(|e| panic!("failed to parse example {}: {}", name, e));
            assert!(seq.note_on_count >= 10, "{} should have >= 10 notes", name);
            assert!(seq.duration_secs() >= 7.0, "{} should be >= 7s long", name);
        }
    }
}

//! Zero-dependency RFC 6455 WebSocket MIDI client for `music-specializer`'s
//! 40 ms Audio-to-MIDI bridge (`python -m ear.ws_bridge serve`, default
//! `ws://127.0.0.1:8765`).
//!
//! Connects to the localhost bridge, sends `{"type":"subscribe"}`, decodes
//! incoming JSON `midi_event` frames (`midi_bytes: [status, note, velocity]`),
//! and drives `RealtimeRunnerBridge::set_note_on` / `set_note_off` on a
//! dedicated background thread with lock-free TUI state and guaranteed
//! all-notes-off cleanup on disconnect or stop.

use crate::ffi::ffi::RealtimeRunnerBridge;
use crate::midi::midi_note_name;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

/// Parsed `ws://host:port/path` endpoint for the localhost Ear bridge.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WsEndpoint {
    pub uri: String,
    pub host: String,
    pub port: u16,
    pub path: String,
}

impl WsEndpoint {
    /// Parses a `ws://` URI (e.g. `ws://127.0.0.1:8765` or `ws://localhost:8765/midi`).
    pub fn parse(raw: &str) -> Result<Self, String> {
        let trimmed = raw.trim();
        let rest = trimmed.strip_prefix("ws://").ok_or_else(|| {
            format!(
                "Invalid --midi-ws URI '{}': must start with ws:// (e.g. ws://127.0.0.1:8765)",
                raw
            )
        })?;
        if rest.is_empty() {
            return Err("Invalid --midi-ws URI: missing host".to_string());
        }
        let (authority, path) = match rest.find('/') {
            Some(idx) => (&rest[..idx], rest[idx..].to_string()),
            None => (rest, "/".to_string()),
        };
        if authority.is_empty() {
            return Err(format!("Invalid --midi-ws URI '{}': empty host", raw));
        }

        let (host, port) = if let Some(bracket_end) = authority.find(']') {
            // IPv6 literal like [::1]:8765
            if !authority.starts_with('[') {
                return Err(format!("Invalid --midi-ws authority '{}'", authority));
            }
            let h = authority[1..bracket_end].to_string();
            let after = &authority[bracket_end + 1..];
            let p = if after.is_empty() {
                80u16
            } else if let Some(port_str) = after.strip_prefix(':') {
                port_str
                    .parse::<u16>()
                    .map_err(|_| format!("Invalid port '{}' in --midi-ws URI", port_str))?
            } else {
                return Err(format!("Invalid --midi-ws authority '{}'", authority));
            };
            (h, p)
        } else if let Some(colon) = authority.rfind(':') {
            let h = authority[..colon].to_string();
            let port_str = &authority[colon + 1..];
            let p = port_str
                .parse::<u16>()
                .map_err(|_| format!("Invalid port '{}' in --midi-ws URI", port_str))?;
            (h, p)
        } else {
            (authority.to_string(), 80u16)
        };

        if host.is_empty() {
            return Err(format!("Invalid --midi-ws URI '{}': empty host", raw));
        }

        Ok(Self {
            uri: trimmed.to_string(),
            host,
            port,
            path,
        })
    }

    pub fn host_header(&self) -> String {
        if self.host.contains(':') {
            format!("[{}]:{}", self.host, self.port)
        } else {
            format!("{}:{}", self.host, self.port)
        }
    }
}

/// Options filtering live WebSocket MIDI note events.
#[derive(Debug, Clone, Copy, Default)]
pub struct WsMidiOptions {
    pub transpose: i8,
    /// Optional 1-indexed MIDI channel filter (1..=16).
    pub channel: Option<u8>,
}

/// Normalized action parsed from a `music-specializer` WebSocket JSON message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WsMidiAction {
    Ready { midi_port: String },
    Subscribed,
    NoteOn { note: u8, velocity: u8 },
    NoteOff { note: u8 },
    AllNotesOff,
    PhraseComplete { phrase_id: String },
    Ignore,
}

/// Parses a single JSON text payload from `ear/ws_bridge.py` into a `WsMidiAction`.
pub fn parse_bridge_message(text: &str, opts: WsMidiOptions) -> WsMidiAction {
    let Ok(val) = serde_json::from_str::<serde_json::Value>(text) else {
        return WsMidiAction::Ignore;
    };
    let Some(msg_type) = val.get("type").and_then(|v| v.as_str()) else {
        return WsMidiAction::Ignore;
    };

    match msg_type {
        "ready" => {
            let midi_port = val
                .get("midi_port")
                .and_then(|v| v.as_str())
                .unwrap_or("ws")
                .to_string();
            WsMidiAction::Ready { midi_port }
        }
        "subscribed" => WsMidiAction::Subscribed,
        "phrase_complete" => {
            let phrase_id = val
                .get("phrase_id")
                .and_then(|v| v.as_str())
                .unwrap_or("phrase")
                .to_string();
            WsMidiAction::PhraseComplete { phrase_id }
        }
        "midi_event" => {
            let Some(bytes) = val.get("midi_bytes").and_then(|v| v.as_array()) else {
                return WsMidiAction::Ignore;
            };
            if bytes.len() < 3 {
                return WsMidiAction::Ignore;
            }
            let (Some(status), Some(data1), Some(data2)) = (
                bytes[0].as_u64().and_then(|n| u8::try_from(n).ok()),
                bytes[1].as_u64().and_then(|n| u8::try_from(n).ok()),
                bytes[2].as_u64().and_then(|n| u8::try_from(n).ok()),
            ) else {
                return WsMidiAction::Ignore;
            };

            let status_hi = status & 0xF0;
            let channel_1based = (status & 0x0F) + 1;
            if let Some(filter_ch) = opts.channel {
                if channel_1based != filter_ch {
                    return WsMidiAction::Ignore;
                }
            }

            // CC 123 (All Notes Off) or CC 120 (All Sound Off)
            if status_hi == 0xB0 && (data1 == 120 || data1 == 123) {
                return WsMidiAction::AllNotesOff;
            }

            if status_hi == 0x90 || status_hi == 0x80 {
                let raw_note = data1 & 0x7F;
                let shifted = raw_note as i16 + opts.transpose as i16;
                if !(0..=127).contains(&shifted) {
                    return WsMidiAction::Ignore;
                }
                let note = shifted as u8;
                let vel = data2 & 0x7F;
                if status_hi == 0x90 && vel > 0 {
                    return WsMidiAction::NoteOn {
                        note,
                        velocity: vel,
                    };
                }
                return WsMidiAction::NoteOff { note };
            }

            WsMidiAction::Ignore
        }
        _ => WsMidiAction::Ignore,
    }
}

/// Lock-free live WebSocket MIDI state shared between the reader thread and TUI.
pub struct WsMidiLiveState {
    pub uri: String,
    connected: AtomicBool,
    held_low: AtomicU64,
    held_high: AtomicU64,
    events_received: AtomicU64,
}

impl WsMidiLiveState {
    fn new(uri: String) -> Self {
        Self {
            uri,
            connected: AtomicBool::new(false),
            held_low: AtomicU64::new(0),
            held_high: AtomicU64::new(0),
            events_received: AtomicU64::new(0),
        }
    }

    pub fn is_connected(&self) -> bool {
        self.connected.load(Ordering::Relaxed)
    }

    pub fn events_received(&self) -> u64 {
        self.events_received.load(Ordering::Relaxed)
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

    /// Returns currently held MIDI notes sorted ascending.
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

    /// Formats currently held notes for TUI rendering.
    pub fn active_notes_display(&self) -> String {
        let notes = self.active_notes();
        if notes.is_empty() {
            return if self.is_connected() {
                "(listening)".to_string()
            } else {
                "(waiting)".to_string()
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

/// Handle to the background WebSocket MIDI receiver thread.
pub struct WsMidiHandle {
    stop_flag: Arc<AtomicBool>,
    live_state: Arc<WsMidiLiveState>,
    join_handle: Option<JoinHandle<()>>,
}

impl WsMidiHandle {
    pub fn live_state(&self) -> Arc<WsMidiLiveState> {
        Arc::clone(&self.live_state)
    }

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

impl Drop for WsMidiHandle {
    fn drop(&mut self) {
        self.stop_inner();
    }
}

/// Minimal trait so WebSocket MIDI dispatch can be unit-tested without C++ FFI.
pub trait MidiNoteSink {
    fn note_on(&self, note: u8);
    fn note_off(&self, note: u8);
}

impl MidiNoteSink for cxx::UniquePtr<RealtimeRunnerBridge> {
    fn note_on(&self, note: u8) {
        self.set_note_on(note);
    }

    fn note_off(&self, note: u8) {
        self.set_note_off(note);
    }
}

/// Spawns the background WebSocket MIDI client thread that connects to `endpoint`,
/// subscribes to `music-specializer` `midi_event` broadcasts, and forwards note
/// events directly to `runner`.
pub fn spawn_ws_midi_client(
    runner: Arc<cxx::UniquePtr<RealtimeRunnerBridge>>,
    endpoint: WsEndpoint,
    opts: WsMidiOptions,
) -> WsMidiHandle {
    let stop_flag = Arc::new(AtomicBool::new(false));
    let live_state = Arc::new(WsMidiLiveState::new(endpoint.uri.clone()));

    let stop_clone = Arc::clone(&stop_flag);
    let state_clone = Arc::clone(&live_state);

    let join_handle = thread::Builder::new()
        .name("mrt2-ws-midi".to_string())
        .spawn(move || {
            run_ws_loop(&*runner, &endpoint, opts, &stop_clone, &state_clone);
        })
        .expect("Failed to spawn WebSocket MIDI bridge thread");

    WsMidiHandle {
        stop_flag,
        live_state,
        join_handle: Some(join_handle),
    }
}

fn release_all_held<S: MidiNoteSink>(
    sink: &S,
    held: &mut [bool; 128],
    live_state: &WsMidiLiveState,
) {
    for (note, is_held) in held.iter_mut().enumerate() {
        if *is_held {
            sink.note_off(note as u8);
            *is_held = false;
        }
    }
    live_state.clear_all();
}

fn run_ws_loop<S: MidiNoteSink>(
    sink: &S,
    endpoint: &WsEndpoint,
    opts: WsMidiOptions,
    stop_flag: &AtomicBool,
    live_state: &WsMidiLiveState,
) {
    let mut held = [false; 128];

    while !stop_flag.load(Ordering::Acquire) {
        match connect_websocket(endpoint) {
            Ok(mut ws) => {
                live_state.connected.store(true, Ordering::Release);
                let _ = ws.send_text(r#"{"type":"subscribe"}"#);

                loop {
                    if stop_flag.load(Ordering::Acquire) {
                        let _ = ws.send_close();
                        break;
                    }
                    match ws.read_next_text() {
                        Ok(Some(text)) => {
                            match parse_bridge_message(&text, opts) {
                                WsMidiAction::NoteOn { note, .. } => {
                                    held[note as usize] = true;
                                    sink.note_on(note);
                                    live_state.set_held(note, true);
                                    live_state.events_received.fetch_add(1, Ordering::Relaxed);
                                }
                                WsMidiAction::NoteOff { note } => {
                                    held[note as usize] = false;
                                    sink.note_off(note);
                                    live_state.set_held(note, false);
                                    live_state.events_received.fetch_add(1, Ordering::Relaxed);
                                }
                                WsMidiAction::AllNotesOff => {
                                    release_all_held(sink, &mut held, live_state);
                                }
                                WsMidiAction::Ready { .. }
                                | WsMidiAction::Subscribed
                                | WsMidiAction::PhraseComplete { .. }
                                | WsMidiAction::Ignore => {}
                            }
                        }
                        Ok(None) => {
                            // Read timeout — loop to check stop_flag.
                        }
                        Err(_) => {
                            // Connection closed or transport error -> reconnect after backoff.
                            break;
                        }
                    }
                }

                live_state.connected.store(false, Ordering::Release);
                release_all_held(sink, &mut held, live_state);
            }
            Err(_) => {
                live_state.connected.store(false, Ordering::Release);
            }
        }

        // Sleep up to 500ms in short slices so stop_flag exits promptly.
        for _ in 0..10 {
            if stop_flag.load(Ordering::Acquire) {
                break;
            }
            thread::sleep(Duration::from_millis(50));
        }
    }

    release_all_held(sink, &mut held, live_state);
    live_state.connected.store(false, Ordering::Release);
}

// ---------------------------------------------------------------------------
// Minimal RFC 6455 Client Implementation (zero external dependencies)
// ---------------------------------------------------------------------------

const WS_GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

struct RawWsClient {
    reader: BufReader<TcpStream>,
    writer: TcpStream,
    mask_state: u64,
    fragment_buf: Vec<u8>,
}

fn connect_websocket(endpoint: &WsEndpoint) -> Result<RawWsClient, String> {
    let addr = (endpoint.host.as_str(), endpoint.port)
        .to_socket_addrs()
        .map_err(|e| format!("DNS resolution failed for {}: {}", endpoint.uri, e))?
        .next()
        .ok_or_else(|| format!("No socket address for {}", endpoint.uri))?;

    let stream = TcpStream::connect_timeout(&addr, Duration::from_secs(2))
        .map_err(|e| format!("TCP connect failed for {}: {}", endpoint.uri, e))?;
    let _ = stream.set_nodelay(true);
    let _ = stream.set_read_timeout(Some(Duration::from_millis(100)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(2)));

    let mut writer = stream
        .try_clone()
        .map_err(|e| format!("Failed to clone TCP stream: {}", e))?;
    let mut reader = BufReader::new(stream);

    let seed = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0x5A17_BEEF_CAFE_BABEu64);
    let nonce_bytes = [
        (seed & 0xFF) as u8,
        ((seed >> 8) & 0xFF) as u8,
        ((seed >> 16) & 0xFF) as u8,
        ((seed >> 24) & 0xFF) as u8,
        ((seed >> 32) & 0xFF) as u8,
        ((seed >> 40) & 0xFF) as u8,
        ((seed >> 48) & 0xFF) as u8,
        ((seed >> 56) & 0xFF) as u8,
        0x4D, 0x52, 0x54, 0x32, 0x45, 0x41, 0x52, 0x31,
    ];
    let ws_key = base64_encode(&nonce_bytes);
    let expected_accept = compute_accept_key(&ws_key);

    let request = format!(
        "GET {} HTTP/1.1\r\n\
         Host: {}\r\n\
         Upgrade: websocket\r\n\
         Connection: Upgrade\r\n\
         Sec-WebSocket-Key: {}\r\n\
         Sec-WebSocket-Version: 13\r\n\r\n",
        endpoint.path,
        endpoint.host_header(),
        ws_key
    );
    writer
        .write_all(request.as_bytes())
        .map_err(|e| format!("Failed to write WebSocket upgrade: {}", e))?;
    writer
        .flush()
        .map_err(|e| format!("Failed to flush WebSocket upgrade: {}", e))?;

    // Allow up to 2s for HTTP upgrade response.
    let _ = reader
        .get_ref()
        .set_read_timeout(Some(Duration::from_secs(2)));

    let mut status_line = String::new();
    reader
        .read_line(&mut status_line)
        .map_err(|e| format!("Failed to read HTTP upgrade status: {}", e))?;
    if !status_line.contains(" 101 ") {
        return Err(format!(
            "WebSocket upgrade rejected ({})",
            status_line.trim()
        ));
    }

    let mut accept_ok = false;
    loop {
        let mut line = String::new();
        let n = reader
            .read_line(&mut line)
            .map_err(|e| format!("Failed to read HTTP header: {}", e))?;
        if n == 0 || line == "\r\n" || line == "\n" {
            break;
        }
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case("sec-websocket-accept")
                && v.trim() == expected_accept
            {
                accept_ok = true;
            }
        }
    }
    if !accept_ok {
        return Err("WebSocket Sec-WebSocket-Accept mismatch".to_string());
    }

    // Short read timeout for responsive polling of stop_flag.
    let _ = reader
        .get_ref()
        .set_read_timeout(Some(Duration::from_millis(80)));

    Ok(RawWsClient {
        reader,
        writer,
        mask_state: seed ^ 0x9E37_79B9_7F4A_7C15u64,
        fragment_buf: Vec::new(),
    })
}

impl RawWsClient {
    fn next_mask(&mut self) -> [u8; 4] {
        // xorshift64*
        let mut x = self.mask_state;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.mask_state = x;
        (x.wrapping_mul(0x2545_F491_4F6C_DD1Du64) as u32).to_be_bytes()
    }

    fn send_frame(&mut self, opcode: u8, payload: &[u8]) -> std::io::Result<()> {
        let mask = self.next_mask();
        let mut header = Vec::with_capacity(14);
        header.push(0x80 | (opcode & 0x0F));
        let len = payload.len();
        if len < 126 {
            header.push(0x80 | (len as u8));
        } else if len <= u16::MAX as usize {
            header.push(0x80 | 126);
            header.extend_from_slice(&(len as u16).to_be_bytes());
        } else {
            header.push(0x80 | 127);
            header.extend_from_slice(&(len as u64).to_be_bytes());
        }
        header.extend_from_slice(&mask);

        let mut masked = Vec::with_capacity(len);
        for (i, b) in payload.iter().enumerate() {
            masked.push(b ^ mask[i & 3]);
        }

        self.writer.write_all(&header)?;
        self.writer.write_all(&masked)?;
        self.writer.flush()
    }

    fn send_text(&mut self, text: &str) -> std::io::Result<()> {
        self.send_frame(0x1, text.as_bytes())
    }

    fn send_pong(&mut self, payload: &[u8]) -> std::io::Result<()> {
        self.send_frame(0xA, payload)
    }

    fn send_close(&mut self) -> std::io::Result<()> {
        self.send_frame(0x8, &[])
    }

    /// Reads the next text message. Returns `Ok(None)` on read timeout so caller
    /// can check `stop_flag`, and `Err` on close/EOF/error.
    fn read_next_text(&mut self) -> Result<Option<String>, String> {
        loop {
            let mut hdr = [0u8; 2];
            match self.reader.read_exact(&mut hdr) {
                Ok(()) => {}
                Err(e)
                    if e.kind() == std::io::ErrorKind::WouldBlock
                        || e.kind() == std::io::ErrorKind::TimedOut =>
                {
                    return Ok(None);
                }
                Err(e) => return Err(format!("WebSocket read error: {}", e)),
            }

            let fin = (hdr[0] & 0x80) != 0;
            let opcode = hdr[0] & 0x0F;
            let masked = (hdr[1] & 0x80) != 0;
            let len7 = (hdr[1] & 0x7F) as u64;

            let payload_len: usize = if len7 < 126 {
                len7 as usize
            } else if len7 == 126 {
                let mut ext = [0u8; 2];
                self.reader
                    .read_exact(&mut ext)
                    .map_err(|e| format!("WebSocket ext16 read error: {}", e))?;
                u16::from_be_bytes(ext) as usize
            } else {
                let mut ext = [0u8; 8];
                self.reader
                    .read_exact(&mut ext)
                    .map_err(|e| format!("WebSocket ext64 read error: {}", e))?;
                let len64 = u64::from_be_bytes(ext);
                if len64 > 4 * 1024 * 1024 {
                    return Err("WebSocket frame exceeds 4 MiB safety limit".to_string());
                }
                len64 as usize
            };

            let mask_key = if masked {
                let mut m = [0u8; 4];
                self.reader
                    .read_exact(&mut m)
                    .map_err(|e| format!("WebSocket mask read error: {}", e))?;
                Some(m)
            } else {
                None
            };

            let mut payload = vec![0u8; payload_len];
            self.reader
                .read_exact(&mut payload)
                .map_err(|e| format!("WebSocket payload read error: {}", e))?;
            if let Some(m) = mask_key {
                for (i, b) in payload.iter_mut().enumerate() {
                    *b ^= m[i & 3];
                }
            }

            match opcode {
                0x1 => {
                    // Text frame
                    if fin {
                        let text = String::from_utf8(payload)
                            .map_err(|e| format!("Invalid UTF-8 text frame: {}", e))?;
                        return Ok(Some(text));
                    }
                    self.fragment_buf.clear();
                    self.fragment_buf.extend_from_slice(&payload);
                }
                0x0 => {
                    // Continuation frame
                    self.fragment_buf.extend_from_slice(&payload);
                    if fin {
                        let bytes = std::mem::take(&mut self.fragment_buf);
                        let text = String::from_utf8(bytes)
                            .map_err(|e| format!("Invalid UTF-8 fragmented text: {}", e))?;
                        return Ok(Some(text));
                    }
                }
                0x8 => {
                    // Close frame
                    let _ = self.send_close();
                    return Err("WebSocket closed by server".to_string());
                }
                0x9 => {
                    // Ping -> reply with Pong
                    let _ = self.send_pong(&payload);
                }
                0xA | 0x2 => {
                    // Pong or binary frame -> ignore and continue reading
                }
                _ => return Err(format!("Unsupported WebSocket opcode 0x{:X}", opcode)),
            }
        }
    }
}

/// Computes `Sec-WebSocket-Accept = base64(SHA-1(key + WS_GUID))` per RFC 6455 §1.3.
pub fn compute_accept_key(sec_websocket_key: &str) -> String {
    let mut input = Vec::with_capacity(sec_websocket_key.len() + WS_GUID.len());
    input.extend_from_slice(sec_websocket_key.as_bytes());
    input.extend_from_slice(WS_GUID.as_bytes());
    let digest = sha1(&input);
    base64_encode(&digest)
}

/// Compact FIPS 180-4 SHA-1 used exclusively for the RFC 6455 handshake header.
fn sha1(data: &[u8]) -> [u8; 20] {
    let mut h0: u32 = 0x6745_2301;
    let mut h1: u32 = 0xEFCD_AB89;
    let mut h2: u32 = 0x98BA_DCFE;
    let mut h3: u32 = 0x1032_5476;
    let mut h4: u32 = 0xC3D2_E1F0;

    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut msg = data.to_vec();
    msg.push(0x80);
    while (msg.len() % 64) != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());

    let mut w = [0u32; 80];
    for chunk in msg.chunks_exact(64) {
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                chunk[4 * i],
                chunk[4 * i + 1],
                chunk[4 * i + 2],
                chunk[4 * i + 3],
            ]);
        }
        for i in 16..80 {
            w[i] = (w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]).rotate_left(1);
        }

        let (mut a, mut b, mut c, mut d, mut e) = (h0, h1, h2, h3, h4);
        for (i, &wi) in w.iter().enumerate() {
            let (f, k) = match i {
                0..=19 => ((b & c) | ((!b) & d), 0x5A82_7999),
                20..=39 => (b ^ c ^ d, 0x6ED9_EBA1),
                40..=59 => ((b & c) | (b & d) | (c & d), 0x8F1B_BCDC),
                _ => (b ^ c ^ d, 0xCA62_C1D6),
            };
            let temp = a
                .rotate_left(5)
                .wrapping_add(f)
                .wrapping_add(e)
                .wrapping_add(k)
                .wrapping_add(wi);
            e = d;
            d = c;
            c = b.rotate_left(30);
            b = a;
            a = temp;
        }

        h0 = h0.wrapping_add(a);
        h1 = h1.wrapping_add(b);
        h2 = h2.wrapping_add(c);
        h3 = h3.wrapping_add(d);
        h4 = h4.wrapping_add(e);
    }

    let mut out = [0u8; 20];
    out[0..4].copy_from_slice(&h0.to_be_bytes());
    out[4..8].copy_from_slice(&h1.to_be_bytes());
    out[8..12].copy_from_slice(&h2.to_be_bytes());
    out[12..16].copy_from_slice(&h3.to_be_bytes());
    out[16..20].copy_from_slice(&h4.to_be_bytes());
    out
}

fn base64_encode(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let triple = (b0 << 16) | (b1 << 8) | b2;

        out.push(TABLE[((triple >> 18) & 0x3F) as usize] as char);
        out.push(TABLE[((triple >> 12) & 0x3F) as usize] as char);
        if chunk.len() > 1 {
            out.push(TABLE[((triple >> 6) & 0x3F) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(TABLE[(triple & 0x3F) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;
    use std::sync::Mutex;

    #[test]
    fn rfc6455_accept_key_matches_official_vector() {
        assert_eq!(
            compute_accept_key("dGhlIHNhbXBsZSBub25jZQ=="),
            "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
        );
    }

    #[test]
    fn parses_ws_endpoints() {
        let ep = WsEndpoint::parse("ws://127.0.0.1:8765").expect("valid ws uri");
        assert_eq!(ep.host, "127.0.0.1");
        assert_eq!(ep.port, 8765);
        assert_eq!(ep.path, "/");

        let ep2 = WsEndpoint::parse("ws://localhost:9001/stream").expect("valid ws uri with path");
        assert_eq!(ep2.host, "localhost");
        assert_eq!(ep2.port, 9001);
        assert_eq!(ep2.path, "/stream");

        assert!(WsEndpoint::parse("http://127.0.0.1:8765").is_err());
        assert!(WsEndpoint::parse("ws://").is_err());
    }

    #[test]
    fn parses_ear_bridge_midi_events_with_transpose_and_channel_filter() {
        let note_on = r#"{"type":"midi_event","midi_bytes":[144,62,84],"note_name":"D4"}"#;
        assert_eq!(
            parse_bridge_message(note_on, WsMidiOptions::default()),
            WsMidiAction::NoteOn {
                note: 62,
                velocity: 84
            }
        );

        // Velocity 0 NoteOn -> NoteOff
        let vel0 = r#"{"type":"midi_event","midi_bytes":[144,62,0]}"#;
        assert_eq!(
            parse_bridge_message(vel0, WsMidiOptions::default()),
            WsMidiAction::NoteOff { note: 62 }
        );

        // Transpose +2 and channel filter ch 1 vs ch 2
        let opts_ch1 = WsMidiOptions {
            transpose: 2,
            channel: Some(1),
        };
        assert_eq!(
            parse_bridge_message(note_on, opts_ch1),
            WsMidiAction::NoteOn {
                note: 64,
                velocity: 84
            }
        );
        let opts_ch2 = WsMidiOptions {
            transpose: 0,
            channel: Some(2),
        };
        assert_eq!(parse_bridge_message(note_on, opts_ch2), WsMidiAction::Ignore);

        // CC 123 -> AllNotesOff
        let all_off = r#"{"type":"midi_event","midi_bytes":[176,123,0]}"#;
        assert_eq!(
            parse_bridge_message(all_off, WsMidiOptions::default()),
            WsMidiAction::AllNotesOff
        );
    }

    struct RecordingSink {
        events: Mutex<Vec<(bool, u8)>>,
    }

    impl MidiNoteSink for RecordingSink {
        fn note_on(&self, note: u8) {
            self.events.lock().unwrap().push((true, note));
        }

        fn note_off(&self, note: u8) {
            self.events.lock().unwrap().push((false, note));
        }
    }

    fn write_server_text_frame(stream: &mut TcpStream, text: &str) {
        let bytes = text.as_bytes();
        let mut frame = Vec::new();
        frame.push(0x81); // FIN + text
        if bytes.len() < 126 {
            frame.push(bytes.len() as u8);
        } else {
            frame.push(126);
            frame.extend_from_slice(&(bytes.len() as u16).to_be_bytes());
        }
        frame.extend_from_slice(bytes);
        stream.write_all(&frame).unwrap();
        stream.flush().unwrap();
    }

    #[test]
    fn loopback_websocket_roundtrip_receives_midi_and_releases_on_stop() {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback");
        listener.set_nonblocking(true).expect("set nonblocking");
        let port = listener.local_addr().unwrap().port();
        let server_stop = Arc::new(AtomicBool::new(false));
        let server_stop_c = Arc::clone(&server_stop);

        let server_thread = thread::spawn(move || {
            let mut sock = loop {
                if server_stop_c.load(Ordering::Acquire) {
                    return;
                }
                match listener.accept() {
                    Ok((s, _)) => {
                        let _ = s.set_nonblocking(false);
                        break s;
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                        thread::sleep(Duration::from_millis(10));
                    }
                    Err(e) => panic!("accept client failed: {}", e),
                }
            };
            let mut reader = BufReader::new(sock.try_clone().unwrap());
            let mut key = String::new();
            loop {
                let mut line = String::new();
                reader.read_line(&mut line).unwrap();
                if line == "\r\n" || line.is_empty() {
                    break;
                }
                if let Some((k, v)) = line.split_once(':') {
                    if k.trim().eq_ignore_ascii_case("sec-websocket-key") {
                        key = v.trim().to_string();
                    }
                }
            }
            let accept = compute_accept_key(&key);
            let resp = format!(
                "HTTP/1.1 101 Switching Protocols\r\n\
                 Upgrade: websocket\r\n\
                 Connection: Upgrade\r\n\
                 Sec-WebSocket-Accept: {}\r\n\r\n",
                accept
            );
            sock.write_all(resp.as_bytes()).unwrap();
            sock.flush().unwrap();

            write_server_text_frame(
                &mut sock,
                r#"{"type":"ready","protocol_version":1,"midi_port":"null"}"#,
            );
            write_server_text_frame(
                &mut sock,
                r#"{"type":"midi_event","midi_bytes":[144,62,90]}"#,
            );
            write_server_text_frame(
                &mut sock,
                r#"{"type":"midi_event","midi_bytes":[144,65,80]}"#,
            );
            write_server_text_frame(
                &mut sock,
                r#"{"type":"midi_event","midi_bytes":[128,62,0]}"#,
            );
            // Keep socket alive briefly so client processes frames, then close so
            // held note 65 is automatically released on disconnect.
            thread::sleep(Duration::from_millis(120));
        });

        let endpoint = WsEndpoint::parse(&format!("ws://127.0.0.1:{}", port)).unwrap();
        let sink = Arc::new(RecordingSink {
            events: Mutex::new(Vec::new()),
        });
        let stop_flag = Arc::new(AtomicBool::new(false));
        let live_state = Arc::new(WsMidiLiveState::new(endpoint.uri.clone()));

        let sink_c = Arc::clone(&sink);
        let stop_c = Arc::clone(&stop_flag);
        let state_c = Arc::clone(&live_state);
        let client_thread = thread::spawn(move || {
            run_ws_loop(&*sink_c, &endpoint, WsMidiOptions::default(), &stop_c, &state_c);
        });

        // Wait up to 1s for the 3 MIDI events to arrive.
        for _ in 0..50 {
            if live_state.events_received() >= 3 {
                break;
            }
            thread::sleep(Duration::from_millis(20));
        }

        stop_flag.store(true, Ordering::Release);
        server_stop.store(true, Ordering::Release);
        client_thread.join().unwrap();
        server_thread.join().unwrap();

        let recorded = sink.events.lock().unwrap().clone();
        assert!(
            recorded.len() >= 4,
            "expected NoteOn(62), NoteOn(65), NoteOff(62), and cleanup NoteOff(65), got {:?}",
            recorded
        );
        assert_eq!(recorded[0], (true, 62));
        assert_eq!(recorded[1], (true, 65));
        assert_eq!(recorded[2], (false, 62));
        assert_eq!(recorded[3], (false, 65));
        assert!(live_state.active_notes().is_empty());
    }
}

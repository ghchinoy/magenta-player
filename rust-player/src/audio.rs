//! CPAL audio output: device setup, the real-time lock-free resampler, and
//! the `--record` WAV capture path.

use crate::ffi::ffi;
use cpal::traits::{DeviceTrait, HostTrait};
use cpal::Stream;
use std::sync::Arc;
use ringbuf::{traits::*, HeapRb};

/// Type alias for the lock-free SPSC audio sample consumer.
pub type AudioConsumer = ringbuf::CachingCons<std::sync::Arc<ringbuf::SharedRb<ringbuf::storage::Heap<f32>>>>;

/// Default preallocated frame capacity for the real-time audio callback scratch
/// buffers (large enough to cover typical 64–4096 frame hardware callbacks
/// without any heap allocation on the RT thread).
const RT_SCRATCH_CAPACITY: usize = 8192;

/// Preallocated, boundary-safe real-time linear resampler from MRT2's native
/// 48 kHz stereo stream to any positive hardware sample rate (including rates
/// above 48 kHz such as 88.2 kHz / 96 kHz / 192 kHz).
///
/// Holds a 2-sample boundary window `(s0, s1)` so every output index `idx`
/// satisfies `idx + 1 <= consumed_inputs + 1 < input.len()`, guaranteeing
/// click-free continuity and zero out-of-bounds panics for all `ratio > 0`.
struct LinearResampler {
    ratio: f64,
    src_accum: f64,
    s0_l: f32,
    s0_r: f32,
    s1_l: f32,
    s1_r: f32,
    left_pull: Vec<f32>,
    right_pull: Vec<f32>,
    input_l: Vec<f32>,
    input_r: Vec<f32>,
    mono: Vec<f32>,
}

impl LinearResampler {
    fn new(device_sample_rate: f64) -> Self {
        Self {
            ratio: 48000.0 / device_sample_rate,
            src_accum: 0.0,
            s0_l: 0.0,
            s0_r: 0.0,
            s1_l: 0.0,
            s1_r: 0.0,
            left_pull: Vec::with_capacity(RT_SCRATCH_CAPACITY),
            right_pull: Vec::with_capacity(RT_SCRATCH_CAPACITY),
            input_l: Vec::with_capacity(RT_SCRATCH_CAPACITY + 2),
            input_r: Vec::with_capacity(RT_SCRATCH_CAPACITY + 2),
            mono: Vec::with_capacity(RT_SCRATCH_CAPACITY),
        }
    }

    /// Resamples `num_frames` output frames into `data` (interleaved across
    /// `channels`), calling `pull_stereo(&mut left, &mut right)` to fetch newly
    /// consumed 48 kHz source samples. Returns a slice of mono tap samples for
    /// visualization.
    fn process<F>(
        &mut self,
        data: &mut [f32],
        channels: usize,
        mut pull_stereo: F,
    ) -> &[f32]
    where
        F: FnMut(&mut [f32], &mut [f32]),
    {
        if channels == 0 {
            self.mono.clear();
            return &self.mono;
        }
        let num_frames = data.len() / channels;
        let next_src_pos = self.src_accum + num_frames as f64 * self.ratio;
        let consumed_inputs = next_src_pos.floor() as usize;

        self.left_pull.resize(consumed_inputs, 0.0);
        self.right_pull.resize(consumed_inputs, 0.0);
        if consumed_inputs > 0 {
            pull_stereo(&mut self.left_pull[..consumed_inputs], &mut self.right_pull[..consumed_inputs]);
        }

        let input_len = consumed_inputs + 2;
        self.input_l.resize(input_len, 0.0);
        self.input_r.resize(input_len, 0.0);
        self.input_l[0] = self.s0_l;
        self.input_r[0] = self.s0_r;
        self.input_l[1] = self.s1_l;
        self.input_r[1] = self.s1_r;

        if consumed_inputs > 0 {
            self.input_l[2..input_len].copy_from_slice(&self.left_pull[..consumed_inputs]);
            self.input_r[2..input_len].copy_from_slice(&self.right_pull[..consumed_inputs]);
        }

        self.mono.resize(num_frames, 0.0);
        for (i, frame) in data.chunks_exact_mut(channels).enumerate() {
            let src_pos = self.src_accum + i as f64 * self.ratio;
            let idx = src_pos.floor() as usize;
            let frac = (src_pos - idx as f64) as f32;

            let out_l = self.input_l[idx] * (1.0 - frac) + self.input_l[idx + 1] * frac;
            let out_r = self.input_r[idx] * (1.0 - frac) + self.input_r[idx + 1] * frac;
            write_frame(frame, out_l, out_r);
            self.mono[i] = (out_l + out_r) * 0.5;
        }

        self.s0_l = self.input_l[consumed_inputs];
        self.s0_r = self.input_r[consumed_inputs];
        self.s1_l = self.input_l[consumed_inputs + 1];
        self.s1_r = self.input_r[consumed_inputs + 1];
        self.src_accum = next_src_pos - consumed_inputs as f64;

        &self.mono[..num_frames]
    }
}

#[inline]
fn write_frame(frame: &mut [f32], out_l: f32, out_r: f32) {
    match frame.len() {
        0 => {}
        1 => frame[0] = (out_l + out_r) * 0.5,
        2 => {
            frame[0] = out_l;
            frame[1] = out_r;
        }
        _ => {
            frame[0] = out_l;
            frame[1] = out_r;
            frame[2..].fill(0.0);
        }
    }
}

/// Opens the default output device, preferring a native 48 kHz stereo stream
/// (MRT2's native rate), and builds an output stream that pulls stereo samples
/// from the runner. If the device can't do 48 kHz (e.g. Sonos/Bluetooth locked
/// to 44.1 kHz), a real-time, lock-free, boundary-safe linear resampler is used
/// so playback stays at the correct pitch/speed.
///
/// Returns the started-elsewhere `Stream`, a human readable "N channels, R Hz"
/// string for display, and a lock-free consumer handle to tap live audio
/// samples for real-time visualization.
pub fn build_output_stream(
    runner: &Arc<cxx::UniquePtr<ffi::RealtimeRunnerBridge>>,
) -> (Stream, String, AudioConsumer) {
    println!("Opening default audio output device...");
    let host = cpal::default_host();
    let device = host
        .default_output_device()
        .expect("❌ Error: No audio output device available");

    // Query supported configurations to request exactly 48000 Hz stereo
    let supported_configs_range = device
        .supported_output_configs()
        .expect("❌ Error: Failed to query supported audio configurations");

    let config_format = supported_configs_range
        .filter(|c| c.channels() == 2 && c.sample_format() == cpal::SampleFormat::F32)
        .find(|c| c.min_sample_rate().0 <= 48000 && c.max_sample_rate().0 >= 48000)
        .map(|c| c.with_sample_rate(cpal::SampleRate(48000)))
        .unwrap_or_else(|| {
            let default_config = device
                .default_output_config()
                .expect("❌ Error: Failed to get default audio output configuration");
            assert_eq!(
                default_config.sample_format(),
                cpal::SampleFormat::F32,
                "❌ Error: Unsupported audio sample format {:?} (expected f32)",
                default_config.sample_format()
            );
            println!("\n[WARNING] 48kHz stereo f32 output not directly supported by this audio device (e.g. Sonos/Bluetooth/AirPlay).");
            println!("          Falling back to default format ({} channels, {} Hz).", default_config.channels(), default_config.sample_rate().0);
            println!("          The MRT2 engine runs internally at exactly 48000 Hz; a real-time");
            println!("          resampler will convert to the device rate to preserve pitch/speed.");
            println!("          -> TIP: For pristine sound, use built-in MBP speakers and set them to 48,000 Hz in Audio MIDI Setup!\n");
            default_config
        });

    let channels = config_format.channels() as usize;
    let audio_format_line = format!(
        "{} channels, {} Hz",
        channels,
        config_format.sample_rate().0
    );
    println!("Audio Format:  {}", audio_format_line);

    // Audio Resampler Setup:
    // MRT2 generates frames strictly at 48000 Hz. If the hardware device runs at a
    // different rate (e.g. 44100 Hz on Sonos Roam or 96000 Hz on a studio interface),
    // we perform real-time lock-free linear resampling with preallocated scratch
    // buffers (zero heap allocations inside the RT callback).
    let device_sample_rate = config_format.sample_rate().0 as f64;
    let is_resampling = (device_sample_rate - 48000.0).abs() > 5.0; // allow small tolerance

    let mut resampler = LinearResampler::new(device_sample_rate);
    let mut native_left = Vec::<f32>::with_capacity(RT_SCRATCH_CAPACITY);
    let mut native_right = Vec::<f32>::with_capacity(RT_SCRATCH_CAPACITY);
    let mut native_mono = Vec::<f32>::with_capacity(RT_SCRATCH_CAPACITY);

    // Create a lock-free SPSC ring buffer for tapping live output audio samples
    // (size is 2048, enough to hold a few blocks of stereo samples).
    let rb = HeapRb::<f32>::new(2048);
    let (mut prod, cons) = rb.split();

    let runner_clone = Arc::clone(runner);
    let stream = device
        .build_output_stream(
            &config_format.into(),
            move |data: &mut [f32], _: &cpal::OutputCallbackInfo| {
                if channels == 0 {
                    return;
                }
                let num_frames = data.len() / channels;

                if !is_resampling {
                    // Fast native path (no resampling overhead, preallocated buffers)
                    native_left.resize(num_frames, 0.0);
                    native_right.resize(num_frames, 0.0);
                    native_mono.resize(num_frames, 0.0);
                    runner_clone.read_audio_stereo(
                        &mut native_left[..num_frames],
                        &mut native_right[..num_frames],
                    );
                    for (i, frame) in data.chunks_exact_mut(channels).enumerate() {
                        let l = native_left[i];
                        let r = native_right[i];
                        write_frame(frame, l, r);
                        native_mono[i] = (l + r) * 0.5;
                    }
                    prod.push_slice(&native_mono[..num_frames]);
                } else {
                    let mono = resampler.process(data, channels, |l, r| {
                        runner_clone.read_audio_stereo(l, r);
                    });
                    prod.push_slice(mono);
                }
            },
            |err| eprintln!("❌ Audio stream error: {}", err),
            None,
        )
        .expect("❌ Error: Failed to build CPAL audio output stream");

    (stream, audio_format_line, cons)
}

/// Records `seconds` of audio from the engine's internal recording buffer and
/// writes a 16-bit PCM stereo WAV into `output_dir`. Pulls at the engine's
/// native 48 kHz regardless of the live output device rate.
pub fn record_to_wav(
    runner: &Arc<cxx::UniquePtr<ffi::RealtimeRunnerBridge>>,
    output_dir: &str,
    seconds: u64,
) {
    std::fs::create_dir_all(output_dir).unwrap_or_else(|e| {
        eprintln!("❌ Error: Failed to create output directory {}: {}", output_dir, e);
        std::process::exit(1);
    });

    println!("\n[INFO] Recording {} seconds...", seconds);
    runner.start_recording();
    std::thread::sleep(std::time::Duration::from_secs(seconds));
    runner.stop_recording();

    let sample_count = runner.get_recorded_sample_count();
    if sample_count == 0 {
        eprintln!("❌ Error: No audio was captured (0 samples recorded).");
        std::process::exit(1);
    }

    let mut left = vec![0.0f32; sample_count];
    let mut right = vec![0.0f32; sample_count];
    runner.get_recorded_audio(0, &mut left, &mut right);

    let filename = format!(
        "recording-{}.wav",
        chrono::Local::now().format("%Y%m%d-%H%M%S")
    );
    let out_path = std::path::Path::new(output_dir).join(&filename);

    let spec = hound::WavSpec {
        channels: 2,
        sample_rate: 48000,
        bits_per_sample: 16,
        sample_format: hound::SampleFormat::Int,
    };
    let mut writer = hound::WavWriter::create(&out_path, spec).unwrap_or_else(|e| {
        eprintln!("❌ Error: Failed to create WAV file {}: {}", out_path.display(), e);
        std::process::exit(1);
    });
    for i in 0..sample_count {
        let l_i16 = (left[i].clamp(-1.0, 1.0) * i16::MAX as f32) as i16;
        let r_i16 = (right[i].clamp(-1.0, 1.0) * i16::MAX as f32) as i16;
        if let Err(e) = writer.write_sample(l_i16).and_then(|_| writer.write_sample(r_i16)) {
            eprintln!("❌ Error: Failed to write WAV sample {}: {}", i, e);
            std::process::exit(1);
        }
    }
    writer.finalize().unwrap_or_else(|e| {
        eprintln!("❌ Error: Failed to finalize WAV file: {}", e);
        std::process::exit(1);
    });

    println!(
        "✓ Recorded {:.1}s ({} samples) to: {}",
        sample_count as f64 / 48000.0,
        sample_count,
        out_path.display()
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resampler_handles_all_sample_rates_without_panic() {
        for &rate in &[44100.0, 48000.0, 88200.0, 96000.0, 192000.0] {
            let mut resampler = LinearResampler::new(rate);
            let mut sample_idx = 0usize;
            for &block_frames in &[1usize, 2, 3, 17, 128, 256, 512, 1024] {
                let mut out = vec![0.0f32; block_frames * 2];
                let mono = resampler.process(&mut out, 2, |l, r| {
                    for i in 0..l.len() {
                        let v = ((sample_idx + i) as f32 * 0.01).sin();
                        l[i] = v;
                        r[i] = -v;
                    }
                    sample_idx += l.len();
                });
                assert_eq!(mono.len(), block_frames);
                assert!(out.iter().all(|s| s.is_finite()));
            }
        }
    }

    #[test]
    fn resampler_96khz_edge_case_does_not_oob() {
        // Reproduces the previous OOB panic case: ratio = 0.5, src_accum = 0.9, num_frames = 2
        let mut resampler = LinearResampler::new(96000.0);
        resampler.src_accum = 0.9;
        let mut out = vec![0.0f32; 4]; // 2 stereo frames
        let mono = resampler.process(&mut out, 2, |l, r| {
            l.fill(0.5);
            r.fill(0.5);
        });
        assert_eq!(mono.len(), 2);
        assert!(out.iter().all(|s| s.is_finite()));
    }

    #[test]
    fn resampler_supports_mono_and_multichannel_frames() {
        let mut mono_resampler = LinearResampler::new(44100.0);
        let mut mono_out = vec![0.0f32; 64];
        mono_resampler.process(&mut mono_out, 1, |l, r| {
            l.fill(0.4);
            r.fill(0.6);
        });
        assert!(mono_out.iter().all(|s| s.is_finite()));

        let mut quad_resampler = LinearResampler::new(44100.0);
        let mut quad_out = vec![1.0f32; 64 * 4];
        quad_resampler.process(&mut quad_out, 4, |l, r| {
            l.fill(0.25);
            r.fill(0.75);
        });
        // Extra channels 2 and 3 should be zeroed cleanly
        assert!(quad_out.chunks_exact(4).all(|f| f[2] == 0.0 && f[3] == 0.0));
    }
}

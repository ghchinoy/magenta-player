//! Command-line interface: clap arg structs and the `config` subcommand handler.

use crate::config::{get_config_path, save_config, AppConfig};
use clap::{Args as ClapArgs, Parser, Subcommand};
use std::path::PathBuf;

#[derive(Parser, Debug)]
#[command(name = "magenta-rust-player", author, version, about = "Rust CLI Player for Magenta RealTime 2", long_about = None)]
pub struct Cli {
    #[command(subcommand)]
    pub command: Option<Commands>,
}

#[derive(Subcommand, Debug)]
pub enum Commands {
    /// Start real-time audio playback (CLI overrides local XDG config defaults)
    Play(PlayArgs),

    /// View or modify the local XDG config settings
    Config(ConfigArgs),
}

#[derive(ClapArgs, Debug, Default)]
pub struct PlayArgs {
    /// Path to the model directory or .mlxfn file
    #[arg(short = 'm', long, value_name = "MODEL_PATH")]
    pub model: Option<PathBuf>,

    /// Path to the assets/resources directory
    #[arg(short = 'r', long, value_name = "RESOURCES_PATH")]
    pub resources: Option<String>,

    /// Text style conditioning prompt
    #[arg(short = 'p', long)]
    pub prompt: Option<String>,

    /// Generation temperature (scales randomness)
    #[arg(short = 't', long)]
    pub temperature: Option<f32>,

    /// Top-K sampling (restricts likely choices)
    #[arg(short = 'k', long)]
    pub topk: Option<u32>,

    /// Enable low-latency MIDI gate envelope
    #[arg(short = 'g', long)]
    pub midi_gate: Option<bool>,

    /// Path to a Standard MIDI File (.mid) to condition MRT2 notes in real time
    #[arg(long, value_name = "MIDI_PATH")]
    pub midi: Option<PathBuf>,

    /// Localhost WebSocket URI of music-specializer's 40ms Audio-to-MIDI bridge (e.g. ws://127.0.0.1:8765)
    #[arg(long, value_name = "WS_URI")]
    pub midi_ws: Option<String>,

    /// Loop the --midi file continuously when it reaches the end [true|false]
    #[arg(long, default_value_t = true, action = clap::ArgAction::Set)]
    pub midi_loop: bool,

    /// Transpose --midi notes by semitones (negative values OK, e.g. --midi-transpose=-2)
    #[arg(long, default_value_t = 0, allow_hyphen_values = true)]
    pub midi_transpose: i8,

    /// Scale --midi playback tempo (1.0 = file tempo, 0.5 = half speed, 1.5 = faster)
    #[arg(long, default_value_t = 1.0)]
    pub midi_tempo: f64,

    /// Filter --midi playback to a single 1-indexed MIDI channel (1-16); skips GM ch 10 by default
    #[arg(long, value_name = "1..=16")]
    pub midi_channel: Option<u8>,

    /// CFG weight for the text/style prompt (higher = more adherent to prompt). Factory default: 3.0
    #[arg(long)]
    pub cfg_text: Option<f32>,

    /// CFG weight for MIDI note conditioning. Factory default: 5.0
    #[arg(long)]
    pub cfg_notes: Option<f32>,

    /// CFG weight for drum conditioning. Factory default: 1.0
    #[arg(long)]
    pub cfg_drums: Option<f32>,

    /// Suppress drums entirely, independent of the style prompt
    #[arg(long)]
    pub drumless: Option<bool>,

    /// Output gain in dB (0.0 = unity gain). Use --volume-db=-6.0 syntax for negative values.
    #[arg(long, allow_hyphen_values = true)]
    pub volume_db: Option<f32>,

    /// Record a WAV clip of this session and exit once done (see --record-seconds, --output-dir)
    #[arg(long)]
    pub record: bool,

    /// Duration in seconds to record when --record is set
    #[arg(long, default_value_t = 10)]
    pub record_seconds: u64,

    /// Directory to save recorded WAV clips into (overrides config output_dir)
    #[arg(long, value_name = "OUTPUT_DIR")]
    pub output_dir: Option<String>,
}

#[derive(ClapArgs, Debug)]
pub struct ConfigArgs {
    #[command(subcommand)]
    pub action: ConfigAction,
}

#[derive(Subcommand, Debug)]
pub enum ConfigAction {
    /// Show the path and contents of the configuration file
    List,

    /// Print the absolute file path to config.toml
    Path,

    /// Modify a specific configuration value (e.g. config set prompt "jazz")
    Set {
        /// Configuration key to modify (model, resources, prompt, temperature, topk, midi_gate,
        /// cfg_text, cfg_notes, cfg_drums, drumless, volume_db, output_dir)
        key: String,

        /// New value for the configuration key (negative numbers OK, e.g. -6.0)
        #[arg(allow_hyphen_values = true)]
        value: String,
    },
}

/// Handle the `config` subcommand (list / path / set).
pub fn handle_config(mut config: AppConfig, action: ConfigAction) {
    match action {
        ConfigAction::Path => {
            println!("{}", get_config_path().display());
        }
        ConfigAction::List => {
            let path = get_config_path();
            println!("Config File Path: {}\n", path.display());
            if let Ok(content) = std::fs::read_to_string(&path) {
                println!("{}", content);
            } else if let Ok(serialized) = toml::to_string_pretty(&config) {
                println!("# (default settings; file not yet saved)\n{}", serialized);
            }
        }
        ConfigAction::Set { key, value } => {
            match key.as_str() {
                "model" => {
                    config.model = if value.is_empty() || value == "none" {
                        None
                    } else {
                        Some(value.clone())
                    };
                }
                "resources" => config.resources = value.clone(),
                "prompt" => config.prompt = value.clone(),
                "temperature" => config.temperature = parse_or_exit(&value, "temperature (float)"),
                "topk" => config.topk = parse_or_exit(&value, "topk (integer)"),
                "midi_gate" => config.midi_gate = parse_or_exit(&value, "midi_gate (true/false)"),
                "cfg_text" => config.cfg_text = parse_or_exit(&value, "cfg_text (float)"),
                "cfg_notes" => config.cfg_notes = parse_or_exit(&value, "cfg_notes (float)"),
                "cfg_drums" => config.cfg_drums = parse_or_exit(&value, "cfg_drums (float)"),
                "drumless" => config.drumless = parse_or_exit(&value, "drumless (true/false)"),
                "volume_db" => config.volume_db = parse_or_exit(&value, "volume_db (float)"),
                "output_dir" => config.output_dir = value.clone(),
                _ => {
                    eprintln!("❌ Error: Unknown configuration key '{}'", key);
                    eprintln!("Valid keys: model, resources, prompt, temperature, topk, midi_gate, cfg_text, cfg_notes, cfg_drums, drumless, volume_db, output_dir");
                    std::process::exit(1);
                }
            }
            if let Err(err) = save_config(&config) {
                eprintln!("❌ Error: Failed to save config: {}", err);
                std::process::exit(1);
            }
            println!("✓ Successfully set '{}' to '{}' in config!", key, value);
        }
    }
}

/// Parse a config value or exit(1) with a descriptive error.
fn parse_or_exit<T: std::str::FromStr>(value: &str, what: &str) -> T {
    value.parse::<T>().unwrap_or_else(|_| {
        eprintln!("❌ Error: Failed to parse {} value: '{}'", what, value);
        std::process::exit(1);
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cli_parses_play_with_negative_volume_db() {
        let parsed = Cli::try_parse_from([
            "magenta-rust-player",
            "play",
            "--prompt",
            "warm jazz",
            "--volume-db",
            "-6.5",
        ])
        .expect("should parse play args");

        match parsed.command {
            Some(Commands::Play(args)) => {
                assert_eq!(args.prompt.as_deref(), Some("warm jazz"));
                assert_eq!(args.volume_db, Some(-6.5));
            }
            _ => panic!("expected Play subcommand"),
        }
    }

    #[test]
    fn cli_parses_play_with_midi_flags() {
        let parsed = Cli::try_parse_from([
            "magenta-rust-player",
            "play",
            "--midi",
            "examples/midi/d-hijaz-carol.mid",
            "--midi-loop",
            "false",
            "--midi-transpose",
            "-2",
            "--midi-tempo",
            "1.25",
            "--midi-channel",
            "1",
            "--cfg-notes",
            "6.5",
        ])
        .expect("should parse midi play args");

        match parsed.command {
            Some(Commands::Play(args)) => {
                assert_eq!(
                    args.midi.as_deref(),
                    Some(std::path::Path::new("examples/midi/d-hijaz-carol.mid"))
                );
                assert!(!args.midi_loop);
                assert_eq!(args.midi_transpose, -2);
                assert!((args.midi_tempo - 1.25).abs() < 1e-6);
                assert_eq!(args.midi_channel, Some(1));
                assert_eq!(args.cfg_notes, Some(6.5));
            }
            _ => panic!("expected Play subcommand"),
        }
    }

    #[test]
    fn cli_parses_play_with_midi_ws_flag() {
        let parsed = Cli::try_parse_from([
            "magenta-rust-player",
            "play",
            "--midi-ws",
            "ws://127.0.0.1:8765",
            "--midi-transpose",
            "3",
            "--cfg-notes",
            "5.0",
        ])
        .expect("should parse --midi-ws args");

        match parsed.command {
            Some(Commands::Play(args)) => {
                assert_eq!(args.midi_ws.as_deref(), Some("ws://127.0.0.1:8765"));
                assert_eq!(args.midi_transpose, 3);
                assert_eq!(args.cfg_notes, Some(5.0));
            }
            _ => panic!("expected Play subcommand"),
        }
    }

    #[test]
    fn cli_parses_config_set_negative_value() {
        let parsed = Cli::try_parse_from([
            "magenta-rust-player",
            "config",
            "set",
            "volume_db",
            "-3.0",
        ])
        .expect("should parse config set");

        match parsed.command {
            Some(Commands::Config(cfg)) => match cfg.action {
                ConfigAction::Set { key, value } => {
                    assert_eq!(key, "volume_db");
                    assert_eq!(value, "-3.0");
                }
                _ => panic!("expected ConfigAction::Set"),
            },
            _ => panic!("expected Config subcommand"),
        }
    }
}

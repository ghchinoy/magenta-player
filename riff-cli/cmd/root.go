package cmd

import (
	"encoding/json"
	"fmt"
	"os"

	"github.com/spf13/cobra"
	"github.com/spf13/viper"

	"github.com/ghchinoy/magenta-player/riff-cli/internal/config"
	"github.com/ghchinoy/magenta-player/riff-cli/internal/style"
)

const (
	groupWorkflow    = "workflow"
	groupDiagnostics = "diagnostics"
)

// AppState holds resolved runtime config and styling shared across subcommands.
type AppState struct {
	Config  *config.Config
	Palette style.Palette
	Viper   *viper.Viper
}

var (
	flagConfigFile     string
	flagOutput         string
	flagJSON           bool
	flagNoColor        bool
	flagMRTBinary      string
	flagMRTModel       string
	flagGenAIModel     string
	flagBackend        string
	flagSpecializerDir string
	flagAdapterRepo    string
	flagAnalyzeBackend string

	app = &AppState{Viper: viper.New()}
)

var rootCmd = &cobra.Command{
	Use:   "magenta-riff",
	Short: "Orchestrate Gemini musical analysis and Magenta RT3 audio-to-audio riffs",
	Long: `magenta-riff pairs the Google GenAI Go SDK (Gemini multimodal analysis) with
Magenta RealTime 3 (mrt3_base) audio-to-audio stem generation and FFmpeg
40 ms-aligned spectral-pocket mixing.

Designed for both human producers (clean semantic output) and automated coding
agents (deterministic --json payloads, --dry-run planning, and headless auth).`,
	Example: `  # Verify ffmpeg, Magenta RT3 assets, and GenAI credentials
  magenta-riff doctor

  # Download missing Magenta RT3 weights and initialize XDG config
  magenta-riff setup --yes

  # Analyze an input video/WAV with Gemini and return top 3 riff proposals as JSON
  magenta-riff analyze clip.mp4 --genai-model gemini-helium --limit 3 --json

  # Preview a full end-to-end riff pipeline without executing heavy inference
  magenta-riff riff clip.mp4 --role bass+other --prompt "electro qawwali synthwave" --dry-run

  # Mix an isolated MRT3 stem with automatic 40ms trim and midrange lead pocket
  magenta-riff mix --original in.wav --stem stem.wav --role bass+other --out mix.wav`,
	SilenceUsage:  true,
	SilenceErrors: true,
	PersistentPreRunE: func(cmd *cobra.Command, _ []string) error {
		cfg, err := config.Load(app.Viper, flagConfigFile)
		if err != nil {
			return err
		}
		if cmd.Flags().Changed("json") {
			cfg.JSONOutput = flagJSON
		}
		if cmd.Flags().Changed("output") {
			switch flagOutput {
			case "json":
				cfg.JSONOutput = true
			case "text":
				cfg.JSONOutput = false
			default:
				return fmt.Errorf("unsupported --output format %q (valid: text, json)", flagOutput)
			}
		}
		if cmd.Flags().Changed("no-color") {
			cfg.NoColor = flagNoColor
		}
		if cmd.Flags().Changed("mrt-binary") {
			cfg.MRTBinary = flagMRTBinary
		}
		if cmd.Flags().Changed("mrt-model") {
			cfg.MRTModel = flagMRTModel
		}
		if cmd.Flags().Changed("genai-model") {
			cfg.GenAIModel = flagGenAIModel
		}
		if cmd.Flags().Changed("genai-backend") {
			cfg.GenAIBackend = flagBackend
		}
		if cmd.Flags().Changed("adapter-repo") {
			cfg.AdapterRepo = flagAdapterRepo
		}
		if cmd.Flags().Changed("specializer-dir") || cmd.Flags().Changed("adapter-repo") {
			if cmd.Flags().Changed("specializer-dir") {
				cfg.SpecializerDir = flagSpecializerDir
			}
			cfg.SpecializerAdapter = config.DetectSpecializerAdapterWithRepo(cfg.SpecializerDir, cfg.AdapterRepo)
		}
		if cmd.Flags().Changed("analyze-backend") {
			cfg.AnalyzeBackend = flagAnalyzeBackend
		}
		app.Config = cfg
		app.Palette = style.New(cfg.NoColor || cfg.JSONOutput, os.Stdout)
		return nil
	},
}

// Execute runs the root Cobra command and surfaces actionable errors cleanly.
func Execute() error {
	if err := rootCmd.Execute(); err != nil {
		pal := style.New(flagNoColor || flagJSON, os.Stderr)
		fmt.Fprintf(os.Stderr, "%s %v\n", pal.Fail.Render("Error:"), err)
		return err
	}
	return nil
}

func init() {
	rootCmd.AddGroup(
		&cobra.Group{ID: groupWorkflow, Title: "Workflow Commands:"},
		&cobra.Group{ID: groupDiagnostics, Title: "Diagnostics:"},
	)

	pf := rootCmd.PersistentFlags()
	pf.StringVar(&flagConfigFile, "config", "", "Path to XDG config YAML (default ~/.config/magenta-riff/config.yaml)")
	pf.StringVar(&flagOutput, "output", "text", "Output format: text or json")
	pf.BoolVar(&flagJSON, "json", false, "Shorthand for --output json (machine-readable JSON to stdout)")
	pf.BoolVar(&flagNoColor, "no-color", false, "Disable ANSI terminal colors (also honors NO_COLOR and MAGENTA_RIFF_NO_TUI)")
	pf.StringVar(&flagMRTBinary, "mrt-binary", "", "Path to upstream Magenta RT3 'mrt' CLI binary")
	pf.StringVar(&flagMRTModel, "mrt-model", config.DefaultMRTModel, "Magenta RT3 model variant (e.g. mrt3_base)")
	pf.StringVar(&flagGenAIModel, "genai-model", config.DefaultGenAIModel, "Gemini model ID for musical analysis (gemini-helium, gemini-4-neon, gemini-4-hydrogen, gemini-4-carbon)")
	pf.StringVar(&flagBackend, "genai-backend", "auto", "GenAI backend: auto, gemini-api, or vertex")
	pf.StringVar(&flagSpecializerDir, "specializer-dir", "", "Path to local music-specializer repo (auto-detected if adjacent)")
	pf.StringVar(&flagAdapterRepo, "adapter-repo", config.DefaultHFAdapterRepo, "Hugging Face Hub repo ID for Path A MLX LoRA auto-download")
	pf.StringVar(&flagAnalyzeBackend, "analyze-backend", config.DefaultAnalyzeBackend, "Default analysis backend: auto (local-first + Gemini escalation), local, or gemini")

	_ = app.Viper.BindPFlag("json", pf.Lookup("json"))
	_ = app.Viper.BindPFlag("no_color", pf.Lookup("no-color"))
	_ = app.Viper.BindPFlag("mrt_binary", pf.Lookup("mrt-binary"))
	_ = app.Viper.BindPFlag("mrt_model", pf.Lookup("mrt-model"))
	_ = app.Viper.BindPFlag("genai_model", pf.Lookup("genai-model"))
	_ = app.Viper.BindPFlag("genai_backend", pf.Lookup("genai-backend"))
	_ = app.Viper.BindPFlag("specializer_dir", pf.Lookup("specializer-dir"))
	_ = app.Viper.BindPFlag("adapter_repo", pf.Lookup("adapter-repo"))
	_ = app.Viper.BindPFlag("analyze_backend", pf.Lookup("analyze-backend"))

	applyStyledUsageTemplate(rootCmd)
}

func applyStyledUsageTemplate(cmd *cobra.Command) {
	pal := style.New(os.Getenv("NO_COLOR") != "" || os.Getenv("MAGENTA_RIFF_NO_TUI") != "", os.Stdout)
	usageHeader := pal.Accent.Render("Usage:")
	examplesHeader := pal.Accent.Render("Examples:")
	flagsHeader := pal.Accent.Render("Flags:")
	globalFlagsHeader := pal.Accent.Render("Global Flags:")

	tmpl := fmt.Sprintf(`%s{{if .Runnable}}
  {{.UseLine}}{{end}}{{if .HasAvailableSubCommands}}
  {{.CommandPath}} [command]{{end}}{{if gt (len .Aliases) 0}}

Aliases:
  {{.NameAndAliases}}{{end}}{{if .HasExample}}

%s
{{.Example}}{{end}}{{if .HasAvailableSubCommands}}{{$cmds := .Commands}}{{if eq (len .Groups) 0}}

Available Commands:{{range $cmds}}{{if (or .IsAvailableCommand (eq .Name "help"))}}
  {{rpad .Name .NamePadding }} {{.Short}}{{end}}{{end}}{{else}}{{range $group := .Groups}}

{{.Title}}{{range $cmds}}{{if (and (eq .GroupID $group.ID) (or .IsAvailableCommand (eq .Name "help")))}}
  {{rpad .Name .NamePadding }} {{.Short}}{{end}}{{end}}{{end}}{{if not .AllChildCommandsHaveGroup}}

Additional Commands:{{range $cmds}}{{if (and (eq .GroupID "") (or .IsAvailableCommand (eq .Name "help")))}}
  {{rpad .Name .NamePadding }} {{.Short}}{{end}}{{end}}{{end}}{{end}}{{end}}{{if .HasAvailableLocalFlags}}

%s
{{.LocalFlags.FlagUsages | trimTrailingWhitespaces}}{{end}}{{if .HasAvailableInheritedFlags}}

%s
{{.InheritedFlags.FlagUsages | trimTrailingWhitespaces}}{{end}}{{if .HasHelpSubCommands}}

Additional help topics:{{range .Commands}}{{if .IsAdditionalHelpTopicCommand}}
  {{rpad .CommandPath .CommandPathPadding}} {{.Short}}{{end}}{{end}}{{end}}{{if .HasAvailableSubCommands}}

Use "{{.CommandPath}} [command] --help" for more information about a command.{{end}}
`, usageHeader, examplesHeader, flagsHeader, globalFlagsHeader)

	cmd.SetUsageTemplate(tmpl)
}

func emitJSON(payload any) error {
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	return enc.Encode(payload)
}

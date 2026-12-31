package cmd

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/spf13/cobra"

	"github.com/ghchinoy/magenta-player/riff-cli/internal/analyzer"
	"github.com/ghchinoy/magenta-player/riff-cli/internal/media"
	"github.com/ghchinoy/magenta-player/riff-cli/internal/style"
)

var (
	analyzeLimit             int
	analyzeStyleFocus        string
	analyzeOutPath           string
	analyzeBackend           string
	analyzePrefilter         string
	analyzeEscalateThreshold float64
	analyzeNoLLM             bool
	analyzeMIDIOut           string
	analyzeABCOut            string
	analyzeMusicXMLOut       string
	analyzeDryRun            bool
)

var analyzeCmd = &cobra.Command{
	Use:     "analyze <audio-or-video>",
	GroupID: groupWorkflow,
	Short:   "Analyze input music (local Gemma 4 LoRA or Gemini) and propose MRT3 riffs",
	Long: `Probes an audio or video file with ffprobe, extracts a 48 kHz WAV if needed,
and analyzes tempo, meter, key/mode, song sections, and tailored Magenta RT3
accompaniment recipes. Supports local-first Assistive Ear + promoted Gemma 4 E4B
Path A MLX LoRA with automatic confidence escalation to Gemini (--backend auto),
strictly offline local execution (--backend local), or direct Gemini API/Vertex
inference (--backend gemini).`,
	Example: `  # Inspect probe metadata and validate request without calling models
  magenta-riff analyze clip.mp4 --dry-run

  # Local-first Assistive Ear + Gemma 4 Path A LoRA with automatic Gemini escalation
  magenta-riff analyze input.wav --backend auto --limit 3 --json

  # Force direct Gemini analysis with gemini-helium and save RiffPlan JSON
  magenta-riff analyze input.wav --backend gemini --genai-model gemini-helium --focus "electro qawwali synthwave" --out plan.json`,
	Args: cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		ctx := cmd.Context()
		inputPath := args[0]

		if _, err := os.Stat(inputPath); err != nil {
			app.Palette.PrintHint(os.Stderr, fmt.Sprintf("ls -lh %q", filepath.Dir(inputPath)))
			return fmt.Errorf("input file %q not accessible: %w", inputPath, err)
		}

		probe, err := media.Probe(ctx, inputPath)
		if err != nil {
			app.Palette.PrintHint(os.Stderr, "magenta-riff doctor")
			return err
		}

		backend := analyzeBackend
		if !cmd.Flags().Changed("backend") {
			backend = app.Config.AnalyzeBackend
		}
		threshold := analyzeEscalateThreshold
		if !cmd.Flags().Changed("escalate-threshold") {
			threshold = app.Config.EscalateThreshold
		}
		prefilter := analyzePrefilter
		if !cmd.Flags().Changed("prefilter") {
			prefilter = app.Config.EarPrefilter
		}

		if analyzeDryRun {
			preview := map[string]any{
				"dry_run":             true,
				"input":               probe,
				"analyze_backend":     backend,
				"ear_prefilter":       prefilter,
				"escalate_threshold":  threshold,
				"specializer_dir":     app.Config.SpecializerDir,
				"specializer_adapter": app.Config.SpecializerAdapter,
				"genai_backend":       app.Config.ResolvedBackend(),
				"genai_model":         app.Config.GenAIModel,
				"limit":               analyzeLimit,
				"style_focus":         analyzeStyleFocus,
				"out":                 analyzeOutPath,
			}
			if app.Config.JSONOutput {
				return emitJSON(preview)
			}
			pal := app.Palette
			fmt.Println(pal.Accent.Render("Dry-run: analyze"))
			fmt.Printf("  %s %s (%.2fs, %d Hz, %d ch)\n", pal.Muted.Render("Input:  "), inputPath, probe.DurationSeconds, probe.SampleRate, probe.Channels)
			fmt.Printf("  %s %s (prefilter=%s, fallback: %s via %s)\n", pal.Muted.Render("Backend:"), backend, prefilter, app.Config.GenAIModel, app.Config.ResolvedBackend())
			fmt.Printf("  %s %d proposal(s)\n", pal.Muted.Render("Limit:  "), analyzeLimit)
			return nil
		}

		wavPath, cleanup, err := ensureWAV(ctx, inputPath, probe)
		if err != nil {
			return err
		}
		defer cleanup()

		localClient, localErr := analyzer.NewLocalClient(app.Config)
		cloudClient, cloudErr := analyzer.NewClient(ctx, app.Config)

		var localArg analyzer.LocalPlanAnalyzer
		if localErr == nil {
			localArg = localClient
		}
		var cloudArg analyzer.PlanAnalyzer
		if cloudErr == nil {
			cloudArg = cloudClient
		}

		plan, err := analyzer.AnalyzeWithEscalation(ctx, analyzer.EscalationRequest{
			Backend:    backend,
			CloudModel: app.Config.GenAIModel,
			Local: analyzer.LocalRequest{
				AudioPath:         wavPath,
				Engine:            "fast_yin_40ms",
				Prefilter:         prefilter,
				AdapterPath:       app.Config.SpecializerAdapter,
				NoLLM:             analyzeNoLLM,
				EscalateThreshold: threshold,
				MaxRiffs:          analyzeLimit,
				StyleFocus:        analyzeStyleFocus,
				MIDIOut:           analyzeMIDIOut,
				ABCOut:            analyzeABCOut,
				MusicXMLOut:       analyzeMusicXMLOut,
			},
		}, localArg, cloudArg)
		if err != nil {
			if errors.Is(err, analyzer.ErrMissingCredentials) {
				app.Palette.PrintHint(os.Stderr, "export GEMINI_API_KEY=<your-key>  # or pass --backend local")
			}
			if errors.Is(err, analyzer.ErrSpecializerUnavailable) {
				app.Palette.PrintHint(os.Stderr, "export MAGENTA_RIFF_SPECIALIZER_DIR=~/projects/music-specializer")
			}
			return err
		}

		if analyzeOutPath != "" {
			raw, marshalErr := json.MarshalIndent(plan, "", "  ")
			if marshalErr != nil {
				return fmt.Errorf("marshaling RiffPlan: %w", marshalErr)
			}
			if writeErr := os.WriteFile(analyzeOutPath, append(raw, '\n'), 0o644); writeErr != nil {
				return fmt.Errorf("writing RiffPlan to %q: %w", analyzeOutPath, writeErr)
			}
		}

		if app.Config.JSONOutput {
			return emitJSON(plan)
		}

		renderPlanHuman(plan)
		return nil
	},
}

func init() {
	analyzeCmd.Flags().IntVar(&analyzeLimit, "limit", 3, "Maximum number of MRT3 riff proposals to return")
	analyzeCmd.Flags().StringVar(&analyzeStyleFocus, "focus", "", "Optional musical vibe or genre direction to prioritize")
	analyzeCmd.Flags().StringVar(&analyzeOutPath, "out", "", "Optional path to write the structured RiffPlan JSON")
	analyzeCmd.Flags().StringVar(&analyzeBackend, "backend", "auto", "Analysis backend: auto (local-first + Gemini escalation), local, or gemini")
	analyzeCmd.Flags().StringVar(&analyzePrefilter, "prefilter", "auto", "Ear DSP pre-filter: auto (adaptive percussive HPSS gate), hpss, or none")
	analyzeCmd.Flags().Float64Var(&analyzeEscalateThreshold, "escalate-threshold", 0.78, "Confidence floor below which auto mode escalates to Gemini")
	analyzeCmd.Flags().BoolVar(&analyzeNoLLM, "no-llm", false, "Skip local Gemma 4 LoRA and use deterministic Assistive Ear only")
	analyzeCmd.Flags().StringVar(&analyzeMIDIOut, "midi-out", "", "Optional path to also export MRT2-playable .mid file")
	analyzeCmd.Flags().StringVar(&analyzeABCOut, "abc-out", "", "Optional path to also export ABC notation file")
	analyzeCmd.Flags().StringVar(&analyzeMusicXMLOut, "musicxml-out", "", "Optional path to also export MusicXML score")
	analyzeCmd.Flags().BoolVar(&analyzeDryRun, "dry-run", false, "Probe input and validate settings without calling models")
	rootCmd.AddCommand(analyzeCmd)
}

func ensureWAV(ctx context.Context, inputPath string, probe *media.ProbeInfo) (string, func(), error) {
	if !probe.HasVideo && strings.EqualFold(filepath.Ext(inputPath), ".wav") && probe.SampleRate == media.DefaultSampleRate && probe.Channels == 2 {
		return inputPath, func() {}, nil
	}
	tmpFile, err := os.CreateTemp("", "magenta-riff-*.wav")
	if err != nil {
		return "", func() {}, fmt.Errorf("creating temporary WAV file: %w", err)
	}
	tmpPath := tmpFile.Name()
	_ = tmpFile.Close()

	if err := media.ExtractWAV(ctx, inputPath, tmpPath); err != nil {
		_ = os.Remove(tmpPath)
		return "", func() {}, err
	}
	return tmpPath, func() { _ = os.Remove(tmpPath) }, nil
}

func renderPlanHuman(plan *analyzer.RiffPlan) {
	pal := app.Palette
	fmt.Println(pal.Accent.Render("Musical Analysis"))
	fmt.Printf("  %s\n", plan.Summary)
	fmt.Printf("  %s %.0f BPM | %s | %s\n", pal.Muted.Render("Groove:"), plan.TempoBPM, plan.Meter, plan.KeyOrMode)
	if plan.Backend != "" {
		gateBadge := pal.Pass.Render("LOCAL")
		escTag := ""
		if plan.Escalated {
			gateBadge = pal.Warn.Render("ESCALATED")
			escTag = fmt.Sprintf(" (%s)", plan.EscalationReason)
		} else if plan.NeedsEscalation {
			gateBadge = pal.Warn.Render("LOW-CONF")
			if plan.EscalationReason != "" {
				escTag = fmt.Sprintf(" (%s)", plan.EscalationReason)
			}
		} else if plan.EscalationReason != "" {
			escTag = fmt.Sprintf(" (%s)", plan.EscalationReason)
		}
		fmt.Printf("  %s %s %s (confidence=%.2f)%s\n", pal.Muted.Render("Engine:"), gateBadge, plan.Backend, plan.Confidence, escTag)
	}
	fmt.Printf("  %s %s\n", pal.Muted.Render("Open:  "), strings.Join(plan.OpenBands, ", "))
	if plan.Symbolic != nil {
		if plan.Symbolic.EarEngine != "" {
			prefInfo := plan.Symbolic.EarPrefilter
			if plan.Symbolic.EarAppliedPrefilter != "" && plan.Symbolic.EarAppliedPrefilter != prefInfo {
				prefInfo = fmt.Sprintf("%s->%s", prefInfo, plan.Symbolic.EarAppliedPrefilter)
			}
			percInfo := ""
			if plan.Symbolic.EarPercussiveRatio != nil {
				percInfo = fmt.Sprintf(", perc=%.2f", *plan.Symbolic.EarPercussiveRatio)
			}
			adapterLabel := filepath.Base(plan.Symbolic.AdapterPath)
			if adapterLabel == "." || adapterLabel == "" {
				adapterLabel = "ear-only"
			}
			fmt.Printf("  %s %s (prefilter=%s%s, ear=%.0fms, lora=%.0fms, adapter=%s)\n",
				pal.Muted.Render("Ear:   "), plan.Symbolic.EarEngine, prefInfo, percInfo,
				plan.Symbolic.EarLatencyMS, plan.Symbolic.LLMLatencyMS, adapterLabel)
		}
		if len(plan.Symbolic.Chords) > 0 {
			fmt.Printf("  %s %s (%d notes, scale adherence=%.0f%%)\n",
				pal.Muted.Render("Chords:"), strings.Join(plan.Symbolic.Chords, " - "),
				plan.Symbolic.NoteCount, plan.Symbolic.ScaleAdherence*100)
		}
		if plan.Symbolic.MIDIPath != "" {
			fmt.Printf("  %s %s\n", pal.Muted.Render("MIDI:  "), plan.Symbolic.MIDIPath)
		}
		if plan.Symbolic.ABCPath != "" {
			fmt.Printf("  %s %s\n", pal.Muted.Render("ABC:   "), plan.Symbolic.ABCPath)
		}
		if plan.Symbolic.MusicXMLPath != "" {
			fmt.Printf("  %s %s\n", pal.Muted.Render("XML:   "), plan.Symbolic.MusicXMLPath)
		}
	}
	fmt.Println()
	fmt.Println(pal.Accent.Render("Proposed MRT3 Riffs"))
	for i, prop := range plan.Proposals {
		idCol := pal.ID.Render(style.PadRight(fmt.Sprintf("#%d", i+1), 3))
		roleCol := pal.Command.Render(style.PadRight(prop.Role, 12))
		fmt.Printf("  %s %s %s\n", idCol, roleCol, prop.Name)
		fmt.Printf("      %s %q\n", pal.Muted.Render("Prompt:"), prop.Prompt)
		fmt.Printf("      %s gain=%.2f eq=%.0fHz/%.1fdB cfg=%.1f/%.1f/%.1f\n",
			pal.Muted.Render("Mix:   "), prop.StemGain, prop.EQPocketHz, prop.EQPocketDB,
			prop.CFGAudio, prop.CFGMusicCoCa, prop.CFGRole)
	}
}

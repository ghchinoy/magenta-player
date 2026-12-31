package cmd

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/spf13/cobra"

	"github.com/ghchinoy/magenta-player/riff-cli/internal/analyzer"
	"github.com/ghchinoy/magenta-player/riff-cli/internal/media"
)

var (
	transcribeBackend           string
	transcribeEngine            string
	transcribePrefilter         string
	transcribeBPM               float64
	transcribeEscalateThreshold float64
	transcribeNoLLM             bool
	transcribeOutDir            string
	transcribeMIDIOut           string
	transcribeABCOut            string
	transcribeMusicXMLOut       string
	transcribePlanOut           string
	transcribeFocus             string
	transcribeLimit             int
	transcribeDryRun            bool
)

var transcribeCmd = &cobra.Command{
	Use:     "transcribe <audio-or-video>",
	GroupID: groupWorkflow,
	Short:   "Transcribe audio locally into MRT2 MIDI, ABC, MusicXML, and RiffPlan",
	Long: `Runs the local-first Music Specializer pipeline (40 ms Assistive Ear +
promoted Gemma 4 E4B Path A Symbolic MLX LoRA) to transcribe a recording into:
  - MRT2-playable Standard MIDI File (.mid, Format 0 PPQN=480, melodic ch 0)
  - Deterministic ABC notation (.abc) and MusicXML (.musicxml)
  - MRT3 RiffPlan JSON with automatic confidence escalation to Gemini (gemini-helium / gemini-4-neon).

In 'auto' mode (default), confident monophonic/modal phrases complete 100% locally
in ~1.7s without cloud calls; low-confidence or polyphonic clips automatically
escalate to Gemini while keeping the local MIDI/ABC/MusicXML exports intact.`,
	Example: `  # Preview artifact paths and backend routing without running inference
  magenta-riff transcribe hum.wav --out-dir ./out --dry-run

  # Local-first transcription with automatic Gemini confidence escalation
  magenta-riff transcribe hum.wav --out-dir ./out --json

  # Strictly offline local mode (Assistive Ear + Path A MLX LoRA, zero cloud calls)
  magenta-riff transcribe motif.wav --backend local --midi-out motif.mid --abc-out motif.abc

  # Ultra-fast zero-LLM Assistive Ear MIDI export (~6 ms) for MRT2 conditioning
  magenta-riff transcribe hum.wav --backend local --no-llm --midi-out hum.mid`,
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

		backend := transcribeBackend
		if !cmd.Flags().Changed("backend") {
			backend = app.Config.AnalyzeBackend
		}
		threshold := transcribeEscalateThreshold
		if !cmd.Flags().Changed("escalate-threshold") {
			threshold = app.Config.EscalateThreshold
		}
		prefilter := transcribePrefilter
		if !cmd.Flags().Changed("prefilter") {
			prefilter = app.Config.EarPrefilter
		}

		outDir := transcribeOutDir
		if outDir == "" {
			outDir = filepath.Dir(inputPath)
		}
		base := strings.TrimSuffix(filepath.Base(inputPath), filepath.Ext(inputPath))

		midiOut := transcribeMIDIOut
		if midiOut == "" {
			midiOut = filepath.Join(outDir, base+".mid")
		}
		abcOut := transcribeABCOut
		if abcOut == "" {
			abcOut = filepath.Join(outDir, base+".abc")
		}
		xmlOut := transcribeMusicXMLOut
		if xmlOut == "" {
			xmlOut = filepath.Join(outDir, base+".musicxml")
		}
		planOut := transcribePlanOut
		if planOut == "" {
			planOut = filepath.Join(outDir, base+"-plan.json")
		}

		if transcribeDryRun {
			preview := map[string]any{
				"dry_run":             true,
				"input":               probe,
				"backend":             backend,
				"ear_engine":          transcribeEngine,
				"ear_prefilter":       prefilter,
				"no_llm":              transcribeNoLLM,
				"escalate_threshold":  threshold,
				"specializer_dir":     app.Config.SpecializerDir,
				"specializer_adapter": app.Config.SpecializerAdapter,
				"genai_model":         app.Config.GenAIModel,
				"genai_backend":       app.Config.ResolvedBackend(),
				"outputs": map[string]string{
					"midi":     midiOut,
					"abc":      abcOut,
					"musicxml": xmlOut,
					"plan":     planOut,
				},
			}
			if app.Config.JSONOutput {
				return emitJSON(preview)
			}
			pal := app.Palette
			fmt.Println(pal.Accent.Render("Dry-run: transcribe"))
			fmt.Printf("  %s %s (%.2fs, %d Hz, %d ch)\n", pal.Muted.Render("Input:   "), inputPath, probe.DurationSeconds, probe.SampleRate, probe.Channels)
			fmt.Printf("  %s %s (ear=%s, prefilter=%s, threshold=%.2f, fallback=%s)\n", pal.Muted.Render("Backend: "), backend, transcribeEngine, prefilter, threshold, app.Config.GenAIModel)
			fmt.Printf("  %s %s\n", pal.Muted.Render("MIDI:    "), midiOut)
			fmt.Printf("  %s %s\n", pal.Muted.Render("ABC:     "), abcOut)
			fmt.Printf("  %s %s\n", pal.Muted.Render("MusicXML:"), xmlOut)
			fmt.Printf("  %s %s\n", pal.Muted.Render("Plan:    "), planOut)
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
				Engine:            transcribeEngine,
				Prefilter:         prefilter,
				BPM:               transcribeBPM,
				AdapterPath:       app.Config.SpecializerAdapter,
				NoLLM:             transcribeNoLLM,
				EscalateThreshold: threshold,
				MaxRiffs:          transcribeLimit,
				StyleFocus:        transcribeFocus,
				MIDIOut:           midiOut,
				ABCOut:            abcOut,
				MusicXMLOut:       xmlOut,
			},
		}, localArg, cloudArg)
		if err != nil {
			if errors.Is(err, analyzer.ErrSpecializerUnavailable) {
				app.Palette.PrintHint(os.Stderr, "export MAGENTA_RIFF_SPECIALIZER_DIR=~/projects/music-specializer")
			}
			if errors.Is(err, analyzer.ErrMissingCredentials) {
				app.Palette.PrintHint(os.Stderr, "export GEMINI_API_KEY=<your-key>  # or pass --backend local")
			}
			return err
		}

		if planOut != "" {
			if mkErr := os.MkdirAll(filepath.Dir(planOut), 0o755); mkErr != nil {
				return fmt.Errorf("creating output directory for %q: %w", planOut, mkErr)
			}
			raw, marshalErr := json.MarshalIndent(plan, "", "  ")
			if marshalErr != nil {
				return fmt.Errorf("marshaling RiffPlan: %w", marshalErr)
			}
			if writeErr := os.WriteFile(planOut, append(raw, '\n'), 0o644); writeErr != nil {
				return fmt.Errorf("writing RiffPlan to %q: %w", planOut, writeErr)
			}
		}

		if app.Config.JSONOutput {
			return emitJSON(plan)
		}

		renderPlanHuman(plan)
		if plan.Symbolic != nil && plan.Symbolic.MRT2Command != "" {
			fmt.Println()
			fmt.Println(app.Palette.Accent.Render("Play Directly in Magenta RT2"))
			fmt.Printf("  %s\n", app.Palette.Command.Render(plan.Symbolic.MRT2Command))
		}
		return nil
	},
}

func init() {
	transcribeCmd.Flags().StringVar(&transcribeBackend, "backend", "auto", "Routing backend: auto (local-first + Gemini escalation), local, or gemini")
	transcribeCmd.Flags().StringVar(&transcribeEngine, "engine", "fast_yin_40ms", "Assistive Ear engine: fast_yin_40ms, pyin, or basic_pitch")
	transcribeCmd.Flags().StringVar(&transcribePrefilter, "prefilter", "auto", "Ear DSP pre-filter: auto (adaptive percussive HPSS gate), hpss, or none")
	transcribeCmd.Flags().Float64Var(&transcribeBPM, "bpm", 0, "Optional BPM override (0 = auto-detect)")
	transcribeCmd.Flags().Float64Var(&transcribeEscalateThreshold, "escalate-threshold", 0.78, "Confidence floor below which auto mode escalates to Gemini")
	transcribeCmd.Flags().BoolVar(&transcribeNoLLM, "no-llm", false, "Skip local Gemma 4 LoRA and use deterministic Assistive Ear only")
	transcribeCmd.Flags().StringVar(&transcribeOutDir, "out-dir", "", "Output directory for .mid, .abc, .musicxml, and -plan.json (defaults to input directory)")
	transcribeCmd.Flags().StringVar(&transcribeMIDIOut, "midi-out", "", "Explicit output path for MRT2-playable .mid file")
	transcribeCmd.Flags().StringVar(&transcribeABCOut, "abc-out", "", "Explicit output path for ABC notation file")
	transcribeCmd.Flags().StringVar(&transcribeMusicXMLOut, "musicxml-out", "", "Explicit output path for MusicXML score")
	transcribeCmd.Flags().StringVar(&transcribePlanOut, "plan-out", "", "Explicit output path for MRT3 RiffPlan JSON")
	transcribeCmd.Flags().StringVar(&transcribeFocus, "focus", "", "Optional musical vibe or genre direction for MRT3 proposals")
	transcribeCmd.Flags().IntVar(&transcribeLimit, "limit", 3, "Maximum number of MRT3 riff proposals to return")
	transcribeCmd.Flags().BoolVar(&transcribeDryRun, "dry-run", false, "Probe input and print planned outputs without running inference")
	rootCmd.AddCommand(transcribeCmd)
}

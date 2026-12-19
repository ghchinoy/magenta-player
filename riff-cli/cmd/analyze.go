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
	analyzeLimit      int
	analyzeStyleFocus string
	analyzeOutPath    string
	analyzeDryRun     bool
)

var analyzeCmd = &cobra.Command{
	Use:     "analyze <audio-or-video>",
	GroupID: groupWorkflow,
	Short:   "Analyze input music with Gemini and propose MRT3 riffs",
	Long: `Probes an audio or video file with ffprobe, extracts a 48 kHz WAV if needed,
and calls the Google GenAI Go SDK with a strict JSON ResponseSchema to identify
tempo, meter, key/mode, song sections, open frequency space, and tailored
Magenta RT3 accompaniment recipes.`,
	Example: `  # Inspect probe metadata and validate request without calling Gemini
  magenta-riff analyze clip.mp4 --dry-run

  # Analyze with gemini-helium and emit structured JSON proposals
  magenta-riff analyze input.wav --genai-model gemini-helium --limit 3 --json

  # Focus proposals on a specific vibe and save the RiffPlan JSON to disk
  magenta-riff analyze input.wav --focus "electro qawwali synthwave" --out plan.json`,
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

		if analyzeDryRun {
			preview := map[string]any{
				"dry_run":       true,
				"input":         probe,
				"genai_backend": app.Config.ResolvedBackend(),
				"genai_model":   app.Config.GenAIModel,
				"limit":         analyzeLimit,
				"style_focus":   analyzeStyleFocus,
				"out":           analyzeOutPath,
			}
			if app.Config.JSONOutput {
				return emitJSON(preview)
			}
			pal := app.Palette
			fmt.Println(pal.Accent.Render("Dry-run: analyze"))
			fmt.Printf("  %s %s (%.2fs, %d Hz, %d ch)\n", pal.Muted.Render("Input:  "), inputPath, probe.DurationSeconds, probe.SampleRate, probe.Channels)
			fmt.Printf("  %s %s via %s\n", pal.Muted.Render("Model:  "), app.Config.GenAIModel, app.Config.ResolvedBackend())
			fmt.Printf("  %s %d proposal(s)\n", pal.Muted.Render("Limit:  "), analyzeLimit)
			return nil
		}

		wavPath, cleanup, err := ensureWAV(ctx, inputPath, probe)
		if err != nil {
			return err
		}
		defer cleanup()

		client, err := analyzer.NewClient(ctx, app.Config)
		if err != nil {
			if errors.Is(err, analyzer.ErrMissingCredentials) {
				app.Palette.PrintHint(os.Stderr, "export GEMINI_API_KEY=<your-key>  # or export GOOGLE_CLOUD_PROJECT=<gcp-project>")
			}
			return err
		}

		plan, err := client.Analyze(ctx, analyzer.Request{
			AudioPath:  wavPath,
			Model:      app.Config.GenAIModel,
			MaxRiffs:   analyzeLimit,
			StyleFocus: analyzeStyleFocus,
		})
		if err != nil {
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
	analyzeCmd.Flags().BoolVar(&analyzeDryRun, "dry-run", false, "Probe input and validate settings without calling Gemini")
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
	fmt.Printf("  %s %s\n", pal.Muted.Render("Open:  "), strings.Join(plan.OpenBands, ", "))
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

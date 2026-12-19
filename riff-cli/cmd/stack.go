package cmd

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/spf13/cobra"

	"github.com/ghchinoy/magenta-player/riff-cli/internal/analyzer"
	"github.com/ghchinoy/magenta-player/riff-cli/internal/media"
	"github.com/ghchinoy/magenta-player/riff-cli/internal/mrt3"
)

var (
	stackRoles        string
	stackBassPrompt   string
	stackDrumsPrompt  string
	stackOtherPrompt  string
	stackPlanPath     string
	stackEnterOtherAt float64
	stackFadeDur      float64
	stackAutoPass2    bool
	stackAutoLUFS     bool
	stackAutoQC       bool
	stackOutDir       string
	stackName         string
	stackDryRun       bool
)

var stackCmd = &cobra.Command{
	Use:     "stack <audio-or-video>",
	GroupID: groupWorkflow,
	Short:   "Generate and stack multiple isolated MRT3 single-role stems with section fades",
	Long: `Runs ONE warm Python MagentaRTA2AMlxfn worker to generate separate single-role
stems (e.g. bass, drums, other) against the same input recording with zero model
reload overhead, exports each isolated WAV for DAW use, and blends them together
with per-stem 40 ms alignment, midrange EQ pockets, and optional Pass-2 fade-in
swells (such as holding strings/synths out until Pass 2).`,
	Example: `  # Preview a 2-stem bass + Pass-2 strings stack without running inference
  magenta-riff stack clip.mp4 --roles bass,other --bass-prompt "deep upright bass, 6/8 groove" --other-prompt "lush arabic strings" --enter-other-at 26 --dry-run

  # Auto-detect Pass 2 timestamp from a saved Gemini RiffPlan JSON
  magenta-riff stack clip.mp4 --plan plan.json --roles bass,other --auto-pass2 --auto-lufs --out-dir ./out

  # Stack bass, drums, and other stems with closed-loop Gemini mix QC
  magenta-riff stack input.wav --roles bass,drums,other --bass-prompt "warm sub bass" --drums-prompt "crisp boom bap kit" --other-prompt "analog juno pads" --enter-other-at 26 --auto-qc --json`,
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

		roles, err := parseStackRoles(stackRoles)
		if err != nil {
			return err
		}

		var plan *analyzer.RiffPlan
		if stackPlanPath != "" {
			raw, readErr := os.ReadFile(stackPlanPath)
			if readErr != nil {
				return fmt.Errorf("reading plan %q: %w", stackPlanPath, readErr)
			}
			var parsed analyzer.RiffPlan
			if unmarshalErr := json.Unmarshal(raw, &parsed); unmarshalErr != nil {
				return fmt.Errorf("parsing RiffPlan %q: %w", stackPlanPath, unmarshalErr)
			}
			plan = &parsed
		}

		enterOtherAt := stackEnterOtherAt
		if stackAutoPass2 && enterOtherAt <= 0 && plan != nil {
			enterOtherAt = detectPass2Start(plan, probe.DurationSeconds)
		}

		outDir := stackOutDir
		if outDir == "" {
			outDir = filepath.Dir(inputPath)
		}
		baseName := strings.TrimSuffix(filepath.Base(inputPath), filepath.Ext(inputPath))
		tag := stackName
		if tag == "" {
			tag = "stack"
		}

		extractedWAV := filepath.Join(outDir, baseName+"-"+tag+"-source.wav")
		mixWAV := filepath.Join(outDir, baseName+"-"+tag+"-mix.wav")
		outMP4 := ""
		if probe.HasVideo {
			outMP4 = filepath.Join(outDir, baseName+"-"+tag+".mp4")
		}

		type roleJob struct {
			Role   string
			Prompt string
			Path   string
		}
		var jobs []roleJob
		var layers []media.StemLayer

		for _, role := range roles {
			rolePrompt := resolveRolePrompt(role, plan)
			if rolePrompt == "" {
				return fmt.Errorf("missing prompt for role %q (pass --%s-prompt or --plan)", role, role)
			}
			stemPath := filepath.Join(outDir, fmt.Sprintf("%s-%s-%s-stem.wav", baseName, tag, role))
			jobs = append(jobs, roleJob{Role: role, Prompt: rolePrompt, Path: stemPath})

			defaults := media.DefaultMixOptions(role)
			layer := media.StemLayer{
				Path:        stemPath,
				Role:        role,
				Gain:        defaults.StemGain,
				TrimSeconds: defaults.TrimSeconds,
				EQPocketHz:  defaults.EQPocketHz,
				EQPocketQ:   defaults.EQPocketQ,
				EQPocketDB:  defaults.EQPocketDB,
			}
			if role == "other" && enterOtherAt > 0 {
				layer.FadeInStart = enterOtherAt
				layer.FadeInDuration = stackFadeDur
			}
			layers = append(layers, layer)
		}

		filterGraph, err := media.BuildMultiStemFilter(1.18, layers, 0.95)
		if err != nil {
			return err
		}

		if stackDryRun {
			payload := map[string]any{
				"dry_run":        true,
				"input":          probe,
				"roles":          roles,
				"enter_other_at": enterOtherAt,
				"layers":         layers,
				"filter_graph":   filterGraph,
				"outputs": map[string]string{
					"mix_wav": mixWAV,
					"video":   outMP4,
				},
			}
			if app.Config.JSONOutput {
				return emitJSON(payload)
			}
			pal := app.Palette
			fmt.Println(pal.Accent.Render("Dry-run: multi-stem stack"))
			fmt.Printf("  %s %s (%.2fs)\n", pal.Muted.Render("Input:  "), inputPath, probe.DurationSeconds)
			for _, job := range jobs {
				fmt.Printf("  %s role=%-6s prompt=%q -> %s\n", pal.ID.Render("Stem"), job.Role, job.Prompt, job.Path)
			}
			if enterOtherAt > 0 {
				fmt.Printf("  %s 'other' stem enters at %.1fs (%.1fs swell)\n", pal.Muted.Render("Swell:  "), enterOtherAt, stackFadeDur)
			}
			fmt.Printf("  %s %s\n", pal.Muted.Render("Mix:    "), mixWAV)
			return nil
		}

		if err := os.MkdirAll(outDir, 0o755); err != nil {
			return fmt.Errorf("creating output directory %q: %w", outDir, err)
		}
		if err := media.ExtractWAV(ctx, inputPath, extractedWAV); err != nil {
			return err
		}
		defer func() { _ = os.Remove(extractedWAV) }()

		worker, err := mrt3.StartWorker(ctx, app.Config.MRTBinary, app.Config.MRTModel)
		if err != nil {
			app.Palette.PrintHint(os.Stderr, "magenta-riff doctor")
			return err
		}
		defer func() { _ = worker.Close() }()

		var genResults []*mrt3.GenerateResult
		for _, job := range jobs {
			res, genErr := worker.Generate(ctx, mrt3.GenerateRequest{
				InputAudio:   extractedWAV,
				OutputAudio:  job.Path,
				Role:         job.Role,
				Prompt:       job.Prompt,
				Temperature:  1.0,
				TopK:         30,
				CFGAudio:     0.8,
				CFGMusicCoCa: 1.5,
				CFGRole:      3.6,
			}, nil)
			if genErr != nil {
				return genErr
			}
			genResults = append(genResults, res)
		}

		if stackAutoLUFS {
			if origLUFS, lErr := media.MeasureLUFS(ctx, extractedWAV); lErr == nil {
				for i := range layers {
					if stemLUFS, sErr := media.MeasureLUFS(ctx, layers[i].Path); sErr == nil {
						layers[i].Gain = media.ComputeAutoStemGain(layers[i].Role, origLUFS.IntegratedLUFS, stemLUFS.IntegratedLUFS)
					}
				}
			}
		}

		if err := media.MixMultiStem(ctx, extractedWAV, layers, mixWAV, 1.18, 0.95); err != nil {
			return err
		}

		var qcReport *analyzer.MixQCReport
		if stackAutoQC {
			if qcClient, qcErr := analyzer.NewClient(ctx, app.Config); qcErr == nil {
				if rep, cErr := qcClient.CritiqueMix(ctx, analyzer.MixQCRequest{
					MixedWAVPath: mixWAV,
					Model:        app.Config.GenAIModel,
					Role:         strings.Join(roles, "+"),
					CurrentMix:   media.DefaultMixOptions(strings.Join(roles, "+")),
				}); cErr == nil {
					qcReport = rep
				}
			}
		}

		if outMP4 != "" {
			if err := media.MuxVideo(ctx, inputPath, mixWAV, outMP4); err != nil {
				return err
			}
		}

		result := map[string]any{
			"mix_wav":     mixWAV,
			"video":       outMP4,
			"layers":      layers,
			"generations": genResults,
			"qc_report":   qcReport,
		}
		if app.Config.JSONOutput {
			return emitJSON(result)
		}
		pal := app.Palette
		fmt.Printf("%s Generated %d single-role stem(s) via warm worker (warmup %.1fs)\n", pal.Pass.Render("✓"), len(genResults), worker.WarmupSeconds())
		fmt.Printf("%s Stacked Mix WAV: %s\n", pal.Pass.Render("✓"), mixWAV)
		if outMP4 != "" {
			fmt.Printf("%s Muxed MP4: %s\n", pal.Pass.Render("✓"), outMP4)
		}
		return nil
	},
}

func init() {
	stackCmd.Flags().StringVar(&stackRoles, "roles", "bass,other", "Comma-separated single roles to generate and stack (bass, drums, other)")
	stackCmd.Flags().StringVar(&stackBassPrompt, "bass-prompt", "", "MusicCoCa prompt for the isolated 'bass' stem")
	stackCmd.Flags().StringVar(&stackDrumsPrompt, "drums-prompt", "", "MusicCoCa prompt for the isolated 'drums' stem")
	stackCmd.Flags().StringVar(&stackOtherPrompt, "other-prompt", "", "MusicCoCa prompt for the isolated 'other' stem")
	stackCmd.Flags().StringVar(&stackPlanPath, "plan", "", "Optional saved RiffPlan JSON used to populate missing prompts and Pass-2 timing")
	stackCmd.Flags().Float64Var(&stackEnterOtherAt, "enter-other-at", 0, "Seconds into the clip when the 'other' stem swells in (0 = from start)")
	stackCmd.Flags().Float64Var(&stackFadeDur, "fade-seconds", 1.5, "Fade-in swell duration in seconds when --enter-other-at is set")
	stackCmd.Flags().BoolVar(&stackAutoPass2, "auto-pass2", false, "Auto-detect Pass-2 entry timestamp from --plan sections for the 'other' stem")
	stackCmd.Flags().BoolVar(&stackAutoLUFS, "auto-lufs", false, "Measure EBU R128 LUFS per stem and auto-calibrate stem gains")
	stackCmd.Flags().BoolVar(&stackAutoQC, "auto-qc", false, "Run closed-loop Gemini mix QC on the final stacked mix")
	stackCmd.Flags().StringVar(&stackOutDir, "out-dir", "", "Output directory for stems, mix WAV, and MP4")
	stackCmd.Flags().StringVar(&stackName, "name", "stack", "Short tag appended to output filenames")
	stackCmd.Flags().BoolVar(&stackDryRun, "dry-run", false, "Preview planned stems, fade envelopes, and filter graph without running inference")

	rootCmd.AddCommand(stackCmd)
}

func parseStackRoles(raw string) ([]string, error) {
	parts := strings.Split(raw, ",")
	var roles []string
	seen := make(map[string]bool)
	for _, part := range parts {
		role := strings.ToLower(strings.TrimSpace(part))
		if role == "" {
			continue
		}
		if role != "bass" && role != "drums" && role != "other" {
			return nil, fmt.Errorf("stack expects single roles (bass, drums, other), got %q", role)
		}
		if !seen[role] {
			seen[role] = true
			roles = append(roles, role)
		}
	}
	if len(roles) == 0 {
		return nil, fmt.Errorf("at least one role (bass, drums, other) must be specified")
	}
	return roles, nil
}

func resolveRolePrompt(role string, plan *analyzer.RiffPlan) string {
	switch role {
	case "bass":
		if strings.TrimSpace(stackBassPrompt) != "" {
			return strings.TrimSpace(stackBassPrompt)
		}
	case "drums":
		if strings.TrimSpace(stackDrumsPrompt) != "" {
			return strings.TrimSpace(stackDrumsPrompt)
		}
	case "other":
		if strings.TrimSpace(stackOtherPrompt) != "" {
			return strings.TrimSpace(stackOtherPrompt)
		}
	}
	if plan != nil {
		for _, prop := range plan.Proposals {
			if strings.EqualFold(prop.Role, role) || strings.Contains(strings.ToLower(prop.Role), role) {
				return prop.Prompt
			}
		}
	}
	return ""
}

func detectPass2Start(plan *analyzer.RiffPlan, totalDuration float64) float64 {
	if plan != nil {
		for _, sec := range plan.Sections {
			lower := strings.ToLower(sec.Label)
			if strings.Contains(lower, "a2") || strings.Contains(lower, "pass 2") || strings.Contains(lower, "verse 2") || strings.Contains(lower, "repeat") {
				if sec.StartSeconds > 2.0 && sec.StartSeconds < totalDuration-2.0 {
					return sec.StartSeconds
				}
			}
		}
	}
	if totalDuration >= 16.0 {
		return totalDuration / 2.0
	}
	return 0
}

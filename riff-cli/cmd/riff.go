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
	riffRole         string
	riffPrompt       string
	riffPlanPath     string
	riffSchedulePath string
	riffUseWorker    bool
	riffAutoLUFS     bool
	riffAutoQC       bool
	riffOutDir       string
	riffName         string
	riffFocus        string
	riffPick         int
	riffTemperature  float64
	riffTopK         int
	riffCFGAudio     float64
	riffCFGMusicCoCa float64
	riffCFGRole      float64
	riffDryRun       bool
)

var riffCmd = &cobra.Command{
	Use:     "riff <audio-or-video>",
	GroupID: groupWorkflow,
	Short:   "Generate an MRT3 accompaniment riff from an input audio or video file",
	Long: `End-to-end audio-to-audio riffing workflow:
  1. Extracts a 48 kHz stereo WAV from the input audio or video (leaving the source untouched).
  2. If --prompt is omitted, calls Gemini via the Go GenAI SDK to analyze the recording
     and pick a tailored role, prompt, CFG balance, and EQ pocket.
  3. Runs Magenta RT3 (mrt3_base) to generate the isolated accompaniment stem.
  4. Applies 40 ms SpectroStream alignment + role-aware spectral-pocket mixing and
     remuxes back to MP4 when the input contains video.`,
	Example: `  # Preview the full pipeline without running inference
  magenta-riff riff clip.mp4 --role bass+other --prompt "electro qawwali synthwave" --dry-run

  # Let Gemini analyze the clip and auto-select proposal #1
  magenta-riff riff clip.mp4 --genai-model gemini-helium --pick 1 --out-dir ./out

  # Run an explicit MRT3 prompt directly and emit JSON artifact paths
  magenta-riff riff input.wav --role bass+drums --prompt "crisp boom bap drums, warm sub bass" --name beatflip --json`,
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

		outDir := riffOutDir
		if outDir == "" {
			outDir = filepath.Dir(inputPath)
		}
		baseName := strings.TrimSuffix(filepath.Base(inputPath), filepath.Ext(inputPath))
		tag := riffName
		if tag == "" {
			tag = "riff"
		}

		extractedWAV := filepath.Join(outDir, baseName+"-"+tag+"-source.wav")
		stemWAV := filepath.Join(outDir, baseName+"-"+tag+"-stem.wav")
		mixWAV := filepath.Join(outDir, baseName+"-"+tag+"-mix.wav")
		outMP4 := ""
		if probe.HasVideo {
			outMP4 = filepath.Join(outDir, baseName+"-"+tag+".mp4")
		}

		prompt := strings.TrimSpace(riffPrompt)
		role := strings.TrimSpace(riffRole)
		mixOpts := media.DefaultMixOptions(role)

		var schedule []mrt3.SectionDirective
		if riffSchedulePath != "" {
			rawSched, readErr := os.ReadFile(riffSchedulePath)
			if readErr != nil {
				return fmt.Errorf("reading schedule file %q: %w", riffSchedulePath, readErr)
			}
			if unmarshalErr := json.Unmarshal(rawSched, &schedule); unmarshalErr != nil {
				return fmt.Errorf("parsing schedule JSON %q: %w", riffSchedulePath, unmarshalErr)
			}
			if err := mrt3.ValidateSchedule(schedule); err != nil {
				return err
			}
		}

		var loadedPlan *analyzer.RiffPlan
		if riffPlanPath != "" {
			rawPlan, readErr := os.ReadFile(riffPlanPath)
			if readErr != nil {
				return fmt.Errorf("reading plan file %q: %w", riffPlanPath, readErr)
			}
			var parsed analyzer.RiffPlan
			if unmarshalErr := json.Unmarshal(rawPlan, &parsed); unmarshalErr != nil {
				return fmt.Errorf("parsing RiffPlan JSON %q: %w", riffPlanPath, unmarshalErr)
			}
			loadedPlan = &parsed
			if prompt == "" && len(parsed.Proposals) > 0 {
				idx := riffPick - 1
				if idx < 0 || idx >= len(parsed.Proposals) {
					idx = 0
				}
				chosen := parsed.Proposals[idx]
				role = chosen.Role
				prompt = chosen.Prompt
				riffTemperature = chosen.Temperature
				riffTopK = chosen.TopK
				riffCFGAudio = chosen.CFGAudio
				riffCFGMusicCoCa = chosen.CFGMusicCoCa
				riffCFGRole = chosen.CFGRole
				mixOpts = media.DefaultMixOptions(chosen.Role)
				if chosen.StemGain > 0 {
					mixOpts.StemGain = chosen.StemGain
				}
				if chosen.EQPocketHz > 0 && chosen.EQPocketDB < 0 {
					mixOpts.EQPocketHz = chosen.EQPocketHz
					mixOpts.EQPocketDB = chosen.EQPocketDB
				}
			}
		}

		useWorker := riffUseWorker || len(schedule) > 0

		genReq := mrt3.GenerateRequest{
			MRTBinary:    app.Config.MRTBinary,
			Model:        app.Config.MRTModel,
			InputAudio:   extractedWAV,
			OutputAudio:  stemWAV,
			Role:         role,
			Prompt:       prompt,
			Temperature:  riffTemperature,
			TopK:         riffTopK,
			CFGAudio:     riffCFGAudio,
			CFGMusicCoCa: riffCFGMusicCoCa,
			CFGRole:      riffCFGRole,
		}

		if riffDryRun {
			var mrtArgs []string
			if prompt != "" && !useWorker {
				mrtArgs, err = mrt3.BuildArgs(genReq)
				if err != nil {
					return err
				}
			}
			backendMode := "mrt-cli"
			if useWorker {
				backendMode = "warm-python-worker"
			}
			preview := map[string]any{
				"dry_run":      true,
				"input":        probe,
				"auto_analyze": prompt == "" && len(schedule) == 0 && loadedPlan == nil,
				"genai_model":  app.Config.GenAIModel,
				"mrt_backend":  backendMode,
				"mrt_command":  append([]string{app.Config.MRTBinary}, mrtArgs...),
				"schedule":     schedule,
				"auto_lufs":    riffAutoLUFS,
				"auto_qc":      riffAutoQC,
				"mix_options":  mixOpts,
				"filter_graph": media.BuildMixFilter(mixOpts),
				"outputs": map[string]string{
					"stem_wav": stemWAV,
					"mix_wav":  mixWAV,
					"video":    outMP4,
				},
			}
			if app.Config.JSONOutput {
				return emitJSON(preview)
			}
			pal := app.Palette
			fmt.Println(pal.Accent.Render("Dry-run: riff pipeline"))
			fmt.Printf("  %s %s (%.2fs)\n", pal.Muted.Render("Input:  "), inputPath, probe.DurationSeconds)
			fmt.Printf("  %s %s\n", pal.Muted.Render("Engine: "), backendMode)
			if prompt == "" && len(schedule) == 0 {
				fmt.Printf("  %s Gemini (%s) will propose role/prompt (pick #%d)\n", pal.Muted.Render("Analyze:"), app.Config.GenAIModel, riffPick)
			} else if len(schedule) > 0 {
				fmt.Printf("  %s %d scheduled section(s)\n", pal.Muted.Render("MRT3:   "), len(schedule))
			} else {
				fmt.Printf("  %s role=%s prompt=%q\n", pal.Muted.Render("MRT3:   "), role, prompt)
			}
			fmt.Printf("  %s %s\n", pal.Muted.Render("Stem:   "), stemWAV)
			fmt.Printf("  %s %s\n", pal.Muted.Render("Mix:    "), mixWAV)
			if outMP4 != "" {
				fmt.Printf("  %s %s\n", pal.Muted.Render("Video:  "), outMP4)
			}
			return nil
		}

		if err := os.MkdirAll(outDir, 0o755); err != nil {
			return fmt.Errorf("creating output directory %q: %w", outDir, err)
		}

		if err := media.ExtractWAV(ctx, inputPath, extractedWAV); err != nil {
			return err
		}
		defer func() { _ = os.Remove(extractedWAV) }()

		plan := loadedPlan
		if prompt == "" && len(schedule) == 0 {
			client, clientErr := analyzer.NewClient(ctx, app.Config)
			if clientErr != nil {
				app.Palette.PrintHint(os.Stderr, "export GEMINI_API_KEY=<your-key>  # or pass --prompt and --role explicitly")
				return clientErr
			}
			plan, err = client.Analyze(ctx, analyzer.Request{
				AudioPath:  extractedWAV,
				Model:      app.Config.GenAIModel,
				MaxRiffs:   max(riffPick, 3),
				StyleFocus: riffFocus,
			})
			if err != nil {
				return err
			}
			idx := riffPick - 1
			if idx < 0 || idx >= len(plan.Proposals) {
				idx = 0
			}
			chosen := plan.Proposals[idx]
			genReq.Role = chosen.Role
			genReq.Prompt = chosen.Prompt
			genReq.Temperature = chosen.Temperature
			genReq.TopK = chosen.TopK
			genReq.CFGAudio = chosen.CFGAudio
			genReq.CFGMusicCoCa = chosen.CFGMusicCoCa
			genReq.CFGRole = chosen.CFGRole
			mixOpts = media.DefaultMixOptions(chosen.Role)
			if chosen.StemGain > 0 {
				mixOpts.StemGain = chosen.StemGain
			}
			if chosen.EQPocketHz > 0 && chosen.EQPocketDB < 0 {
				mixOpts.EQPocketHz = chosen.EQPocketHz
				mixOpts.EQPocketDB = chosen.EQPocketDB
			}
		}

		var genRes *mrt3.GenerateResult
		if useWorker {
			worker, startErr := mrt3.StartWorker(ctx, app.Config.MRTBinary, app.Config.MRTModel)
			if startErr != nil {
				app.Palette.PrintHint(os.Stderr, "magenta-riff doctor")
				return startErr
			}
			defer func() { _ = worker.Close() }()
			genRes, err = worker.Generate(ctx, genReq, schedule)
		} else {
			genRes, err = mrt3.Generate(ctx, genReq)
		}
		if err != nil {
			app.Palette.PrintHint(os.Stderr, "magenta-riff doctor")
			return err
		}

		if riffAutoLUFS {
			origLUFS, lErr := media.MeasureLUFS(ctx, extractedWAV)
			if lErr == nil {
				if stemLUFS, sErr := media.MeasureLUFS(ctx, stemWAV); sErr == nil {
					mixOpts.StemGain = media.ComputeAutoStemGain(genReq.Role, origLUFS.IntegratedLUFS, stemLUFS.IntegratedLUFS)
				}
			}
		}

		if err := media.MixAudio(ctx, extractedWAV, stemWAV, mixWAV, mixOpts); err != nil {
			return err
		}

		var qcReport *analyzer.MixQCReport
		if riffAutoQC {
			if qcClient, qcErr := analyzer.NewClient(ctx, app.Config); qcErr == nil {
				if rep, cErr := qcClient.CritiqueMix(ctx, analyzer.MixQCRequest{
					MixedWAVPath: mixWAV,
					Model:        app.Config.GenAIModel,
					Role:         genReq.Role,
					CurrentMix:   mixOpts,
				}); cErr == nil {
					qcReport = rep
					if rep.Verdict == "adjust" {
						mixOpts = analyzer.ApplyQCAdjustments(mixOpts, rep)
						if err := media.MixAudio(ctx, extractedWAV, stemWAV, mixWAV, mixOpts); err != nil {
							return err
						}
					}
				}
			}
		}

		if outMP4 != "" {
			if err := media.MuxVideo(ctx, inputPath, mixWAV, outMP4); err != nil {
				return err
			}
		}

		output := map[string]any{
			"stem_wav":   stemWAV,
			"mix_wav":    mixWAV,
			"video":      outMP4,
			"generation": genRes,
			"mix":        mixOpts,
			"plan":       plan,
			"qc_report":  qcReport,
		}
		if app.Config.JSONOutput {
			return emitJSON(output)
		}

		pal := app.Palette
		fmt.Printf("%s Generated stem (%d frames, %.1f ms/step): %s\n", pal.Pass.Render("✓"), genRes.Frames, genRes.MsPerStep, stemWAV)
		fmt.Printf("%s Mixed WAV: %s\n", pal.Pass.Render("✓"), mixWAV)
		if outMP4 != "" {
			fmt.Printf("%s Muxed MP4: %s\n", pal.Pass.Render("✓"), outMP4)
		}
		return nil
	},
}

func init() {
	riffCmd.Flags().StringVar(&riffRole, "role", "bass+other", "MRT3 target role: bass, drums, other, bass+drums, bass+other, drums+other, bass+drums+other")
	riffCmd.Flags().StringVar(&riffPrompt, "prompt", "", "Explicit MusicCoCa prompt (omit to auto-analyze with Gemini)")
	riffCmd.Flags().StringVar(&riffPlanPath, "plan", "", "Path to a saved RiffPlan JSON from 'magenta-riff analyze --out'")
	riffCmd.Flags().StringVar(&riffSchedulePath, "schedule", "", "Path to a JSON array of time-varying SectionDirectives (auto-enables warm Python worker)")
	riffCmd.Flags().BoolVar(&riffUseWorker, "worker", false, "Run inference through the embedded warm Python MagentaRTA2AMlxfn worker")
	riffCmd.Flags().BoolVar(&riffAutoLUFS, "auto-lufs", false, "Auto-calibrate stem gain from EBU R128 integrated LUFS")
	riffCmd.Flags().BoolVar(&riffAutoQC, "auto-qc", false, "Run closed-loop Gemini mix QC on the rendered mix and rebalance if needed")
	riffCmd.Flags().StringVar(&riffFocus, "focus", "", "Optional creative vibe hint passed to Gemini when --prompt is omitted")
	riffCmd.Flags().IntVar(&riffPick, "pick", 1, "1-based proposal index to render when auto-analyzing with Gemini")
	riffCmd.Flags().StringVar(&riffOutDir, "out-dir", "", "Output directory for generated stem, mix, and MP4 (default: input directory)")
	riffCmd.Flags().StringVar(&riffName, "name", "riff", "Short tag appended to generated output filenames")
	riffCmd.Flags().Float64Var(&riffTemperature, "temperature", 1.0, "MRT3 sampling temperature")
	riffCmd.Flags().IntVar(&riffTopK, "top-k", 30, "MRT3 top-k sampling threshold")
	riffCmd.Flags().Float64Var(&riffCFGAudio, "cfg-audio", 0.8, "MRT3 audio-conditioning CFG scale")
	riffCmd.Flags().Float64Var(&riffCFGMusicCoCa, "cfg-musiccoca", 1.5, "MRT3 text-style CFG scale")
	riffCmd.Flags().Float64Var(&riffCFGRole, "cfg-role", 3.6, "MRT3 role-isolation CFG scale")
	riffCmd.Flags().BoolVar(&riffDryRun, "dry-run", false, "Preview the planned pipeline without running Gemini or MRT3")

	rootCmd.AddCommand(riffCmd)
}

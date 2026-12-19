package cmd

import (
	"fmt"
	"os"

	"github.com/spf13/cobra"

	"github.com/ghchinoy/magenta-player/riff-cli/internal/analyzer"
	"github.com/ghchinoy/magenta-player/riff-cli/internal/media"
)

var (
	mixOrigPath  string
	mixStemPath  string
	mixOutWAV    string
	mixVideoPath string
	mixOutMP4    string
	mixRole      string
	mixOrigGain  float64
	mixStemGain  float64
	mixTrimMs    float64
	mixEQHz      float64
	mixEQDB      float64
	mixAutoLUFS  bool
	mixAutoQC    bool
	mixQCRounds  int
	mixDryRun    bool
)

var mixCmd = &cobra.Command{
	Use:     "mix",
	GroupID: groupWorkflow,
	Short:   "Blend original audio and an MRT3 stem with 40ms alignment and EQ pocket",
	Long: `Mixes an original 48 kHz WAV with an isolated Magenta RT3 accompaniment stem,
applying automatic 40 ms SpectroStream encoder-delay compensation, role-aware
gain defaults, an optional midrange EQ lead pocket, and a soft safety limiter.
Optionally remuxes the resulting mix onto an existing MP4 video stream losslessly.`,
	Example: `  # Preview the FFmpeg filter graph without writing files
  magenta-riff mix --original input.wav --stem stem.wav --role bass+other --out /tmp/test.wav --dry-run

  # Mix with role defaults and remux onto an MP4 video
  magenta-riff mix --original input.wav --stem stem.wav --role bass+other --out mix.wav --video clip.mp4 --out-video final.mp4

  # Override stem gain and midrange EQ pocket explicitly
  magenta-riff mix --original in.wav --stem stem.wav --orig-gain 1.18 --stem-gain 0.40 --eq-hz 2400 --eq-db -3.5 --out mix.wav`,
	RunE: func(cmd *cobra.Command, _ []string) error {
		ctx := cmd.Context()
		opts := media.DefaultMixOptions(mixRole)
		if cmd.Flags().Changed("orig-gain") {
			opts.OriginalGain = mixOrigGain
		}
		if cmd.Flags().Changed("stem-gain") {
			opts.StemGain = mixStemGain
		}
		if cmd.Flags().Changed("trim-ms") {
			opts.TrimSeconds = mixTrimMs / 1000.0
		}
		if cmd.Flags().Changed("eq-hz") {
			opts.EQPocketHz = mixEQHz
		}
		if cmd.Flags().Changed("eq-db") {
			opts.EQPocketDB = mixEQDB
		}

		var origLUFS, stemLUFS *media.LoudnessMetrics
		if mixAutoLUFS && !cmd.Flags().Changed("stem-gain") {
			var err error
			origLUFS, err = media.MeasureLUFS(ctx, mixOrigPath)
			if err != nil {
				return err
			}
			stemLUFS, err = media.MeasureLUFS(ctx, mixStemPath)
			if err != nil {
				return err
			}
			opts.StemGain = media.ComputeAutoStemGain(mixRole, origLUFS.IntegratedLUFS, stemLUFS.IntegratedLUFS)
		}

		filterGraph := media.BuildMixFilter(opts)
		if mixDryRun {
			payload := map[string]any{
				"dry_run":       true,
				"original":      mixOrigPath,
				"stem":          mixStemPath,
				"out_wav":       mixOutWAV,
				"video":         mixVideoPath,
				"out_video":     mixOutMP4,
				"original_lufs": origLUFS,
				"stem_lufs":     stemLUFS,
				"auto_qc":       mixAutoQC,
				"qc_rounds":     mixQCRounds,
				"options":       opts,
				"filter_graph":  filterGraph,
			}
			if app.Config.JSONOutput {
				return emitJSON(payload)
			}
			pal := app.Palette
			fmt.Println(pal.Accent.Render("Dry-run: mix"))
			fmt.Printf("  %s %s\n", pal.Muted.Render("Filter: "), filterGraph)
			fmt.Printf("  %s %s\n", pal.Muted.Render("Output: "), mixOutWAV)
			if mixVideoPath != "" && mixOutMP4 != "" {
				fmt.Printf("  %s %s -> %s\n", pal.Muted.Render("Mux:    "), mixVideoPath, mixOutMP4)
			}
			return nil
		}

		if err := media.MixAudio(ctx, mixOrigPath, mixStemPath, mixOutWAV, opts); err != nil {
			app.Palette.PrintHint(os.Stderr, "magenta-riff doctor")
			return err
		}

		var qcReports []*analyzer.MixQCReport
		if mixAutoQC {
			qcClient, qcErr := analyzer.NewClient(ctx, app.Config)
			if qcErr != nil {
				app.Palette.PrintHint(os.Stderr, "export GEMINI_API_KEY=<your-key>  # or omit --auto-qc")
				return qcErr
			}
			rounds := mixQCRounds
			if rounds <= 0 {
				rounds = 1
			}
			for round := 0; round < rounds; round++ {
				report, critiqueErr := qcClient.CritiqueMix(ctx, analyzer.MixQCRequest{
					MixedWAVPath: mixOutWAV,
					Model:        app.Config.GenAIModel,
					Role:         mixRole,
					CurrentMix:   opts,
				})
				if critiqueErr != nil {
					return critiqueErr
				}
				qcReports = append(qcReports, report)
				if report.Verdict != "adjust" {
					break
				}
				opts = analyzer.ApplyQCAdjustments(opts, report)
				filterGraph = media.BuildMixFilter(opts)
				if err := media.MixAudio(ctx, mixOrigPath, mixStemPath, mixOutWAV, opts); err != nil {
					return err
				}
			}
		}

		if mixVideoPath != "" && mixOutMP4 != "" {
			if err := media.MuxVideo(ctx, mixVideoPath, mixOutWAV, mixOutMP4); err != nil {
				return err
			}
		}

		result := map[string]any{
			"out_wav":      mixOutWAV,
			"out_video":    mixOutMP4,
			"options":      opts,
			"filter_graph": filterGraph,
			"qc_reports":   qcReports,
		}
		if app.Config.JSONOutput {
			return emitJSON(result)
		}
		fmt.Printf("%s Mixed %s\n", app.Palette.Pass.Render("✓"), mixOutWAV)
		for i, rep := range qcReports {
			fmt.Printf("  %s Round %d: verdict=%s clarity=%s sync=%s — %s\n",
				app.Palette.ID.Render("QC"), i+1, rep.Verdict, rep.LeadClarity, rep.TimingSync, rep.Critique)
		}
		if mixOutMP4 != "" {
			fmt.Printf("%s Muxed %s\n", app.Palette.Pass.Render("✓"), mixOutMP4)
		}
		return nil
	},
}

func init() {
	mixCmd.Flags().StringVar(&mixOrigPath, "original", "", "Path to original 48 kHz WAV (required)")
	mixCmd.Flags().StringVar(&mixStemPath, "stem", "", "Path to isolated MRT3 stem WAV (required)")
	mixCmd.Flags().StringVar(&mixOutWAV, "out", "", "Output mixed WAV path (required)")
	mixCmd.Flags().StringVar(&mixVideoPath, "video", "", "Optional source MP4 to remux with mixed audio")
	mixCmd.Flags().StringVar(&mixOutMP4, "out-video", "", "Optional output MP4 path when --video is set")
	mixCmd.Flags().StringVar(&mixRole, "role", "bass+other", "Role preset for default gain and EQ pocket (bass, drums, other, bass+other, bass+drums)")
	mixCmd.Flags().Float64Var(&mixOrigGain, "orig-gain", 0, "Override original audio gain multiplier")
	mixCmd.Flags().Float64Var(&mixStemGain, "stem-gain", 0, "Override stem gain multiplier")
	mixCmd.Flags().Float64Var(&mixTrimMs, "trim-ms", 40.0, "Leading milliseconds trimmed from MRT3 stem for SpectroStream delay compensation")
	mixCmd.Flags().Float64Var(&mixEQHz, "eq-hz", 0, "Override midrange EQ pocket center frequency in Hz")
	mixCmd.Flags().Float64Var(&mixEQDB, "eq-db", 0, "Override midrange EQ pocket cut in dB (negative)")
	mixCmd.Flags().BoolVar(&mixAutoLUFS, "auto-lufs", false, "Measure EBU R128 integrated LUFS of both files and auto-calibrate stem gain by role")
	mixCmd.Flags().BoolVar(&mixAutoQC, "auto-qc", false, "Run closed-loop Gemini mix QC on the candidate WAV and auto-rebalance if needed")
	mixCmd.Flags().IntVar(&mixQCRounds, "qc-rounds", 1, "Maximum Gemini mix QC rebalance iterations when --auto-qc is set")
	mixCmd.Flags().BoolVar(&mixDryRun, "dry-run", false, "Validate options and print FFmpeg filter graph without writing files")

	_ = mixCmd.MarkFlagRequired("original")
	_ = mixCmd.MarkFlagRequired("stem")
	_ = mixCmd.MarkFlagRequired("out")

	rootCmd.AddCommand(mixCmd)
}

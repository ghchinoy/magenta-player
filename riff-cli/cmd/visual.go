package cmd

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/spf13/cobra"

	"github.com/ghchinoy/magenta-player/riff-cli/internal/media"
)

var (
	visualPrepOutDir     string
	visualPrepSegSeconds float64
	visualPrepFPS        int
	visualPrepDryRun     bool

	visualStitchSegments string
	visualStitchAudio    string
	visualStitchOut      string
	visualStitchDryRun   bool
)

var visualCmd = &cobra.Command{
	Use:     "visual",
	GroupID: groupWorkflow,
	Short:   "Prepare upright <=15s video segments and stitch Gemini Omni visual FX outputs",
	Long: `Video workflow helpers designed to pair cleanly with Gemini Omni (gemini-omni-1.2-flash)
video-to-video editing, which supports 3-15 second clips per edit pass:
  - 'visual prep' normalizes phone rotation metadata to upright 9:16/16:9 H.264 and slices
    the source into aligned <=15s segments + a JSON manifest.
  - 'visual stitch' concatenates Omni-edited segments and remuxes a pristine 48 kHz WAV mix.`,
	Example: `  # Slice a portrait phone video into upright 13s segments for Gemini Omni
  magenta-riff visual prep clip.mp4 --segment-seconds 13 --out-dir ./visual_work --json

  # Stitch edited Omni segments and remux pristine 48 kHz MRT3 mix audio
  magenta-riff visual stitch --segments seg1.mp4,seg2.mp4,seg3.mp4,seg4.mp4 --audio mix.wav --out final-fx.mp4`,
}

var visualPrepCmd = &cobra.Command{
	Use:   "prep <video>",
	Short: "Normalize rotation and slice a video into <=15s upright chunks for Gemini Omni",
	Long: `Inspects display-matrix rotation (such as 90° phone portrait recordings), normalizes
video frames upright into yuv420p H.264, and slices into aligned <=15s segments
while folding any <3s tail into the final chunk so every clip satisfies Omni's 3-15s window.`,
	Example: `  # Preview planned segment boundaries without writing files
  magenta-riff visual prep clip.mp4 --segment-seconds 13 --dry-run --json

  # Generate upright 13s chunks and write segments.json manifest
  magenta-riff visual prep clip.mp4 --segment-seconds 13 --out-dir ./visual_work`,
	Args: cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		ctx := cmd.Context()
		inputPath := args[0]

		probe, err := media.Probe(ctx, inputPath)
		if err != nil {
			app.Palette.PrintHint(os.Stderr, "magenta-riff doctor")
			return err
		}
		if !probe.HasVideo {
			return fmt.Errorf("input %q has no video stream", inputPath)
		}

		outDir := visualPrepOutDir
		if outDir == "" {
			outDir = filepath.Join(filepath.Dir(inputPath), "visual_work")
		}

		if visualPrepDryRun {
			payload := map[string]any{
				"dry_run":         true,
				"input":           probe,
				"out_dir":         outDir,
				"segment_seconds": visualPrepSegSeconds,
				"fps":             visualPrepFPS,
			}
			if app.Config.JSONOutput {
				return emitJSON(payload)
			}
			fmt.Println(app.Palette.Accent.Render("Dry-run: visual prep"))
			fmt.Printf("  Input: %s (%dx%d effective, %.2fs) -> %s (%.1fs chunks @ %dfps)\n",
				inputPath, probe.EffectiveWidth, probe.EffectiveHeight, probe.DurationSeconds, outDir, visualPrepSegSeconds, visualPrepFPS)
			return nil
		}

		if err := os.MkdirAll(outDir, 0o755); err != nil {
			return fmt.Errorf("creating %q: %w", outDir, err)
		}
		segments, err := media.SliceUprightSegments(ctx, inputPath, outDir, visualPrepSegSeconds, visualPrepFPS)
		if err != nil {
			return err
		}

		manifestPath := filepath.Join(outDir, "segments.json")
		raw, _ := json.MarshalIndent(segments, "", "  ")
		_ = os.WriteFile(manifestPath, append(raw, '\n'), 0o644)

		result := map[string]any{
			"manifest": manifestPath,
			"segments": segments,
		}
		if app.Config.JSONOutput {
			return emitJSON(result)
		}
		fmt.Printf("%s Created %d upright segment(s) in %s (manifest: %s)\n", app.Palette.Pass.Render("✓"), len(segments), outDir, manifestPath)
		return nil
	},
}

var visualStitchCmd = &cobra.Command{
	Use:   "stitch",
	Short: "Concatenate Omni-edited video segments and remux pristine 48 kHz WAV audio",
	Long: `Concatenates a comma-separated list of Omni-edited MP4 segments via FFmpeg concat
and replaces the audio track with a pristine 48 kHz MRT3 mixed WAV encoded at 192k AAC.`,
	Example: `  # Preview stitching without writing output
  magenta-riff visual stitch --segments seg1.mp4,seg2.mp4 --audio mix.wav --out final.mp4 --dry-run

  # Stitch four Omni segments and mux the balanced mix WAV
  magenta-riff visual stitch --segments s1.mp4,s2.mp4,s3.mp4,s4.mp4 --audio mix.wav --out final-fx.mp4 --json`,
	RunE: func(cmd *cobra.Command, _ []string) error {
		ctx := cmd.Context()
		var segPaths []string
		for _, item := range strings.Split(visualStitchSegments, ",") {
			if trimmed := strings.TrimSpace(item); trimmed != "" {
				segPaths = append(segPaths, trimmed)
			}
		}
		if len(segPaths) == 0 {
			return fmt.Errorf("--segments must list at least one MP4 path")
		}

		if visualStitchDryRun {
			payload := map[string]any{
				"dry_run":  true,
				"segments": segPaths,
				"audio":    visualStitchAudio,
				"out":      visualStitchOut,
			}
			if app.Config.JSONOutput {
				return emitJSON(payload)
			}
			fmt.Println(app.Palette.Accent.Render("Dry-run: visual stitch"))
			fmt.Printf("  Segments: %d -> %s (audio: %s)\n", len(segPaths), visualStitchOut, visualStitchAudio)
			return nil
		}

		if err := media.StitchAndMux(ctx, segPaths, visualStitchAudio, visualStitchOut); err != nil {
			app.Palette.PrintHint(os.Stderr, "magenta-riff doctor")
			return err
		}

		if app.Config.JSONOutput {
			return emitJSON(map[string]any{
				"out_video": visualStitchOut,
				"segments":  len(segPaths),
				"audio":     visualStitchAudio,
			})
		}
		fmt.Printf("%s Stitched %d segment(s) with %s -> %s\n", app.Palette.Pass.Render("✓"), len(segPaths), visualStitchAudio, visualStitchOut)
		return nil
	},
}

func init() {
	visualPrepCmd.Flags().StringVar(&visualPrepOutDir, "out-dir", "", "Output directory for upright chunks and segments.json")
	visualPrepCmd.Flags().Float64Var(&visualPrepSegSeconds, "segment-seconds", 13.0, "Target chunk duration in seconds (3-15s for Gemini Omni)")
	visualPrepCmd.Flags().IntVar(&visualPrepFPS, "fps", 30, "Target output frame rate for normalized upright chunks")
	visualPrepCmd.Flags().BoolVar(&visualPrepDryRun, "dry-run", false, "Probe input and preview chunking plan without writing files")

	visualStitchCmd.Flags().StringVar(&visualStitchSegments, "segments", "", "Comma-separated list of edited MP4 segment paths in order (required)")
	visualStitchCmd.Flags().StringVar(&visualStitchAudio, "audio", "", "Path to pristine 48 kHz mixed WAV audio (required)")
	visualStitchCmd.Flags().StringVar(&visualStitchOut, "out", "", "Output stitched MP4 path (required)")
	visualStitchCmd.Flags().BoolVar(&visualStitchDryRun, "dry-run", false, "Validate paths and print stitch plan without encoding")
	_ = visualStitchCmd.MarkFlagRequired("segments")
	_ = visualStitchCmd.MarkFlagRequired("audio")
	_ = visualStitchCmd.MarkFlagRequired("out")

	visualCmd.AddCommand(visualPrepCmd, visualStitchCmd)
	rootCmd.AddCommand(visualCmd)
}

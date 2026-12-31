package cmd

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"github.com/spf13/cobra"

	"github.com/ghchinoy/magenta-player/riff-cli/internal/config"
	"github.com/ghchinoy/magenta-player/riff-cli/internal/style"
)

type doctorCheck struct {
	Name   string `json:"name"`
	Status string `json:"status"`
	Detail string `json:"detail"`
	Hint   string `json:"hint,omitempty"`
}

type doctorReport struct {
	Healthy bool          `json:"healthy"`
	Checks  []doctorCheck `json:"checks"`
}

var doctorCmd = &cobra.Command{
	Use:     "doctor",
	GroupID: groupDiagnostics,
	Short:   "Verify ffmpeg, Magenta RT3 weights, and GenAI credentials",
	Long: `Runs read-only preflight checks for all external dependencies required by
magenta-riff: ffmpeg/ffprobe, the upstream Magenta RT3 'mrt' CLI, local
mrt3_base.mlxfn + SpectroStream encoder weights, and headless GenAI auth.`,
	Example: `  # Run human-readable environment checks
  magenta-riff doctor

  # Emit structured JSON diagnostics for automation
  magenta-riff doctor --json

  # Check an alternate Magenta RT3 binary path
  magenta-riff doctor --mrt-binary ./mrt2-build/.venv/bin/mrt`,
	RunE: func(_ *cobra.Command, _ []string) error {
		report := runDoctorChecks()
		if app.Config.JSONOutput {
			return emitJSON(report)
		}

		pal := app.Palette
		fmt.Println(pal.Accent.Render("magenta-riff environment check"))
		fmt.Println()
		for _, chk := range report.Checks {
			var badge string
			switch chk.Status {
			case "pass":
				badge = pal.Pass.Render(style.PadRight("PASS", 6))
			case "warn":
				badge = pal.Warn.Render(style.PadRight("WARN", 6))
			default:
				badge = pal.Fail.Render(style.PadRight("FAIL", 6))
			}
			nameCol := pal.Command.Render(style.PadRight(chk.Name, 24))
			fmt.Printf("  %s  %s  %s\n", badge, nameCol, pal.Muted.Render(chk.Detail))
			if chk.Hint != "" {
				pal.PrintHint(os.Stderr, chk.Hint)
			}
		}

		if !report.Healthy {
			return fmt.Errorf("one or more required dependencies failed preflight checks")
		}
		return nil
	},
}

func init() {
	rootCmd.AddCommand(doctorCmd)
}

func runDoctorChecks() doctorReport {
	var checks []doctorCheck
	healthy := true

	checks = append(checks, checkExecutable("ffmpeg", "brew install ffmpeg"))
	checks = append(checks, checkExecutable("ffprobe", "brew install ffmpeg"))

	if _, err := os.Stat(app.Config.MRTBinary); err == nil {
		checks = append(checks, doctorCheck{
			Name:   "mrt cli",
			Status: "pass",
			Detail: app.Config.MRTBinary,
		})
	} else {
		healthy = false
		checks = append(checks, doctorCheck{
			Name:   "mrt cli",
			Status: "fail",
			Detail: fmt.Sprintf("not found at %s", app.Config.MRTBinary),
			Hint:   "make setup",
		})
	}

	modelFile := filepath.Join(app.Config.AssetsDir, "models", app.Config.MRTModel, app.Config.MRTModel+".mlxfn")
	if _, err := os.Stat(modelFile); err == nil {
		checks = append(checks, doctorCheck{
			Name:   "mrt3 weights",
			Status: "pass",
			Detail: modelFile,
		})
	} else {
		healthy = false
		checks = append(checks, doctorCheck{
			Name:   "mrt3 weights",
			Status: "fail",
			Detail: fmt.Sprintf("missing %s", modelFile),
			Hint:   fmt.Sprintf("magenta-riff setup --model %s --yes", app.Config.MRTModel),
		})
	}

	encoderFile := filepath.Join(app.Config.AssetsDir, "resources", "spectrostream", "spectrostream_encoder_step.mlxfn")
	if _, err := os.Stat(encoderFile); err == nil {
		checks = append(checks, doctorCheck{
			Name:   "spectrostream encoder",
			Status: "pass",
			Detail: encoderFile,
		})
	} else {
		healthy = false
		checks = append(checks, doctorCheck{
			Name:   "spectrostream encoder",
			Status: "fail",
			Detail: fmt.Sprintf("missing %s", encoderFile),
			Hint:   "magenta-riff setup --yes",
		})
	}

	backend := app.Config.ResolvedBackend()
	switch backend {
	case "gemini-api":
		checks = append(checks, doctorCheck{
			Name:   "genai auth",
			Status: "pass",
			Detail: fmt.Sprintf("gemini-api (model: %s)", app.Config.GenAIModel),
		})
	case "vertex":
		checks = append(checks, doctorCheck{
			Name:   "genai auth",
			Status: "pass",
			Detail: fmt.Sprintf("vertex project=%s location=%s (model: %s)", app.Config.VertexProject, app.Config.VertexLocation, app.Config.GenAIModel),
		})
	default:
		checks = append(checks, doctorCheck{
			Name:   "genai auth",
			Status: "warn",
			Detail: "no GEMINI_API_KEY or GOOGLE_CLOUD_PROJECT configured (required for Gemini escalation)",
			Hint:   "export GEMINI_API_KEY=<your-key>  # or export GOOGLE_CLOUD_PROJECT=<gcp-project>",
		})
	}

	if pyBin := app.Config.ResolvedSpecializerPython(); pyBin != "" {
		checks = append(checks, doctorCheck{
			Name:   "music-specializer",
			Status: "pass",
			Detail: fmt.Sprintf("%s (%s)", app.Config.SpecializerDir, pyBin),
		})
	} else {
		checks = append(checks, doctorCheck{
			Name:   "music-specializer",
			Status: "warn",
			Detail: "local Assistive Ear + Gemma 4 repo/venv not detected (auto mode will use Gemini)",
			Hint:   "export MAGENTA_RIFF_SPECIALIZER_DIR=~/projects/music-specializer",
		})
	}

	if app.Config.SpecializerAdapter != "" {
		source := "local"
		if cacheRoot, err := config.AdapterCacheDir(); err == nil && strings.HasPrefix(app.Config.SpecializerAdapter, cacheRoot) {
			source = "hf-cache"
		}
		checks = append(checks, doctorCheck{
			Name:   "path-a lora adapter",
			Status: "pass",
			Detail: fmt.Sprintf("[%s] %s (%s)", source, filepath.Base(app.Config.SpecializerAdapter), app.Config.SpecializerAdapter),
		})
	} else {
		checks = append(checks, doctorCheck{
			Name:   "path-a lora adapter",
			Status: "warn",
			Detail: fmt.Sprintf("Path A MLX LoRA adapter not cached locally (HF repo: %s)", app.Config.AdapterRepo),
			Hint:   "magenta-riff setup --adapter-only --yes",
		})
	}

	for _, chk := range checks {
		if chk.Status == "fail" {
			healthy = false
		}
	}
	return doctorReport{Healthy: healthy, Checks: checks}
}

func checkExecutable(name, hint string) doctorCheck {
	path, err := exec.LookPath(name)
	if err != nil {
		return doctorCheck{
			Name:   name,
			Status: "fail",
			Detail: "not found on PATH",
			Hint:   hint,
		}
	}
	return doctorCheck{
		Name:   name,
		Status: "pass",
		Detail: path,
	}
}

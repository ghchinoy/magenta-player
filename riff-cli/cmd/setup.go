package cmd

import (
	"bufio"
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"github.com/mattn/go-isatty"
	"github.com/spf13/cobra"

	"github.com/ghchinoy/magenta-player/riff-cli/internal/config"
	"github.com/ghchinoy/magenta-player/riff-cli/internal/hfadapter"
	"github.com/ghchinoy/magenta-player/riff-cli/internal/style"
)

var (
	setupYes         bool
	setupDryRun      bool
	setupSource      string
	setupModel       string
	setupWriteConfig bool
	setupAdapterOnly bool
	setupSkipAdapter bool
)

type setupAction struct {
	ID          string   `json:"id"`
	Description string   `json:"description"`
	Command     []string `json:"command,omitempty"`
	Path        string   `json:"path,omitempty"`
	Status      string   `json:"status"`
}

var setupCmd = &cobra.Command{
	Use:     "setup",
	GroupID: groupDiagnostics,
	Short:   "Download missing Magenta RT3 assets and initialize standalone config",
	Long: `Companion bootstrap command to 'magenta-riff doctor' so magenta-riff can
operate standalone. Inspects your local environment and offers to:
  1. Write a clean XDG config file (~/.config/magenta-riff/config.yaml) without storing secrets.
  2. Download and SHA-256 verify the 21 MB Path A v4 Gemma 4 E4B Music Theory MLX LoRA
     from Hugging Face Hub (default: GH/gemma-4-e4b-music-theory-mlx) into ~/.cache/magenta-riff/adapters/.
  3. Download shared Magenta RT3 codec assets (musiccoca + spectrostream_encoder_step.mlxfn)
     via 'mrt models init --a2a'.
  4. Download the requested Magenta RT3 model weights (default: mrt3_base)
     via 'mrt models download <model> --a2a'.

Use --adapter-only to fetch only the 21 MB Music Theory LoRA without requiring the upstream
Magenta RT3 Python CLI, --dry-run to preview actions safely, or --yes for headless execution.`,
	Example: `  # Preview what setup would download or write without making changes
  magenta-riff setup --dry-run

  # Fetch only the 21 MB Path A v4 Music Theory MLX LoRA from Hugging Face Hub
  magenta-riff setup --adapter-only --yes

  # Run interactively and confirm before downloading multi-GB model weights
  magenta-riff setup

  # Headless/agent setup downloading adapter + mrt3_base from HuggingFace and emitting JSON
  magenta-riff setup --model mrt3_base --source hf --yes --json`,
	RunE: func(cmd *cobra.Command, _ []string) error {
		ctx := cmd.Context()
		targetModel := setupModel
		if targetModel == "" {
			targetModel = app.Config.MRTModel
		}
		isA2A := strings.HasPrefix(strings.ToLower(targetModel), "mrt3")

		actions, missingPrereqHint, err := planSetupActions(targetModel, isA2A)
		if err != nil {
			if missingPrereqHint != "" {
				app.Palette.PrintHint(os.Stderr, missingPrereqHint)
			}
			return err
		}

		if len(actions) == 0 {
			result := map[string]any{
				"up_to_date": true,
				"model":      targetModel,
				"assets_dir": app.Config.AssetsDir,
				"actions":    []setupAction{},
			}
			if app.Config.JSONOutput {
				return emitJSON(result)
			}
			fmt.Printf("%s All Magenta RT3 assets (%s) and XDG config are already present.\n", app.Palette.Pass.Render("✓"), targetModel)
			return nil
		}

		if setupDryRun {
			payload := map[string]any{
				"dry_run":    true,
				"model":      targetModel,
				"assets_dir": app.Config.AssetsDir,
				"actions":    actions,
			}
			if app.Config.JSONOutput {
				return emitJSON(payload)
			}
			renderSetupPlan(actions, true)
			return nil
		}

		if !setupYes {
			if !isatty.IsTerminal(os.Stdin.Fd()) || app.Config.JSONOutput {
				app.Palette.PrintHint(os.Stderr, "magenta-riff setup --yes  # or preview first with: magenta-riff setup --dry-run")
				return fmt.Errorf("non-interactive setup requires --yes confirmation")
			}
			renderSetupPlan(actions, false)
			fmt.Print("\nProceed with these setup actions? [y/N]: ")
			reader := bufio.NewReader(os.Stdin)
			reply, _ := reader.ReadString('\n')
			answer := strings.ToLower(strings.TrimSpace(reply))
			if answer != "y" && answer != "yes" {
				fmt.Println(app.Palette.Muted.Render("Setup cancelled."))
				return nil
			}
		}

		executed, err := executeSetupActions(ctx, actions)
		if err != nil {
			return err
		}

		if app.Config.JSONOutput {
			return emitJSON(map[string]any{
				"completed":  true,
				"model":      targetModel,
				"assets_dir": app.Config.AssetsDir,
				"actions":    executed,
			})
		}

		fmt.Printf("\n%s Setup complete. Run 'magenta-riff doctor' to verify.\n", app.Palette.Pass.Render("✓"))
		return nil
	},
}

func init() {
	setupCmd.Flags().BoolVarP(&setupYes, "yes", "y", false, "Auto-confirm asset downloads and config creation (headless/agent safe)")
	setupCmd.Flags().BoolVar(&setupDryRun, "dry-run", false, "Print planned setup actions without writing files or downloading models")
	setupCmd.Flags().StringVar(&setupSource, "source", "hf", "Model download source passed to 'mrt models': hf or gcs")
	setupCmd.Flags().StringVar(&setupModel, "model", "", "Magenta RT model variant to download (defaults to --mrt-model, e.g. mrt3_base)")
	setupCmd.Flags().BoolVar(&setupWriteConfig, "write-config", false, "Write or refresh ~/.config/magenta-riff/config.yaml even if it already exists")
	setupCmd.Flags().BoolVar(&setupAdapterOnly, "adapter-only", false, "Download and cache only the 21 MB Hugging Face Path A MLX LoRA adapter (+ XDG config)")
	setupCmd.Flags().BoolVar(&setupSkipAdapter, "skip-adapter", false, "Skip downloading the Hugging Face Path A MLX LoRA adapter")

	rootCmd.AddCommand(setupCmd)
}

func planSetupActions(targetModel string, isA2A bool) ([]setupAction, string, error) {
	var actions []setupAction

	cfgPath := app.Config.ConfigFile
	if cfgPath == "" {
		var err error
		cfgPath, err = config.XDGConfigPath()
		if err != nil {
			return nil, "", err
		}
	}
	if _, err := os.Stat(cfgPath); os.IsNotExist(err) || setupWriteConfig {
		actions = append(actions, setupAction{
			ID:          "write-config",
			Description: fmt.Sprintf("Write XDG config to %s", cfgPath),
			Path:        cfgPath,
			Status:      "planned",
		})
	}

	if !setupSkipAdapter && strings.TrimSpace(app.Config.AdapterRepo) != "" {
		needsAdapter := app.Config.SpecializerAdapter == ""
		if setupAdapterOnly {
			// In --adapter-only mode, ensure the HF cache itself is populated.
			needsAdapter = config.CachedAdapterDir(app.Config.AdapterRepo) == ""
		}
		if needsAdapter {
			cacheRoot, cacheErr := config.AdapterCacheDir()
			if cacheErr != nil {
				return nil, "", cacheErr
			}
			targetDir := filepath.Join(cacheRoot, hfadapter.SanitizeRepoID(app.Config.AdapterRepo))
			actions = append(actions, setupAction{
				ID:          "download-adapter",
				Description: fmt.Sprintf("Download Path A v4 MLX LoRA (~21 MB) from Hugging Face Hub (%s) to %s", app.Config.AdapterRepo, targetDir),
				Path:        targetDir,
				Status:      "planned",
			})
		}
	}

	if setupAdapterOnly {
		return actions, "", nil
	}

	encoderFile := filepath.Join(app.Config.AssetsDir, "resources", "spectrostream", "spectrostream_encoder_step.mlxfn")
	modelFile := filepath.Join(app.Config.AssetsDir, "models", targetModel, targetModel+".mlxfn")

	needsEncoder := fileMissing(encoderFile)
	needsModel := fileMissing(modelFile)

	if needsEncoder || needsModel {
		if fileMissing(app.Config.MRTBinary) {
			if _, lookErr := exec.LookPath(app.Config.MRTBinary); lookErr != nil {
				hint := "make setup  # or install upstream magenta-realtime into a Python 3.12 venv and set --mrt-binary"
				return nil, hint, fmt.Errorf("upstream 'mrt' CLI not found at %q (required to download Magenta RT3 assets)", app.Config.MRTBinary)
			}
		}
	}

	if needsEncoder {
		cmdArgs := []string{app.Config.MRTBinary, "models", "init", "--download-path", app.Config.AssetsDir, "--source", setupSource}
		if isA2A {
			cmdArgs = append(cmdArgs, "--a2a")
		}
		actions = append(actions, setupAction{
			ID:          "download-codecs",
			Description: fmt.Sprintf("Download shared codec assets (musiccoca + spectrostream) to %s", app.Config.AssetsDir),
			Command:     cmdArgs,
			Path:        encoderFile,
			Status:      "planned",
		})
	}

	if needsModel {
		cmdArgs := []string{app.Config.MRTBinary, "models", "download", targetModel, "--download-path", app.Config.AssetsDir, "--source", setupSource}
		if isA2A {
			cmdArgs = append(cmdArgs, "--a2a")
		}
		actions = append(actions, setupAction{
			ID:          "download-model",
			Description: fmt.Sprintf("Download Magenta model %q (~2.5 GB) to %s", targetModel, app.Config.AssetsDir),
			Command:     cmdArgs,
			Path:        modelFile,
			Status:      "planned",
		})
	}

	return actions, "", nil
}

func executeSetupActions(ctx context.Context, actions []setupAction) ([]setupAction, error) {
	results := make([]setupAction, 0, len(actions))
	for _, act := range actions {
		switch act.ID {
		case "write-config":
			if err := config.WriteDefault(act.Path, app.Config); err != nil {
				return results, err
			}
			act.Status = "done"
		case "download-adapter":
			if !app.Config.JSONOutput {
				fmt.Printf("%s %s\n", app.Palette.Accent.Render("==>"), act.Description)
			}
			cacheRoot, cacheErr := config.AdapterCacheDir()
			if cacheErr != nil {
				act.Status = "failed"
				results = append(results, act)
				return results, cacheErr
			}
			res, dlErr := hfadapter.NewClient().Ensure(ctx, app.Config.AdapterRepo, cacheRoot, hfadapter.EnsureOptions{})
			if dlErr != nil {
				act.Status = "failed"
				results = append(results, act)
				return results, fmt.Errorf("setup action %q failed: %w", act.ID, dlErr)
			}
			act.Path = res.Dir
			act.Status = "done"
			if !app.Config.JSONOutput {
				fmt.Printf("    Verified %d SHA-256 checksums in %s\n", res.VerifiedChecksums, res.Dir)
			}
		default:
			if !app.Config.JSONOutput {
				fmt.Printf("%s %s\n", app.Palette.Accent.Render("==>"), act.Description)
			}
			cmd := exec.CommandContext(ctx, act.Command[0], act.Command[1:]...)
			if !app.Config.JSONOutput {
				cmd.Stdout = os.Stdout
				cmd.Stderr = os.Stderr
			}
			if err := cmd.Run(); err != nil {
				act.Status = "failed"
				results = append(results, act)
				return results, fmt.Errorf("setup action %q failed: %w", act.ID, err)
			}
			act.Status = "done"
		}
		results = append(results, act)
	}
	return results, nil
}

func renderSetupPlan(actions []setupAction, dryRun bool) {
	pal := app.Palette
	title := "Planned magenta-riff setup actions"
	if dryRun {
		title = "Dry-run: magenta-riff setup actions"
	}
	fmt.Println(pal.Accent.Render(title))
	fmt.Println()
	for i, act := range actions {
		idCol := pal.ID.Render(style.PadRight(fmt.Sprintf("[%d]", i+1), 4))
		fmt.Printf("  %s %s\n", idCol, act.Description)
		if len(act.Command) > 0 {
			fmt.Printf("       %s %s\n", pal.Muted.Render("Cmd:"), strings.Join(act.Command, " "))
		}
	}
}

func fileMissing(path string) bool {
	_, err := os.Stat(path)
	return err != nil
}

package cmd

import (
	"fmt"
	"runtime"

	"github.com/spf13/cobra"
)

// Build metadata injected via -ldflags during Homebrew / GoReleaser builds.
var (
	Version = "dev"
	Commit  = "none"
	Date    = "unknown"
)

var versionCmd = &cobra.Command{
	Use:     "version",
	GroupID: groupDiagnostics,
	Short:   "Print magenta-riff version and build metadata",
	Example: `  # Print human-readable version
  magenta-riff version

  # Emit structured JSON version info
  magenta-riff version --json`,
	RunE: func(_ *cobra.Command, _ []string) error {
		info := map[string]string{
			"version": Version,
			"commit":  Commit,
			"date":    Date,
			"go":      runtime.Version(),
			"os":      runtime.GOOS,
			"arch":    runtime.GOARCH,
		}
		if app.Config.JSONOutput {
			return emitJSON(info)
		}
		fmt.Printf("magenta-riff %s (commit=%s, built=%s, %s/%s)\n", Version, Commit, Date, runtime.GOOS, runtime.GOARCH)
		return nil
	},
}

func init() {
	rootCmd.Version = Version
	rootCmd.AddCommand(versionCmd)
}

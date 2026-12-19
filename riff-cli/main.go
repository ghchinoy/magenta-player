package main

import (
	"os"

	"github.com/ghchinoy/magenta-player/riff-cli/cmd"
)

func main() {
	if err := cmd.Execute(); err != nil {
		os.Exit(1)
	}
}

package mrt3

import (
	"slices"
	"testing"
)

func TestBuildArgs_ValidDefaults(t *testing.T) {
	req := GenerateRequest{
		InputAudio:  "in.wav",
		OutputAudio: "stem.wav",
		Role:        "bass+other",
		Prompt:      "electro qawwali synthwave",
	}
	args, err := BuildArgs(req)
	if err != nil {
		t.Fatalf("BuildArgs() unexpected error: %v", err)
	}
	for _, want := range []string{"mlx", "generate", "--model", "mrt3_base", "--role", "bass+other", "-o", "stem.wav"} {
		if !slices.Contains(args, want) {
			t.Errorf("BuildArgs() = %v, missing %q", args, want)
		}
	}
}

func TestBuildArgs_InvalidRole(t *testing.T) {
	req := GenerateRequest{
		InputAudio:  "in.wav",
		OutputAudio: "stem.wav",
		Role:        "vocals",
		Prompt:      "choir",
	}
	if _, err := BuildArgs(req); err == nil {
		t.Fatalf("BuildArgs() expected error for invalid role %q, got nil", req.Role)
	}
}

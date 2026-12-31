package config

import (
	"os"
	"path/filepath"
	"testing"
)

func TestDetectSpecializerAdapter_FallbackOrder(t *testing.T) {
	baseDir := t.TempDir()
	loraRoot := filepath.Join(baseDir, ".run", "rung4_lora")

	writeAdapter := func(name string) string {
		t.Helper()
		dir := filepath.Join(loraRoot, name)
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatalf("os.MkdirAll(%q) failed: %v", dir, err)
		}
		weights := filepath.Join(dir, "adapters.safetensors")
		if err := os.WriteFile(weights, []byte("stub"), 0o644); err != nil {
			t.Fatalf("os.WriteFile(%q) failed: %v", weights, err)
		}
		return dir
	}

	if got := DetectSpecializerAdapter(baseDir); got != "" {
		t.Fatalf("DetectSpecializerAdapter(empty) = %q, want empty", got)
	}

	v2Dir := writeAdapter("path_a_symbolic_2ep")
	if got := DetectSpecializerAdapter(baseDir); got != v2Dir {
		t.Fatalf("DetectSpecializerAdapter(v2 only) = %q, want %q", got, v2Dir)
	}

	v3Dir := writeAdapter("path_a_symbolic_v3")
	if got := DetectSpecializerAdapter(baseDir); got != v3Dir {
		t.Fatalf("DetectSpecializerAdapter(v3+v2) = %q, want %q", got, v3Dir)
	}

	v4Dir := writeAdapter("path_a_symbolic_v4")
	if got := DetectSpecializerAdapter(baseDir); got != v4Dir {
		t.Fatalf("DetectSpecializerAdapter(v4+v3+v2) = %q, want %q", got, v4Dir)
	}
}

func TestDetectSpecializerAdapter_FallsBackToHFCache(t *testing.T) {
	cacheHome := t.TempDir()
	t.Setenv("XDG_CACHE_HOME", cacheHome)

	emptySpec := t.TempDir()
	if got := DetectSpecializerAdapter(emptySpec); got != "" {
		t.Fatalf("DetectSpecializerAdapter(empty cache) = %q, want empty", got)
	}

	hfDir := filepath.Join(cacheHome, AppName, "adapters", "GH--gemma-4-e4b-music-theory-mlx")
	if err := os.MkdirAll(hfDir, 0o755); err != nil {
		t.Fatalf("os.MkdirAll(%q) failed: %v", hfDir, err)
	}
	if err := os.WriteFile(filepath.Join(hfDir, "adapters.safetensors"), []byte("weights"), 0o644); err != nil {
		t.Fatalf("os.WriteFile failed: %v", err)
	}

	if got := DetectSpecializerAdapter(""); got != hfDir {
		t.Fatalf("DetectSpecializerAdapter(no specializer dir, cached HF) = %q, want %q", got, hfDir)
	}
	if got := DetectSpecializerAdapter(emptySpec); got != hfDir {
		t.Fatalf("DetectSpecializerAdapter(empty specializer dir, cached HF) = %q, want %q", got, hfDir)
	}
}

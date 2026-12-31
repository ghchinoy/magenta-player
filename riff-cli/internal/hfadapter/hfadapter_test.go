package hfadapter

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
)

func TestClient_Ensure_DownloadsVerifiesAndCaches(t *testing.T) {
	repoID := "GH/gemma-4-e4b-music-theory-mlx"
	files := map[string]string{
		"adapters.safetensors":  "fake-safetensors-weights",
		"adapter_config.json":   `{"fine_tune_type":"lora"}`,
		"schema.json":           `{"type":"object"}`,
		"example_features.json": `{"bpm":120}`,
		"example_inference.py":  "print('ok')\n",
		"training_summary.json": `{"release":"path_a_symbolic_v4"}`,
	}

	var sumLines []string
	for _, name := range RequiredFiles {
		sum := sha256.Sum256([]byte(files[name]))
		sumLines = append(sumLines, fmt.Sprintf("%s  %s", hex.EncodeToString(sum[:]), name))
	}
	files[checksumFileName] = strings.Join(sumLines, "\n") + "\n"

	var hits atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		prefix := "/" + repoID + "/resolve/main/"
		if !strings.HasPrefix(r.URL.Path, prefix) {
			http.NotFound(w, r)
			return
		}
		name := strings.TrimPrefix(r.URL.Path, prefix)
		body, ok := files[name]
		if !ok {
			http.NotFound(w, r)
			return
		}
		_, _ = w.Write([]byte(body))
	}))
	defer srv.Close()

	cacheRoot := t.TempDir()
	client := &Client{
		BaseURL:    srv.URL,
		HTTPClient: srv.Client(),
	}

	// First call: downloads and verifies every required file.
	got, err := client.Ensure(t.Context(), repoID, cacheRoot, EnsureOptions{})
	if err != nil {
		t.Fatalf("Ensure(first) unexpected error: %v", err)
	}
	if got.Cached {
		t.Errorf("Ensure(first).Cached = true, want false")
	}
	if len(got.FilesDownloaded) != len(RequiredFiles) {
		t.Errorf("Ensure(first).FilesDownloaded = %d, want %d", len(got.FilesDownloaded), len(RequiredFiles))
	}
	if got.VerifiedChecksums != len(RequiredFiles) {
		t.Errorf("Ensure(first).VerifiedChecksums = %d, want %d", got.VerifiedChecksums, len(RequiredFiles))
	}
	wantDir := filepath.Join(cacheRoot, "GH--gemma-4-e4b-music-theory-mlx")
	if got.Dir != wantDir {
		t.Errorf("Ensure(first).Dir = %q, want %q", got.Dir, wantDir)
	}
	if _, err := os.Stat(filepath.Join(wantDir, "adapters.safetensors")); err != nil {
		t.Fatalf("cached adapters.safetensors missing: %v", err)
	}

	// Second call: cache hit with zero HTTP requests.
	hitsBefore := hits.Load()
	gotCached, err := client.Ensure(t.Context(), repoID, cacheRoot, EnsureOptions{})
	if err != nil {
		t.Fatalf("Ensure(cached) unexpected error: %v", err)
	}
	if !gotCached.Cached {
		t.Errorf("Ensure(cached).Cached = false, want true")
	}
	if hits.Load() != hitsBefore {
		t.Errorf("Ensure(cached) made %d HTTP requests, want 0", hits.Load()-hitsBefore)
	}
}

func TestClient_Ensure_RejectsChecksumMismatch(t *testing.T) {
	repoID := "GH/corrupt-adapter"
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case strings.HasSuffix(r.URL.Path, "/SHA256SUMS.txt"):
			_, _ = w.Write([]byte("0000000000000000000000000000000000000000000000000000000000000000  adapters.safetensors\n"))
		case strings.HasSuffix(r.URL.Path, "/adapters.safetensors"):
			_, _ = w.Write([]byte("tampered-bytes"))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	cacheRoot := t.TempDir()
	client := &Client{BaseURL: srv.URL, HTTPClient: srv.Client()}

	_, err := client.Ensure(t.Context(), repoID, cacheRoot, EnsureOptions{})
	if err == nil || !strings.Contains(err.Error(), "checksum mismatch") {
		t.Fatalf("Ensure(corrupt) error = %v, want checksum mismatch", err)
	}
	if _, statErr := os.Stat(filepath.Join(cacheRoot, "GH--corrupt-adapter", "adapters.safetensors")); !os.IsNotExist(statErr) {
		t.Errorf("corrupt adapters.safetensors should not be committed into cache")
	}
}

// Package hfadapter downloads, verifies, and caches MLX LoRA adapters from Hugging Face Hub.
package hfadapter

import (
	"bufio"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

const (
	// DefaultBaseURL is the public Hugging Face Hub root URL.
	DefaultBaseURL = "https://huggingface.co"

	// DefaultRevision is the default Hugging Face branch/revision to fetch.
	DefaultRevision = "main"

	checksumFileName = "SHA256SUMS.txt"
)

// RequiredFiles lists the adapter artifacts needed for local MLX Path A inference.
var RequiredFiles = []string{
	"adapters.safetensors",
	"adapter_config.json",
	"schema.json",
	"example_features.json",
	"example_inference.py",
	"training_summary.json",
}

// EnsureOptions controls adapter download and verification behavior.
type EnsureOptions struct {
	Revision string
	Force    bool
}

// Result reports where an adapter resides on disk and what Ensure performed.
type Result struct {
	RepoID            string   `json:"repo_id"`
	Dir               string   `json:"dir"`
	Cached            bool     `json:"cached"`
	FilesDownloaded   []string `json:"files_downloaded,omitempty"`
	BytesDownloaded   int64    `json:"bytes_downloaded,omitempty"`
	VerifiedChecksums int      `json:"verified_checksums"`
}

// Client fetches and caches Hugging Face Hub LoRA adapters over standard HTTPS.
type Client struct {
	BaseURL    string
	HTTPClient *http.Client
	Token      string
}

// NewClient constructs a Client using optional HF_TOKEN / HUGGING_FACE_HUB_TOKEN auth.
func NewClient() *Client {
	token := strings.TrimSpace(os.Getenv("HF_TOKEN"))
	if token == "" {
		token = strings.TrimSpace(os.Getenv("HUGGING_FACE_HUB_TOKEN"))
	}
	return &Client{
		BaseURL: DefaultBaseURL,
		HTTPClient: &http.Client{
			Timeout: 5 * time.Minute,
		},
		Token: token,
	}
}

// SanitizeRepoID converts a Hugging Face repo ID ("org/name") into a safe directory name.
func SanitizeRepoID(repoID string) string {
	cleaned := strings.TrimSpace(repoID)
	cleaned = strings.Trim(cleaned, "/")
	return strings.ReplaceAll(cleaned, "/", "--")
}

// Ensure guarantees that repoID's Path A MLX LoRA adapter is present under cacheRoot,
// downloading missing files from Hugging Face Hub and verifying SHA-256 checksums.
func (c *Client) Ensure(ctx context.Context, repoID, cacheRoot string, opts EnsureOptions) (*Result, error) {
	repoID = strings.TrimSpace(repoID)
	if repoID == "" || !strings.Contains(repoID, "/") {
		return nil, fmt.Errorf("invalid Hugging Face repo ID %q (expected owner/repo)", repoID)
	}
	if strings.TrimSpace(cacheRoot) == "" {
		return nil, fmt.Errorf("adapter cache directory must not be empty")
	}

	revision := strings.TrimSpace(opts.Revision)
	if revision == "" {
		revision = DefaultRevision
	}

	targetDir := filepath.Join(cacheRoot, SanitizeRepoID(repoID))
	if !opts.Force && isCompleteCache(targetDir) {
		return &Result{
			RepoID: repoID,
			Dir:    targetDir,
			Cached: true,
		}, nil
	}

	if err := os.MkdirAll(targetDir, 0o755); err != nil {
		return nil, fmt.Errorf("creating adapter cache directory %q: %w", targetDir, err)
	}

	checksums, hasChecksums, err := c.fetchChecksums(ctx, repoID, revision, targetDir)
	if err != nil {
		return nil, err
	}

	res := &Result{
		RepoID: repoID,
		Dir:    targetDir,
		Cached: false,
	}

	for _, name := range RequiredFiles {
		dst := filepath.Join(targetDir, name)
		expectedHash := checksums[name]

		if !opts.Force && fileExists(dst) {
			if !hasChecksums || expectedHash == "" {
				continue
			}
			actualHash, hashErr := sha256File(dst)
			if hashErr == nil && strings.EqualFold(actualHash, expectedHash) {
				res.VerifiedChecksums++
				continue
			}
		}

		n, dlErr := c.downloadFile(ctx, repoID, revision, name, dst, expectedHash)
		if dlErr != nil {
			return nil, dlErr
		}
		res.FilesDownloaded = append(res.FilesDownloaded, name)
		res.BytesDownloaded += n
		if expectedHash != "" {
			res.VerifiedChecksums++
		}
	}

	return res, nil
}

func (c *Client) resolveURL(repoID, revision, fileName string) string {
	base := strings.TrimRight(c.BaseURL, "/")
	if base == "" {
		base = DefaultBaseURL
	}
	return fmt.Sprintf("%s/%s/resolve/%s/%s", base, repoID, revision, fileName)
}

func (c *Client) httpClient() *http.Client {
	if c.HTTPClient != nil {
		return c.HTTPClient
	}
	return http.DefaultClient
}

func (c *Client) fetchChecksums(ctx context.Context, repoID, revision, targetDir string) (map[string]string, bool, error) {
	url := c.resolveURL(repoID, revision, checksumFileName)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, false, fmt.Errorf("building request for %s: %w", checksumFileName, err)
	}
	c.attachHeaders(req)

	resp, err := c.httpClient().Do(req)
	if err != nil {
		return nil, false, fmt.Errorf("fetching %s from %s: %w", checksumFileName, repoID, err)
	}
	defer resp.Body.Close()

	if resp.StatusCode == http.StatusNotFound {
		return map[string]string{}, false, nil
	}
	if resp.StatusCode != http.StatusOK {
		return nil, false, fmt.Errorf("fetching %s from %s: HTTP %d", checksumFileName, repoID, resp.StatusCode)
	}

	data, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return nil, false, fmt.Errorf("reading %s: %w", checksumFileName, err)
	}
	if err := os.WriteFile(filepath.Join(targetDir, checksumFileName), data, 0o644); err != nil {
		return nil, false, fmt.Errorf("caching %s: %w", checksumFileName, err)
	}

	parsed := parseChecksums(string(data))
	return parsed, len(parsed) > 0, nil
}

func (c *Client) downloadFile(ctx context.Context, repoID, revision, fileName, dst, expectedSHA string) (int64, error) {
	url := c.resolveURL(repoID, revision, fileName)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return 0, fmt.Errorf("building download request for %s: %w", fileName, err)
	}
	c.attachHeaders(req)

	resp, err := c.httpClient().Do(req)
	if err != nil {
		return 0, fmt.Errorf("downloading %s from %s: %w", fileName, repoID, err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		return 0, fmt.Errorf("downloading %s from %s: HTTP %d", fileName, repoID, resp.StatusCode)
	}

	tmp, err := os.CreateTemp(filepath.Dir(dst), fileName+".tmp-*")
	if err != nil {
		return 0, fmt.Errorf("creating temp file for %s: %w", fileName, err)
	}
	tmpPath := tmp.Name()
	cleanupTmp := true
	defer func() {
		if cleanupTmp {
			_ = os.Remove(tmpPath)
		}
	}()

	hasher := sha256.New()
	n, copyErr := io.Copy(io.MultiWriter(tmp, hasher), resp.Body)
	closeErr := tmp.Close()
	if copyErr != nil {
		return 0, fmt.Errorf("writing %s: %w", fileName, copyErr)
	}
	if closeErr != nil {
		return 0, fmt.Errorf("closing temp file for %s: %w", fileName, closeErr)
	}

	actualSHA := hex.EncodeToString(hasher.Sum(nil))
	if expectedSHA != "" && !strings.EqualFold(actualSHA, expectedSHA) {
		return 0, fmt.Errorf("checksum mismatch for %s: got %s, want %s", fileName, actualSHA, expectedSHA)
	}

	if err := os.Rename(tmpPath, dst); err != nil {
		return 0, fmt.Errorf("committing %s into cache: %w", fileName, err)
	}
	cleanupTmp = false
	return n, nil
}

func (c *Client) attachHeaders(req *http.Request) {
	req.Header.Set("User-Agent", "magenta-riff/1.0")
	if c.Token != "" {
		req.Header.Set("Authorization", "Bearer "+c.Token)
	}
}

func parseChecksums(raw string) map[string]string {
	out := make(map[string]string)
	scanner := bufio.NewScanner(strings.NewReader(raw))
	for scanner.Scan() {
		fields := strings.Fields(scanner.Text())
		if len(fields) < 2 {
			continue
		}
		out[fields[1]] = fields[0]
	}
	return out
}

func isCompleteCache(dir string) bool {
	return fileExists(filepath.Join(dir, "adapters.safetensors")) &&
		fileExists(filepath.Join(dir, "adapter_config.json"))
}

func fileExists(path string) bool {
	info, err := os.Stat(path)
	return err == nil && !info.IsDir()
}

func sha256File(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

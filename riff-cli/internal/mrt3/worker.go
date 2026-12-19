package mrt3

import (
	"bufio"
	"context"
	_ "embed"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
)

//go:embed mrt3_worker.py
var embeddedWorkerScript string

// SectionDirective specifies a time-varying role and MusicCoCa prompt for a song segment.
type SectionDirective struct {
	StartSeconds float64 `json:"start_seconds"`
	EndSeconds   float64 `json:"end_seconds"`
	Role         string  `json:"role,omitempty"`
	Prompt       string  `json:"prompt"`
}

// WorkerRequest extends GenerateRequest with optional section-scheduled prompts.
type WorkerRequest struct {
	Cmd          string             `json:"cmd"`
	InputAudio   string             `json:"input_audio"`
	OutputAudio  string             `json:"output_audio"`
	Role         string             `json:"role,omitempty"`
	Prompt       string             `json:"prompt"`
	Temperature  float64            `json:"temperature"`
	TopK         int                `json:"top_k"`
	CFGAudio     float64            `json:"cfg_audio"`
	CFGMusicCoCa float64            `json:"cfg_musiccoca"`
	CFGRole      float64            `json:"cfg_role"`
	Duration     float64            `json:"duration,omitempty"`
	Schedule     []SectionDirective `json:"schedule,omitempty"`
}

type workerReadyBanner struct {
	Status        string  `json:"status"`
	Model         string  `json:"model"`
	WarmupSeconds float64 `json:"warmup_seconds"`
}

type workerResponse struct {
	OK               bool    `json:"ok"`
	Error            string  `json:"error,omitempty"`
	OutputAudio      string  `json:"output_audio,omitempty"`
	Frames           int     `json:"frames,omitempty"`
	ElapsedSeconds   float64 `json:"elapsed_seconds,omitempty"`
	MsPerStep        float64 `json:"ms_per_step,omitempty"`
	SegmentsRendered int     `json:"segments_rendered,omitempty"`
}

// Worker manages a persistent local Python MagentaRTA2AMlxfn subprocess over stdio JSON-lines.
type Worker struct {
	mu           sync.Mutex
	cmd          *exec.Cmd
	stdin        io.WriteCloser
	scanner      *bufio.Scanner
	scriptPath   string
	model        string
	warmupSec    float64
	stderrOutput strings.Builder
}

// ResolvePythonBinary finds the Python interpreter colocated with the upstream 'mrt' CLI venv.
func ResolvePythonBinary(mrtBinary string) (string, error) {
	if mrtBinary != "" {
		dir := filepath.Dir(mrtBinary)
		for _, candidate := range []string{"python3", "python"} {
			full := filepath.Join(dir, candidate)
			if info, err := os.Stat(full); err == nil && !info.IsDir() {
				return full, nil
			}
		}
	}
	if path, err := exec.LookPath("python3"); err == nil {
		return path, nil
	}
	return "", fmt.Errorf("python3 binary not found alongside %q or on PATH", mrtBinary)
}

// ValidateSchedule checks section timestamps and role names before invoking the worker.
func ValidateSchedule(schedule []SectionDirective) error {
	for i, seg := range schedule {
		if seg.EndSeconds <= seg.StartSeconds {
			return fmt.Errorf("schedule[%d]: end_seconds (%.2f) must exceed start_seconds (%.2f)", i, seg.EndSeconds, seg.StartSeconds)
		}
		if strings.TrimSpace(seg.Prompt) == "" {
			return fmt.Errorf("schedule[%d]: prompt is required", i)
		}
		if role := strings.ToLower(strings.TrimSpace(seg.Role)); role != "" && !ValidRoles[role] {
			return fmt.Errorf("schedule[%d]: unsupported MRT3 role %q", i, seg.Role)
		}
	}
	return nil
}

// StartWorker launches the embedded mrt3_worker.py process and blocks until the model is warm.
func StartWorker(ctx context.Context, mrtBinary, model string) (*Worker, error) {
	if model == "" {
		model = "mrt3_base"
	}
	pythonBin, err := ResolvePythonBinary(mrtBinary)
	if err != nil {
		return nil, err
	}

	tmpFile, err := os.CreateTemp("", "magenta-riff-worker-*.py")
	if err != nil {
		return nil, fmt.Errorf("creating temporary worker script: %w", err)
	}
	scriptPath := tmpFile.Name()
	if _, err := tmpFile.WriteString(embeddedWorkerScript); err != nil {
		_ = tmpFile.Close()
		_ = os.Remove(scriptPath)
		return nil, fmt.Errorf("writing embedded worker script: %w", err)
	}
	if err := tmpFile.Close(); err != nil {
		_ = os.Remove(scriptPath)
		return nil, fmt.Errorf("closing worker script: %w", err)
	}

	cmd := exec.CommandContext(ctx, pythonBin, "-u", scriptPath, "--model", model)
	stdinPipe, err := cmd.StdinPipe()
	if err != nil {
		_ = os.Remove(scriptPath)
		return nil, fmt.Errorf("creating worker stdin pipe: %w", err)
	}
	stdoutPipe, err := cmd.StdoutPipe()
	if err != nil {
		_ = os.Remove(scriptPath)
		return nil, fmt.Errorf("creating worker stdout pipe: %w", err)
	}

	w := &Worker{
		cmd:        cmd,
		stdin:      stdinPipe,
		scanner:    bufio.NewScanner(stdoutPipe),
		scriptPath: scriptPath,
		model:      model,
	}
	w.scanner.Buffer(make([]byte, 0, 64*1024), 4*1024*1024)
	cmd.Stderr = &w.stderrOutput

	if err := cmd.Start(); err != nil {
		_ = os.Remove(scriptPath)
		return nil, fmt.Errorf("starting MRT3 worker (%s): %w", pythonBin, err)
	}

	if !w.scanner.Scan() {
		_ = w.Close()
		return nil, fmt.Errorf("MRT3 worker exited before ready banner: %s", strings.TrimSpace(w.stderrOutput.String()))
	}
	var banner workerReadyBanner
	if err := json.Unmarshal(w.scanner.Bytes(), &banner); err != nil || banner.Status != "ready" {
		_ = w.Close()
		return nil, fmt.Errorf("unexpected MRT3 worker ready banner %q: %s", w.scanner.Text(), strings.TrimSpace(w.stderrOutput.String()))
	}
	w.warmupSec = banner.WarmupSeconds
	return w, nil
}

// WarmupSeconds reports how long model loading and warmup took on startup.
func (w *Worker) WarmupSeconds() float64 {
	return w.warmupSec
}

// Generate sends a single accompaniment request (static or section-scheduled) to the warm worker.
func (w *Worker) Generate(ctx context.Context, req GenerateRequest, schedule []SectionDirective) (*GenerateResult, error) {
	if err := ValidateSchedule(schedule); err != nil {
		return nil, err
	}
	if len(schedule) == 0 {
		if err := req.Validate(); err != nil {
			return nil, err
		}
	} else {
		if strings.TrimSpace(req.InputAudio) == "" || strings.TrimSpace(req.OutputAudio) == "" {
			return nil, fmt.Errorf("input_audio and output_audio are required")
		}
	}

	w.mu.Lock()
	defer w.mu.Unlock()

	select {
	case <-ctx.Done():
		return nil, ctx.Err()
	default:
	}

	payload := WorkerRequest{
		Cmd:          "generate",
		InputAudio:   req.InputAudio,
		OutputAudio:  req.OutputAudio,
		Role:         strings.ToLower(strings.TrimSpace(req.Role)),
		Prompt:       req.Prompt,
		Temperature:  req.Temperature,
		TopK:         req.TopK,
		CFGAudio:     req.CFGAudio,
		CFGMusicCoCa: req.CFGMusicCoCa,
		CFGRole:      req.CFGRole,
		Duration:     req.Duration,
		Schedule:     schedule,
	}
	line, err := json.Marshal(payload)
	if err != nil {
		return nil, fmt.Errorf("encoding worker request: %w", err)
	}
	if _, err := w.stdin.Write(append(line, '\n')); err != nil {
		return nil, fmt.Errorf("writing to MRT3 worker: %w", err)
	}

	if !w.scanner.Scan() {
		return nil, fmt.Errorf("MRT3 worker terminated unexpectedly: %s", strings.TrimSpace(w.stderrOutput.String()))
	}
	var resp workerResponse
	if err := json.Unmarshal(w.scanner.Bytes(), &resp); err != nil {
		return nil, fmt.Errorf("decoding MRT3 worker response: %w", err)
	}
	if !resp.OK {
		return nil, fmt.Errorf("MRT3 worker generation failed: %s", resp.Error)
	}

	return &GenerateResult{
		OutputAudio:    resp.OutputAudio,
		Frames:         resp.Frames,
		ElapsedSeconds: resp.ElapsedSeconds,
		MsPerStep:      resp.MsPerStep,
		Command:        []string{"mrt3_worker.py", "--model", w.model},
	}, nil
}

// Close shuts down the worker cleanly and deletes the temporary embedded script file.
func (w *Worker) Close() error {
	w.mu.Lock()
	defer w.mu.Unlock()

	if w.stdin != nil {
		_, _ = io.WriteString(w.stdin, "{\"cmd\":\"quit\"}\n")
		_ = w.stdin.Close()
		w.stdin = nil
	}
	var waitErr error
	if w.cmd != nil && w.cmd.Process != nil {
		waitErr = w.cmd.Wait()
	}
	if w.scriptPath != "" {
		_ = os.Remove(w.scriptPath)
		w.scriptPath = ""
	}
	return waitErr
}

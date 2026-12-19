package mrt3

import (
	"bytes"
	"context"
	"fmt"
	"os/exec"
	"regexp"
	"strconv"
	"strings"
)

// ValidRoles enumerates the audio-to-audio target roles supported by mrt3_base.
var ValidRoles = map[string]bool{
	"bass":             true,
	"drums":            true,
	"other":            true,
	"bass+drums":       true,
	"bass+other":       true,
	"drums+other":      true,
	"bass+drums+other": true,
}

// GenerateRequest captures all parameters for an MRT3 audio-to-audio stem generation pass.
type GenerateRequest struct {
	MRTBinary    string  `json:"mrt_binary"`
	Model        string  `json:"model"`
	InputAudio   string  `json:"input_audio"`
	OutputAudio  string  `json:"output_audio"`
	Role         string  `json:"role"`
	Prompt       string  `json:"prompt"`
	Temperature  float64 `json:"temperature"`
	TopK         int     `json:"top_k"`
	CFGAudio     float64 `json:"cfg_audio"`
	CFGMusicCoCa float64 `json:"cfg_musiccoca"`
	CFGRole      float64 `json:"cfg_role"`
	Duration     float64 `json:"duration,omitempty"`
}

// GenerateResult captures runtime telemetry from an MRT3 generation pass.
type GenerateResult struct {
	OutputAudio    string   `json:"output_audio"`
	Frames         int      `json:"frames"`
	ElapsedSeconds float64  `json:"elapsed_seconds"`
	MsPerStep      float64  `json:"ms_per_step"`
	Command        []string `json:"command"`
}

// Validate checks role, paths, and prompts before spawning MRT3.
func (r GenerateRequest) Validate() error {
	if strings.TrimSpace(r.InputAudio) == "" {
		return fmt.Errorf("input audio path is required")
	}
	if strings.TrimSpace(r.OutputAudio) == "" {
		return fmt.Errorf("output audio path is required")
	}
	if strings.TrimSpace(r.Prompt) == "" {
		return fmt.Errorf("prompt is required")
	}
	role := strings.ToLower(strings.TrimSpace(r.Role))
	if role != "" && !ValidRoles[role] {
		return fmt.Errorf("unsupported MRT3 role %q (valid: bass, drums, other, bass+drums, bass+other, drums+other, bass+drums+other)", r.Role)
	}
	return nil
}

// BuildArgs constructs the exact `mrt mlx generate` argument slice.
func BuildArgs(req GenerateRequest) ([]string, error) {
	if err := req.Validate(); err != nil {
		return nil, err
	}
	model := req.Model
	if model == "" {
		model = "mrt3_base"
	}
	temp := req.Temperature
	if temp <= 0 {
		temp = 1.0
	}
	topK := req.TopK
	if topK <= 0 {
		topK = 30
	}
	cfgAudio := req.CFGAudio
	if cfgAudio <= 0 {
		cfgAudio = 0.8
	}
	cfgMusicCoCa := req.CFGMusicCoCa
	if cfgMusicCoCa <= 0 {
		cfgMusicCoCa = 1.5
	}
	cfgRole := req.CFGRole
	if cfgRole <= 0 {
		cfgRole = 3.6
	}

	args := []string{
		"mlx", "generate",
		"--model", model,
		"--input-audio", req.InputAudio,
		"--prompt", req.Prompt,
		"--temperature", strconv.FormatFloat(temp, 'f', 2, 64),
		"--top-k", strconv.Itoa(topK),
		"--cfg-audio", strconv.FormatFloat(cfgAudio, 'f', 2, 64),
		"--cfg-musiccoca", strconv.FormatFloat(cfgMusicCoCa, 'f', 2, 64),
		"--cfg-role", strconv.FormatFloat(cfgRole, 'f', 2, 64),
		"-o", req.OutputAudio,
	}
	if role := strings.ToLower(strings.TrimSpace(req.Role)); role != "" {
		args = append(args, "--role", role)
	}
	if req.Duration > 0 {
		args = append(args, "--duration", strconv.FormatFloat(req.Duration, 'f', 2, 64))
	}
	return args, nil
}

var telemetryRe = regexp.MustCompile(`Generated\s+(\d+)\s+frames\s+in\s+([0-9.]+)s\s+\([0-9.]+\s+steps/s,\s+([0-9.]+)\s+ms/step\)`)

// Generate executes `mrt mlx generate` and parses generation telemetry.
func Generate(ctx context.Context, req GenerateRequest) (*GenerateResult, error) {
	args, err := BuildArgs(req)
	if err != nil {
		return nil, err
	}
	bin := req.MRTBinary
	if bin == "" {
		bin = "mrt"
	}

	cmd := exec.CommandContext(ctx, bin, args...)
	var combined bytes.Buffer
	cmd.Stdout = &combined
	cmd.Stderr = &combined
	if err := cmd.Run(); err != nil {
		return nil, fmt.Errorf("running %q: %w\n%s", bin, err, strings.TrimSpace(combined.String()))
	}

	res := &GenerateResult{
		OutputAudio: req.OutputAudio,
		Command:     append([]string{bin}, args...),
	}
	if matches := telemetryRe.FindStringSubmatch(combined.String()); len(matches) == 4 {
		res.Frames, _ = strconv.Atoi(matches[1])
		res.ElapsedSeconds, _ = strconv.ParseFloat(matches[2], 64)
		res.MsPerStep, _ = strconv.ParseFloat(matches[3], 64)
	}
	return res, nil
}

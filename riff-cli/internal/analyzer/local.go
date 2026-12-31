package analyzer

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/ghchinoy/magenta-player/riff-cli/internal/config"
	"github.com/ghchinoy/magenta-player/riff-cli/internal/hfadapter"
)

// ErrSpecializerUnavailable indicates the sibling music-specializer Python environment is not present.
var ErrSpecializerUnavailable = errors.New("local music-specializer backend unavailable")

// LocalRequest configures a local Assistive Ear + Gemma 4 Path A LoRA run.
type LocalRequest struct {
	AudioPath         string
	Engine            string
	Prefilter         string
	BPM               float64
	AdapterPath       string
	NoLLM             bool
	EscalateThreshold float64
	MaxRiffs          int
	StyleFocus        string
	MIDIOut           string
	ABCOut            string
	MusicXMLOut       string
}

// PlanAnalyzer is the minimal consumer interface implemented by cloud Gemini clients.
type PlanAnalyzer interface {
	Analyze(ctx context.Context, req Request) (*RiffPlan, error)
}

// LocalPlanAnalyzer is the minimal consumer interface implemented by local MLX clients.
type LocalPlanAnalyzer interface {
	AnalyzeLocal(ctx context.Context, req LocalRequest) (*RiffPlan, error)
}

type commandRunner func(ctx context.Context, dir string, env []string, name string, args ...string) ([]byte, []byte, error)

type adapterFetcher func(ctx context.Context, repoID string) (string, error)

// LocalClient invokes music-specializer's local Assistive Ear + Path A MLX LoRA worker.
type LocalClient struct {
	specializerDir string
	pythonBin      string
	uvBin          string
	adapterPath    string
	adapterRepo    string
	fetchAdapter   adapterFetcher
	runCmd         commandRunner
}

// NewLocalClient constructs a LocalClient backed by the music-specializer venv / uv runtime.
func NewLocalClient(cfg *config.Config) (*LocalClient, error) {
	if strings.TrimSpace(cfg.SpecializerDir) == "" {
		return nil, fmt.Errorf("%w: set --specializer-dir or MAGENTA_RIFF_SPECIALIZER_DIR", ErrSpecializerUnavailable)
	}
	workerScript := filepath.Join(cfg.SpecializerDir, "workers", "transcribe_local.py")
	if _, err := os.Stat(workerScript); err != nil {
		return nil, fmt.Errorf("%w: missing %q", ErrSpecializerUnavailable, workerScript)
	}
	pyBin := cfg.ResolvedSpecializerPython()
	uvBin, _ := exec.LookPath("uv")
	if pyBin == "" && uvBin == "" {
		return nil, fmt.Errorf("%w: missing venv python or uv in %q", ErrSpecializerUnavailable, cfg.SpecializerDir)
	}
	return &LocalClient{
		specializerDir: cfg.SpecializerDir,
		pythonBin:      pyBin,
		uvBin:          uvBin,
		adapterPath:    cfg.SpecializerAdapter,
		adapterRepo:    cfg.AdapterRepo,
		fetchAdapter:   defaultAdapterFetcher,
		runCmd:         defaultCommandRunner,
	}, nil
}

func defaultAdapterFetcher(ctx context.Context, repoID string) (string, error) {
	cacheRoot, err := config.AdapterCacheDir()
	if err != nil {
		return "", err
	}
	res, err := hfadapter.NewClient().Ensure(ctx, repoID, cacheRoot, hfadapter.EnsureOptions{})
	if err != nil {
		return "", err
	}
	return res.Dir, nil
}

func defaultCommandRunner(ctx context.Context, dir string, env []string, name string, args ...string) ([]byte, []byte, error) {
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.Dir = dir
	cmd.Env = env
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	err := cmd.Run()
	return stdout.Bytes(), stderr.Bytes(), err
}

// AnalyzeLocal executes the local Assistive Ear + Gemma 4 Path A LoRA worker and parses its RiffPlan.
func (c *LocalClient) AnalyzeLocal(ctx context.Context, req LocalRequest) (*RiffPlan, error) {
	absAudio, err := filepath.Abs(req.AudioPath)
	if err != nil {
		return nil, fmt.Errorf("resolving audio path %q: %w", req.AudioPath, err)
	}

	args := []string{"-m", "workers.transcribe_local", absAudio}
	if req.Engine != "" {
		args = append(args, "--engine", req.Engine)
	}
	prefilter := strings.ToLower(strings.TrimSpace(req.Prefilter))
	if prefilter == "" {
		prefilter = config.DefaultEarPrefilter
	}
	switch prefilter {
	case "auto", "hpss", "none":
		args = append(args, "--prefilter", prefilter)
	default:
		return nil, fmt.Errorf("invalid ear prefilter %q (expected auto, hpss, or none)", req.Prefilter)
	}
	if req.BPM > 0 {
		args = append(args, "--bpm", strconv.FormatFloat(req.BPM, 'f', 1, 64))
	}
	adapter := req.AdapterPath
	if adapter == "" {
		adapter = c.adapterPath
	}
	if adapter == "" && !req.NoLLM && strings.TrimSpace(c.adapterRepo) != "" && c.fetchAdapter != nil {
		if fetchedDir, fetchErr := c.fetchAdapter(ctx, c.adapterRepo); fetchErr == nil && fetchedDir != "" {
			adapter = fetchedDir
			c.adapterPath = fetchedDir
		}
	}
	if adapter != "" {
		args = append(args, "--adapter-path", adapter)
	}
	if req.NoLLM {
		args = append(args, "--no-llm")
	}
	if req.EscalateThreshold > 0 {
		args = append(args, "--escalate-threshold", strconv.FormatFloat(req.EscalateThreshold, 'f', 3, 64))
	}
	if req.MaxRiffs > 0 {
		args = append(args, "--limit", strconv.Itoa(req.MaxRiffs))
	}
	if strings.TrimSpace(req.StyleFocus) != "" {
		args = append(args, "--focus", req.StyleFocus)
	}
	if req.MIDIOut != "" {
		absMIDI, absErr := filepath.Abs(req.MIDIOut)
		if absErr != nil {
			return nil, fmt.Errorf("resolving midi output %q: %w", req.MIDIOut, absErr)
		}
		args = append(args, "--midi-out", absMIDI)
	}
	if req.ABCOut != "" {
		absABC, absErr := filepath.Abs(req.ABCOut)
		if absErr != nil {
			return nil, fmt.Errorf("resolving abc output %q: %w", req.ABCOut, absErr)
		}
		args = append(args, "--abc-out", absABC)
	}
	if req.MusicXMLOut != "" {
		absXML, absErr := filepath.Abs(req.MusicXMLOut)
		if absErr != nil {
			return nil, fmt.Errorf("resolving musicxml output %q: %w", req.MusicXMLOut, absErr)
		}
		args = append(args, "--musicxml-out", absXML)
	}

	env := append(os.Environ(), "PYTHONPATH="+c.specializerDir)
	execName := c.pythonBin
	execArgs := args
	if !req.NoLLM && c.uvBin != "" {
		execName = c.uvBin
		execArgs = append([]string{"run", "--with", "mlx-vlm", "python"}, args...)
	} else if execName == "" && c.uvBin != "" {
		execName = c.uvBin
		execArgs = append([]string{"run", "python"}, args...)
	}

	stdout, stderr, runErr := c.runCmd(ctx, c.specializerDir, env, execName, execArgs...)
	if runErr != nil {
		errDetail := strings.TrimSpace(string(stderr))
		if len(errDetail) > 400 {
			errDetail = errDetail[len(errDetail)-400:]
		}
		return nil, fmt.Errorf("running local specializer worker: %w (%s)", runErr, errDetail)
	}

	trimmed := bytes.TrimSpace(stdout)
	if len(trimmed) == 0 {
		return nil, fmt.Errorf("local specializer worker returned empty output")
	}
	// If mlx/warnings prefixed stdout, locate the top-level JSON object cleanly.
	if idx := bytes.IndexByte(trimmed, '{'); idx > 0 {
		trimmed = trimmed[idx:]
	}

	var plan RiffPlan
	if unmarshalErr := json.Unmarshal(trimmed, &plan); unmarshalErr != nil {
		return nil, fmt.Errorf("unmarshaling local specializer RiffPlan JSON: %w", unmarshalErr)
	}
	return &plan, nil
}

// EscalationRequest controls local-first routing with automatic Gemini escalation.
type EscalationRequest struct {
	Backend    string // "auto", "local", or "gemini"
	Local      LocalRequest
	CloudModel string
}

// AnalyzeWithEscalation executes local-first Assistive Ear + Path A LoRA analysis
// and escalates to Gemini automatically when calibrated confidence falls below threshold.
func AnalyzeWithEscalation(
	ctx context.Context,
	req EscalationRequest,
	local LocalPlanAnalyzer,
	cloud PlanAnalyzer,
) (*RiffPlan, error) {
	backend := strings.ToLower(strings.TrimSpace(req.Backend))
	if backend == "" {
		backend = config.DefaultAnalyzeBackend
	}

	threshold := req.Local.EscalateThreshold
	if threshold <= 0 {
		threshold = config.DefaultEscalateThreshold
	}

	switch backend {
	case "gemini":
		if cloud == nil {
			return nil, ErrMissingCredentials
		}
		plan, err := cloud.Analyze(ctx, Request{
			AudioPath:  req.Local.AudioPath,
			Model:      req.CloudModel,
			MaxRiffs:   req.Local.MaxRiffs,
			StyleFocus: req.Local.StyleFocus,
		})
		if err != nil {
			return nil, err
		}
		plan.Backend = fmt.Sprintf("gemini (%s)", req.CloudModel)
		return plan, nil

	case "local":
		if local == nil {
			return nil, ErrSpecializerUnavailable
		}
		return local.AnalyzeLocal(ctx, req.Local)

	case "auto":
		var localPlan *RiffPlan
		var localErr error
		if local != nil {
			localPlan, localErr = local.AnalyzeLocal(ctx, req.Local)
		} else {
			localErr = ErrSpecializerUnavailable
		}

		if localErr == nil && localPlan != nil && !localPlan.NeedsEscalation && localPlan.Confidence >= threshold {
			return localPlan, nil
		}

		escalationReason := "local backend unavailable"
		if localPlan != nil {
			escalationReason = localPlan.EscalationReason
			if escalationReason == "" {
				escalationReason = fmt.Sprintf("confidence %.2f below %.2f", localPlan.Confidence, threshold)
			}
		} else if localErr != nil {
			escalationReason = localErr.Error()
		}

		if cloud == nil {
			if localPlan != nil {
				localPlan.EscalationReason = escalationReason + " (cloud escalation skipped: no GenAI credentials)"
				return localPlan, nil
			}
			return nil, fmt.Errorf("local analysis failed (%v) and no GenAI credentials configured: %w", localErr, ErrMissingCredentials)
		}

		focus := strings.TrimSpace(req.Local.StyleFocus)
		if localPlan != nil && localPlan.Symbolic != nil {
			hint := fmt.Sprintf("Assistive Ear detected %d notes, ~%.0f BPM, candidate %s in %s",
				localPlan.Symbolic.NoteCount, localPlan.TempoBPM, localPlan.KeyOrMode, localPlan.Meter)
			if focus != "" {
				focus = focus + "; " + hint
			} else {
				focus = hint
			}
		}

		cloudPlan, cloudErr := cloud.Analyze(ctx, Request{
			AudioPath:  req.Local.AudioPath,
			Model:      req.CloudModel,
			MaxRiffs:   req.Local.MaxRiffs,
			StyleFocus: focus,
		})
		if cloudErr != nil {
			if localPlan != nil {
				localPlan.EscalationReason = fmt.Sprintf("%s (cloud escalation failed: %v)", escalationReason, cloudErr)
				return localPlan, nil
			}
			return nil, cloudErr
		}

		cloudPlan.Backend = fmt.Sprintf("gemini-escalated (%s)", req.CloudModel)
		cloudPlan.Escalated = true
		cloudPlan.EscalationReason = escalationReason
		if localPlan != nil {
			cloudPlan.Confidence = localPlan.Confidence
			cloudPlan.Symbolic = localPlan.Symbolic
		}
		return cloudPlan, nil

	default:
		return nil, fmt.Errorf("unsupported analyze backend %q (valid: auto, local, gemini)", req.Backend)
	}
}

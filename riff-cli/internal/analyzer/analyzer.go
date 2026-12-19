package analyzer

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strings"

	"google.golang.org/genai"

	"github.com/ghchinoy/magenta-player/riff-cli/internal/config"
)

// ErrMissingCredentials indicates no headless Gemini API key or Vertex AI project was configured.
var ErrMissingCredentials = errors.New("no GenAI credentials configured")

// Request configures a multimodal Gemini musical analysis call.
type Request struct {
	AudioPath  string
	Model      string
	MaxRiffs   int
	StyleFocus string
}

// Client wraps the Google GenAI Go SDK for structured musical analysis.
type Client struct {
	genaiClient *genai.Client
	model       string
}

// NewClient initializes a headless-safe GenAI SDK client (Gemini API key or Vertex AI ADC).
func NewClient(ctx context.Context, cfg *config.Config) (*Client, error) {
	backend := cfg.ResolvedBackend()
	var clientCfg *genai.ClientConfig

	switch backend {
	case "gemini-api":
		apiKey := os.Getenv("GEMINI_API_KEY")
		if apiKey == "" {
			apiKey = os.Getenv("GOOGLE_API_KEY")
		}
		if apiKey == "" {
			return nil, fmt.Errorf("%w: GEMINI_API_KEY is empty", ErrMissingCredentials)
		}
		clientCfg = &genai.ClientConfig{
			APIKey:  apiKey,
			Backend: genai.BackendGeminiAPI,
		}
	case "vertex":
		if cfg.VertexProject == "" {
			return nil, fmt.Errorf("%w: GOOGLE_CLOUD_PROJECT is empty for vertex backend", ErrMissingCredentials)
		}
		clientCfg = &genai.ClientConfig{
			Project:  cfg.VertexProject,
			Location: cfg.VertexLocation,
			Backend:  genai.BackendVertexAI,
		}
	default:
		return nil, ErrMissingCredentials
	}

	sdkClient, err := genai.NewClient(ctx, clientCfg)
	if err != nil {
		return nil, fmt.Errorf("initializing google.golang.org/genai client (%s): %w", backend, err)
	}

	return &Client{
		genaiClient: sdkClient,
		model:       cfg.GenAIModel,
	}, nil
}

// Analyze uploads or attaches the input audio and requests a structured RiffPlan from Gemini.
func (c *Client) Analyze(ctx context.Context, req Request) (*RiffPlan, error) {
	modelName := req.Model
	if modelName == "" {
		modelName = c.model
	}
	maxRiffs := req.MaxRiffs
	if maxRiffs <= 0 {
		maxRiffs = 3
	}

	audioBytes, err := os.ReadFile(req.AudioPath)
	if err != nil {
		return nil, fmt.Errorf("reading audio %q: %w", req.AudioPath, err)
	}

	promptText := buildAnalysisPrompt(maxRiffs, req.StyleFocus)
	parts := []*genai.Part{
		genai.NewPartFromBytes(audioBytes, "audio/wav"),
		genai.NewPartFromText(promptText),
	}

	genCfg := &genai.GenerateContentConfig{
		ResponseMIMEType: "application/json",
		ResponseSchema:   RiffPlanSchema(),
	}

	resp, err := c.genaiClient.Models.GenerateContent(
		ctx,
		modelName,
		[]*genai.Content{genai.NewContentFromParts(parts, genai.RoleUser)},
		genCfg,
	)
	if err != nil {
		return nil, fmt.Errorf("calling Gemini model %q: %w", modelName, err)
	}

	rawJSON := strings.TrimSpace(resp.Text())
	if rawJSON == "" {
		return nil, fmt.Errorf("model %q returned an empty response", modelName)
	}

	var plan RiffPlan
	if err := json.Unmarshal([]byte(rawJSON), &plan); err != nil {
		return nil, fmt.Errorf("unmarshaling RiffPlan JSON: %w", err)
	}
	if len(plan.Proposals) > maxRiffs {
		plan.Proposals = plan.Proposals[:maxRiffs]
	}
	return &plan, nil
}

func buildAnalysisPrompt(maxRiffs int, styleFocus string) string {
	var focusClause string
	if strings.TrimSpace(styleFocus) != "" {
		focusClause = fmt.Sprintf(" Prioritize creative directions aligned with: %q.", styleFocus)
	}
	return fmt.Sprintf(
		"You are a senior music producer and Magenta RealTime 3 (MRT3) audio-to-audio arranger. "+
			"Listen carefully to this recording and return a JSON RiffPlan. "+
			"Accurately identify any recognizable melody or motif, tempo (BPM), meter (e.g. 6/8 vs 4/4), tonal center and scale/mode/maqam, exact instruments/patches, timestamped song sections down to the second, occupied frequency bands, and open mix space. "+
			"Propose exactly %d distinct, high-impact MRT3 accompaniment recipes targeting the open frequency space without fighting the existing lead. "+
			"Write each proposal 'prompt' as a concise, comma-separated MusicCoCa musical tag list (instruments, style, groove, mood — e.g. 'lush arabic string orchestra, soaring violins, deep cello harmonies, festive'), NOT a prose sentence. "+
			"For sustained 'other' or 'bass+other' roles, recommend lower stem_gain (0.38-0.46) and a midrange EQ pocket around 2400 Hz (-3.5 to -4.0 dB) so the original performance stays front-and-center. "+
			"Use MRT3 A2A defaults as a baseline (temperature ~1.0, top_k ~30, cfg_audio ~0.8, cfg_musiccoca ~1.5, cfg_role ~3.6).%s",
		maxRiffs,
		focusClause,
	)
}

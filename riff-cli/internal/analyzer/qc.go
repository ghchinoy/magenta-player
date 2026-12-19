package analyzer

import (
	"context"
	"encoding/json"
	"fmt"
	"math"
	"os"
	"strings"

	"google.golang.org/genai"

	"github.com/ghchinoy/magenta-player/riff-cli/internal/media"
)

// MixQCRequest configures a closed-loop Gemini mastering/mix critique call.
type MixQCRequest struct {
	MixedWAVPath string
	Model        string
	Role         string
	CurrentMix   media.MixOptions
}

// MixQCReport captures Gemini's structured listening audit and recommended mix deltas.
type MixQCReport struct {
	Verdict                    string  `json:"verdict"`
	LeadClarity                string  `json:"lead_clarity"`
	TimingSync                 string  `json:"timing_sync"`
	Critique                   string  `json:"critique"`
	RecommendedOrigGainDeltaDB float64 `json:"recommended_orig_gain_delta_db"`
	RecommendedStemGainDeltaDB float64 `json:"recommended_stem_gain_delta_db"`
	RecommendedEQPocketHz      float64 `json:"recommended_eq_pocket_hz"`
	RecommendedEQPocketDB      float64 `json:"recommended_eq_pocket_db"`
}

// MixQCSchema returns the strict GenAI JSON Schema for MixQCReport.
func MixQCSchema() *genai.Schema {
	return &genai.Schema{
		Type: genai.TypeObject,
		Properties: map[string]*genai.Schema{
			"verdict": {
				Type:        genai.TypeString,
				Enum:        []string{"pass", "adjust"},
				Description: "Set to 'pass' if the original performance leads clearly and timing is locked; 'adjust' if accompaniment overpowers or masks the lead.",
			},
			"lead_clarity": {
				Type: genai.TypeString,
				Enum: []string{"clear", "slightly_masked", "overpowered"},
			},
			"timing_sync": {
				Type: genai.TypeString,
				Enum: []string{"tight", "slightly_off", "drifting"},
			},
			"critique": {
				Type:        genai.TypeString,
				Description: "Concise 1-2 sentence mixing engineer note.",
			},
			"recommended_orig_gain_delta_db": {
				Type:        genai.TypeNumber,
				Description: "Suggested gain adjustment for original track in dB (-3.0 to +3.0; 0 if unchanged).",
			},
			"recommended_stem_gain_delta_db": {
				Type:        genai.TypeNumber,
				Description: "Suggested gain adjustment for accompaniment stem in dB (-9.0 to +6.0; negative lowers stem).",
			},
			"recommended_eq_pocket_hz": {
				Type:        genai.TypeNumber,
				Description: "Center frequency in Hz for midrange lead carve on the accompaniment stem (e.g. 2400, or 0 for none).",
			},
			"recommended_eq_pocket_db": {
				Type:        genai.TypeNumber,
				Description: "Negative dB cut at recommended_eq_pocket_hz (-6.0 to 0.0).",
			},
		},
		Required: []string{
			"verdict",
			"lead_clarity",
			"timing_sync",
			"critique",
			"recommended_orig_gain_delta_db",
			"recommended_stem_gain_delta_db",
			"recommended_eq_pocket_hz",
			"recommended_eq_pocket_db",
		},
	}
}

// CritiqueMix sends a candidate mixed WAV to Gemini for closed-loop balance and clarity QC.
func (c *Client) CritiqueMix(ctx context.Context, req MixQCRequest) (*MixQCReport, error) {
	modelName := req.Model
	if modelName == "" {
		modelName = c.model
	}

	wavBytes, err := os.ReadFile(req.MixedWAVPath)
	if err != nil {
		return nil, fmt.Errorf("reading mixed WAV %q: %w", req.MixedWAVPath, err)
	}

	promptText := fmt.Sprintf(
		"You are a mastering and mixing engineer auditing an AI-accompanied music mix (Magenta RT3 role=%q). "+
			"The current FFmpeg mix uses orig_gain=%.3f, stem_gain=%.3f, eq_pocket=%.0f Hz (%.1f dB). "+
			"Listen closely to the balance between the original live performance (melody + original percussion) and the added accompaniment stem. "+
			"Judge whether the accompaniment overpowers or masks the original lead, whether rhythmic alignment feels tight, and return a JSON MixQCReport. "+
			"Only return verdict='adjust' if a meaningful gain or midrange EQ change (>= 1.5 dB) is genuinely warranted; otherwise return verdict='pass' with 0 dB deltas.",
		req.Role,
		req.CurrentMix.OriginalGain,
		req.CurrentMix.StemGain,
		req.CurrentMix.EQPocketHz,
		req.CurrentMix.EQPocketDB,
	)

	parts := []*genai.Part{
		genai.NewPartFromBytes(wavBytes, "audio/wav"),
		genai.NewPartFromText(promptText),
	}

	resp, err := c.genaiClient.Models.GenerateContent(
		ctx,
		modelName,
		[]*genai.Content{genai.NewContentFromParts(parts, genai.RoleUser)},
		&genai.GenerateContentConfig{
			ResponseMIMEType: "application/json",
			ResponseSchema:   MixQCSchema(),
		},
	)
	if err != nil {
		return nil, fmt.Errorf("calling Gemini QC model %q: %w", modelName, err)
	}

	rawJSON := strings.TrimSpace(resp.Text())
	if rawJSON == "" {
		return nil, fmt.Errorf("QC model %q returned an empty response", modelName)
	}

	var report MixQCReport
	if err := json.Unmarshal([]byte(rawJSON), &report); err != nil {
		return nil, fmt.Errorf("unmarshaling MixQCReport JSON: %w", err)
	}
	return &report, nil
}

// ApplyQCAdjustments safely applies bounded dB gain and EQ deltas from a MixQCReport.
func ApplyQCAdjustments(current media.MixOptions, report *MixQCReport) media.MixOptions {
	if report == nil || report.Verdict != "adjust" {
		return current
	}
	updated := current

	origDelta := clampFloat(report.RecommendedOrigGainDeltaDB, -3.0, 3.0)
	stemDelta := clampFloat(report.RecommendedStemGainDeltaDB, -9.0, 6.0)

	origBase := updated.OriginalGain
	if origBase <= 0 {
		origBase = 1.0
	}
	stemBase := updated.StemGain
	if stemBase <= 0 {
		stemBase = 0.5
	}

	updated.OriginalGain = round3(clampFloat(origBase*math.Pow(10, origDelta/20.0), 0.70, 1.50))
	updated.StemGain = round3(clampFloat(stemBase*math.Pow(10, stemDelta/20.0), 0.18, 1.35))

	if report.RecommendedEQPocketHz >= 500 && report.RecommendedEQPocketHz <= 8000 && report.RecommendedEQPocketDB < 0 {
		updated.EQPocketHz = math.Round(report.RecommendedEQPocketHz)
		updated.EQPocketDB = math.Round(clampFloat(report.RecommendedEQPocketDB, -6.0, 0.0)*10) / 10
		if updated.EQPocketQ <= 0 {
			updated.EQPocketQ = 1.2
		}
	}
	return updated
}

func clampFloat(val, minVal, maxVal float64) float64 {
	if val < minVal {
		return minVal
	}
	if val > maxVal {
		return maxVal
	}
	return val
}

func round3(val float64) float64 {
	return math.Round(val*1000) / 1000
}

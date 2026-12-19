package analyzer

import (
	"testing"

	"github.com/ghchinoy/magenta-player/riff-cli/internal/media"
)

func TestApplyQCAdjustments_PassNoChange(t *testing.T) {
	base := media.DefaultMixOptions("bass+other")
	report := &MixQCReport{
		Verdict:                    "pass",
		LeadClarity:                "clear",
		TimingSync:                 "tight",
		RecommendedStemGainDeltaDB: -6.0,
	}
	got := ApplyQCAdjustments(base, report)
	if got != base {
		t.Errorf("ApplyQCAdjustments(pass) mutated options: got %+v, want %+v", got, base)
	}
}

func TestApplyQCAdjustments_AdjustBounded(t *testing.T) {
	base := media.MixOptions{
		OriginalGain: 1.0,
		StemGain:     0.80,
		TrimSeconds:  0.04,
		LimiterLimit: 0.95,
	}
	report := &MixQCReport{
		Verdict:                    "adjust",
		LeadClarity:                "overpowered",
		TimingSync:                 "tight",
		RecommendedOrigGainDeltaDB: 1.5,
		RecommendedStemGainDeltaDB: -6.0,
		RecommendedEQPocketHz:      2400,
		RecommendedEQPocketDB:      -4.0,
	}
	got := ApplyQCAdjustments(base, report)
	if got.OriginalGain <= 1.15 || got.OriginalGain >= 1.22 {
		t.Errorf("OriginalGain = %v, want ~1.189 (+1.5 dB)", got.OriginalGain)
	}
	if got.StemGain <= 0.38 || got.StemGain >= 0.43 {
		t.Errorf("StemGain = %v, want ~0.401 (-6.0 dB)", got.StemGain)
	}
	if got.EQPocketHz != 2400 || got.EQPocketDB != -4.0 || got.EQPocketQ != 1.2 {
		t.Errorf("EQ pocket = (%.0f Hz, %.1f dB, Q=%.1f), want (2400, -4.0, 1.2)", got.EQPocketHz, got.EQPocketDB, got.EQPocketQ)
	}
}

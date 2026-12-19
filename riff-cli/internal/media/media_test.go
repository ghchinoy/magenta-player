package media

import (
	"strings"
	"testing"
)

func TestDefaultMixOptions_Roles(t *testing.T) {
	otherOpts := DefaultMixOptions("bass+other")
	if otherOpts.EQPocketDB >= 0 {
		t.Errorf("DefaultMixOptions(%q).EQPocketDB = %v, want negative midrange cut", "bass+other", otherOpts.EQPocketDB)
	}
	if otherOpts.StemGain >= 0.6 {
		t.Errorf("DefaultMixOptions(%q).StemGain = %v, want <= 0.6 so pads do not overpower lead", "bass+other", otherOpts.StemGain)
	}

	drumsOpts := DefaultMixOptions("bass+drums")
	if drumsOpts.EQPocketDB != 0 {
		t.Errorf("DefaultMixOptions(%q).EQPocketDB = %v, want 0", "bass+drums", drumsOpts.EQPocketDB)
	}
	if drumsOpts.TrimSeconds != DefaultSpectroStreamTrimSeconds {
		t.Errorf("DefaultMixOptions(%q).TrimSeconds = %v, want %v", "bass+drums", drumsOpts.TrimSeconds, DefaultSpectroStreamTrimSeconds)
	}
}

func TestBuildMixFilter_WithPocketAndTrim(t *testing.T) {
	opts := DefaultMixOptions("bass+other")
	got := BuildMixFilter(opts)
	for _, wantSubstr := range []string{
		"[0:a]volume=1.180[orig]",
		"atrim=start=0.0400,asetpts=PTS-STARTPTS",
		"equalizer=f=2400:t=q:w=1.20:g=-3.50",
		"volume=0.420",
		"alimiter=limit=0.95",
	} {
		if !strings.Contains(got, wantSubstr) {
			t.Errorf("BuildMixFilter() = %q, missing substring %q", got, wantSubstr)
		}
	}
}

func TestParseVolumeDetect(t *testing.T) {
	sample := `
[Parsed_volumedetect_0 @ 0x1] n_samples: 4999999
[Parsed_volumedetect_0 @ 0x1] mean_volume: -18.5 dB
[Parsed_volumedetect_0 @ 0x1] max_volume: -1.9 dB
`
	levels, err := ParseVolumeDetect(sample)
	if err != nil {
		t.Fatalf("ParseVolumeDetect() unexpected error: %v", err)
	}
	if levels.MeanDB != -18.5 || levels.MaxDB != -1.9 {
		t.Errorf("ParseVolumeDetect() = %+v, want MeanDB=-18.5 MaxDB=-1.9", levels)
	}
}

func TestParseEBU128(t *testing.T) {
	sample := `
  Integrated loudness:
    I:         -16.4 LUFS
    Threshold: -26.8 LUFS

  Loudness range:
    LRA:         4.2 LU

  True peak:
    Peak:       -1.3 dBFS
`
	metrics, err := ParseEBU128(sample)
	if err != nil {
		t.Fatalf("ParseEBU128() unexpected error: %v", err)
	}
	if metrics.IntegratedLUFS != -16.4 || metrics.LoudnessRange != 4.2 || metrics.TruePeakDB != -1.3 {
		t.Errorf("ParseEBU128() = %+v, want I=-16.4 LRA=4.2 Peak=-1.3", metrics)
	}
}

func TestComputeAutoStemGain(t *testing.T) {
	// Equal LUFS (-18 vs -18) for bass+other targets -6.5 LU (~0.473 linear).
	otherGain := ComputeAutoStemGain("bass+other", -18.0, -18.0)
	if otherGain < 0.45 || otherGain > 0.50 {
		t.Errorf("ComputeAutoStemGain(bass+other, -18, -18) = %v, want ~0.473", otherGain)
	}

	// Equal LUFS (-18 vs -18) for bass+drums targets -3.0 LU (~0.708 linear).
	drumsGain := ComputeAutoStemGain("bass+drums", -18.0, -18.0)
	if drumsGain < 0.68 || drumsGain > 0.73 {
		t.Errorf("ComputeAutoStemGain(bass+drums, -18, -18) = %v, want ~0.708", drumsGain)
	}

	// Clamping safety on extreme outliers.
	if got := ComputeAutoStemGain("other", -28.0, -6.0); got != 0.20 {
		t.Errorf("ComputeAutoStemGain lower clamp = %v, want 0.20", got)
	}
	if got := ComputeAutoStemGain("bass", -10.0, -35.0); got != 1.35 {
		t.Errorf("ComputeAutoStemGain upper clamp = %v, want 1.35", got)
	}
}

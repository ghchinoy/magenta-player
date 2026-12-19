package media

import (
	"strings"
	"testing"
)

func TestBuildMultiStemFilter_StackedWithPass2Swell(t *testing.T) {
	layers := []StemLayer{
		{
			Path:        "bass.wav",
			Role:        "bass",
			Gain:        0.75,
			TrimSeconds: 0.04,
		},
		{
			Path:           "other.wav",
			Role:           "other",
			Gain:           0.40,
			TrimSeconds:    0.04,
			EQPocketHz:     2400,
			EQPocketQ:      1.2,
			EQPocketDB:     -3.8,
			FadeInStart:    26.0,
			FadeInDuration: 1.5,
		},
	}

	got, err := BuildMultiStemFilter(1.18, layers, 0.95)
	if err != nil {
		t.Fatalf("BuildMultiStemFilter() unexpected error: %v", err)
	}
	for _, want := range []string{
		"[0:a]volume=1.180[orig]",
		"[1:a]atrim=start=0.0400,asetpts=PTS-STARTPTS,volume=0.750[stem1]",
		"equalizer=f=2400:t=q:w=1.20:g=-3.80",
		"if(lt(t,26.000),0,if(lt(t,27.500),(t-26.000)/1.500,1))",
		"[orig][stem1][stem2]amix=inputs=3:duration=first:normalize=0,alimiter=limit=0.95[aout]",
	} {
		if !strings.Contains(got, want) {
			t.Errorf("BuildMultiStemFilter() = %q, missing substring %q", got, want)
		}
	}
}

func TestBuildMultiStemFilter_EmptyLayers(t *testing.T) {
	if _, err := BuildMultiStemFilter(1.0, nil, 0.95); err == nil {
		t.Fatal("BuildMultiStemFilter(nil) expected error, got nil")
	}
}

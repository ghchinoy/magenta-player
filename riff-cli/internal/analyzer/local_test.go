package analyzer

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"testing"

	"github.com/google/go-cmp/cmp"
)

type stubLocalAnalyzer struct {
	plan *RiffPlan
	err  error
	seen LocalRequest
}

func (s *stubLocalAnalyzer) AnalyzeLocal(_ context.Context, req LocalRequest) (*RiffPlan, error) {
	s.seen = req
	return s.plan, s.err
}

type stubCloudAnalyzer struct {
	plan   *RiffPlan
	err    error
	called bool
	seen   Request
}

func (s *stubCloudAnalyzer) Analyze(_ context.Context, req Request) (*RiffPlan, error) {
	s.called = true
	s.seen = req
	return s.plan, s.err
}

func TestLocalClient_AnalyzeLocal(t *testing.T) {
	percRatio := 0.34
	wantPlan := &RiffPlan{
		Summary:    "Local Path A analysis",
		TempoBPM:   120,
		Meter:      "6/8",
		KeyOrMode:  "C Nahawand",
		Backend:    "local-gemma4-lora-path-a",
		Confidence: 0.96,
		Symbolic: &SymbolicOutput{
			Tonic:               "C",
			Mode:                "nahawand",
			EarPrefilter:        "auto",
			EarAppliedPrefilter: "hpss",
			EarPercussiveRatio:  &percRatio,
			MIDIPath:            "/tmp/out.mid",
		},
	}
	encoded, err := json.Marshal(wantPlan)
	if err != nil {
		t.Fatalf("json.Marshal(%+v) failed: %v", wantPlan, err)
	}

	var gotArgs []string
	client := &LocalClient{
		specializerDir: "/opt/music-specializer",
		pythonBin:      "/opt/music-specializer/.venv/bin/python",
		adapterPath:    "/opt/music-specializer/.run/rung4_lora/path_a_symbolic_v4",
		runCmd: func(_ context.Context, _ string, _ []string, _ string, args ...string) ([]byte, []byte, error) {
			gotArgs = append([]string(nil), args...)
			// Simulate prefix log noise before JSON object.
			return append([]byte("Fetching weights...\n"), encoded...), nil, nil
		},
	}

	got, err := client.AnalyzeLocal(t.Context(), LocalRequest{
		AudioPath:         "phrase.wav",
		Engine:            "fast_yin_40ms",
		Prefilter:         "auto",
		BPM:               120,
		EscalateThreshold: 0.78,
		MaxRiffs:          3,
		MIDIOut:           "out.mid",
	})
	if err != nil {
		t.Fatalf("AnalyzeLocal(phrase.wav) unexpected error: %v", err)
	}
	if diff := cmp.Diff(wantPlan, got); diff != "" {
		t.Errorf("AnalyzeLocal(phrase.wav) mismatch (-want +got):\n%s", diff)
	}
	joined := strings.Join(gotArgs, " ")
	for _, wantFlag := range []string{"-m workers.transcribe_local", "--engine fast_yin_40ms", "--prefilter auto", "--adapter-path", "--midi-out"} {
		if !strings.Contains(joined, wantFlag) {
			t.Errorf("AnalyzeLocal args %q missing expected flag %q", joined, wantFlag)
		}
	}

	if _, err := client.AnalyzeLocal(t.Context(), LocalRequest{
		AudioPath: "phrase.wav",
		Prefilter: "invalid-mode",
	}); err == nil {
		t.Errorf("AnalyzeLocal(invalid-mode) expected error, got nil")
	}
}

func TestLocalClient_AutoFetchesAdapterWhenMissing(t *testing.T) {
	encoded, err := json.Marshal(&RiffPlan{
		KeyOrMode:  "D Hijaz",
		Meter:      "4/4",
		TempoBPM:   120,
		Confidence: 0.92,
	})
	if err != nil {
		t.Fatalf("json.Marshal failed: %v", err)
	}

	var fetchedRepo string
	var gotArgs []string
	client := &LocalClient{
		specializerDir: "/opt/music-specializer",
		pythonBin:      "/opt/music-specializer/.venv/bin/python",
		adapterRepo:    "GH/gemma-4-e4b-music-theory-mlx",
		fetchAdapter: func(_ context.Context, repoID string) (string, error) {
			fetchedRepo = repoID
			return "/tmp/cache/GH--gemma-4-e4b-music-theory-mlx", nil
		},
		runCmd: func(_ context.Context, _ string, _ []string, _ string, args ...string) ([]byte, []byte, error) {
			gotArgs = append([]string(nil), args...)
			return encoded, nil, nil
		},
	}

	if _, err := client.AnalyzeLocal(t.Context(), LocalRequest{AudioPath: "phrase.wav"}); err != nil {
		t.Fatalf("AnalyzeLocal(auto-fetch) unexpected error: %v", err)
	}
	if fetchedRepo != "GH/gemma-4-e4b-music-theory-mlx" {
		t.Errorf("fetchAdapter repo = %q, want %q", fetchedRepo, "GH/gemma-4-e4b-music-theory-mlx")
	}
	joined := strings.Join(gotArgs, " ")
	if !strings.Contains(joined, "--adapter-path /tmp/cache/GH--gemma-4-e4b-music-theory-mlx") {
		t.Errorf("AnalyzeLocal args %q missing auto-fetched adapter path", joined)
	}
}

func TestAnalyzeWithEscalation(t *testing.T) {
	highConfLocal := &RiffPlan{
		KeyOrMode:  "D Hijaz",
		Meter:      "4/4",
		TempoBPM:   120,
		Backend:    "local-gemma4-lora-path-a",
		Confidence: 0.94,
		Symbolic: &SymbolicOutput{
			Tonic:     "D",
			Mode:      "hijaz",
			NoteCount: 9,
			MIDIPath:  "/tmp/d_hijaz.mid",
		},
	}
	lowConfLocal := &RiffPlan{
		KeyOrMode:        "C Major",
		Meter:            "4/4",
		TempoBPM:         118,
		Backend:          "local-gemma4-lora-path-a",
		Confidence:       0.58,
		NeedsEscalation:  true,
		EscalationReason: "low_scale_adherence (0.52)",
		Symbolic: &SymbolicOutput{
			Tonic:     "C",
			Mode:      "major",
			NoteCount: 7,
			MIDIPath:  "/tmp/poly.mid",
		},
	}
	cloudResp := &RiffPlan{
		KeyOrMode: "A Minor",
		Meter:     "6/8",
		TempoBPM:  118,
	}

	tests := []struct {
		name            string
		backend         string
		local           *stubLocalAnalyzer
		cloud           *stubCloudAnalyzer
		wantKey         string
		wantEscalated   bool
		wantCloudCalled bool
		wantMIDIPath    string
		wantErr         bool
	}{
		{
			name:            "auto_accepts_high_confidence_local",
			backend:         "auto",
			local:           &stubLocalAnalyzer{plan: highConfLocal},
			cloud:           &stubCloudAnalyzer{plan: cloudResp},
			wantKey:         "D Hijaz",
			wantEscalated:   false,
			wantCloudCalled: false,
			wantMIDIPath:    "/tmp/d_hijaz.mid",
		},
		{
			name:            "auto_escalates_low_confidence_to_gemini_and_preserves_midi",
			backend:         "auto",
			local:           &stubLocalAnalyzer{plan: lowConfLocal},
			cloud:           &stubCloudAnalyzer{plan: &RiffPlan{KeyOrMode: "A Minor", Meter: "6/8", TempoBPM: 118}},
			wantKey:         "A Minor",
			wantEscalated:   true,
			wantCloudCalled: true,
			wantMIDIPath:    "/tmp/poly.mid",
		},
		{
			name:            "auto_offline_returns_local_without_cloud",
			backend:         "auto",
			local:           &stubLocalAnalyzer{plan: &RiffPlan{KeyOrMode: "C Major", Confidence: 0.60, NeedsEscalation: true}},
			cloud:           nil,
			wantKey:         "C Major",
			wantEscalated:   false,
			wantCloudCalled: false,
		},
		{
			name:            "local_never_calls_cloud",
			backend:         "local",
			local:           &stubLocalAnalyzer{plan: lowConfLocal},
			cloud:           &stubCloudAnalyzer{plan: cloudResp},
			wantKey:         "C Major",
			wantEscalated:   false,
			wantCloudCalled: false,
			wantMIDIPath:    "/tmp/poly.mid",
		},
		{
			name:            "gemini_skips_local",
			backend:         "gemini",
			local:           &stubLocalAnalyzer{err: errors.New("should not run")},
			cloud:           &stubCloudAnalyzer{plan: &RiffPlan{KeyOrMode: "E Dorian"}},
			wantKey:         "E Dorian",
			wantEscalated:   false,
			wantCloudCalled: true,
		},
		{
			name:    "invalid_backend_errors",
			backend: "bogus",
			local:   &stubLocalAnalyzer{plan: highConfLocal},
			wantErr: true,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			var localArg LocalPlanAnalyzer
			if tc.local != nil {
				localArg = tc.local
			}
			var cloudArg PlanAnalyzer
			if tc.cloud != nil {
				cloudArg = tc.cloud
			}

			got, err := AnalyzeWithEscalation(t.Context(), EscalationRequest{
				Backend:    tc.backend,
				CloudModel: "gemini-helium",
				Local: LocalRequest{
					AudioPath:         "clip.wav",
					EscalateThreshold: 0.78,
				},
			}, localArg, cloudArg)
			if tc.wantErr {
				if err == nil {
					t.Errorf("AnalyzeWithEscalation(%q) succeeded, want error", tc.backend)
				}
				return
			}
			if err != nil {
				t.Fatalf("AnalyzeWithEscalation(%q) unexpected error: %v", tc.backend, err)
			}
			if got.KeyOrMode != tc.wantKey {
				t.Errorf("AnalyzeWithEscalation(%q).KeyOrMode = %q, want %q", tc.backend, got.KeyOrMode, tc.wantKey)
			}
			if got.Escalated != tc.wantEscalated {
				t.Errorf("AnalyzeWithEscalation(%q).Escalated = %v, want %v", tc.backend, got.Escalated, tc.wantEscalated)
			}
			if tc.cloud != nil && tc.cloud.called != tc.wantCloudCalled {
				t.Errorf("AnalyzeWithEscalation(%q) cloud.called = %v, want %v", tc.backend, tc.cloud.called, tc.wantCloudCalled)
			}
			gotMIDI := ""
			if got.Symbolic != nil {
				gotMIDI = got.Symbolic.MIDIPath
			}
			if gotMIDI != tc.wantMIDIPath {
				t.Errorf("AnalyzeWithEscalation(%q).Symbolic.MIDIPath = %q, want %q", tc.backend, gotMIDI, tc.wantMIDIPath)
			}
		})
	}
}

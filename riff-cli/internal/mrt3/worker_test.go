package mrt3

import (
	"os"
	"path/filepath"
	"testing"
)

func TestValidateSchedule_Valid(t *testing.T) {
	sched := []SectionDirective{
		{StartSeconds: 0, EndSeconds: 26, Role: "bass", Prompt: "deep upright bass, 6/8 groove"},
		{StartSeconds: 26, EndSeconds: 52, Role: "bass+other", Prompt: "lush arabic strings, warm cello"},
	}
	if err := ValidateSchedule(sched); err != nil {
		t.Fatalf("ValidateSchedule() unexpected error: %v", err)
	}
}

func TestValidateSchedule_InvalidRangeAndRole(t *testing.T) {
	badRange := []SectionDirective{
		{StartSeconds: 30, EndSeconds: 20, Role: "bass", Prompt: "sub bass"},
	}
	if err := ValidateSchedule(badRange); err == nil {
		t.Errorf("ValidateSchedule() expected error for end <= start, got nil")
	}

	badRole := []SectionDirective{
		{StartSeconds: 0, EndSeconds: 10, Role: "choir", Prompt: "vocal choir"},
	}
	if err := ValidateSchedule(badRole); err == nil {
		t.Errorf("ValidateSchedule() expected error for invalid role, got nil")
	}
}

func TestResolvePythonBinary_ColocatedVenv(t *testing.T) {
	tmpDir := t.TempDir()
	fakeMRT := filepath.Join(tmpDir, "mrt")
	fakePy := filepath.Join(tmpDir, "python3")
	if err := os.WriteFile(fakeMRT, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(fakePy, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}

	got, err := ResolvePythonBinary(fakeMRT)
	if err != nil {
		t.Fatalf("ResolvePythonBinary() unexpected error: %v", err)
	}
	if got != fakePy {
		t.Errorf("ResolvePythonBinary(%q) = %q, want %q", fakeMRT, got, fakePy)
	}
}

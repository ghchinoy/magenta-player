package media

import (
	"context"
	"fmt"
	"path/filepath"
	"strconv"
	"strings"
)

// StemLayer describes one isolated MRT3 stem participating in a multi-stem stack mix.
type StemLayer struct {
	Path            string  `json:"path"`
	Role            string  `json:"role"`
	Gain            float64 `json:"gain"`
	TrimSeconds     float64 `json:"trim_seconds"`
	EQPocketHz      float64 `json:"eq_pocket_hz,omitempty"`
	EQPocketQ       float64 `json:"eq_pocket_q,omitempty"`
	EQPocketDB      float64 `json:"eq_pocket_db,omitempty"`
	FadeInStart     float64 `json:"fade_in_start,omitempty"`
	FadeInDuration  float64 `json:"fade_in_duration,omitempty"`
	FadeOutStart    float64 `json:"fade_out_start,omitempty"`
	FadeOutDuration float64 `json:"fade_out_duration,omitempty"`
}

// BuildMultiStemFilter constructs a deterministic FFmpeg filter_complex blending the
// original recording ([0:a]) with N isolated accompaniment stems ([1:a]..[N:a]),
// supporting per-stem 40 ms trims, midrange EQ pockets, and section fade-in/out envelopes.
func BuildMultiStemFilter(origGain float64, layers []StemLayer, limiter float64) (string, error) {
	if len(layers) == 0 {
		return "", fmt.Errorf("at least one stem layer is required")
	}
	if origGain <= 0 {
		origGain = 1.15
	}
	if limiter <= 0 || limiter > 1.0 {
		limiter = 0.95
	}

	var chains []string
	var mixInputs []string

	chains = append(chains, fmt.Sprintf("[0:a]volume=%.3f[orig]", origGain))
	mixInputs = append(mixInputs, "[orig]")

	for i, layer := range layers {
		var filters []string
		if layer.TrimSeconds > 0 {
			filters = append(filters, fmt.Sprintf("atrim=start=%.4f,asetpts=PTS-STARTPTS", layer.TrimSeconds))
		}
		if layer.EQPocketHz > 0 && layer.EQPocketDB != 0 {
			qFactor := layer.EQPocketQ
			if qFactor <= 0 {
				qFactor = 1.2
			}
			filters = append(filters, fmt.Sprintf("equalizer=f=%.0f:t=q:w=%.2f:g=%.2f", layer.EQPocketHz, qFactor, layer.EQPocketDB))
		}

		gain := layer.Gain
		if gain <= 0 {
			gain = DefaultMixOptions(layer.Role).StemGain
		}
		filters = append(filters, fmt.Sprintf("volume=%.3f", gain))

		if layer.FadeInStart > 0 {
			fadeDur := layer.FadeInDuration
			if fadeDur <= 0 {
				fadeDur = 1.5
			}
			// Mute strictly before FadeInStart, then ramp linearly to 1.0 over fadeDur seconds.
			filters = append(filters, fmt.Sprintf(
				"volume='if(lt(t,%.3f),0,if(lt(t,%.3f),(t-%.3f)/%.3f,1))':eval=frame",
				layer.FadeInStart,
				layer.FadeInStart+fadeDur,
				layer.FadeInStart,
				fadeDur,
			))
		}
		if layer.FadeOutStart > 0 && layer.FadeOutDuration > 0 {
			filters = append(filters, fmt.Sprintf(
				"afade=t=out:st=%.3f:d=%.3f",
				layer.FadeOutStart,
				layer.FadeOutDuration,
			))
		}

		label := fmt.Sprintf("stem%d", i+1)
		chains = append(chains, fmt.Sprintf("[%d:a]%s[%s]", i+1, strings.Join(filters, ","), label))
		mixInputs = append(mixInputs, fmt.Sprintf("[%s]", label))
	}

	chains = append(chains, fmt.Sprintf(
		"%samix=inputs=%d:duration=first:normalize=0,alimiter=limit=%.2f[aout]",
		strings.Join(mixInputs, ""),
		len(mixInputs),
		limiter,
	))
	return strings.Join(chains, ";"), nil
}

// MixMultiStem executes a single-pass FFmpeg mix of the original WAV and multiple StemLayers.
func MixMultiStem(ctx context.Context, origWAV string, layers []StemLayer, outputWAV string, origGain, limiter float64) error {
	filterGraph, err := BuildMultiStemFilter(origGain, layers, limiter)
	if err != nil {
		return err
	}

	args := []string{"-y", "-i", origWAV}
	for _, layer := range layers {
		args = append(args, "-i", layer.Path)
	}
	args = append(args,
		"-filter_complex", filterGraph,
		"-map", "[aout]",
		"-c:a", "pcm_s16le",
		"-ar", strconv.Itoa(DefaultSampleRate),
		outputWAV,
	)
	return runFFmpeg(ctx, args)
}

// VideoSegment describes one upright chunk prepared for <=15s Gemini Omni video editing.
type VideoSegment struct {
	Index        int     `json:"index"`
	Path         string  `json:"path"`
	StartSeconds float64 `json:"start_seconds"`
	Duration     float64 `json:"duration_seconds"`
}

// SliceUprightSegments normalizes rotation metadata and slices a video into <=maxSegSeconds chunks
// suitable for Gemini Omni video-to-video editing (which caps individual passes at 15s).
func SliceUprightSegments(ctx context.Context, inputMP4, outDir string, segmentSeconds float64, fps int) ([]VideoSegment, error) {
	if segmentSeconds <= 0 || segmentSeconds > 15 {
		segmentSeconds = 13.0
	}
	if fps <= 0 {
		fps = 30
	}

	probe, err := Probe(ctx, inputMP4)
	if err != nil {
		return nil, err
	}
	if !probe.HasVideo {
		return nil, fmt.Errorf("input %q contains no video stream", inputMP4)
	}

	var segments []VideoSegment
	idx := 1
	for start := 0.0; start < probe.DurationSeconds-0.05; start += segmentSeconds {
		remaining := probe.DurationSeconds - start
		dur := segmentSeconds
		if remaining < segmentSeconds {
			dur = remaining
		}
		// Avoid creating a tiny trailing <3s sliver (Omni requires >=3s) by folding it into the previous slice when <=15s.
		if remaining < 3.0 && len(segments) > 0 && segments[len(segments)-1].Duration+remaining <= 15.0 {
			prev := &segments[len(segments)-1]
			prev.Duration += remaining
			args := []string{
				"-y",
				"-i", inputMP4,
				"-ss", strconv.FormatFloat(prev.StartSeconds, 'f', 3, 64),
				"-c:v", "libx264", "-preset", "fast", "-crf", "18",
				"-pix_fmt", "yuv420p", "-r", strconv.Itoa(fps),
				"-c:a", "aac", "-b:a", "192k",
				prev.Path,
			}
			if err := runFFmpeg(ctx, args); err != nil {
				return nil, err
			}
			break
		}

		segPath := filepath.Join(outDir, fmt.Sprintf("seg_%02d.mp4", idx))
		args := []string{
			"-y",
			"-i", inputMP4,
			"-ss", strconv.FormatFloat(start, 'f', 3, 64),
			"-t", strconv.FormatFloat(dur, 'f', 3, 64),
			"-c:v", "libx264", "-preset", "fast", "-crf", "18",
			"-pix_fmt", "yuv420p", "-r", strconv.Itoa(fps),
			"-c:a", "aac", "-b:a", "192k",
			segPath,
		}
		if err := runFFmpeg(ctx, args); err != nil {
			return nil, err
		}
		segments = append(segments, VideoSegment{
			Index:        idx,
			Path:         segPath,
			StartSeconds: start,
			Duration:     dur,
		})
		idx++
	}
	return segments, nil
}

// StitchAndMux concatenates edited video segments and remuxes a pristine 48 kHz WAV audio track.
func StitchAndMux(ctx context.Context, segmentPaths []string, audioWAV, outputMP4 string) error {
	if len(segmentPaths) == 0 {
		return fmt.Errorf("at least one video segment path is required")
	}

	args := []string{"-y"}
	var concatInputs strings.Builder
	for i, seg := range segmentPaths {
		args = append(args, "-i", seg)
		fmt.Fprintf(&concatInputs, "[%d:v]", i)
	}
	audioIdx := len(segmentPaths)
	args = append(args, "-i", audioWAV)

	filterComplex := fmt.Sprintf("%sconcat=n=%d:v=1:a=0[v]", concatInputs.String(), len(segmentPaths))
	args = append(args,
		"-filter_complex", filterComplex,
		"-map", "[v]",
		"-map", fmt.Sprintf("%d:a:0", audioIdx),
		"-c:v", "libx264", "-preset", "medium", "-crf", "18", "-pix_fmt", "yuv420p",
		"-c:a", "aac", "-b:a", "192k",
		"-movflags", "+faststart",
		"-shortest",
		outputMP4,
	)
	return runFFmpeg(ctx, args)
}

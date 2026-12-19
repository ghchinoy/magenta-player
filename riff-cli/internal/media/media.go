package media

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"math"
	"os/exec"
	"regexp"
	"strconv"
	"strings"
)

const (
	// DefaultSpectroStreamTrimSeconds compensates for MRT3's 1-frame (40 ms) encoder delay.
	DefaultSpectroStreamTrimSeconds = 0.04

	// DefaultSampleRate is the native 48 kHz sample rate required by Magenta RT3.
	DefaultSampleRate = 48000
)

// ProbeInfo summarizes audio/video metadata returned by ffprobe.
type ProbeInfo struct {
	Path            string  `json:"path"`
	DurationSeconds float64 `json:"duration_seconds"`
	HasVideo        bool    `json:"has_video"`
	HasAudio        bool    `json:"has_audio"`
	VideoCodec      string  `json:"video_codec,omitempty"`
	AudioCodec      string  `json:"audio_codec,omitempty"`
	Width           int     `json:"width,omitempty"`
	Height          int     `json:"height,omitempty"`
	Rotation        int     `json:"rotation,omitempty"`
	EffectiveWidth  int     `json:"effective_width,omitempty"`
	EffectiveHeight int     `json:"effective_height,omitempty"`
	SampleRate      int     `json:"sample_rate,omitempty"`
	Channels        int     `json:"channels,omitempty"`
}

// AudioLevels holds volumedetect loudness readings in dBFS.
type AudioLevels struct {
	MeanDB float64 `json:"mean_db"`
	MaxDB  float64 `json:"max_db"`
}

// LoudnessMetrics holds EBU R128 loudness measurements returned by FFmpeg ebur128.
type LoudnessMetrics struct {
	IntegratedLUFS float64 `json:"integrated_lufs"`
	LoudnessRange  float64 `json:"loudness_range_lu"`
	TruePeakDB     float64 `json:"true_peak_db,omitempty"`
}

// MixOptions controls 40 ms-aligned spectral-pocket mixing between original and MRT3 stem audio.
type MixOptions struct {
	OriginalGain float64 `json:"original_gain"`
	StemGain     float64 `json:"stem_gain"`
	TrimSeconds  float64 `json:"trim_seconds"`
	EQPocketHz   float64 `json:"eq_pocket_hz"`
	EQPocketQ    float64 `json:"eq_pocket_q"`
	EQPocketDB   float64 `json:"eq_pocket_db"`
	LimiterLimit float64 `json:"limiter_limit"`
}

// DefaultMixOptions returns role-aware mixing defaults tuned so sustained pads/strings
// support rather than overpower the original recording.
func DefaultMixOptions(role string) MixOptions {
	normalized := strings.ToLower(strings.TrimSpace(role))
	if strings.Contains(normalized, "other") {
		return MixOptions{
			OriginalGain: 1.18,
			StemGain:     0.42,
			TrimSeconds:  DefaultSpectroStreamTrimSeconds,
			EQPocketHz:   2400,
			EQPocketQ:    1.2,
			EQPocketDB:   -3.5,
			LimiterLimit: 0.95,
		}
	}
	return MixOptions{
		OriginalGain: 1.0,
		StemGain:     0.85,
		TrimSeconds:  DefaultSpectroStreamTrimSeconds,
		EQPocketHz:   0,
		EQPocketQ:    0,
		EQPocketDB:   0,
		LimiterLimit: 0.95,
	}
}

// BuildMixFilter renders the deterministic FFmpeg filter_complex string for MixAudio.
func BuildMixFilter(opts MixOptions) string {
	origGain := opts.OriginalGain
	if origGain <= 0 {
		origGain = 1.0
	}
	stemGain := opts.StemGain
	if stemGain <= 0 {
		stemGain = 0.5
	}
	limiter := opts.LimiterLimit
	if limiter <= 0 || limiter > 1.0 {
		limiter = 0.95
	}

	var stemFilters []string
	if opts.TrimSeconds > 0 {
		stemFilters = append(stemFilters, fmt.Sprintf("atrim=start=%.4f,asetpts=PTS-STARTPTS", opts.TrimSeconds))
	}
	if opts.EQPocketHz > 0 && opts.EQPocketDB != 0 {
		qFactor := opts.EQPocketQ
		if qFactor <= 0 {
			qFactor = 1.2
		}
		stemFilters = append(stemFilters, fmt.Sprintf("equalizer=f=%.0f:t=q:w=%.2f:g=%.2f", opts.EQPocketHz, qFactor, opts.EQPocketDB))
	}
	stemFilters = append(stemFilters, fmt.Sprintf("volume=%.3f", stemGain))

	return fmt.Sprintf(
		"[0:a]volume=%.3f[orig];[1:a]%s[acc];[orig][acc]amix=inputs=2:duration=first:normalize=0,alimiter=limit=%.2f[aout]",
		origGain,
		strings.Join(stemFilters, ","),
		limiter,
	)
}

type ffprobeJSON struct {
	Format struct {
		Duration string `json:"duration"`
	} `json:"format"`
	Streams []struct {
		CodecType    string `json:"codec_type"`
		CodecName    string `json:"codec_name"`
		Width        int    `json:"width"`
		Height       int    `json:"height"`
		SampleRate   string `json:"sample_rate"`
		Channels     int    `json:"channels"`
		SideDataList []struct {
			Rotation int `json:"rotation"`
		} `json:"side_data_list"`
	} `json:"streams"`
}

// Probe inspects an audio or video file with ffprobe.
func Probe(ctx context.Context, inputPath string) (*ProbeInfo, error) {
	cmd := exec.CommandContext(
		ctx,
		"ffprobe",
		"-v", "error",
		"-print_format", "json",
		"-show_format",
		"-show_streams",
		inputPath,
	)
	output, err := cmd.Output()
	if err != nil {
		return nil, fmt.Errorf("probing %q with ffprobe: %w", inputPath, err)
	}

	var parsed ffprobeJSON
	if err := json.Unmarshal(output, &parsed); err != nil {
		return nil, fmt.Errorf("parsing ffprobe output for %q: %w", inputPath, err)
	}

	info := &ProbeInfo{Path: inputPath}
	if parsed.Format.Duration != "" {
		if dur, parseErr := strconv.ParseFloat(parsed.Format.Duration, 64); parseErr == nil {
			info.DurationSeconds = dur
		}
	}

	for _, stream := range parsed.Streams {
		switch stream.CodecType {
		case "video":
			info.HasVideo = true
			info.VideoCodec = stream.CodecName
			info.Width = stream.Width
			info.Height = stream.Height
			for _, sideData := range stream.SideDataList {
				if sideData.Rotation != 0 {
					info.Rotation = sideData.Rotation
				}
			}
			rotAbs := int(math.Abs(float64(info.Rotation))) % 360
			if rotAbs == 90 || rotAbs == 270 {
				info.EffectiveWidth = stream.Height
				info.EffectiveHeight = stream.Width
			} else {
				info.EffectiveWidth = stream.Width
				info.EffectiveHeight = stream.Height
			}
		case "audio":
			info.HasAudio = true
			info.AudioCodec = stream.CodecName
			info.Channels = stream.Channels
			if sr, parseErr := strconv.Atoi(stream.SampleRate); parseErr == nil {
				info.SampleRate = sr
			}
		}
	}

	return info, nil
}

// ExtractWAV extracts a 48 kHz 16-bit stereo PCM WAV suitable for MRT3 SpectroStream encoding.
func ExtractWAV(ctx context.Context, inputPath, outputWAV string) error {
	args := []string{
		"-y",
		"-i", inputPath,
		"-vn",
		"-ar", strconv.Itoa(DefaultSampleRate),
		"-ac", "2",
		"-c:a", "pcm_s16le",
		outputWAV,
	}
	return runFFmpeg(ctx, args)
}

var (
	meanVolRe  = regexp.MustCompile(`mean_volume:\s*(-?[0-9]+(?:\.[0-9]+)?)\s*dB`)
	maxVolRe   = regexp.MustCompile(`max_volume:\s*(-?[0-9]+(?:\.[0-9]+)?)\s*dB`)
	eburIntRe  = regexp.MustCompile(`(?m)^\s*I:\s*(-?[0-9]+(?:\.[0-9]+)?)\s*LUFS`)
	eburLRARe  = regexp.MustCompile(`(?m)^\s*LRA:\s*(-?[0-9]+(?:\.[0-9]+)?)\s*LU`)
	eburPeakRe = regexp.MustCompile(`(?m)^\s*Peak:\s*(-?[0-9]+(?:\.[0-9]+)?)\s*dBFS`)
)

// MeasureLUFS measures integrated loudness (EBU R128 LUFS) using FFmpeg's ebur128 filter.
func MeasureLUFS(ctx context.Context, wavPath string) (*LoudnessMetrics, error) {
	cmd := exec.CommandContext(ctx, "ffmpeg", "-i", wavPath, "-af", "ebur128=peak=true:framelog=quiet", "-f", "null", "-")
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		return nil, fmt.Errorf("measuring EBU R128 loudness for %q: %w", wavPath, err)
	}
	return ParseEBU128(stderr.String())
}

// ParseEBU128 parses FFmpeg ebur128 summary output into LoudnessMetrics.
func ParseEBU128(ffmpegStderr string) (*LoudnessMetrics, error) {
	intMatches := eburIntRe.FindAllStringSubmatch(ffmpegStderr, -1)
	if len(intMatches) == 0 {
		return nil, fmt.Errorf("ebur128 integrated loudness (I:) not found in ffmpeg output")
	}
	integrated, err := strconv.ParseFloat(intMatches[len(intMatches)-1][1], 64)
	if err != nil {
		return nil, fmt.Errorf("parsing integrated LUFS: %w", err)
	}

	metrics := &LoudnessMetrics{IntegratedLUFS: integrated}
	if lraMatches := eburLRARe.FindAllStringSubmatch(ffmpegStderr, -1); len(lraMatches) > 0 {
		metrics.LoudnessRange, _ = strconv.ParseFloat(lraMatches[len(lraMatches)-1][1], 64)
	}
	if peakMatches := eburPeakRe.FindAllStringSubmatch(ffmpegStderr, -1); len(peakMatches) > 0 {
		metrics.TruePeakDB, _ = strconv.ParseFloat(peakMatches[len(peakMatches)-1][1], 64)
	}
	return metrics, nil
}

// ComputeAutoStemGain calculates a clamped linear gain multiplier so the accompaniment stem
// sits at a role-calibrated LUFS offset below the original recording.
func ComputeAutoStemGain(role string, origLUFS, stemLUFS float64) float64 {
	targetDeltaLU := -3.0
	if strings.Contains(strings.ToLower(strings.TrimSpace(role)), "other") {
		targetDeltaLU = -6.5
	}
	desiredStemLUFS := origLUFS + targetDeltaLU
	gainDB := desiredStemLUFS - stemLUFS
	linearGain := math.Pow(10, gainDB/20.0)
	if linearGain < 0.20 {
		return 0.20
	}
	if linearGain > 1.35 {
		return 1.35
	}
	return math.Round(linearGain*1000) / 1000
}

// NormalizeUpright re-encodes a video applying any display-matrix rotation (e.g. phone 90° portrait)
// into a clean upright yuv420p MP4 suitable for downstream video-to-video editors like Gemini Omni.
func NormalizeUpright(ctx context.Context, inputMP4, outputMP4 string, fps int) error {
	if fps <= 0 {
		fps = 30
	}
	args := []string{
		"-y",
		"-i", inputMP4,
		"-c:v", "libx264",
		"-preset", "fast",
		"-crf", "18",
		"-pix_fmt", "yuv420p",
		"-r", strconv.Itoa(fps),
		"-c:a", "aac",
		"-b:a", "192k",
		"-movflags", "+faststart",
		outputMP4,
	}
	return runFFmpeg(ctx, args)
}

// MeasureLevels measures mean and peak loudness (dBFS) using FFmpeg's volumedetect filter.
func MeasureLevels(ctx context.Context, wavPath string) (*AudioLevels, error) {
	cmd := exec.CommandContext(ctx, "ffmpeg", "-i", wavPath, "-af", "volumedetect", "-f", "null", "-")
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		return nil, fmt.Errorf("measuring levels for %q: %w", wavPath, err)
	}
	return ParseVolumeDetect(stderr.String())
}

// ParseVolumeDetect parses FFmpeg volumedetect output into AudioLevels.
func ParseVolumeDetect(ffmpegStderr string) (*AudioLevels, error) {
	meanMatch := meanVolRe.FindStringSubmatch(ffmpegStderr)
	maxMatch := maxVolRe.FindStringSubmatch(ffmpegStderr)
	if len(meanMatch) < 2 || len(maxMatch) < 2 {
		return nil, fmt.Errorf("volumedetect metrics not found in ffmpeg output")
	}
	meanDB, err := strconv.ParseFloat(meanMatch[1], 64)
	if err != nil {
		return nil, fmt.Errorf("parsing mean_volume %q: %w", meanMatch[1], err)
	}
	maxDB, err := strconv.ParseFloat(maxMatch[1], 64)
	if err != nil {
		return nil, fmt.Errorf("parsing max_volume %q: %w", maxMatch[1], err)
	}
	return &AudioLevels{MeanDB: meanDB, MaxDB: maxDB}, nil
}

// MixAudio blends an original WAV and MRT3 accompaniment stem using BuildMixFilter.
func MixAudio(ctx context.Context, origWAV, stemWAV, outputWAV string, opts MixOptions) error {
	args := []string{
		"-y",
		"-i", origWAV,
		"-i", stemWAV,
		"-filter_complex", BuildMixFilter(opts),
		"-map", "[aout]",
		"-c:a", "pcm_s16le",
		"-ar", strconv.Itoa(DefaultSampleRate),
		outputWAV,
	}
	return runFFmpeg(ctx, args)
}

// MuxVideo copies the video stream losslessly and attaches the mixed WAV encoded as 192k AAC.
func MuxVideo(ctx context.Context, videoPath, audioWAV, outputMP4 string) error {
	args := []string{
		"-y",
		"-i", videoPath,
		"-i", audioWAV,
		"-map", "0:v:0",
		"-map", "1:a:0",
		"-c:v", "copy",
		"-c:a", "aac",
		"-b:a", "192k",
		"-movflags", "+faststart",
		"-shortest",
		outputMP4,
	}
	return runFFmpeg(ctx, args)
}

func runFFmpeg(ctx context.Context, args []string) error {
	cmd := exec.CommandContext(ctx, "ffmpeg", args...)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("ffmpeg failed: %w: %s", err, strings.TrimSpace(stderr.String()))
	}
	return nil
}

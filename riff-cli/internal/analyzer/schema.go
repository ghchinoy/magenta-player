package analyzer

import "google.golang.org/genai"

// RiffPlan is the structured musical analysis and accompaniment recommendation
// returned by either the local Assistive Ear + Gemma 4 Path A LoRA or Gemini.
type RiffPlan struct {
	Summary          string          `json:"summary"`
	TempoBPM         float64         `json:"tempo_bpm"`
	Meter            string          `json:"meter"`
	KeyOrMode        string          `json:"key_or_mode"`
	Instruments      []string        `json:"instruments"`
	OccupiedBands    []string        `json:"occupied_bands"`
	OpenBands        []string        `json:"open_bands"`
	Sections         []SongSection   `json:"sections"`
	Proposals        []RiffProposal  `json:"proposals"`
	Backend          string          `json:"backend,omitempty"`
	Confidence       float64         `json:"confidence,omitempty"`
	Escalated        bool            `json:"escalated,omitempty"`
	EscalationReason string          `json:"escalation_reason,omitempty"`
	NeedsEscalation  bool            `json:"needs_escalation,omitempty"`
	Symbolic         *SymbolicOutput `json:"symbolic,omitempty"`
}

// SymbolicOutput carries local Assistive Ear + Path A LoRA symbolic artifacts
// (MRT2-playable .mid, ABC notation, MusicXML, and timing telemetry).
type SymbolicOutput struct {
	Tonic               string   `json:"tonic"`
	Mode                string   `json:"mode"`
	Chords              []string `json:"chords"`
	NoteCount           int      `json:"note_count"`
	ModelConfidence     float64  `json:"model_confidence"`
	ScaleAdherence      float64  `json:"scale_adherence"`
	EarEngine           string   `json:"ear_engine"`
	EarPrefilter        string   `json:"ear_prefilter,omitempty"`
	EarAppliedPrefilter string   `json:"ear_applied_prefilter,omitempty"`
	EarPercussiveRatio  *float64 `json:"ear_percussive_ratio,omitempty"`
	EarLatencyMS        float64  `json:"ear_latency_ms"`
	LLMLatencyMS        float64  `json:"llm_latency_ms"`
	TotalLatencyMS      float64  `json:"total_latency_ms"`
	AdapterPath         string   `json:"adapter_path,omitempty"`
	ABC                 string   `json:"abc,omitempty"`
	MIDIPath            string   `json:"midi_path,omitempty"`
	ABCPath             string   `json:"abc_path,omitempty"`
	MusicXMLPath        string   `json:"musicxml_path,omitempty"`
	MRT2Command         string   `json:"mrt2_command,omitempty"`
}

// SongSection describes a timestamped structural section of the input track.
type SongSection struct {
	Label        string  `json:"label"`
	StartSeconds float64 `json:"start_seconds"`
	EndSeconds   float64 `json:"end_seconds"`
	Notes        string  `json:"notes"`
}

// RiffProposal is an executable Magenta RT3 accompaniment recipe tailored to the source track.
type RiffProposal struct {
	Name         string  `json:"name"`
	Role         string  `json:"role"`
	Prompt       string  `json:"prompt"`
	Rationale    string  `json:"rationale"`
	Temperature  float64 `json:"temperature"`
	TopK         int     `json:"top_k"`
	CFGAudio     float64 `json:"cfg_audio"`
	CFGMusicCoCa float64 `json:"cfg_musiccoca"`
	CFGRole      float64 `json:"cfg_role"`
	StemGain     float64 `json:"stem_gain"`
	EQPocketHz   float64 `json:"eq_pocket_hz"`
	EQPocketDB   float64 `json:"eq_pocket_db"`
}

// RiffPlanSchema returns the strict GenAI JSON Schema for structured RiffPlan output.
func RiffPlanSchema() *genai.Schema {
	return &genai.Schema{
		Type: genai.TypeObject,
		Properties: map[string]*genai.Schema{
			"summary":     {Type: genai.TypeString, Description: "Concise 1-2 sentence musical summary of the source recording."},
			"tempo_bpm":   {Type: genai.TypeNumber, Description: "Estimated tempo in beats per minute."},
			"meter":       {Type: genai.TypeString, Description: "Time signature or rhythmic feel (e.g. '6/8', '4/4')."},
			"key_or_mode": {Type: genai.TypeString, Description: "Tonal center and scale/mode/maqam (e.g. 'D Hijaz', 'A minor')."},
			"instruments": {
				Type:  genai.TypeArray,
				Items: &genai.Schema{Type: genai.TypeString},
			},
			"occupied_bands": {
				Type:  genai.TypeArray,
				Items: &genai.Schema{Type: genai.TypeString},
			},
			"open_bands": {
				Type:  genai.TypeArray,
				Items: &genai.Schema{Type: genai.TypeString},
			},
			"sections": {
				Type: genai.TypeArray,
				Items: &genai.Schema{
					Type: genai.TypeObject,
					Properties: map[string]*genai.Schema{
						"label":         {Type: genai.TypeString},
						"start_seconds": {Type: genai.TypeNumber},
						"end_seconds":   {Type: genai.TypeNumber},
						"notes":         {Type: genai.TypeString},
					},
					Required: []string{"label", "start_seconds", "end_seconds", "notes"},
				},
			},
			"proposals": {
				Type: genai.TypeArray,
				Items: &genai.Schema{
					Type: genai.TypeObject,
					Properties: map[string]*genai.Schema{
						"name":          {Type: genai.TypeString},
						"role":          {Type: genai.TypeString, Enum: []string{"bass", "drums", "other", "bass+drums", "bass+other", "drums+other", "bass+drums+other"}},
						"prompt":        {Type: genai.TypeString, Description: "Descriptive MusicCoCa text prompt for Magenta RT3."},
						"rationale":     {Type: genai.TypeString},
						"temperature":   {Type: genai.TypeNumber},
						"top_k":         {Type: genai.TypeInteger},
						"cfg_audio":     {Type: genai.TypeNumber},
						"cfg_musiccoca": {Type: genai.TypeNumber},
						"cfg_role":      {Type: genai.TypeNumber},
						"stem_gain":     {Type: genai.TypeNumber, Description: "Recommended mix volume multiplier (0.35-0.90) so accompaniment supports rather than overpowers the lead."},
						"eq_pocket_hz":  {Type: genai.TypeNumber, Description: "Optional midrange EQ pocket center frequency in Hz (e.g. 2400 for sustained pads/strings, 0 for bass/drums)."},
						"eq_pocket_db":  {Type: genai.TypeNumber, Description: "Optional negative dB cut at eq_pocket_hz (e.g. -3.5 to -4.0, or 0 if no cut needed)."},
					},
					Required: []string{"name", "role", "prompt", "rationale", "temperature", "top_k", "cfg_audio", "cfg_musiccoca", "cfg_role", "stem_gain", "eq_pocket_hz", "eq_pocket_db"},
				},
			},
		},
		Required: []string{"summary", "tempo_bpm", "meter", "key_or_mode", "instruments", "occupied_bands", "open_bands", "sections", "proposals"},
	}
}

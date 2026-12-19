package config

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"github.com/spf13/viper"
)

const (
	// AppName is the CLI binary and XDG directory name.
	AppName = "magenta-riff"

	// DefaultMRTModel is the default Magenta RT3 audio-to-audio model variant.
	DefaultMRTModel = "mrt3_base"

	// DefaultGenAIModel is the default Gemini model for musical analysis.
	// Supported models include gemini-helium, gemini-4-neon, gemini-4-hydrogen, and gemini-4-carbon.
	DefaultGenAIModel = "gemini-helium"

	// DefaultVertexLocation is the default Google Cloud region for Vertex AI.
	DefaultVertexLocation = "global"
)

// Config holds resolved runtime settings across CLI flags, env vars, XDG config, and defaults.
type Config struct {
	ConfigFile     string `json:"config_file" mapstructure:"config_file"`
	MRTBinary      string `json:"mrt_binary" mapstructure:"mrt_binary"`
	MRTModel       string `json:"mrt_model" mapstructure:"mrt_model"`
	AssetsDir      string `json:"assets_dir" mapstructure:"assets_dir"`
	GenAIModel     string `json:"genai_model" mapstructure:"genai_model"`
	GenAIBackend   string `json:"genai_backend" mapstructure:"genai_backend"`
	VertexProject  string `json:"vertex_project" mapstructure:"vertex_project"`
	VertexLocation string `json:"vertex_location" mapstructure:"vertex_location"`
	JSONOutput     bool   `json:"json_output" mapstructure:"json"`
	NoColor        bool   `json:"no_color" mapstructure:"no_color"`
}

// XDGConfigPath returns ~/.config/magenta-riff/config.yaml (honoring XDG_CONFIG_HOME).
func XDGConfigPath() (string, error) {
	if xdg := os.Getenv("XDG_CONFIG_HOME"); xdg != "" {
		return filepath.Join(xdg, AppName, "config.yaml"), nil
	}
	homeDir, err := os.UserHomeDir()
	if err != nil {
		return "", fmt.Errorf("resolving user home directory: %w", err)
	}
	return filepath.Join(homeDir, ".config", AppName, "config.yaml"), nil
}

// DefaultAssetsDir returns ~/Documents/Magenta/magenta-rt-v3.
func DefaultAssetsDir() string {
	homeDir, err := os.UserHomeDir()
	if err != nil {
		return ""
	}
	return filepath.Join(homeDir, "Documents", "Magenta", "magenta-rt-v3")
}

// DetectMRTBinary locates the upstream Magenta RT3 Python CLI in the monorepo venv or PATH.
func DetectMRTBinary() string {
	candidates := []string{
		filepath.Join("mrt2-build", ".venv", "bin", "mrt"),
		filepath.Join("..", "mrt2-build", ".venv", "bin", "mrt"),
	}
	for _, candidate := range candidates {
		absPath, err := filepath.Abs(candidate)
		if err != nil {
			continue
		}
		if info, err := os.Stat(absPath); err == nil && !info.IsDir() {
			return absPath
		}
	}
	if path, err := exec.LookPath("mrt"); err == nil {
		return path
	}
	return filepath.Join("mrt2-build", ".venv", "bin", "mrt")
}

// Load reads Viper configuration following Flag > Env > XDG Config File > Default precedence.
func Load(v *viper.Viper, explicitConfigFile string) (*Config, error) {
	v.SetEnvPrefix("MAGENTA_RIFF")
	v.SetEnvKeyReplacer(strings.NewReplacer("-", "_", ".", "_"))
	v.AutomaticEnv()

	v.SetDefault("mrt_binary", DetectMRTBinary())
	v.SetDefault("mrt_model", DefaultMRTModel)
	v.SetDefault("assets_dir", DefaultAssetsDir())
	v.SetDefault("genai_model", DefaultGenAIModel)
	v.SetDefault("genai_backend", "auto")
	v.SetDefault("vertex_project", os.Getenv("GOOGLE_CLOUD_PROJECT"))
	v.SetDefault("vertex_location", firstNonEmpty(os.Getenv("GOOGLE_CLOUD_LOCATION"), DefaultVertexLocation))

	cfgPath := explicitConfigFile
	if cfgPath == "" {
		defaultPath, err := XDGConfigPath()
		if err == nil {
			cfgPath = defaultPath
		}
	}

	if cfgPath != "" {
		v.SetConfigFile(cfgPath)
		if err := v.ReadInConfig(); err != nil {
			if explicitConfigFile != "" {
				return nil, fmt.Errorf("reading config file %q: %w", explicitConfigFile, err)
			}
			// Missing default XDG config file is expected on first run.
		}
	}

	cfg := &Config{
		ConfigFile:     cfgPath,
		MRTBinary:      v.GetString("mrt_binary"),
		MRTModel:       v.GetString("mrt_model"),
		AssetsDir:      v.GetString("assets_dir"),
		GenAIModel:     v.GetString("genai_model"),
		GenAIBackend:   v.GetString("genai_backend"),
		VertexProject:  v.GetString("vertex_project"),
		VertexLocation: v.GetString("vertex_location"),
		JSONOutput:     v.GetBool("json"),
		NoColor:        v.GetBool("no_color") || os.Getenv("NO_COLOR") != "" || os.Getenv("MAGENTA_RIFF_NO_TUI") != "",
	}
	return cfg, nil
}

// ResolvedBackend determines whether to call Gemini Developer API or Vertex AI.
func (c *Config) ResolvedBackend() string {
	switch strings.ToLower(strings.TrimSpace(c.GenAIBackend)) {
	case "gemini", "gemini-api", "api":
		return "gemini-api"
	case "vertex", "vertexai", "vertex-ai":
		return "vertex"
	default:
		if os.Getenv("GEMINI_API_KEY") != "" || os.Getenv("GOOGLE_API_KEY") != "" {
			return "gemini-api"
		}
		if c.VertexProject != "" {
			return "vertex"
		}
		return "none"
	}
}

// WriteDefault persists a clean XDG YAML configuration file without storing secrets.
func WriteDefault(path string, cfg *Config) error {
	if strings.TrimSpace(path) == "" {
		var err error
		path, err = XDGConfigPath()
		if err != nil {
			return err
		}
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return fmt.Errorf("creating config directory for %q: %w", path, err)
	}
	content := fmt.Sprintf(`# magenta-riff XDG configuration (secrets stay in environment variables: GEMINI_API_KEY / GOOGLE_CLOUD_PROJECT)
mrt_binary: %q
mrt_model: %q
assets_dir: %q
genai_model: %q
genai_backend: %q
vertex_location: %q
`, cfg.MRTBinary, cfg.MRTModel, cfg.AssetsDir, cfg.GenAIModel, cfg.GenAIBackend, cfg.VertexLocation)

	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		return fmt.Errorf("writing config file %q: %w", path, err)
	}
	return nil
}

func firstNonEmpty(values ...string) string {
	for _, value := range values {
		if strings.TrimSpace(value) != "" {
			return value
		}
	}
	return ""
}

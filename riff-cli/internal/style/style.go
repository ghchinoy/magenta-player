package style

import (
	"fmt"
	"io"
	"os"
	"strings"

	"github.com/charmbracelet/lipgloss"
	"github.com/mattn/go-isatty"
)

// Palette defines semantic terminal styles that degrade cleanly to plain text.
type Palette struct {
	Enabled bool

	Accent  lipgloss.Style
	Command lipgloss.Style
	Pass    lipgloss.Style
	Warn    lipgloss.Style
	Fail    lipgloss.Style
	Muted   lipgloss.Style
	ID      lipgloss.Style
}

// New constructs a Palette respecting NO_COLOR, MAGENTA_RIFF_NO_TUI, JSON mode, and TTY state.
func New(noColor bool, out io.Writer) Palette {
	enabled := !noColor &&
		os.Getenv("NO_COLOR") == "" &&
		os.Getenv("MAGENTA_RIFF_NO_TUI") == "" &&
		isTerminal(out)

	if !enabled {
		plain := lipgloss.NewStyle()
		return Palette{
			Enabled: false,
			Accent:  plain,
			Command: plain,
			Pass:    plain,
			Warn:    plain,
			Fail:    plain,
			Muted:   plain,
			ID:      plain,
		}
	}

	return Palette{
		Enabled: true,
		Accent:  lipgloss.NewStyle().Foreground(lipgloss.Color("39")).Bold(true),
		Command: lipgloss.NewStyle().Foreground(lipgloss.Color("252")).Bold(true),
		Pass:    lipgloss.NewStyle().Foreground(lipgloss.Color("42")).Bold(true),
		Warn:    lipgloss.NewStyle().Foreground(lipgloss.Color("214")).Bold(true),
		Fail:    lipgloss.NewStyle().Foreground(lipgloss.Color("196")).Bold(true),
		Muted:   lipgloss.NewStyle().Foreground(lipgloss.Color("244")),
		ID:      lipgloss.NewStyle().Foreground(lipgloss.Color("44")),
	}
}

// PadRight pads text to width before applying any ANSI color style to avoid alignment drift.
func PadRight(text string, width int) string {
	if len(text) >= width {
		return text
	}
	return text + strings.Repeat(" ", width-len(text))
}

// PrintHint writes an actionable, copy-pasteable fix hint to stderr.
func (p Palette) PrintHint(w io.Writer, hint string) {
	label := p.Warn.Render("Hint:")
	fmt.Fprintf(w, "%s %s\n", label, hint)
}

func isTerminal(w io.Writer) bool {
	file, ok := w.(*os.File)
	if !ok {
		return false
	}
	return isatty.IsTerminal(file.Fd()) || isatty.IsCygwinTerminal(file.Fd())
}

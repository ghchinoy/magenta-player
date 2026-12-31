class MagentaRiff < Formula
  desc "Local-first music transcription, Gemini escalation, and Magenta RT3 riff CLI"
  homepage "https://github.com/ghchinoy/magenta-player"
  license "Apache-2.0"
  head "https://github.com/ghchinoy/magenta-player.git", branch: "main"

  depends_on "go" => :build
  depends_on "ffmpeg"

  def install
    cd "riff-cli" do
      ldflags = %W[
        -s -w
        -X github.com/ghchinoy/magenta-player/riff-cli/cmd.Version=#{version}
        -X github.com/ghchinoy/magenta-player/riff-cli/cmd.Commit=homebrew
        -X github.com/ghchinoy/magenta-player/riff-cli/cmd.Date=#{Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ")}
      ]
      system "go", "build", *std_go_args(ldflags:, output: bin/"magenta-riff"), "."
    end
    generate_completions_from_executable(bin/"magenta-riff", "completion")
  end

  def caveats
    <<~EOS
      Quick start for musician-creators:
        1. Fetch the 21 MB Gemma 4 E4B Music Theory MLX LoRA adapter & initialize config:
             magenta-riff setup --adapter-only --yes

        2. Verify your environment:
             magenta-riff doctor

        3. Optional cloud escalation (Gemini) and Magenta RT3 accompaniment:
             export GEMINI_API_KEY=<your-key>
             magenta-riff setup --yes

      Model Card (Apple Silicon MLX):
        https://huggingface.co/GH/gemma-4-e4b-music-theory-mlx
    EOS
  end

  test do
    assert_match "magenta-riff", shell_output("#{bin}/magenta-riff version")
    json_out = shell_output("#{bin}/magenta-riff doctor --json", 1)
    assert_match "\"checks\"", json_out
  end
end

import SwiftUI

// MARK: - Style Prompt field

struct PromptField: View {
    @Binding var text: String
    var isFocused: FocusState<Bool>.Binding
    let onSubmit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Style Prompt", systemImage: "music.mic")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                TextField(
                    "e.g. jazz piano trio, ambient synth, heavy metal drums…",
                    text: $text
                )
                .textFieldStyle(.plain)
                .font(.body)
                .focused(isFocused)
                .accessibilityLabel("Style Prompt")
                .onSubmit { onSubmit() }

                if !text.isEmpty {
                    Button {
                        text = ""
                        onSubmit()
                    } label: {
                        Label("Clear prompt", systemImage: "xmark.circle.fill")
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Clear prompt")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(.rect(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(
                        isFocused.wrappedValue
                            ? Color.accentColor.opacity(0.8)
                            : text.isEmpty
                                ? Color.secondary.opacity(0.25)
                                : Color.accentColor.opacity(0.45),
                        lineWidth: isFocused.wrappedValue ? 1.5 : 1
                    )
            )
        }
    }
}

// MARK: - Prompt Strength slider (cfg_musiccoca)

struct PromptStrengthSlider: View {
    @Binding var value: Float
    let onChange: () -> Void

    private let range: ClosedRange<Float> = 1.0...8.0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Prompt Strength", systemImage: "dial.medium")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(String(format: "%.1f", value))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 32, alignment: .trailing)
            }

            HStack(spacing: 8) {
                Text("Free")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Slider(
                    value: Binding(
                        get: { Double(value) },
                        set: { value = (Float($0) * 10).rounded() / 10; onChange() }
                    ),
                    in: Double(range.lowerBound)...Double(range.upperBound)
                ) {
                    Text("Prompt Strength")
                }
                .labelsHidden()
                .accessibilityLabel("Prompt Strength")
                .accessibilityValue(String(format: "%.1f", value))
                .tint(.accentColor)
                Text("Locked")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Advanced guidance (cfg_notes / cfg_drums)

struct AdvancedGuidanceSection: View {
    @Binding var cfgNotes: Float
    @Binding var cfgDrums: Float
    let onNotesChange: () -> Void
    let onDrumsChange: () -> Void
    @State private var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(spacing: 10) {
                CFGSlider(
                    label: "Note Guidance",
                    icon: "pianokeys",
                    value: $cfgNotes,
                    range: 0.0...4.0,
                    onChange: onNotesChange
                )
                CFGSlider(
                    label: "Drum Guidance",
                    icon: "metronome",
                    value: $cfgDrums,
                    range: 0.0...4.0,
                    onChange: onDrumsChange
                )
            }
            .padding(.top, 8)
        } label: {
            Label("Advanced Guidance", systemImage: "slider.horizontal.3")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
        }
    }
}

struct CFGSlider: View {
    let label: String
    let icon: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    let onChange: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Label(label, systemImage: icon)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 112, alignment: .leading)
            Slider(
                value: Binding(
                    get: { Double(value) },
                    set: { value = (Float($0) * 10).rounded() / 10; onChange() }
                ),
                in: Double(range.lowerBound)...Double(range.upperBound)
            ) {
                Text(label)
            }
            .labelsHidden()
            .accessibilityLabel(label)
            .accessibilityValue(String(format: "%.1f", value))
            .tint(.accentColor)
            Text(String(format: "%.1f", value))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 32, alignment: .trailing)
        }
    }
}

// MARK: - Volume row

struct VolumeRow: View {
    @Binding var volume: Float   // dB, range -40...+6
    @Binding var muted: Bool
    let onVolumeChange: () -> Void
    let onMuteToggle: () -> Void

    private let range: ClosedRange<Float> = -40.0...6.0

    private var formattedVolume: String {
        volume >= -39.5 ? String(format: "%+.0f dB", volume) : "-∞"
    }

    var body: some View {
        HStack(spacing: 10) {
            Button {
                muted.toggle()
                onMuteToggle()
            } label: {
                Label(
                    muted ? "Unmute audio" : "Mute audio",
                    systemImage: muted ? "speaker.slash.fill" : "speaker.wave.2.fill"
                )
                .labelStyle(.iconOnly)
                .font(.body)
                .foregroundStyle(muted ? .red : .primary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(muted ? "Unmute (⇧⌘M)" : "Mute (⇧⌘M)")

            Slider(
                value: Binding(
                    get: { Double(volume) },
                    set: { volume = (Float($0) * 2).rounded() / 2; onVolumeChange() }
                ),
                in: Double(range.lowerBound)...Double(range.upperBound)
            ) {
                Text("Output Volume")
            }
            .labelsHidden()
            .accessibilityLabel("Output Volume")
            .accessibilityValue(muted ? "Muted" : formattedVolume)
            .tint(muted ? .secondary : .accentColor)
            .disabled(muted)

            Text(formattedVolume)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 42, alignment: .trailing)
        }
        .opacity(muted ? 0.55 : 1.0)
        .animation(.easeOut(duration: 0.15), value: muted)
    }
}

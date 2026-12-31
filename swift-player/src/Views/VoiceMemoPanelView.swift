import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Drag-and-drop Voice Memo transcription card exporting MIDI & MusicXML directly into DAWs.
struct VoiceMemoPanelView: View {
    @Bindable var transcriber: VoiceMemoTranscriber
    var onApplyPrompt: (String) -> Void

    @State private var isDropTargeted = false
    @Environment(\.controlActiveState) private var controlActiveState

    private var isWindowActive: Bool { controlActiveState != .inactive }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "waveform.and.magnifyingglass")
                    .foregroundStyle(isWindowActive ? Color.accentColor : .secondary)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                Text("Voice Memo → MIDI & Sheet Music")
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
            }

            HStack(spacing: 8) {
                Picker("Prefilter", selection: $transcriber.prefilter) {
                    ForEach(TranscribePrefilterOption.allCases) { opt in
                        Text(opt.label).tag(opt)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .accessibilityLabel("Ear Prefilter Mode")

                Picker("Backend", selection: $transcriber.backend) {
                    ForEach(TranscribeBackendOption.allCases) { opt in
                        Text(opt.label).tag(opt)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .accessibilityLabel("Transcription Backend")

                Spacer()
            }

            dropZone

            if let errorMessage = transcriber.errorMessage {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                        .accessibilityHidden(true)
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }

            if let result = transcriber.lastResult {
                resultCard(result)
            }
        }
    }

    private var dropZone: some View {
        VStack(spacing: 8) {
            if transcriber.isTranscribing {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityHidden(true)
                    Text("Transcribing \(transcriber.activeFileName ?? "recording")…")
                        .font(.subheadline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Cancel") {
                        transcriber.cancel()
                    }
                    .controlSize(.regular)
                    .buttonStyle(.bordered)
                }
            } else {
                HStack(spacing: 10) {
                    Image(systemName: isDropTargeted ? "arrow.down.doc.fill" : "music.note.list")
                        .font(.title3)
                        .foregroundStyle(isDropTargeted && isWindowActive ? Color.accentColor : .secondary)
                        .frame(width: 24)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Drop a Voice Memo or audio clip (.m4a, .wav, .mp3)")
                            .font(.subheadline)
                        Text("Extracts Key, Mode, Meter, Chords, .mid, and .musicxml")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Choose File…") {
                        transcriber.pickAndTranscribe()
                    }
                    .controlSize(.regular)
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isDropTargeted ? Color.accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.28),
                    style: StrokeStyle(lineWidth: isDropTargeted ? 2 : 1, dash: [6, 4])
                )
        )
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDroppedProviders(providers)
        }
    }

    private func resultCard(_ result: TranscriptionResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Top badges: Key/Mode, Meter, BPM, Confidence
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    badge(result.displayKeyAndMode, tint: .accentColor)
                    badge(result.meter, tint: .blue)
                    if result.tempoBPM > 0 {
                        badge("\(Int(result.tempoBPM.rounded())) BPM", tint: .purple)
                    }
                    badge(
                        "\(result.confidencePercent)% conf",
                        tint: result.confidence >= 0.78 ? .green : .orange
                    )
                    Text(result.escalated ? "Gemini (\(result.backend))" : "Local MLX (\(result.earAppliedPrefilter))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }

            // Chord progression pills + copy action
            if !result.chords.isEmpty {
                HStack(spacing: 6) {
                    Text("Chords:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 5) {
                            ForEach(Array(result.chords.enumerated()), id: \.offset) { _, chord in
                                Text(chord)
                                    .font(.caption.monospaced().weight(.semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.secondary.opacity(0.14), in: Capsule())
                            }
                        }
                    }
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(result.chords.joined(separator: " | "), forType: .string)
                    }
                    .controlSize(.regular)
                    .buttonStyle(.bordered)
                }
            }

            // Drag-out export chips directly into Logic / Ableton / MuseScore
            HStack(spacing: 8) {
                if let midiURL = result.midiURL {
                    draggableExportChip(title: "Drag MIDI", systemImage: "pianokeys", url: midiURL)
                }
                if let xmlURL = result.musicXMLURL {
                    draggableExportChip(title: "Drag Score", systemImage: "doc.text.fill", url: xmlURL)
                }
                if let dirURL = result.midiURL?.deletingLastPathComponent() ?? result.planURL?.deletingLastPathComponent() {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([result.midiURL ?? dirURL])
                    } label: {
                        Label("Reveal", systemImage: "folder")
                            .font(.caption)
                    }
                    .controlSize(.regular)
                    .buttonStyle(.bordered)
                }
                Spacer()
                if let firstProposal = result.proposals.first, !firstProposal.prompt.isEmpty {
                    Button {
                        onApplyPrompt(firstProposal.prompt)
                    } label: {
                        Label("Jam Prompt", systemImage: "sparkles")
                            .font(.caption)
                    }
                    .controlSize(.regular)
                    .buttonStyle(.bordered)
                    .tint(.accentColor)
                    .help("Load suggested accompaniment prompt into Magenta RealTime: \(firstProposal.prompt)")
                }
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func badge(_ text: String, tint: Color) -> some View {
        let resolvedTint = isWindowActive ? tint : .secondary
        return Text(text)
            .font(.caption.weight(.semibold))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(resolvedTint.opacity(0.16), in: Capsule())
            .foregroundStyle(resolvedTint)
    }

    private func draggableExportChip(title: String, systemImage: String, url: URL) -> some View {
        let resolvedTint = isWindowActive ? Color.accentColor : .secondary
        return Label(title, systemImage: systemImage)
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(resolvedTint.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .foregroundStyle(resolvedTint)
            .draggable(url)
            .help("Drag directly into Logic Pro, Ableton Live, GarageBand, or MuseScore (\(url.lastPathComponent))")
    }

    private func handleDroppedProviders(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            let resolvedURL: URL?
            if let data = item as? Data {
                resolvedURL = URL(dataRepresentation: data, relativeTo: nil)
            } else if let url = item as? URL {
                resolvedURL = url
            } else if let str = item as? String {
                resolvedURL = URL(string: str)
            } else {
                resolvedURL = nil
            }
            guard let fileURL = resolvedURL else { return }
            Task { @MainActor in
                transcriber.transcribe(url: fileURL)
            }
        }
        return true
    }
}

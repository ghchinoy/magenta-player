import AppKit
import SwiftUI

/// Native macOS Settings scene (⌘,) with persisted tab selection.
struct MagentaSettingsView: View {
    @Bindable var voiceTranscriber: VoiceMemoTranscriber
    @Bindable var earBridge: EarBridgeClient
    @Bindable var liveMicBridge: LiveMicMIDIBridge
    @AppStorage("MagentaSettingsSelectedTab") private var selectedTab = "audio"

    var body: some View {
        TabView(selection: $selectedTab) {
            audioTab
                .tabItem {
                    Label("Audio & MIDI", systemImage: "pianokeys")
                }
                .tag("audio")

            transcriptionTab
                .tabItem {
                    Label("Transcription", systemImage: "waveform.and.magnifyingglass")
                }
                .tag("transcription")

            storageTab
                .tabItem {
                    Label("Storage", systemImage: "externaldrive")
                }
                .tag("storage")
        }
        .frame(width: 460, height: 270)
    }

    private var audioTab: some View {
        Form {
            Section("Live Mic → CoreMIDI") {
                LabeledContent("Virtual Port") {
                    Text(liveMicBridge.portName)
                        .foregroundStyle(.secondary)
                }
                Toggle("Forward Live Mic notes to Magenta RealTime", isOn: $liveMicBridge.forwardToMagenta)
            }

            Section("WebSocket Ear Bridge") {
                TextField("Endpoint URL", text: $earBridge.endpointURL)
                    .font(.body.monospaced())
                    .disabled(earBridge.isEnabled)
            }
        }
        .formStyle(.grouped)
    }

    private var transcriptionTab: some View {
        Form {
            Section("Voice Memo Defaults") {
                Picker("Ear Prefilter", selection: $voiceTranscriber.prefilter) {
                    ForEach(TranscribePrefilterOption.allCases) { opt in
                        Text(opt.label).tag(opt)
                    }
                }
                Picker("Transcription Backend", selection: $voiceTranscriber.backend) {
                    ForEach(TranscribeBackendOption.allCases) { opt in
                        Text(opt.label).tag(opt)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var storageTab: some View {
        Form {
            Section("Local Model Caches") {
                LabeledContent("MRT2 Models") {
                    Button("Reveal in Finder") {
                        revealDirectory(ModelDownloader.magentaHome)
                    }
                }
                LabeledContent("Music Theory LoRA") {
                    Button("Reveal in Finder") {
                        revealDirectory(ModelDownloader.theoryAdapterCacheDir())
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func revealDirectory(_ url: URL) {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }
}

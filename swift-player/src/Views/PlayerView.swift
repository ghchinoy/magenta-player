import SwiftUI

struct PlayerView: View {
    @Bindable var playerManager: PlayerManager
    var downloader: ModelDownloader
    @Binding var showingAbout: Bool
    @Binding var showingDownload: Bool
    @FocusState private var isPromptFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                // Header
                VStack(spacing: 4) {
                    Text("Magenta RealTime")
                        .font(.largeTitle)
                        .fontWeight(.bold)
                    HStack(spacing: 6) {
                        if playerManager.isLoadingModel {
                            ProgressView()
                                .controlSize(.small)
                                .accessibilityLabel("Loading model")
                        }
                        Text(playerManager.modelDescription)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        CompactIconButton(
                            systemImage: "folder.badge.plus",
                            accessibilityLabel: "Load Model",
                            help: "Load a Magenta RealTime model (⌘O)"
                        ) {
                            ModelFilePicker.present { path in
                                playerManager.loadModel(at: path)
                            }
                        }
                        .disabled(playerManager.isLoadingModel)
                        CompactIconButton(
                            systemImage: "icloud.and.arrow.down",
                            accessibilityLabel: "Download Model",
                            help: "Download a model from HuggingFace (⇧⌘D)"
                        ) {
                            showingDownload = true
                        }
                        .disabled(playerManager.isLoadingModel)
                    }
                    .animation(.easeInOut(duration: 0.2), value: playerManager.modelDescription)
                }
                .padding(.top)

                // Style prompt — primary creative control
                PromptField(
                    text: $playerManager.parameters.textPrompt,
                    isFocused: $isPromptFocused
                ) {
                    playerManager.setTextPrompt(playerManager.parameters.textPrompt, immediate: true)
                }
                .onChange(of: playerManager.parameters.textPrompt) { _, newValue in
                    playerManager.setTextPrompt(newValue, immediate: false)
                }

                // Prompt Strength — cfg_musiccoca (targeted setter; never re-encodes prompt)
                PromptStrengthSlider(
                    value: $playerManager.parameters.cfgmusiccoca,
                    onChange: { playerManager.setCfgMusicCoCa(playerManager.parameters.cfgmusiccoca) }
                )

                // Advanced guidance — cfg_notes / cfg_drums (targeted setters)
                AdvancedGuidanceSection(
                    cfgNotes: $playerManager.parameters.cfgnotes,
                    cfgDrums: $playerManager.parameters.cfgdrums,
                    onNotesChange: { playerManager.setCfgNotes(playerManager.parameters.cfgnotes) },
                    onDrumsChange: { playerManager.setCfgDrums(playerManager.parameters.cfgdrums) }
                )

                // Main controls — layout changes with playback state
                HStack(spacing: 12) {
                    MainPlaybackButton(
                        state: playerManager.state,
                        isEnabled: playerManager.isModelLoaded && !playerManager.isLoadingModel
                    ) {
                        playerManager.smartToggle()
                    }

                    if playerManager.state.isPlaying {
                        StopButton { playerManager.stop() }
                            .transition(reduceMotion ? .opacity : .scale.combined(with: .opacity))
                    }

                    if playerManager.state.isGenerating {
                        ResetContextButton { playerManager.resetContext() }
                            .transition(reduceMotion ? .opacity : .scale.combined(with: .opacity))
                    }
                }
                .animation(.easeOut(duration: 0.15), value: playerManager.state.isPlaying)
                .animation(.easeOut(duration: 0.15), value: playerManager.state.isPaused)

                // Loading progress indicator or initial hint
                if playerManager.isLoadingModel {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Loading assets & compiling MLX graph…")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .transition(.opacity)
                } else if !playerManager.isModelLoaded {
                    Text("Load a model to begin")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .transition(.opacity)
                }

                // Volume and mute
                VolumeRow(
                    volume: $playerManager.parameters.volume,
                    muted: $playerManager.parameters.mute,
                    onVolumeChange: { playerManager.setVolume(playerManager.parameters.volume) },
                    onMuteToggle: { playerManager.setMute(playerManager.parameters.mute) }
                )

                // Rolling waveform visualiser (paused when not generating)
                WaveformView(
                    waveform: playerManager.waveform,
                    isPlaying: playerManager.state.isGenerating
                )
                .frame(height: 72)
                .padding(.horizontal)

                Divider()

                // Audio levels (isolated @Observable telemetry observer)
                AudioLevelsSection(telemetry: playerManager.telemetry)

                // Performance metrics (isolated @Observable telemetry observer)
                PerformanceSection(telemetry: playerManager.telemetry)

                // Live 40 ms Audio-to-MIDI Bridge (music-specializer WebSocket + CoreMIDI)
                Divider()
                EarBridgeSection(
                    earBridge: playerManager.earBridge,
                    midiSourceNames: playerManager.state.midiSourceNames
                )
            }
            .padding(.bottom, 20)
            .frame(maxWidth: 900)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Magenta RealTime")
        // Unmodified Spacebar toggles playback only when the prompt TextField is not focused
        .onKeyPress(.space) {
            guard !isPromptFocused, playerManager.isModelLoaded, !playerManager.isLoadingModel else {
                return .ignored
            }
            playerManager.smartToggle()
            return .handled
        }
        // Async launch bootstrap — keeps first frame instant (quick-bounce safe)
        .task {
            downloader.onComplete = { [weak playerManager] path in
                playerManager?.loadModel(at: path)
                showingDownload = false
            }
            await playerManager.bootstrap()
        }
        .errorAlert($playerManager.error)
        .sheet(isPresented: $showingAbout) {
            AboutView(
                version: playerManager.appVersion,
                modelDescription: playerManager.modelDescription
            )
        }
        .sheet(isPresented: $showingDownload) {
            DownloadModelSheet(downloader: downloader)
        }
    }
}

// MARK: - Isolated telemetry sub-views

private struct EarBridgeSection: View {
    @Bindable var earBridge: EarBridgeClient
    let midiSourceNames: [String]

    private var statusColor: Color {
        switch earBridge.status {
        case .connected: return .green
        case .connecting, .reconnecting: return .orange
        case .disconnected: return .secondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text("Ear Bridge (40 ms MIDI)")
                    .font(.headline)
                Text(earBridge.status.label)
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                if earBridge.eventsReceived > 0 {
                    Text("\(earBridge.eventsReceived) ev")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                }
                Button(earBridge.isEnabled ? "Disconnect" : "Connect") {
                    earBridge.toggle()
                }
                .controlSize(.small)
            }

            HStack(spacing: 8) {
                TextField("ws://127.0.0.1:8765", text: $earBridge.endpointURL)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.caption, design: .monospaced))
                    .disabled(earBridge.isEnabled)
                    .accessibilityLabel("Ear Bridge WebSocket URL")
                Text(earBridge.activeNotesDisplay)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(earBridge.activeNotes.isEmpty ? .secondary : .accentColor)
                    .frame(minWidth: 96, alignment: .trailing)
            }

            if let phrase = earBridge.lastPhraseSummary {
                Text("Last phrase: \(phrase)")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            if !midiSourceNames.isEmpty {
                Text("CoreMIDI: \(midiSourceNames.joined(separator: ", "))")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal)
    }
}

private struct AudioLevelsSection: View {
    var telemetry: TelemetryStore

    var body: some View {
        VStack(spacing: 8) {
            Text("Audio Levels")
                .font(.headline)
            HStack(spacing: 40) {
                ChannelLevel(
                    label: "L",
                    accessibilityTitle: "Left channel level",
                    value: telemetry.audioLevels.left,
                    color: .blue
                )
                ChannelLevel(
                    label: "R",
                    accessibilityTitle: "Right channel level",
                    value: telemetry.audioLevels.right,
                    color: .green
                )
            }
        }
        .padding(.horizontal)
    }
}

private struct PerformanceSection: View {
    var telemetry: TelemetryStore

    var body: some View {
        if let metrics = telemetry.metrics {
            Divider()
            VStack(spacing: 8) {
                Text("Performance")
                    .font(.headline)
                HStack(spacing: 40) {
                    MetricCell(
                        label: "Frame Time",
                        value: String(format: "%.1f ms", metrics.transformerMs)
                    )
                    MetricCell(
                        label: "Buffer",
                        value: "\(metrics.bufferAvailable) / \(metrics.bufferCapacity)"
                    )
                    MetricCell(
                        label: "Dropped",
                        value: "\(metrics.droppedFrames)"
                    )
                }
            }
            .padding(.horizontal)
        }
    }
}

struct ChannelLevel: View {
    let label: String
    var accessibilityTitle: String?
    let value: Float   // 0.0 – 1.0 linear amplitude
    let color: Color

    private var dBFS: Float {
        value > 0 ? 20 * log10(value) : -Float.infinity
    }

    private var displayValue: String {
        value > 0 ? String(format: "%.1f dB", dBFS) : "–∞ dB"
    }

    var body: some View {
        VStack(spacing: 4) {
            Text(label).font(.caption).foregroundColor(.secondary)
            Text(displayValue)
                .font(.system(.title2, design: .monospaced))
                .fontWeight(.bold)
                .foregroundColor(color)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityTitle ?? "Channel \(label)")
        .accessibilityValue(displayValue)
    }
}

struct MetricCell: View {
    let label: String
    let value: String

    var body: some View {
        VStack(spacing: 4) {
            Text(label).font(.caption).foregroundColor(.secondary)
            Text(value)
                .font(.system(.body, design: .monospaced))
                .fontWeight(.semibold)
        }
        .accessibilityElement(children: .combine)
    }
}

#Preview {
    PlayerView(
        playerManager: PlayerManager(),
        downloader: ModelDownloader(),
        showingAbout: .constant(false),
        showingDownload: .constant(false)
    )
}

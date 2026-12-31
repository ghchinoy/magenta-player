import SwiftUI

struct PlayerView: View {
    @Bindable var playerManager: PlayerManager
    var downloader: ModelDownloader
    @Bindable var voiceTranscriber: VoiceMemoTranscriber
    @Bindable var liveMicBridge: LiveMicMIDIBridge
    @Binding var showingAbout: Bool
    @Binding var showingDownload: Bool
    @FocusState private var isPromptFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var showEarBridge = false

    var body: some View {
        ScrollView {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 20) {
                    synthEngineColumn
                        .frame(minWidth: 380, maxWidth: .infinity, alignment: .topLeading)
                    Divider()
                    musicianEarColumn
                        .frame(minWidth: 380, maxWidth: .infinity, alignment: .topLeading)
                }
                .frame(minWidth: 820)

                VStack(alignment: .leading, spacing: 20) {
                    synthEngineColumn
                    Divider()
                    musicianEarColumn
                }
            }
            .padding(20)
            .frame(maxWidth: 1120)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Magenta RealTime")
        .navigationSubtitle(playerManager.modelDescription)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    ModelFilePicker.present { path in
                        playerManager.loadModel(at: path)
                    }
                } label: {
                    Label("Load Model", systemImage: "folder.badge.plus")
                }
                .disabled(playerManager.isLoadingModel)
                .help("Load a Magenta RealTime model (⌘O)")

                Button {
                    showingDownload = true
                } label: {
                    Label("Download Models", systemImage: "icloud.and.arrow.down")
                }
                .disabled(playerManager.isLoadingModel)
                .help("Download MRT2 synthesis weights & Music Theory LoRA from Hugging Face (⇧⌘D)")

                Button {
                    voiceTranscriber.pickAndTranscribe()
                } label: {
                    Label("Transcribe", systemImage: "waveform.and.magnifyingglass")
                }
                .disabled(voiceTranscriber.isTranscribing)
                .help("Transcribe a Voice Memo to MIDI & MusicXML (⇧⌘T)")

                Button {
                    liveMicBridge.toggle()
                } label: {
                    Label(
                        liveMicBridge.isRunning ? "Stop Mic MIDI" : "Mic → MIDI",
                        systemImage: liveMicBridge.isRunning ? "mic.fill" : "mic"
                    )
                }
                .tint(liveMicBridge.isRunning ? .red : nil)
                .help("Toggle Live Mic → CoreMIDI virtual port (⇧⌘L)")
            }
        }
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
            let manager = playerManager
            downloader.onComplete = { [weak manager] path in
                manager?.loadModel(at: path)
                showingDownload = false
            }
            await manager.bootstrap()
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

    // MARK: - Left Column: Synth & Jam Engine

    private var synthEngineColumn: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Single-source model status banner (eliminates duplicate spinners)
            if playerManager.isLoadingModel {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityHidden(true)
                    Text("Loading assets & compiling MLX graph…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
            } else if !playerManager.isModelLoaded {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("Load or download an MRT2 model to start real-time generation.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Download…") {
                        showingDownload = true
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
            }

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

            // Transport bar — single primary prominent CTA (Play/Pause)
            HStack(spacing: 10) {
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

                Spacer()
            }
            .animation(.easeOut(duration: 0.15), value: playerManager.state.isPlaying)
            .animation(.easeOut(duration: 0.15), value: playerManager.state.isPaused)

            // Prompt Strength — cfg_musiccoca (targeted setter; never re-encodes prompt)
            PromptStrengthSlider(
                value: $playerManager.parameters.cfgmusiccoca,
                onChange: { playerManager.setCfgMusicCoCa(playerManager.parameters.cfgmusiccoca) }
            )

            // Volume and mute
            VolumeRow(
                volume: $playerManager.parameters.volume,
                muted: $playerManager.parameters.mute,
                onVolumeChange: { playerManager.setVolume(playerManager.parameters.volume) },
                onMuteToggle: { playerManager.setMute(playerManager.parameters.mute) }
            )

            // Advanced guidance — cfg_notes / cfg_drums (targeted setters)
            AdvancedGuidanceSection(
                cfgNotes: $playerManager.parameters.cfgnotes,
                cfgDrums: $playerManager.parameters.cfgdrums,
                onNotesChange: { playerManager.setCfgNotes(playerManager.parameters.cfgnotes) },
                onDrumsChange: { playerManager.setCfgDrums(playerManager.parameters.cfgdrums) }
            )

            // Compact waveform + inline stereo dBFS & performance telemetry
            VStack(alignment: .leading, spacing: 8) {
                StereoTelemetryStrip(telemetry: playerManager.telemetry)
                WaveformView(
                    waveform: playerManager.waveform,
                    isPlaying: playerManager.state.isGenerating
                )
                .frame(height: 84)
            }
        }
    }

    // MARK: - Right Column: Musician-Creator Ear

    private var musicianEarColumn: some View {
        VStack(alignment: .leading, spacing: 16) {
            VoiceMemoPanelView(transcriber: voiceTranscriber) { suggestedPrompt in
                playerManager.parameters.textPrompt = suggestedPrompt
                playerManager.setTextPrompt(suggestedPrompt, immediate: true)
            }

            Divider()

            LiveMicSection(
                liveMicBridge: liveMicBridge,
                isWindowActive: controlActiveState != .inactive
            )

            Divider()

            DisclosureGroup(isExpanded: $showEarBridge) {
                EarBridgeSection(
                    earBridge: playerManager.earBridge,
                    midiSourceNames: playerManager.state.midiSourceNames,
                    isWindowActive: controlActiveState != .inactive
                )
                .padding(.top, 8)
            } label: {
                HStack(spacing: 6) {
                    Label("WebSocket Ear Bridge", systemImage: "dot.radiowaves.left.and.right")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Text(playerManager.earBridge.status.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - Isolated telemetry & bridge sub-views

private struct StereoTelemetryStrip: View {
    var telemetry: TelemetryStore

    var body: some View {
        HStack(spacing: 14) {
            Text("Output Monitor")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer()
            ChannelLevelPill(label: "L", value: telemetry.audioLevels.left, tint: .blue)
            ChannelLevelPill(label: "R", value: telemetry.audioLevels.right, tint: .green)
            if let metrics = telemetry.metrics {
                Text(String(format: "%.1f ms", metrics.transformerMs))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .help("Transformer frame time · Buffer \(metrics.bufferAvailable)/\(metrics.bufferCapacity) · Dropped \(metrics.droppedFrames)")
            }
        }
    }
}

private struct ChannelLevelPill: View {
    let label: String
    let value: Float
    let tint: Color

    private var displayValue: String {
        guard value > 0 else { return "–∞ dB" }
        return String(format: "%.1f dB", 20 * log10(value))
    }

    var body: some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(displayValue)
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(value > 0 ? tint : .secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label == "L" ? "Left channel level" : "Right channel level")
        .accessibilityValue(displayValue)
    }
}

private struct LiveMicSection: View {
    @Bindable var liveMicBridge: LiveMicMIDIBridge
    let isWindowActive: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: liveMicBridge.isRunning ? "mic.fill" : "mic.slash")
                    .foregroundStyle(liveMicBridge.isRunning && isWindowActive ? .red : .secondary)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Live Mic → CoreMIDI")
                        .font(.headline)
                    Text("DAW MIDI In: \(liveMicBridge.portName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    liveMicBridge.toggle()
                } label: {
                    Label(
                        liveMicBridge.isRunning ? "Stop Mic" : "Start Mic → MIDI",
                        systemImage: liveMicBridge.isRunning ? "stop.fill" : "mic.fill"
                    )
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .tint(liveMicBridge.isRunning ? .red : .accentColor)
            }

            HStack(spacing: 10) {
                ProgressView(value: Double(liveMicBridge.inputLevel), total: 1.0)
                    .progressViewStyle(.linear)
                    .frame(maxWidth: 160)
                    .accessibilityLabel("Microphone Input Level")
                Text(liveMicBridge.currentPitchLabel)
                    .font(.caption.monospaced().weight(.semibold))
                    .foregroundStyle(liveMicBridge.activeNote == nil || !isWindowActive ? Color.secondary : Color.accentColor)
                if liveMicBridge.notesEmitted > 0 {
                    Text("\(liveMicBridge.notesEmitted) notes")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Jam Magenta", isOn: $liveMicBridge.forwardToMagenta)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .help("Forward detected live mic MIDI notes into Magenta RealTime in addition to the CoreMIDI virtual port")
            }

            if let errorMessage = liveMicBridge.errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }
}

private struct EarBridgeSection: View {
    @Bindable var earBridge: EarBridgeClient
    let midiSourceNames: [String]
    let isWindowActive: Bool

    private var statusSymbol: String {
        switch earBridge.status {
        case .connected: return "checkmark.circle.fill"
        case .connecting, .reconnecting: return "arrow.triangle.2.circlepath"
        case .disconnected: return "bolt.slash.circle"
        }
    }

    private var statusColor: Color {
        guard isWindowActive else { return .secondary }
        switch earBridge.status {
        case .connected: return .green
        case .connecting, .reconnecting: return .orange
        case .disconnected: return .secondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: statusSymbol)
                    .foregroundStyle(statusColor)
                    .accessibilityHidden(true)
                Text(earBridge.status.label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                if earBridge.eventsReceived > 0 {
                    Text("\(earBridge.eventsReceived) ev")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(earBridge.isEnabled ? "Disconnect" : "Connect") {
                    earBridge.toggle()
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
            }

            HStack(spacing: 8) {
                TextField("ws://127.0.0.1:8765", text: $earBridge.endpointURL)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption.monospaced())
                    .disabled(earBridge.isEnabled)
                    .accessibilityLabel("Ear Bridge WebSocket URL")
                Text(earBridge.activeNotesDisplay)
                    .font(.caption.monospaced())
                    .foregroundStyle(earBridge.activeNotes.isEmpty || !isWindowActive ? Color.secondary : Color.accentColor)
                    .frame(minWidth: 72, alignment: .trailing)
            }

            if let phrase = earBridge.lastPhraseSummary {
                Text("Last phrase: \(phrase)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if !midiSourceNames.isEmpty {
                Text("CoreMIDI: \(midiSourceNames.joined(separator: ", "))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

#Preview {
    PlayerView(
        playerManager: PlayerManager(),
        downloader: ModelDownloader(),
        voiceTranscriber: VoiceMemoTranscriber(),
        liveMicBridge: LiveMicMIDIBridge(),
        showingAbout: .constant(false),
        showingDownload: .constant(false)
    )
    .frame(width: 980, height: 640)
}

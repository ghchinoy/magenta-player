import SwiftUI
import UniformTypeIdentifiers

struct PlayerView: View {
    @StateObject private var playerManager = PlayerManager()
    @StateObject private var downloader    = ModelDownloader()
    @State private var showingAbout    = false
    @State private var showingDownload = false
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
                            openModelPicker()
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

                // Audio levels (isolated telemetry observer)
                AudioLevelsSection(telemetry: playerManager.telemetry)

                // Performance metrics (isolated telemetry observer)
                PerformanceSection(telemetry: playerManager.telemetry)

                // MIDI sources (visible when connected)
                if !playerManager.state.midiSources.isEmpty {
                    Divider()
                    VStack(spacing: 4) {
                        Text("MIDI Sources").font(.headline)
                        ForEach(playerManager.state.midiSources, id: \.self) { _ in
                            Text("Connected MIDI Source")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.horizontal)
                }
            }
            .padding(.bottom, 20)
            .frame(maxWidth: 900)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Magenta RealTime")
        // Unmodified Spacebar toggles playback only when the prompt TextField is not focused
        .onKeyPress(.space) {
            guard !isPromptFocused, playerManager.isModelLoaded else { return .ignored }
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
        // Receive menu-bar commands
        .onReceive(NotificationCenter.default.publisher(for: .magentaLoadModel)) { _ in
            openModelPicker()
        }
        .onReceive(NotificationCenter.default.publisher(for: .magentaDownloadModel)) { _ in
            showingDownload = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .magentaTogglePlay)) { _ in
            playerManager.smartToggle()
        }
        .onReceive(NotificationCenter.default.publisher(for: .magentaStop)) { _ in
            playerManager.stop()
        }
        .onReceive(NotificationCenter.default.publisher(for: .magentaToggleMute)) { _ in
            playerManager.toggleMute()
        }
        .onReceive(NotificationCenter.default.publisher(for: .magentaResetContext)) { _ in
            playerManager.resetContext()
        }
        .onReceive(NotificationCenter.default.publisher(for: .magentaShowAbout)) { _ in
            showingAbout = true
        }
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

    private func openModelPicker() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        if let mlxfnType = UTType(filenameExtension: "mlxfn") {
            panel.allowedContentTypes = [mlxfnType, .folder]
        }
        panel.message = "Select a Magenta RealTime .mlxfn model file or model folder"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            let resolvedPath = Self.resolveModelFile(from: url)
            Task { @MainActor in
                playerManager.loadModel(at: resolvedPath)
            }
        }
    }

    /// If the user picks a folder containing an `.mlxfn` file, resolve the
    /// `.mlxfn` path automatically; otherwise return the selected path as-is.
    private static func resolveModelFile(from url: URL) -> String {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue,
           let items = try? FileManager.default.contentsOfDirectory(
               at: url, includingPropertiesForKeys: nil
           ),
           let mlxfn = items.first(where: { $0.pathExtension == "mlxfn" }) {
            return mlxfn.path
        }
        return url.path
    }
}

// MARK: - Isolated telemetry sub-views

private struct AudioLevelsSection: View {
    @ObservedObject var telemetry: TelemetryStore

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
    @ObservedObject var telemetry: TelemetryStore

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

// MARK: - Sub-views

struct MainPlaybackButton: View {
    let state: PlayerState
    var isEnabled: Bool = true
    let action: () -> Void
    @State private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var icon: String {
        if state.isPaused { return "play.circle.fill" }
        if state.isPlaying { return "pause.circle.fill" }
        return "play.circle.fill"
    }

    private var label: String {
        if state.isPaused { return "Resume" }
        if state.isPlaying { return "Pause" }
        return "Play"
    }

    private var backgroundColor: Color {
        guard isEnabled else { return Color.secondary.opacity(0.2) }
        if state.isPaused { return .green }
        if state.isPlaying { return .orange }
        return .green
    }

    private var helpText: String {
        guard isEnabled else { return "Load a model first (⌘O)" }
        if state.isPaused { return "Resume generation (⌘P or Space)" }
        if state.isPlaying { return "Pause — keeps context, silent (⌘P or Space)" }
        return "Start generation (⌘P or Space)"
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).font(.system(size: 28))
                Text(label).font(.title3).fontWeight(.semibold)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(backgroundColor)
            .foregroundColor(isEnabled ? .white : .secondary)
            .cornerRadius(10)
            .shadow(radius: isEnabled && isHovering ? 6 : isEnabled ? 3 : 0)
            .scaleEffect(!reduceMotion && isEnabled && isHovering ? 1.03 : 1.0)
            .animation(.easeOut(duration: 0.15), value: isHovering)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .onHover { isHovering = $0 }
        .accessibilityLabel(label)
        .accessibilityHint(helpText)
        .help(helpText)
    }
}

struct StopButton: View {
    let action: () -> Void
    @State private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "stop.circle.fill").font(.system(size: 22))
                Text("Stop").font(.body).fontWeight(.semibold)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.red)
            .foregroundColor(.white)
            .cornerRadius(10)
            .shadow(radius: isHovering ? 5 : 2)
            .scaleEffect(!reduceMotion && isHovering ? 1.03 : 1.0)
            .animation(.easeOut(duration: 0.15), value: isHovering)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityLabel("Stop")
        .accessibilityHint("Stop generation and clear audio context")
        .help("Stop generation and clear context (⌘.)")
    }
}

/// Small icon-only button, sized to sit inline with the model description
/// text under the header.
struct CompactIconButton: View {
    let systemImage: String
    let accessibilityLabel: String
    let help: String
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(isHovering ? .accentColor : .secondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
                .background(
                    Circle().fill(isHovering ? Color.secondary.opacity(0.15) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityLabel(accessibilityLabel)
        .help(help)
    }
}

// MARK: - Download Model sheet

private struct DownloadableModel: Identifiable {
    let id: String          // "mrt2_small" / "mrt2_base"
    let params: String
    let hardware: String
    let modelBytes: Int64   // combined .mlxfn + _state.safetensors
}

private let downloadableModels: [DownloadableModel] = [
    .init(id: "mrt2_small", params: "230 M params",
          hardware: "Any Apple Silicon", modelBytes: 464_331_548),
    .init(id: "mrt2_base", params: "2.4 B params",
          hardware: "M2 Max / M3 Max / M4 Max (real-time)", modelBytes: 2_788_354_715)
]

private let resourcesBytes: Int64 = 1_375_741_343   // musiccoca + spectrostream, one-time

@MainActor
private let byteFormatter: ByteCountFormatter = {
    let f = ByteCountFormatter()
    f.countStyle = .file
    return f
}()

struct DownloadModelSheet: View {
    @ObservedObject var downloader: ModelDownloader
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Text("Download a Model")
                .font(.title2).fontWeight(.bold)
                .padding(.top, 24)
            Text("From HuggingFace — google/magenta-realtime-2")
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.bottom, 20)

            if downloader.isDownloading {
                downloadingView
            } else {
                modelList
            }

            if let err = downloader.errorMessage {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundColor(.red)
                    .padding(.horizontal)
                    .padding(.bottom, 12)
            }

            Divider()
            HStack {
                if downloader.isDownloading {
                    Button("Cancel") { downloader.cancel() }
                        .keyboardShortcut(.cancelAction)
                } else {
                    Button("Close") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                Spacer()
            }
            .padding()
        }
        .frame(width: 440)
        .task {
            await downloader.refreshLocalStatus(modelIds: downloadableModels.map(\.id))
        }
    }

    private var modelList: some View {
        VStack(spacing: 12) {
            if !downloader.hasResources {
                let resSize = byteFormatter.string(fromByteCount: resourcesBytes)
                Label(
                    "First download also fetches \(resSize) of shared codec resources (one-time).",
                    systemImage: "info.circle"
                )
                .font(.footnote)
                .foregroundColor(.secondary)
                .padding(.horizontal)
            }

            ForEach(downloadableModels) { model in
                ModelDownloadRow(
                    model: model,
                    alreadyDownloaded: downloader.downloadedModels.contains(model.id),
                    onDownload: { downloader.startDownload(model: model.id) },
                    onLoad: {
                        downloader.onComplete?(downloader.modelPath(model.id))
                    }
                )
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 20)
    }

    private var downloadingView: some View {
        VStack(spacing: 12) {
            ProgressView(value: downloader.overallProgress)
                .progressViewStyle(.linear)
            HStack {
                Text(downloader.statusMessage)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text("\(Int(downloader.overallProgress * 100))%")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 20)
    }
}

private struct ModelDownloadRow: View {
    let model: DownloadableModel
    let alreadyDownloaded: Bool
    let onDownload: () -> Void
    let onLoad: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(model.id).font(.body).fontWeight(.semibold)
                    if alreadyDownloaded {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                            .font(.caption)
                            .accessibilityLabel("Downloaded")
                    }
                }
                Text("\(model.params) · \(model.hardware)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text(byteFormatter.string(fromByteCount: model.modelBytes))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Button(alreadyDownloaded ? "Load" : "Download") {
                alreadyDownloaded ? onLoad() : onDownload()
            }
            .buttonStyle(.borderedProminent)
            .tint(alreadyDownloaded ? .green : .indigo)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 12)
        .background(Color.secondary.opacity(0.08))
        .cornerRadius(8)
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
        HStack(spacing: 12) {
            // Mute toggle
            Button {
                muted.toggle()
                onMuteToggle()
            } label: {
                Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 16))
                    .foregroundColor(muted ? .red : .primary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(muted ? "Unmute audio" : "Mute audio")
            .help(muted ? "Unmute (⇧⌘M)" : "Mute (⇧⌘M)")

            // Volume slider
            Slider(
                value: Binding(
                    get: { Double(volume) },
                    set: { volume = Float($0); onVolumeChange() }
                ),
                in: Double(range.lowerBound)...Double(range.upperBound),
                step: 0.5
            ) {
                Text("Output Volume")
            }
            .labelsHidden()
            .accessibilityLabel("Output Volume")
            .accessibilityValue(muted ? "Muted" : formattedVolume)
            .tint(muted ? .secondary : .accentColor)
            .disabled(muted)

            // Value label
            Text(formattedVolume)
                .font(.caption.monospacedDigit())
                .foregroundColor(.secondary)
                .frame(width: 42, alignment: .trailing)
        }
        .padding(.horizontal)
        .opacity(muted ? 0.55 : 1.0)
        .animation(.easeOut(duration: 0.15), value: muted)
    }
}

// MARK: - Waveform visualiser

@MainActor
private final class WaveformScratch {
    var snapL = [Float](repeating: 0, count: WaveformBuffer.capacity)
    var snapR = [Float](repeating: 0, count: WaveformBuffer.capacity)
}

struct WaveformView: View {
    let waveform: WaveformBuffer
    let isPlaying: Bool
    @State private var scratch = WaveformScratch()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !isPlaying)) { context in
            Canvas { ctx, size in
                // Capture context.date to establish an explicit dependency on
                // the timeline tick.
                _ = context.date

                waveform.copySnapshot(intoL: &scratch.snapL, intoR: &scratch.snapR)
                let count = scratch.snapL.count
                guard count > 1 else { return }

                let w = size.width
                let h = size.height
                let midY = h * 0.5
                let amp  = midY * 0.9

                // Background
                ctx.fill(
                    Path(CGRect(origin: .zero, size: size)),
                    with: .color(Color(nsColor: .controlBackgroundColor).opacity(0.6))
                )

                func drawChannel(peaks: [Float], color: Color) {
                    var topLine = Path()
                    var fillPath = Path()
                    let denom = CGFloat(count - 1)
                    for i in 0 ..< count {
                        let x = CGFloat(i) / denom * w
                        let y = midY - CGFloat(peaks[i]) * amp
                        let pt = CGPoint(x: x, y: y)
                        if i == 0 {
                            topLine.move(to: pt)
                            fillPath.move(to: pt)
                        } else {
                            topLine.addLine(to: pt)
                            fillPath.addLine(to: pt)
                        }
                    }
                    for i in stride(from: count - 1, through: 0, by: -1) {
                        let x = CGFloat(i) / denom * w
                        let y = midY + CGFloat(peaks[i]) * amp
                        fillPath.addLine(to: CGPoint(x: x, y: y))
                    }
                    fillPath.closeSubpath()
                    ctx.fill(fillPath, with: .color(color.opacity(0.25)))
                    ctx.stroke(topLine, with: .color(color.opacity(0.8)), lineWidth: 1)
                }

                drawChannel(peaks: scratch.snapL, color: .blue)
                drawChannel(peaks: scratch.snapR, color: .green)

                // Centre line
                var centre = Path()
                centre.move(to: CGPoint(x: 0, y: midY))
                centre.addLine(to: CGPoint(x: w, y: midY))
                ctx.stroke(
                    centre,
                    with: .color(Color.secondary.opacity(0.2)),
                    lineWidth: 0.5
                )
            }
            .cornerRadius(8)
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.secondary.opacity(0.15), lineWidth: 1)
            )
            .opacity(isPlaying ? 1.0 : 0.35)
            .animation(.easeOut(duration: 0.3), value: isPlaying)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Stereo audio waveform")
            .accessibilityValue(isPlaying ? "Active" : "Idle")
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
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                Text(String(format: "%.1f", value))
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
                    .frame(width: 28, alignment: .trailing)
            }

            HStack(spacing: 8) {
                Text("Free")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Slider(
                    value: Binding(
                        get: { Double(value) },
                        set: { value = Float($0); onChange() }
                    ),
                    in: Double(range.lowerBound)...Double(range.upperBound),
                    step: 0.1
                ) {
                    Text("Prompt Strength")
                }
                .labelsHidden()
                .accessibilityLabel("Prompt Strength")
                .accessibilityValue(String(format: "%.1f", value))
                .tint(.accentColor)
                Text("Locked")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal)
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
            .padding(.top, 10)
        } label: {
            Label("Advanced Guidance", systemImage: "slider.horizontal.3")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(.horizontal)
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
                .foregroundColor(.secondary)
                .frame(width: 112, alignment: .leading)
            Slider(
                value: Binding(
                    get: { Double(value) },
                    set: { value = Float($0); onChange() }
                ),
                in: Double(range.lowerBound)...Double(range.upperBound),
                step: 0.1
            ) {
                Text(label)
            }
            .labelsHidden()
            .accessibilityLabel(label)
            .accessibilityValue(String(format: "%.1f", value))
            .tint(.accentColor)
            Text(String(format: "%.1f", value))
                .font(.caption.monospacedDigit())
                .foregroundColor(.secondary)
                .frame(width: 28, alignment: .trailing)
        }
    }
}

// MARK: - Reset Context button

struct ResetContextButton: View {
    let action: () -> Void
    @State private var isHovering = false
    @State private var didFlash = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            action()
            withAnimation(.easeOut(duration: 0.12)) { didFlash = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                withAnimation(.easeOut(duration: 0.2)) { didFlash = false }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 16, weight: .semibold))
                Text("Reset")
                    .font(.title3).fontWeight(.semibold)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(didFlash ? Color.orange : Color.secondary.opacity(isHovering ? 0.25 : 0.15))
            .foregroundColor(didFlash ? .white : .primary)
            .cornerRadius(10)
            .shadow(radius: isHovering ? 4 : 2)
            .scaleEffect(!reduceMotion && isHovering ? 1.03 : 1.0)
            .animation(.easeOut(duration: 0.15), value: isHovering)
            .animation(.easeOut(duration: 0.12), value: didFlash)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityLabel("Reset Context")
        .accessibilityHint("Re-anchors generation to the current style prompt")
        .help("Reset audio context — re-anchors generation to the current prompt (⌘R)")
    }
}

struct PromptField: View {
    @Binding var text: String
    var isFocused: FocusState<Bool>.Binding
    let onSubmit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Style Prompt", systemImage: "music.mic")
                .font(.caption)
                .foregroundColor(.secondary)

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
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear prompt")
                    .help("Clear prompt")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(nsColor: .textBackgroundColor))
            .cornerRadius(8)
            .overlay(
                RoundedRectangle(cornerRadius: 8)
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
        .padding(.horizontal)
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

// MARK: - About sheet

struct AboutView: View {
    let version: String
    let modelDescription: String
    @Environment(\.dismiss) private var dismiss

    // Cached once off-render-loop so body never hits disk on re-evaluation
    private static let cachedLogoImage: NSImage? = {
        if let img = NSImage(named: "about-logo") { return img }
        let dev = URL(fileURLWithPath: #file)
            .deletingLastPathComponent()          // Views/
            .deletingLastPathComponent()          // src/
            .deletingLastPathComponent()          // swift-player/
            .appendingPathComponent("Resources/about-logo.png")
        return NSImage(contentsOf: dev)
    }()

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if let img = Self.cachedLogoImage {
                    Image(nsImage: img)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 160, height: 160)
                        .cornerRadius(32)
                        .shadow(radius: 12)
                        .accessibilityLabel("Magenta Player logo")
                } else {
                    Image(systemName: "waveform.circle.fill")
                        .font(.system(size: 80))
                        .foregroundColor(.accentColor)
                        .accessibilityHidden(true)
                }
            }
            .padding(.top, 32)
            .padding(.bottom, 20)

            Text("Magenta Player")
                .font(.title).fontWeight(.bold)
            Text("Version \(version)")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .padding(.bottom, 12)

            Divider().padding(.horizontal, 40)

            VStack(spacing: 4) {
                Text("Loaded Model")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .textCase(.uppercase)
                    .tracking(0.8)
                Text(modelDescription)
                    .font(.body.monospacedDigit())
            }
            .padding(.vertical, 16)

            Divider().padding(.horizontal, 40)

            VStack(spacing: 8) {
                Link("magenta-realtime on GitHub",
                     destination: URL(string: "https://github.com/magenta/magenta-realtime")!)
                Link("Magenta RealTime 2 — Project Page",
                     destination: URL(string: "https://magenta.withgoogle.com/mrt2")!)
            }
            .font(.footnote)
            .padding(.vertical, 16)

            Button("Close") { dismiss() }
                .keyboardShortcut(.defaultAction)
                .padding(.bottom, 24)
        }
        .frame(width: 340)
    }
}

struct PlayerView_Previews: PreviewProvider {
    static var previews: some View {
        PlayerView()
    }
}

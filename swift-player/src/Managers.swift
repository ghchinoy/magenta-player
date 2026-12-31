import Foundation
import Observation
import os
import SwiftUI
import AVFoundation
import CoreMIDI
import MagentaBridge

private let audioEngineLogger = Logger(subsystem: "com.magenta.magenta-player", category: "AudioEngine")
private let playerManagerLogger = Logger(subsystem: "com.magenta.magenta-player", category: "PlayerManager")

// MARK: - Player errors

enum PlayerError: LocalizedError {
    case engineCreationFailed
    case assetsNotFound(resourcesDir: String)
    case modelLoadFailed(path: String)
    case notLoaded

    var errorDescription: String? {
        switch self {
        case .engineCreationFailed:
            return "Failed to create the Magenta inference engine."
        case .assetsNotFound(let dir):
            return """
            Shared model resources not found at:
              \(dir)
            Run the following command to download them:
              make mrt-init
            """
        case .modelLoadFailed(let path):
            return "Failed to load model at \(URL(fileURLWithPath: path).lastPathComponent)."
        case .notLoaded:
            return "No model loaded. Use File > Load Model… before playing."
        }
    }
}

// MARK: - Engine handle

/// Owns the opaque C MagentaEngineRef so it can be safely retained across
/// isolation boundaries (audio render block, background load tasks, metrics
/// timer). Callers retain `EngineHandle` strongly — never a bare
/// `MagentaEngineRef` — so the underlying C++ runner cannot be destroyed while
/// in use.
final class EngineHandle: @unchecked Sendable {
    let ref: MagentaEngineRef

    init?() {
        guard let created = magentart_create() else { return nil }
        ref = created
    }

    deinit {
        magentart_stop(ref)
        magentart_destroy(ref)
    }
}

// MARK: - Level tracker (lock-free atomic)

/// Holds the most-recent per-channel RMS level using C11/Clang release-acquire
/// 32-bit atomics (safe across the CoreAudio RT thread and UI telemetry timer
/// with zero locks and zero TSan data races).
final class LevelTracker: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<UInt32>

    init() {
        storage = UnsafeMutablePointer<UInt32>.allocate(capacity: 2)
        storage.initialize(repeating: 0, count: 2)
    }

    deinit {
        storage.deinitialize(count: 2)
        storage.deallocate()
    }

    var left: Float {
        get { Float(bitPattern: magentart_atomic_load_u32(storage)) }
        set { magentart_atomic_store_u32(storage, newValue.bitPattern) }
    }

    var right: Float {
        get { Float(bitPattern: magentart_atomic_load_u32(storage.advanced(by: 1))) }
        set { magentart_atomic_store_u32(storage.advanced(by: 1), newValue.bitPattern) }
    }
}

// MARK: - Waveform buffer (lock-free atomic, zero-alloc snapshots)

/// Lock-free circular buffer of peak-amplitude pairs written by the audio
/// render thread, read by the Canvas in WaveformView at 30 fps.
final class WaveformBuffer: @unchecked Sendable {
    static let capacity = 512        // display columns of rolling history
    static let samplesPerPush = 8    // peaks pushed per render callback

    private let peaksL: UnsafeMutablePointer<UInt32>
    private let peaksR: UnsafeMutablePointer<UInt32>
    private let headStorage: UnsafeMutablePointer<UInt32>

    init() {
        peaksL = UnsafeMutablePointer<UInt32>.allocate(capacity: Self.capacity)
        peaksL.initialize(repeating: 0, count: Self.capacity)
        peaksR = UnsafeMutablePointer<UInt32>.allocate(capacity: Self.capacity)
        peaksR.initialize(repeating: 0, count: Self.capacity)
        headStorage = UnsafeMutablePointer<UInt32>.allocate(capacity: 1)
        headStorage.initialize(to: 0)
    }

    deinit {
        peaksL.deinitialize(count: Self.capacity)
        peaksL.deallocate()
        peaksR.deinitialize(count: Self.capacity)
        peaksR.deallocate()
        headStorage.deinitialize(count: 1)
        headStorage.deallocate()
    }

    /// Push one peak pair. Call from the audio render thread (lock-free).
    func push(left: Float, right: Float) {
        let h = Int(magentart_atomic_load_u32(headStorage))
        magentart_atomic_store_u32(peaksL.advanced(by: h), left.bitPattern)
        magentart_atomic_store_u32(peaksR.advanced(by: h), right.bitPattern)
        let next = (h + 1) % Self.capacity
        magentart_atomic_store_u32(headStorage, UInt32(next))
    }

    /// Copy the buffer ordered oldest→newest into caller-owned arrays (reused
    /// across frames for zero per-frame allocations).
    func copySnapshot(intoL destL: inout [Float], intoR destR: inout [Float]) {
        if destL.count != Self.capacity { destL = [Float](repeating: 0, count: Self.capacity) }
        if destR.count != Self.capacity { destR = [Float](repeating: 0, count: Self.capacity) }
        let h = Int(magentart_atomic_load_u32(headStorage))
        for i in 0 ..< Self.capacity {
            let src = (h + i) % Self.capacity
            destL[i] = Float(bitPattern: magentart_atomic_load_u32(peaksL.advanced(by: src)))
            destR[i] = Float(bitPattern: magentart_atomic_load_u32(peaksR.advanced(by: src)))
        }
    }

    /// Convenience allocating snapshot (used by unit tests).
    func snapshot() -> (l: [Float], r: [Float]) {
        var l = [Float](repeating: 0, count: Self.capacity)
        var r = [Float](repeating: 0, count: Self.capacity)
        copySnapshot(intoL: &l, intoR: &r)
        return (l, r)
    }
}

// MARK: - TelemetryStore (@Observable, decoupled from PlayerManager)

@Observable
@MainActor
final class TelemetryStore {
    var audioLevels: (left: Float, right: Float) = (0.0, 0.0)
    var metrics: EngineMetrics?

    func update(levels: (left: Float, right: Float), metrics: EngineMetrics?) {
        self.audioLevels = levels
        self.metrics = metrics
    }

    func resetLevels() {
        self.audioLevels = (0.0, 0.0)
    }
}

// MARK: - Thread-safe lifecycle cancellable bag (Swift 6 nonisolated deinit safe)

private final class LifecycleBag: @unchecked Sendable {
    private let lock = NSLock()
    private var metricsTimer: DispatchSourceTimer?
    private var promptDebounceTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?

    func setMetricsTimer(_ timer: DispatchSourceTimer?) {
        lock.lock()
        let old = metricsTimer
        metricsTimer = timer
        lock.unlock()
        old?.cancel()
    }

    func setPromptDebounceTask(_ task: Task<Void, Never>?) {
        lock.lock()
        let old = promptDebounceTask
        promptDebounceTask = task
        lock.unlock()
        old?.cancel()
    }

    func setLoadTask(_ task: Task<Void, Never>?) {
        lock.lock()
        let old = loadTask
        loadTask = task
        lock.unlock()
        old?.cancel()
    }

    func cancelAll() {
        lock.lock()
        let timer = metricsTimer
        let prompt = promptDebounceTask
        let load = loadTask
        metricsTimer = nil
        promptDebounceTask = nil
        loadTask = nil
        lock.unlock()
        timer?.cancel()
        prompt?.cancel()
        load?.cancel()
    }

    deinit {
        cancelAll()
    }
}

// MARK: - AudioEngineManager

/// Owns the CoreAudio AVAudioEngine pipeline. Configured and started off the
/// main actor so launch-time HAL negotiation never blocks the first SwiftUI frame.
final class AudioEngineManager: @unchecked Sendable {
    private let lock = NSLock()
    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private var isStarted = false

    func configureAndStart(handle: EngineHandle?, levels: LevelTracker, waveform: WaveformBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard sourceNode == nil else {
            if !isStarted {
                do {
                    try engine.start()
                    isStarted = true
                } catch {
                    audioEngineLogger.error("Failed to restart audio engine: \(error.localizedDescription, privacy: .public)")
                }
            }
            return
        }

        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2) else {
            audioEngineLogger.error("Failed to create 48 kHz stereo AVAudioFormat.")
            return
        }

        let source = AVAudioSourceNode(format: format) { _, _, frameCount, outputData in
            let buffers = UnsafeMutableAudioBufferListPointer(outputData)
            guard buffers.count >= 2,
                  let pL = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let pR = buffers[1].mData?.assumingMemoryBound(to: Float.self) else {
                return noErr
            }
            let n = Int(frameCount)

            if let handle {
                magentart_read_audio_stereo(handle.ref, pL, pR, frameCount)
            } else {
                memset(pL, 0, n * MemoryLayout<Float>.size)
                memset(pR, 0, n * MemoryLayout<Float>.size)
            }

            var sumL: Float = 0
            var sumR: Float = 0
            for i in 0 ..< n {
                sumL += pL[i] * pL[i]
                sumR += pR[i] * pR[i]
            }
            levels.left  = n > 0 ? sqrtf(sumL / Float(n)) : 0
            levels.right = n > 0 ? sqrtf(sumR / Float(n)) : 0

            let pushCount = WaveformBuffer.samplesPerPush
            let chunkSize = max(1, n / pushCount)
            for c in 0 ..< pushCount {
                let start = c * chunkSize
                let end = min(start + chunkSize, n)
                var pkL: Float = 0
                var pkR: Float = 0
                for i in start ..< end {
                    pkL = max(pkL, abs(pL[i]))
                    pkR = max(pkR, abs(pR[i]))
                }
                waveform.push(left: pkL, right: pkR)
            }

            return noErr
        }

        sourceNode = source
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)

        do {
            try engine.start()
            isStarted = true
        } catch {
            audioEngineLogger.error("Failed to start audio engine: \(error.localizedDescription, privacy: .public)")
        }
    }

    func stopAndTeardown() {
        lock.lock()
        defer { lock.unlock() }
        if isStarted {
            engine.stop()
            isStarted = false
        }
        if let node = sourceNode {
            engine.detach(node)
            sourceNode = nil
        }
    }
}

// MARK: - PlayerManager (@Observable, Swift 6 concurrency-safe)

@Observable
@MainActor
final class PlayerManager {
    var state = PlayerState()
    var parameters = ParameterValues()
    var isModelLoaded = false
    var isLoadingModel = false
    var error: Error?

    let telemetry = TelemetryStore()
    let waveform = WaveformBuffer()
    let earBridge = EarBridgeClient()
    var activeMIDINotes: Set<UInt8> = []

    @ObservationIgnored private var handle: EngineHandle?
    @ObservationIgnored private let audioEngine = AudioEngineManager()
    @ObservationIgnored private let coreMIDI = CoreMIDIReceiver()
    @ObservationIgnored private let levels = LevelTracker()
    @ObservationIgnored private let lifecycle = LifecycleBag()
    @ObservationIgnored private var loadGeneration: UInt64 = 0
    @ObservationIgnored private var hasBootstrapped = false

    init() {
        // Lightweight init: defer C++ RealtimeRunner construction, CoreAudio
        // HAL startup, and FileManager checks off the main actor until after
        // the first SwiftUI frame renders (`bootstrap()`).
        wireEarBridgeCallbacks()
    }

    deinit {
        lifecycle.cancelAll()
        coreMIDI.stop()
        audioEngine.stopAndTeardown()
    }

    private func wireEarBridgeCallbacks() {
        earBridge.onNoteOn = { [weak self] note in
            self?.setNoteOn(note)
        }
        earBridge.onNoteOff = { [weak self] note in
            self?.setNoteOff(note)
        }
        earBridge.onAllNotesOff = { [weak self] in
            self?.allNotesOff()
        }
    }

    // MARK: - Async launch bootstrap (quick-bounce safe)

    func bootstrap() async {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true

        let engineHandle = await ensureEngineHandle()
        let audio = self.audioEngine
        let levels = self.levels
        let waveform = self.waveform

        await Task.detached(priority: .userInitiated) {
            audio.configureAndStart(handle: engineHandle, levels: levels, waveform: waveform)
        }.value

        startCoreMIDIListener()
        await restoreLastModel()
    }

    private func startCoreMIDIListener() {
        let (endpoints, names) = coreMIDI.start(
            onMessage: { [weak self] msg in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch msg {
                    case .noteOn(let note, _):
                        self.setNoteOn(note)
                    case .noteOff(let note):
                        self.setNoteOff(note)
                    case .allNotesOff:
                        self.allNotesOff()
                    default:
                        break
                    }
                }
            },
            onTopologyChanged: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.refreshMIDISources()
                }
            }
        )
        state.midiSources = endpoints
        state.midiSourceNames = names
    }

    func refreshMIDISources() {
        let (endpoints, names) = coreMIDI.refreshSources()
        state.midiSources = endpoints
        state.midiSourceNames = names
    }

    private func ensureEngineHandle() async -> EngineHandle? {
        if let existing = handle { return existing }
        let created = await Task.detached(priority: .userInitiated) {
            EngineHandle()
        }.value
        if created == nil {
            playerManagerLogger.warning("magentart_create() returned nil — engine unavailable.")
        }
        if handle == nil {
            handle = created
        }
        return handle
    }

    // MARK: - Load model

    /// Suffixed with `_mlx321` because `.mlxfn` exports are tied to the MLX
    /// version that produced them (magenta-realtime v3.0.0 uses MLX 0.32.1).
    private static let lastModelKey = "LastLoadedModelPath_mlx321"

    /// Walk up from the model file looking for a sibling `resources/` directory
    /// that actually contains the required MRT2 assets (`musiccoca/` +
    /// `spectrostream/decoder.safetensors`). Falls back to
    /// `~/Documents/Magenta/magenta-rt-v3/resources` (honoring `MAGENTA_HOME`),
    /// then legacy `magenta-rt-v2/resources` if present on disk.
    nonisolated static func resolveResourcesDir(for modelURL: URL) -> String {
        let fm = FileManager.default
        var dir = modelURL.deletingLastPathComponent()
        for _ in 0 ..< 5 {
            if ModelDownloader.checkResourcesExist(in: dir) {
                return dir.appendingPathComponent("resources").path
            }
            let parent = dir.deletingLastPathComponent()
            if parent == dir { break }
            dir = parent
        }
        if ModelDownloader.checkResourcesExist(in: ModelDownloader.magentaHome) {
            return ModelDownloader.magentaHome.appendingPathComponent("resources").path
        }
        if ModelDownloader.checkResourcesExist(in: ModelDownloader.legacyV2Home) {
            return ModelDownloader.legacyV2Home.appendingPathComponent("resources").path
        }
        var fallbackDir = modelURL.deletingLastPathComponent()
        for _ in 0 ..< 5 {
            let candidate = fallbackDir.appendingPathComponent("resources")
            if fm.fileExists(atPath: candidate.path) { return candidate.path }
            let parent = fallbackDir.deletingLastPathComponent()
            if parent == fallbackDir { break }
            fallbackDir = parent
        }
        return ModelDownloader.magentaHome.appendingPathComponent("resources").path
    }

    func loadModel(at path: String) {
        if state.isPlaying {
            stop()
        }

        loadGeneration &+= 1
        let generation = loadGeneration

        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        isLoadingModel = true
        isModelLoaded = false
        state.modelName = "Loading \(name)…"

        let task = Task { [weak self] in
            guard let self else { return }
            guard let engineHandle = await self.ensureEngineHandle() else {
                self.isLoadingModel = false
                self.state.modelName = "Not Loaded"
                self.error = PlayerError.engineCreationFailed
                return
            }

            let audio = self.audioEngine
            let levels = self.levels
            let waveform = self.waveform

            let outcome: Result<MagentaMetrics, PlayerError> = await Task.detached(priority: .userInitiated) {
                audio.configureAndStart(handle: engineHandle, levels: levels, waveform: waveform)
                let resourcesDir = Self.resolveResourcesDir(for: url)

                let assetsOk = magentart_init_assets(engineHandle.ref, resourcesDir)
                guard assetsOk else {
                    return .failure(.assetsNotFound(resourcesDir: resourcesDir))
                }

                let modelOk = magentart_load_model(engineHandle.ref, path)
                guard modelOk else {
                    return .failure(.modelLoadFailed(path: path))
                }

                return .success(magentart_get_metrics(engineHandle.ref))
            }.value

            guard self.loadGeneration == generation, !Task.isCancelled else { return }
            self.isLoadingModel = false

            switch outcome {
            case .success(let metrics):
                self.state.modelName = name
                self.telemetry.metrics = EngineMetrics(from: metrics)
                self.isModelLoaded = true
                self.applyParameters()
                self.stop()
                UserDefaults.standard.set(path, forKey: Self.lastModelKey)

            case .failure(let loadError):
                self.state.modelName = "Not Loaded"
                self.isModelLoaded = false
                self.error = loadError
                if case .modelLoadFailed = loadError {
                    UserDefaults.standard.removeObject(forKey: Self.lastModelKey)
                }
            }
        }
        lifecycle.setLoadTask(task)
    }

    func restoreLastModel() async {
        let key = Self.lastModelKey
        let savedPath: String? = await Task.detached(priority: .utility) {
            guard let path = UserDefaults.standard.string(forKey: key),
                  FileManager.default.fileExists(atPath: path) else { return nil }
            return path
        }.value
        if let savedPath {
            loadModel(at: savedPath)
        }
    }

    // MARK: - Playback control

    func play() {
        guard let engineHandle = handle else { error = PlayerError.engineCreationFailed; return }
        guard magentart_is_loaded(engineHandle.ref) else { error = PlayerError.notLoaded; return }

        state.isPlaying = true
        state.isPaused = false
        telemetry.metrics = nil

        magentart_reset_dropped_frames(engineHandle.ref)
        magentart_set_bypass(engineHandle.ref, true)
        magentart_trigger_reset(engineHandle.ref)
        magentart_start(engineHandle.ref)
        startMetricsTimer()

        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard let self, let currentHandle = self.handle,
                  self.state.isPlaying, !self.state.isPaused else { return }
            magentart_set_bypass(currentHandle.ref, false)
        }
    }

    func pause() {
        guard let engineHandle = handle, state.isPlaying, !state.isPaused else { return }
        state.isPaused = true
        magentart_set_bypass(engineHandle.ref, true)
    }

    func resume() {
        guard let engineHandle = handle, state.isPlaying, state.isPaused else { return }
        state.isPaused = false
        magentart_set_bypass(engineHandle.ref, false)
    }

    func stop() {
        guard let engineHandle = handle else { return }
        allNotesOff()
        magentart_stop(engineHandle.ref)
        magentart_set_bypass(engineHandle.ref, true)
        state.isPlaying = false
        state.isPaused = false
        stopMetricsTimer()
    }

    // MARK: - Live MIDI note conditioning (Ear Bridge WS + CoreMIDI)

    func setNoteOn(_ note: UInt8) {
        let clamped = min(note, 127)
        activeMIDINotes.insert(clamped)
        guard let ref = handle?.ref else { return }
        magentart_set_note_on(ref, Int32(clamped))
    }

    func setNoteOff(_ note: UInt8) {
        let clamped = min(note, 127)
        activeMIDINotes.remove(clamped)
        guard let ref = handle?.ref else { return }
        magentart_set_note_off(ref, Int32(clamped))
    }

    func allNotesOff() {
        let held = activeMIDINotes
        activeMIDINotes.removeAll()
        guard let ref = handle?.ref else { return }
        for note in held {
            magentart_set_note_off(ref, Int32(note))
        }
    }

    func smartToggle() {
        if !state.isPlaying {
            play()
        } else if state.isPaused {
            resume()
        } else {
            pause()
        }
    }

    var primaryTransportLabel: String {
        if state.isPaused { return "Resume" }
        if state.isPlaying { return "Pause" }
        return "Play"
    }

    // MARK: - Parameter forwarding

    func applyParameters() {
        guard let ref = handle?.ref else { return }
        magentart_set_temperature(ref, parameters.temperature)
        magentart_set_top_k(ref, Int32(parameters.topk))
        magentart_set_volume_db(ref, parameters.volume)
        magentart_set_mute(ref, parameters.mute)
        magentart_set_midi_gate_enabled(ref, parameters.midigate)
        magentart_set_buffer_size(ref, UInt32(parameters.buffersize))
        magentart_set_text_prompt(ref, parameters.textPrompt)
        magentart_set_cfg_musiccoca(ref, parameters.cfgmusiccoca)
        magentart_set_cfg_notes(ref, parameters.cfgnotes)
        magentart_set_cfg_drums(ref, parameters.cfgdrums)
    }

    func setCfgMusicCoCa(_ value: Float) {
        parameters.cfgmusiccoca = value
        guard let ref = handle?.ref else { return }
        magentart_set_cfg_musiccoca(ref, value)
    }

    func setCfgNotes(_ value: Float) {
        parameters.cfgnotes = value
        guard let ref = handle?.ref else { return }
        magentart_set_cfg_notes(ref, value)
    }

    func setCfgDrums(_ value: Float) {
        parameters.cfgdrums = value
        guard let ref = handle?.ref else { return }
        magentart_set_cfg_drums(ref, value)
    }

    var modelDescription: String {
        let name = state.modelName
        if name == "Not Loaded" || name.hasPrefix("Loading") { return name }
        if name.contains("small") { return "\(name)  ·  230 M params" }
        if name.contains("base") { return "\(name)  ·  2.4 B params" }
        return name
    }

    var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    func resetContext() {
        guard let ref = handle?.ref else { return }
        magentart_trigger_reset(ref)
    }

    func setVolume(_ db: Float) {
        parameters.volume = db
        guard let ref = handle?.ref else { return }
        magentart_set_volume_db(ref, db)
    }

    func setMute(_ muted: Bool) {
        parameters.mute = muted
        guard let ref = handle?.ref else { return }
        magentart_set_mute(ref, muted)
    }

    func toggleMute() {
        setMute(!parameters.mute)
    }

    func setTextPrompt(_ text: String, immediate: Bool = true) {
        if parameters.textPrompt != text {
            parameters.textPrompt = text
        }
        guard let engineHandle = handle else {
            lifecycle.setPromptDebounceTask(nil)
            return
        }

        if immediate {
            lifecycle.setPromptDebounceTask(nil)
            magentart_set_text_prompt(engineHandle.ref, text)
        } else {
            let task = Task {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled else { return }
                magentart_set_text_prompt(engineHandle.ref, text)
            }
            lifecycle.setPromptDebounceTask(task)
        }
    }

    // MARK: - Metrics polling

    private func startMetricsTimer() {
        guard let engineHandle = handle else {
            lifecycle.setMetricsTimer(nil)
            return
        }

        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now(), repeating: .milliseconds(200))

        let levels = self.levels
        let telemetry = self.telemetry

        timer.setEventHandler { [weak self] in
            let m = magentart_get_metrics(engineHandle.ref)
            let l = levels.left
            let r = levels.right
            Task { @MainActor [weak self] in
                guard let self, self.state.isPlaying else { return }
                telemetry.update(levels: (l, r), metrics: EngineMetrics(from: m))
            }
        }

        timer.resume()
        lifecycle.setMetricsTimer(timer)
    }

    private func stopMetricsTimer() {
        lifecycle.setMetricsTimer(nil)
        telemetry.resetLevels()
    }
}

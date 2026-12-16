import Foundation
import SwiftUI
import AVFoundation
import CoreMIDI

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
/// Uses fixed unmanaged storage + atomic loads/stores so Swift CoW/array races
/// cannot occur and Canvas snapshots perform zero heap allocations.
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

// MARK: - TelemetryStore (decoupled from PlayerManager to prevent full-tree redraws)

@MainActor
final class TelemetryStore: ObservableObject {
    @Published var audioLevels: (left: Float, right: Float) = (0.0, 0.0)
    @Published var metrics: EngineMetrics?

    func update(levels: (left: Float, right: Float), metrics: EngineMetrics?) {
        self.audioLevels = levels
        self.metrics = metrics
    }

    func resetLevels() {
        self.audioLevels = (0.0, 0.0)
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
                    print("[AudioEngineManager] Failed to restart: \(error)")
                }
            }
            return
        }

        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2) else {
            print("[AudioEngineManager] Failed to create 48 kHz stereo AVAudioFormat.")
            return
        }

        // Strongly capture `handle` (never raw MagentaEngineRef) so the C++
        // engine cannot be destroyed while CoreAudio is executing this block.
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

            // RMS for level meters — atomic store, lock-free
            var sumL: Float = 0
            var sumR: Float = 0
            for i in 0 ..< n {
                sumL += pL[i] * pL[i]
                sumR += pR[i] * pR[i]
            }
            levels.left  = n > 0 ? sqrtf(sumL / Float(n)) : 0
            levels.right = n > 0 ? sqrtf(sumR / Float(n)) : 0

            // Waveform buffer — push one peak per chunk of ~64 samples.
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
            print("[AudioEngineManager] Failed to start: \(error)")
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

// MARK: - PlayerManager

@MainActor
class PlayerManager: ObservableObject {
    @Published var state = PlayerState()
    @Published var parameters = ParameterValues()
    @Published var isModelLoaded = false
    @Published var isLoadingModel = false
    @Published var error: Error?

    let telemetry = TelemetryStore()
    let waveform = WaveformBuffer()

    private var handle: EngineHandle?
    private let audioEngine = AudioEngineManager()
    private let levels = LevelTracker()
    private var metricsTimer: DispatchSourceTimer?
    private var promptDebounceTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0
    private var hasBootstrapped = false

    init() {
        // Lightweight init: defer C++ RealtimeRunner construction, CoreAudio
        // HAL startup, and FileManager checks off the main actor until after
        // the first SwiftUI frame renders (`bootstrap()`).
    }

    deinit {
        metricsTimer?.cancel()
        promptDebounceTask?.cancel()
        loadTask?.cancel()
        audioEngine.stopAndTeardown()
    }

    // MARK: - Async launch bootstrap (quick-bounce safe)

    /// Initializes the C++ engine, starts AVAudioEngine, and restores the last
    /// model off the main actor so the first SwiftUI frame renders immediately.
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

        await restoreLastModel()
    }

    private func ensureEngineHandle() async -> EngineHandle? {
        if let existing = handle { return existing }
        let created = await Task.detached(priority: .userInitiated) {
            EngineHandle()
        }.value
        if created == nil {
            print("[PlayerManager] WARNING: magentart_create() returned nil — engine unavailable.")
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
        // Fallback: accept a sibling `resources/` dir even if partial so error
        // messages point at the expected directory.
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
        // CRITICAL: stop the inference thread before reloading model weights.
        if state.isPlaying {
            stop()
        }

        loadGeneration &+= 1
        let generation = loadGeneration
        loadTask?.cancel()

        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        isLoadingModel = true
        isModelLoaded = false
        state.modelName = "Loading \(name)…"

        loadTask = Task { [weak self] in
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
                // load_model() auto-starts the inference thread; stop so engine
                // state matches UI state until the user presses Play.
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
    }

    /// Restore the last-loaded model path if it exists and is still valid on disk.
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

    /// Start fresh: clear context, prime ring buffer, begin generating.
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
            try? await Task.sleep(nanoseconds: 80_000_000)   // 2 × 40 ms frames
            guard let self, let currentHandle = self.handle,
                  self.state.isPlaying, !self.state.isPaused else { return }
            magentart_set_bypass(currentHandle.ref, false)
        }
    }

    /// Pause: bypass output, keep inference thread running, context intact.
    func pause() {
        guard let engineHandle = handle, state.isPlaying, !state.isPaused else { return }
        state.isPaused = true
        magentart_set_bypass(engineHandle.ref, true)
    }

    /// Resume from pause: unmute bypass, audio flows immediately.
    func resume() {
        guard let engineHandle = handle, state.isPlaying, state.isPaused else { return }
        state.isPaused = false
        magentart_set_bypass(engineHandle.ref, false)
    }

    /// Stop: halt inference thread, clear bypass, reset state.
    func stop() {
        guard let engineHandle = handle else { return }
        magentart_stop(engineHandle.ref)
        magentart_set_bypass(engineHandle.ref, true)
        state.isPlaying = false
        state.isPaused = false
        stopMetricsTimer()
    }

    /// Smart toggle: stopped → play, playing → pause, paused → resume.
    func smartToggle() {
        if !state.isPlaying {
            play()
        } else if state.isPaused {
            resume()
        } else {
            pause()
        }
    }

    // MARK: - Parameter forwarding

    /// Push all current ParameterValues to the engine (used after model load).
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

    /// Targeted CFG setters so slider drags never trigger redundant MusicCoCa
    /// text-prompt re-encoding.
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

    /// Human-readable model description derived from the loaded filename.
    var modelDescription: String {
        let name = state.modelName
        if name == "Not Loaded" || name.hasPrefix("Loading") { return name }
        if name.contains("small") { return "\(name)  ·  230 M params" }
        if name.contains("base") { return "\(name)  ·  2.4 B params" }
        return name
    }

    /// App version from Info.plist, or "dev" if not found.
    var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    /// Clear the audio context window and re-anchor to the current text prompt.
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

    /// Update the text style prompt live. Pass `immediate: false` while typing
    /// to debounce MusicCoCa TFLite encoding by 250 ms; pass `immediate: true`
    /// on submit or clear.
    func setTextPrompt(_ text: String, immediate: Bool = true) {
        if parameters.textPrompt != text {
            parameters.textPrompt = text
        }
        promptDebounceTask?.cancel()
        guard let engineHandle = handle else { return }

        if immediate {
            magentart_set_text_prompt(engineHandle.ref, text)
        } else {
            promptDebounceTask = Task {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled else { return }
                magentart_set_text_prompt(engineHandle.ref, text)
            }
        }
    }

    // MARK: - Metrics polling

    private func startMetricsTimer() {
        metricsTimer?.cancel()
        guard let engineHandle = handle else { return }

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
        metricsTimer = timer
    }

    private func stopMetricsTimer() {
        metricsTimer?.cancel()
        metricsTimer = nil
        telemetry.resetLevels()
    }
}

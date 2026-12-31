import Accelerate
import AVFoundation
import CoreMIDI
import Foundation
import Observation

// MARK: - Native Swift YIN Sub-Cent Pitch Detector

struct PitchEstimate: Sendable, Equatable {
    let frequencyHz: Double
    let midiNote: UInt8
    let centsOffset: Double
    let confidence: Double
    let rms: Float

    var displayLabel: String {
        let sign = centsOffset >= 0 ? "+" : ""
        return "\(midiNoteDisplayName(midiNote)) (\(sign)\(Int(centsOffset.rounded()))¢)"
    }
}

/// Pure-Swift YIN pitch detector tuned for 40 ms monophonic voice & acoustic instruments.
struct YINPitchDetector: Sendable {
    let minFrequencyHz: Double
    let maxFrequencyHz: Double
    let cmndfThreshold: Double
    let rmsGate: Float

    init(
        minFrequencyHz: Double = 65.0,
        maxFrequencyHz: Double = 1046.5,
        cmndfThreshold: Double = 0.16,
        rmsGate: Float = 0.008
    ) {
        self.minFrequencyHz = minFrequencyHz
        self.maxFrequencyHz = maxFrequencyHz
        self.cmndfThreshold = cmndfThreshold
        self.rmsGate = rmsGate
    }

    func detect(samples: [Float], sampleRate: Double) -> PitchEstimate? {
        let count = samples.count
        guard count >= 256, sampleRate >= 8000 else { return nil }

        var rms: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(count))
        guard rms >= rmsGate else { return nil }

        let minLag = max(2, Int(floor(sampleRate / maxFrequencyHz)))
        let maxLag = min(count / 2 - 1, Int(ceil(sampleRate / minFrequencyHz)))
        guard maxLag > minLag else { return nil }

        let windowLen = count - maxLag
        guard windowLen >= 64 else { return nil }

        let cmndf = Self.computeCMNDF(samples: samples, maxLag: maxLag, windowLen: windowLen)
        guard let bestTau = findFirstMinimumLag(cmndf: cmndf, minLag: minLag, maxLag: maxLag) else {
            return nil
        }

        let refinedTau = Self.parabolicRefine(cmndf: cmndf, bestTau: bestTau, minLag: minLag, maxLag: maxLag)
        let freq = sampleRate / refinedTau
        guard freq >= minFrequencyHz && freq <= maxFrequencyHz else { return nil }

        let exactMIDI = 69.0 + 12.0 * log2(freq / 440.0)
        let roundedMIDI = Int(exactMIDI.rounded())
        guard roundedMIDI >= 0 && roundedMIDI <= 127 else { return nil }
        let cents = (exactMIDI - Double(roundedMIDI)) * 100.0
        let confidence = max(0.0, min(1.0, 1.0 - cmndf[bestTau]))

        return PitchEstimate(
            frequencyHz: freq,
            midiNote: UInt8(roundedMIDI),
            centsOffset: cents,
            confidence: confidence,
            rms: rms
        )
    }

    private static func computeCMNDF(samples: [Float], maxLag: Int, windowLen: Int) -> [Double] {
        var diff = [Double](repeating: 0.0, count: maxLag + 1)
        var scratch = [Float](repeating: 0.0, count: windowLen)
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for tau in 1 ... maxLag {
                vDSP_vsub(base.advanced(by: tau), 1, base, 1, &scratch, 1, vDSP_Length(windowLen))
                var energy: Float = 0
                vDSP_svesq(scratch, 1, &energy, vDSP_Length(windowLen))
                diff[tau] = Double(energy)
            }
        }

        var cmndf = [Double](repeating: 1.0, count: maxLag + 1)
        var runningSum = 0.0
        for tau in 1 ... maxLag {
            runningSum += diff[tau]
            cmndf[tau] = runningSum > 0 ? (diff[tau] * Double(tau) / runningSum) : 1.0
        }
        return cmndf
    }

    private func findFirstMinimumLag(cmndf: [Double], minLag: Int, maxLag: Int) -> Int? {
        for tau in minLag ... maxLag where cmndf[tau] < cmndfThreshold {
            var localLag = tau
            while localLag + 1 <= maxLag && cmndf[localLag + 1] < cmndf[localLag] {
                localLag += 1
            }
            return localLag
        }
        return nil
    }

    private static func parabolicRefine(cmndf: [Double], bestTau: Int, minLag: Int, maxLag: Int) -> Double {
        var refinedTau = Double(bestTau)
        guard bestTau > minLag && bestTau < maxLag else { return refinedTau }
        let prevVal = cmndf[bestTau - 1]
        let currVal = cmndf[bestTau]
        let nextVal = cmndf[bestTau + 1]
        let denom = 2.0 * (2.0 * currVal - nextVal - prevVal)
        if abs(denom) > 1e-9 {
            let delta = (nextVal - prevVal) / denom
            if abs(delta) <= 1.0 {
                refinedTau += delta
            }
        }
        return refinedTau
    }
}

// MARK: - Hysteresis Monophonic Note Tracker

enum TrackedMIDIAction: Sendable, Equatable {
    case noteOn(note: UInt8, velocity: UInt8)
    case noteOff(note: UInt8)
    case allNotesOff
}

/// Debounces raw 40 ms pitch frames into clean MIDI NoteOn/NoteOff transitions.
struct PitchNoteTracker: Sendable {
    let onsetConfirmFrames: Int
    let releaseConfirmFrames: Int

    private(set) var activeNote: UInt8?
    private var candidateNote: UInt8?
    private var candidateCount: Int = 0
    private var silentCount: Int = 0

    init(onsetConfirmFrames: Int = 2, releaseConfirmFrames: Int = 2) {
        self.onsetConfirmFrames = max(1, onsetConfirmFrames)
        self.releaseConfirmFrames = max(1, releaseConfirmFrames)
    }

    mutating func process(_ estimate: PitchEstimate?) -> [TrackedMIDIAction] {
        guard let est = estimate else {
            candidateNote = nil
            candidateCount = 0
            guard let current = activeNote else { return [] }
            silentCount += 1
            if silentCount >= releaseConfirmFrames {
                activeNote = nil
                silentCount = 0
                return [.noteOff(note: current)]
            }
            return []
        }

        silentCount = 0
        if est.midiNote == activeNote {
            candidateNote = nil
            candidateCount = 0
            return []
        }

        if est.midiNote == candidateNote {
            candidateCount += 1
        } else {
            candidateNote = est.midiNote
            candidateCount = 1
        }

        guard candidateCount >= onsetConfirmFrames else { return [] }

        var actions: [TrackedMIDIAction] = []
        if let prev = activeNote {
            actions.append(.noteOff(note: prev))
        }
        let vel = Self.velocity(fromRMS: est.rms)
        activeNote = est.midiNote
        candidateNote = nil
        candidateCount = 0
        actions.append(.noteOn(note: est.midiNote, velocity: vel))
        return actions
    }

    mutating func reset() -> [TrackedMIDIAction] {
        candidateNote = nil
        candidateCount = 0
        silentCount = 0
        if activeNote != nil {
            activeNote = nil
            return [.allNotesOff]
        }
        return [.allNotesOff]
    }

    private static func velocity(fromRMS rms: Float) -> UInt8 {
        let clamped = max(0.008, min(0.35, Double(rms)))
        let norm = (log10(clamped) - log10(0.008)) / (log10(0.35) - log10(0.008))
        let vel = Int((48.0 + norm * 72.0).rounded())
        return UInt8(max(40, min(120, vel)))
    }
}

// MARK: - macOS 14+ CoreMIDI Virtual Source ("Music Specializer Ear")

/// Publishes live MIDI 1.0 UMP Type 2 packets on a system-wide virtual CoreMIDI source
/// so Logic Pro, Ableton Live, GarageBand, Reaper, and MuseScore can receive notes directly.
final class CoreMIDIVirtualPublisher: @unchecked Sendable {
    static let defaultPortName = "Music Specializer Ear"

    private let lock = NSLock()
    private var clientRef: MIDIClientRef = 0
    private var sourceRef: MIDIEndpointRef = 0
    let portName: String

    init?(portName: String = CoreMIDIVirtualPublisher.defaultPortName) {
        self.portName = portName
        var client: MIDIClientRef = 0
        let cStatus = MIDIClientCreateWithBlock("MagentaPlayerLiveEar" as CFString, &client) { _ in }
        guard cStatus == noErr else { return nil }

        var source: MIDIEndpointRef = 0
        let sStatus = MIDISourceCreateWithProtocol(client, portName as CFString, ._1_0, &source)
        guard sStatus == noErr else {
            MIDIClientDispose(client)
            return nil
        }

        self.clientRef = client
        self.sourceRef = source
    }

    func send(_ action: TrackedMIDIAction, channel: UInt8 = 0) {
        let midiChannel = channel & 0x0F
        switch action {
        case .noteOn(let note, let velocity):
            sendUMP10(status: 0x90 | midiChannel, data1: note & 0x7F, data2: velocity & 0x7F)
        case .noteOff(let note):
            sendUMP10(status: 0x80 | midiChannel, data1: note & 0x7F, data2: 0)
        case .allNotesOff:
            sendUMP10(status: 0xB0 | midiChannel, data1: 123, data2: 0)
        }
    }

    private func sendUMP10(status: UInt8, data1: UInt8, data2: UInt8) {
        lock.lock()
        let endpoint = sourceRef
        lock.unlock()
        guard endpoint != 0 else { return }

        let word0: UInt32 = (0x2 << 28)
            | (UInt32(status) << 16)
            | (UInt32(data1) << 8)
            | UInt32(data2)

        var packetList = MIDIEventList()
        var packet = MIDIEventListInit(&packetList, ._1_0)
        let words: [UInt32] = [word0]
        packet = words.withUnsafeBufferPointer { buf in
            MIDIEventListAdd(&packetList, MemoryLayout<MIDIEventList>.size, packet, 0, 1, buf.baseAddress!)
        }
        _ = packet
        MIDIReceivedEventList(endpoint, &packetList)
    }

    func shutdown() {
        send(.allNotesOff)
        lock.lock()
        let source = sourceRef
        let client = clientRef
        sourceRef = 0
        clientRef = 0
        lock.unlock()

        if source != 0 {
            MIDIEndpointDispose(source)
        }
        if client != 0 {
            MIDIClientDispose(client)
        }
    }

    deinit {
        shutdown()
    }
}

// MARK: - Nonisolated AVAudioEngine capture session

private final class MicCaptureSession: @unchecked Sendable {
    private let lock = NSLock()
    private let engine = AVAudioEngine()
    private let detector = YINPitchDetector()
    private var tracker = PitchNoteTracker()
    private var publisher: CoreMIDIVirtualPublisher?
    private var isRunning = false

    func start(
        portName: String,
        onFrame: @escaping @Sendable (PitchEstimate?, Float, [TrackedMIDIAction]) -> Void
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !isRunning else { return }

        let pub = CoreMIDIVirtualPublisher(portName: portName)
        self.publisher = pub

        let inputNode = engine.inputNode
        let format = inputNode.inputFormat(forBus: 0)
        guard format.sampleRate > 0 && format.channelCount > 0 else {
            pub?.shutdown()
            self.publisher = nil
            throw NSError(
                domain: "LiveMicMIDIBridge",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "No active audio input device found."]
            )
        }

        let sampleRate = format.sampleRate
        inputNode.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            guard let self, let channelData = buffer.floatChannelData else { return }
            let frameCount = Int(buffer.frameLength)
            guard frameCount > 0 else { return }
            let samples = Array(UnsafeBufferPointer(start: channelData[0], count: frameCount))

            var rms: Float = 0
            vDSP_rmsqv(samples, 1, &rms, vDSP_Length(frameCount))
            let estimate = self.detector.detect(samples: samples, sampleRate: sampleRate)

            self.lock.lock()
            let actions = self.tracker.process(estimate)
            let activePub = self.publisher
            self.lock.unlock()

            for action in actions {
                activePub?.send(action)
            }
            onFrame(estimate, rms, actions)
        }

        engine.prepare()
        try engine.start()
        isRunning = true
    }

    func stop() -> [TrackedMIDIAction] {
        lock.lock()
        let wasRunning = isRunning
        isRunning = false
        let actions = tracker.reset()
        let pub = publisher
        publisher = nil
        lock.unlock()

        if wasRunning {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        for action in actions {
            pub?.send(action)
        }
        pub?.shutdown()
        return actions
    }

    deinit {
        _ = stop()
    }
}

// MARK: - LiveMicMIDIBridge (@Observable, @MainActor)

/// 1-click native macOS Live Mic → CoreMIDI Virtual Port ("Music Specializer Ear") bridge.
@Observable
@MainActor
final class LiveMicMIDIBridge {
    var isRunning: Bool = false
    var portName: String = CoreMIDIVirtualPublisher.defaultPortName
    var forwardToMagenta: Bool = true
    var currentPitchLabel: String = "Idle"
    var inputLevel: Float = 0.0
    var activeNote: UInt8?
    var notesEmitted: Int = 0
    var errorMessage: String?

    @ObservationIgnored var onNoteOn: (@MainActor (UInt8) -> Void)?
    @ObservationIgnored var onNoteOff: (@MainActor (UInt8) -> Void)?
    @ObservationIgnored var onAllNotesOff: (@MainActor () -> Void)?

    @ObservationIgnored private let session = MicCaptureSession()

    deinit {
        _ = session.stop()
    }

    func toggle() {
        if isRunning {
            stop()
        } else {
            Task { await start() }
        }
    }

    func start() async {
        guard !isRunning else { return }
        errorMessage = nil

        let granted = await requestMicrophonePermission()
        guard granted else {
            errorMessage = "Microphone access denied. Enable Magenta Player in System Settings → Privacy & Security → Microphone."
            return
        }

        do {
            try session.start(portName: portName) { [weak self] estimate, rms, actions in
                Task { @MainActor [weak self] in
                    self?.applyFrame(estimate: estimate, rms: rms, actions: actions)
                }
            }
            isRunning = true
            currentPitchLabel = "Listening…"
        } catch {
            errorMessage = error.localizedDescription
            isRunning = false
        }
    }

    func stop() {
        let cleanupActions = session.stop()
        isRunning = false
        inputLevel = 0.0
        activeNote = nil
        currentPitchLabel = "Idle"
        if forwardToMagenta {
            for action in cleanupActions where action == .allNotesOff {
                onAllNotesOff?()
            }
        }
    }

    private func applyFrame(estimate: PitchEstimate?, rms: Float, actions: [TrackedMIDIAction]) {
        guard isRunning else { return }
        inputLevel = min(1.0, rms * 6.0)
        if let est = estimate {
            currentPitchLabel = est.displayLabel
        } else if activeNote == nil {
            currentPitchLabel = "Listening…"
        }

        for action in actions {
            applyAction(action)
        }
    }

    private func applyAction(_ action: TrackedMIDIAction) {
        switch action {
        case .noteOn(let note, _):
            activeNote = note
            notesEmitted += 1
            if forwardToMagenta { onNoteOn?(note) }
        case .noteOff(let note):
            if activeNote == note { activeNote = nil }
            if forwardToMagenta { onNoteOff?(note) }
        case .allNotesOff:
            activeNote = nil
            if forwardToMagenta { onAllNotesOff?() }
        }
    }

    private func requestMicrophonePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }
}

import CoreMIDI
import Foundation
import Observation

// MARK: - Ear Bridge Wire Protocol (music-specializer ear/ws_bridge.py v1)

/// Normalized message decoded from `music-specializer`'s 40 ms WebSocket Audio-to-MIDI bridge.
enum EarBridgeMessage: Sendable, Equatable {
    case ready(protocolVersion: Int, midiPort: String)
    case subscribed(subscribers: Int)
    case noteOn(note: UInt8, velocity: UInt8)
    case noteOff(note: UInt8)
    case allNotesOff
    case phraseComplete(phraseId: String, noteCount: Int)
    case error(code: String, message: String)

    /// Parses a JSON text frame from `ear/ws_bridge.py` (`ws://127.0.0.1:8765`).
    static func parse(_ text: String) -> EarBridgeMessage? {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let msgType = obj["type"] as? String else {
            return nil
        }

        switch msgType {
        case "ready":
            let version = (obj["protocol_version"] as? NSNumber)?.intValue ?? 1
            let port = (obj["midi_port"] as? String) ?? "ws"
            return .ready(protocolVersion: version, midiPort: port)

        case "subscribed":
            let count = (obj["subscribers"] as? NSNumber)?.intValue ?? 1
            return .subscribed(subscribers: count)

        case "midi_event":
            guard let rawBytes = obj["midi_bytes"] as? [NSNumber], rawBytes.count >= 3 else {
                return nil
            }
            let status = UInt8(truncatingIfNeeded: rawBytes[0].intValue)
            let data1 = UInt8(truncatingIfNeeded: rawBytes[1].intValue) & 0x7F
            let data2 = UInt8(truncatingIfNeeded: rawBytes[2].intValue) & 0x7F
            return parseMIDI10Bytes(status: status, data1: data1, data2: data2)

        case "phrase_complete":
            let phraseId = (obj["phrase_id"] as? String) ?? "phrase"
            var noteCount = 0
            if let transcript = obj["transcript"] as? [String: Any],
               let notes = transcript["notes"] as? [Any] {
                noteCount = notes.count
            }
            return .phraseComplete(phraseId: phraseId, noteCount: noteCount)

        case "error":
            let code = (obj["code"] as? String) ?? "error"
            let message = (obj["message"] as? String) ?? ""
            return .error(code: code, message: message)

        default:
            return nil
        }
    }

    /// Decodes standard 3-byte MIDI 1.0 Channel Voice messages (used by both WebMIDI and CoreMIDI).
    static func parseMIDI10Bytes(status: UInt8, data1: UInt8, data2: UInt8) -> EarBridgeMessage? {
        let hi = status & 0xF0
        let d1 = data1 & 0x7F
        let d2 = data2 & 0x7F

        if hi == 0xB0 && (d1 == 120 || d1 == 123) {
            return .allNotesOff
        }
        if hi == 0x90 {
            return d2 > 0 ? .noteOn(note: d1, velocity: d2) : .noteOff(note: d1)
        }
        if hi == 0x80 {
            return .noteOff(note: d1)
        }
        return nil
    }
}

/// Formats a MIDI note number (0..127) as scientific pitch notation (C4 = 60).
func midiNoteDisplayName(_ note: UInt8) -> String {
    let names = ["C", "C#", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"]
    let pc = Int(note) % 12
    let octave = (Int(note) / 12) - 1
    return "\(names[pc])\(octave)"
}

// MARK: - Connection status

enum EarBridgeStatus: Sendable, Equatable {
    case disconnected
    case connecting
    case connected
    case reconnecting

    var label: String {
        switch self {
        case .disconnected: return "Off"
        case .connecting: return "Connecting…"
        case .connected: return "Connected"
        case .reconnecting: return "Reconnecting…"
        }
    }
}

// MARK: - Swift 6 nonisolated cancellation bag for WebSocket tasks

private final class EarBridgeTaskBag: @unchecked Sendable {
    private let lock = NSLock()
    private var receiveTask: Task<Void, Never>?
    private var socketTask: URLSessionWebSocketTask?

    func replace(receive: Task<Void, Never>?, socket: URLSessionWebSocketTask?) {
        lock.lock()
        let oldReceive = receiveTask
        let oldSocket = socketTask
        receiveTask = receive
        socketTask = socket
        lock.unlock()

        oldReceive?.cancel()
        oldSocket?.cancel(with: .goingAway, reason: nil)
    }

    func setSocket(_ socket: URLSessionWebSocketTask?) {
        lock.lock()
        let oldSocket = socketTask
        socketTask = socket
        lock.unlock()
        oldSocket?.cancel(with: .goingAway, reason: nil)
    }

    func cancelAll() {
        replace(receive: nil, socket: nil)
    }

    deinit {
        cancelAll()
    }
}

// MARK: - EarBridgeClient (@Observable, @MainActor)

/// Connects to `music-specializer`'s localhost 40 ms WebSocket Audio-to-MIDI
/// bridge (`ws://127.0.0.1:8765`), subscribes to live `midi_event` broadcasts,
/// and forwards NoteOn / NoteOff messages directly into MRT2.
@Observable
@MainActor
final class EarBridgeClient {
    var endpointURL: String = "ws://127.0.0.1:8765"
    var status: EarBridgeStatus = .disconnected
    var activeNotes: Set<UInt8> = []
    var eventsReceived: Int = 0
    var lastPhraseSummary: String?
    var lastError: String?

    var isEnabled: Bool { status != .disconnected }

    /// Sorted pitch names of currently held notes (e.g. "D4 F#4 A4").
    var activeNotesDisplay: String {
        if activeNotes.isEmpty {
            return status == .connected ? "Listening" : "Idle"
        }
        return activeNotes.sorted().prefix(8).map(midiNoteDisplayName).joined(separator: " ")
    }

    @ObservationIgnored var onNoteOn: (@MainActor (UInt8) -> Void)?
    @ObservationIgnored var onNoteOff: (@MainActor (UInt8) -> Void)?
    @ObservationIgnored var onAllNotesOff: (@MainActor () -> Void)?

    @ObservationIgnored private let bag = EarBridgeTaskBag()

    deinit {
        bag.cancelAll()
    }

    func connect(to rawURL: String? = nil) {
        if let rawURL {
            endpointURL = rawURL
        }
        let trimmed = endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "ws" || scheme == "wss" else {
            lastError = "Invalid WebSocket URL (expected ws://127.0.0.1:8765)"
            status = .disconnected
            return
        }

        lastError = nil
        status = .connecting

        let loopTask = Task { [weak self] in
            guard let self else { return }
            await self.runConnectionLoop(url: url)
        }
        bag.replace(receive: loopTask, socket: nil)
    }

    func disconnect() {
        bag.cancelAll()
        status = .disconnected
        releaseAllActiveNotes()
    }

    func toggle() {
        if isEnabled {
            disconnect()
        } else {
            connect()
        }
    }

    /// Applies one decoded `EarBridgeMessage` to observable state and note callbacks.
    func handleMessage(_ message: EarBridgeMessage) {
        switch message {
        case .ready, .subscribed:
            status = .connected
            lastError = nil

        case .noteOn(let note, _):
            activeNotes.insert(note)
            eventsReceived += 1
            onNoteOn?(note)

        case .noteOff(let note):
            activeNotes.remove(note)
            eventsReceived += 1
            onNoteOff?(note)

        case .allNotesOff:
            releaseAllActiveNotes()

        case .phraseComplete(let phraseId, let noteCount):
            lastPhraseSummary = "\(phraseId) (\(noteCount) notes)"
            releaseAllActiveNotes()

        case .error(_, let msg):
            lastError = msg
        }
    }

    private func releaseAllActiveNotes() {
        if !activeNotes.isEmpty {
            activeNotes.removeAll()
        }
        onAllNotesOff?()
    }

    private func runConnectionLoop(url: URL) async {
        while !Task.isCancelled {
            let wsTask = URLSession.shared.webSocketTask(with: url)
            bag.setSocket(wsTask)
            wsTask.resume()

            do {
                try await wsTask.send(.string(#"{"type":"subscribe"}"#))
                status = .connected
                lastError = nil

                while !Task.isCancelled {
                    let frame = try await wsTask.receive()
                    if case .string(let text) = frame,
                       let parsed = EarBridgeMessage.parse(text) {
                        handleMessage(parsed)
                    }
                }
            } catch {
                if Task.isCancelled { break }
                releaseAllActiveNotes()
                status = .reconnecting
                lastError = error.localizedDescription
            }

            bag.setSocket(nil)
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }
}

// MARK: - CoreMIDI Virtual Source Receiver (e.g. "Music Specializer Ear")

/// Listens to macOS CoreMIDI sources (including `music-specializer`'s virtual
/// `Music Specializer Ear` port) using non-deprecated macOS 14+ MIDI 1.0 UMP APIs.
final class CoreMIDIReceiver: @unchecked Sendable {
    private let lock = NSLock()
    private var clientRef: MIDIClientRef = 0
    private var inputPortRef: MIDIPortRef = 0
    private var connectedSources: Set<MIDIEndpointRef> = []

    /// Starts CoreMIDI listening and connects all currently available sources.
    /// Returns the discovered source endpoints and human-readable names.
    func start(
        onMessage: @escaping @Sendable (EarBridgeMessage) -> Void,
        onTopologyChanged: @escaping @Sendable () -> Void
    ) -> (endpoints: [MIDIEndpointRef], names: [String]) {
        lock.lock()
        defer { lock.unlock() }

        if clientRef == 0 {
            let status = MIDIClientCreateWithBlock("MagentaPlayerMIDI" as CFString, &clientRef) { notif in
                let msgID = notif.pointee.messageID
                if msgID == .msgSetupChanged || msgID == .msgObjectAdded || msgID == .msgObjectRemoved {
                    onTopologyChanged()
                }
            }
            if status != noErr {
                return ([], [])
            }
        }

        if inputPortRef == 0 {
            let portStatus = MIDIInputPortCreateWithProtocol(
                clientRef,
                "MagentaPlayerIn" as CFString,
                ._1_0,
                &inputPortRef
            ) { eventList, _ in
                Self.processUMPList(eventList, onMessage: onMessage)
            }
            if portStatus != noErr {
                return ([], [])
            }
        }

        return refreshSourcesLocked()
    }

    func refreshSources() -> (endpoints: [MIDIEndpointRef], names: [String]) {
        lock.lock()
        defer { lock.unlock() }
        guard inputPortRef != 0 else { return ([], []) }
        return refreshSourcesLocked()
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        for src in connectedSources {
            MIDIPortDisconnectSource(inputPortRef, src)
        }
        connectedSources.removeAll()
        if inputPortRef != 0 {
            MIDIPortDispose(inputPortRef)
            inputPortRef = 0
        }
        if clientRef != 0 {
            MIDIClientDispose(clientRef)
            clientRef = 0
        }
    }

    deinit {
        stop()
    }

    private func refreshSourcesLocked() -> (endpoints: [MIDIEndpointRef], names: [String]) {
        let count = MIDIGetNumberOfSources()
        var endpoints: [MIDIEndpointRef] = []
        var names: [String] = []

        for idx in 0 ..< count {
            let src = MIDIGetSource(idx)
            guard src != 0 else { continue }
            endpoints.append(src)
            names.append(Self.endpointDisplayName(src))
            if !connectedSources.contains(src) {
                if MIDIPortConnectSource(inputPortRef, src, nil) == noErr {
                    connectedSources.insert(src)
                }
            }
        }
        return (endpoints, names)
    }

    private static func endpointDisplayName(_ endpoint: MIDIEndpointRef) -> String {
        var unmanaged: Unmanaged<CFString>?
        if MIDIObjectGetStringProperty(endpoint, kMIDIPropertyDisplayName, &unmanaged) == noErr,
           let name = unmanaged?.takeRetainedValue() as String? {
            return name
        }
        if MIDIObjectGetStringProperty(endpoint, kMIDIPropertyName, &unmanaged) == noErr,
           let name = unmanaged?.takeRetainedValue() as String? {
            return name
        }
        return "MIDI Source"
    }

    private static func processUMPList(
        _ eventList: UnsafePointer<MIDIEventList>,
        onMessage: @Sendable (EarBridgeMessage) -> Void
    ) {
        let numPackets = Int(eventList.pointee.numPackets)
        guard numPackets > 0 else { return }

        var packetPtr = UnsafePointer<MIDIEventPacket>(
            OpaquePointer(UnsafeRawPointer(eventList).advanced(by: MemoryLayout<MIDIEventList>.offset(of: \.packet)!))
        )

        for _ in 0 ..< numPackets {
            let wordCount = Int(packetPtr.pointee.wordCount)
            withUnsafePointer(to: packetPtr.pointee.words) { wordsTuplePtr in
                let words = UnsafeRawPointer(wordsTuplePtr).assumingMemoryBound(to: UInt32.self)
                for wIdx in 0 ..< min(wordCount, 64) {
                    let word = words[wIdx]
                    let msgType = (word >> 28) & 0x0F
                    // UMP Type 2 = 32-bit MIDI 1.0 Channel Voice message
                    if msgType == 0x2 {
                        let status = UInt8((word >> 16) & 0xFF)
                        let d1 = UInt8((word >> 8) & 0xFF)
                        let d2 = UInt8(word & 0xFF)
                        if let msg = EarBridgeMessage.parseMIDI10Bytes(status: status, data1: d1, data2: d2) {
                            onMessage(msg)
                        }
                    }
                }
            }
            packetPtr = UnsafePointer(MIDIEventPacketNext(packetPtr))
        }
    }
}

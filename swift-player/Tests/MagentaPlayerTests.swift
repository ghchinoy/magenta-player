import XCTest

@testable import magenta_player

@MainActor
final class PlayerManagerTests: XCTestCase {
    var sut: PlayerManager!

    override func setUp() async throws {
        try await super.setUp()
        sut = PlayerManager()
    }

    override func tearDown() async throws {
        sut = nil
        try await super.tearDown()
    }

    func testInitialStateIsLightweightAndIdle() {
        XCTAssertFalse(sut.state.isPlaying)
        XCTAssertFalse(sut.state.isPaused)
        XCTAssertFalse(sut.state.isGenerating)
        XCTAssertFalse(sut.isModelLoaded)
        XCTAssertFalse(sut.isLoadingModel)
        XCTAssertEqual(sut.state.modelName, "Not Loaded")
        XCTAssertEqual(sut.modelDescription, "Not Loaded")
        XCTAssertNil(sut.telemetry.metrics)
    }

    func testModelDescriptionAnnotatesSmallAndBase() {
        sut.state.modelName = "mrt2_small.mlxfn"
        XCTAssertEqual(sut.modelDescription, "mrt2_small.mlxfn  ·  230 M params")

        sut.state.modelName = "mrt2_base.mlxfn"
        XCTAssertEqual(sut.modelDescription, "mrt2_base.mlxfn  ·  2.4 B params")

        sut.state.modelName = "Loading mrt2_small.mlxfn…"
        XCTAssertEqual(sut.modelDescription, "Loading mrt2_small.mlxfn…")
    }

    func testTargetedCfgAndVolumeSettersUpdateParameters() {
        sut.setCfgMusicCoCa(5.5)
        sut.setCfgNotes(2.2)
        sut.setCfgDrums(0.8)
        sut.setVolume(-6.0)
        sut.setMute(true)

        XCTAssertEqual(sut.parameters.cfgmusiccoca, 5.5, accuracy: 0.001)
        XCTAssertEqual(sut.parameters.cfgnotes, 2.2, accuracy: 0.001)
        XCTAssertEqual(sut.parameters.cfgdrums, 0.8, accuracy: 0.001)
        XCTAssertEqual(sut.parameters.volume, -6.0, accuracy: 0.001)
        XCTAssertTrue(sut.parameters.mute)

        sut.toggleMute()
        XCTAssertFalse(sut.parameters.mute)
    }

    func testSmartToggleWithoutEngineSetsErrorAndStaysIdle() {
        sut.smartToggle()
        XCTAssertFalse(sut.state.isPlaying)
        XCTAssertNotNil(sut.error)
    }

    func testWaveformBufferRingWrapAroundAndOrdering() {
        let buffer = WaveformBuffer()
        let totalPushes = WaveformBuffer.capacity + 10
        for idx in 0 ..< totalPushes {
            buffer.push(left: Float(idx), right: Float(idx) * 0.5)
        }
        let (snapL, snapR) = buffer.snapshot()
        XCTAssertEqual(snapL.count, WaveformBuffer.capacity)
        XCTAssertEqual(snapL.first ?? -1, 10.0, accuracy: 0.001)
        XCTAssertEqual(snapL.last ?? -1, Float(totalPushes - 1), accuracy: 0.001)
        XCTAssertEqual(snapR.last ?? -1, Float(totalPushes - 1) * 0.5, accuracy: 0.001)
    }

    func testLevelTrackerAtomicRoundTrip() {
        let tracker = LevelTracker()
        XCTAssertEqual(tracker.left, 0.0)
        XCTAssertEqual(tracker.right, 0.0)

        tracker.left = 0.42
        tracker.right = 0.84
        XCTAssertEqual(tracker.left, 0.42, accuracy: 0.0001)
        XCTAssertEqual(tracker.right, 0.84, accuracy: 0.0001)
    }

    func testEngineMetricsMemberwiseInit() {
        let metrics = EngineMetrics(
            transformerMs: 18.4,
            totalMs: 21.0,
            bufferAvailable: 4096,
            bufferCapacity: 8192,
            transportFlags: 0,
            droppedFrames: 2
        )
        XCTAssertEqual(metrics.transformerMs, 18.4, accuracy: 0.001)
        XCTAssertEqual(metrics.bufferAvailable, 4096)
        XCTAssertEqual(metrics.droppedFrames, 2)
    }

    func testResolveResourcesDirPrefersSiblingResourcesOverDefaults() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("magenta-player-test-\(UUID().uuidString)")
        let musiccoca = tmp.appendingPathComponent("resources/musiccoca")
        let spectrostream = tmp.appendingPathComponent("resources/spectrostream")
        let modelDir = tmp.appendingPathComponent("models/mrt2_small")
        try FileManager.default.createDirectory(at: musiccoca, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: spectrostream, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        FileManager.default.createFile(
            atPath: musiccoca.appendingPathComponent("music_encoder.tflite").path,
            contents: Data()
        )
        FileManager.default.createFile(
            atPath: spectrostream.appendingPathComponent("decoder.safetensors").path,
            contents: Data()
        )
        defer { try? FileManager.default.removeItem(at: tmp) }

        let modelURL = modelDir.appendingPathComponent("mrt2_small.mlxfn")
        let resolved = PlayerManager.resolveResourcesDir(for: modelURL)
        XCTAssertEqual(resolved, tmp.appendingPathComponent("resources").path)
    }

    func testEarBridgeParsesWebMIDIAndPhraseCompleteMessages() {
        let ready = EarBridgeMessage.parse(#"{"type":"ready","protocol_version":1,"midi_port":"Music Specializer Ear"}"#)
        XCTAssertEqual(ready, .ready(protocolVersion: 1, midiPort: "Music Specializer Ear"))

        let noteOn = EarBridgeMessage.parse(#"{"type":"midi_event","midi_bytes":[144,62,88]}"#)
        XCTAssertEqual(noteOn, .noteOn(note: 62, velocity: 88))

        let velZeroOff = EarBridgeMessage.parse(#"{"type":"midi_event","midi_bytes":[144,62,0]}"#)
        XCTAssertEqual(velZeroOff, .noteOff(note: 62))

        let explicitOff = EarBridgeMessage.parse(#"{"type":"midi_event","midi_bytes":[128,65,0]}"#)
        XCTAssertEqual(explicitOff, .noteOff(note: 65))

        let cc123 = EarBridgeMessage.parse(#"{"type":"midi_event","midi_bytes":[176,123,0]}"#)
        XCTAssertEqual(cc123, .allNotesOff)

        let phrase = EarBridgeMessage.parse(#"{"type":"phrase_complete","phrase_id":"take-1","transcript":{"notes":[{},{}]}}"#)
        XCTAssertEqual(phrase, .phraseComplete(phraseId: "take-1", noteCount: 2))

        XCTAssertNil(EarBridgeMessage.parse("not-json"))
    }

    func testEarBridgeClientDispatchesNoteEventsToPlayerManager() {
        sut.earBridge.handleMessage(.ready(protocolVersion: 1, midiPort: "null"))
        XCTAssertEqual(sut.earBridge.status, .connected)

        sut.earBridge.handleMessage(.noteOn(note: 62, velocity: 90))
        sut.earBridge.handleMessage(.noteOn(note: 66, velocity: 82))
        XCTAssertEqual(sut.activeMIDINotes, Set([62, 66]))
        XCTAssertEqual(sut.earBridge.activeNotesDisplay, "D4 F#4")
        XCTAssertEqual(sut.earBridge.eventsReceived, 2)

        sut.earBridge.handleMessage(.noteOff(note: 62))
        XCTAssertEqual(sut.activeMIDINotes, Set([66]))

        sut.earBridge.handleMessage(.allNotesOff)
        XCTAssertTrue(sut.activeMIDINotes.isEmpty)
        XCTAssertTrue(sut.earBridge.activeNotes.isEmpty)
    }
}

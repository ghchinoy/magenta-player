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
}

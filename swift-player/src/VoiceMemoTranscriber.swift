import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

// MARK: - Voice Memo Transcription Models (matches magenta-riff transcribe --json)

struct TranscriptionProposal: Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    let role: String
    let prompt: String
    let rationale: String
}

struct TranscriptionResult: Sendable, Equatable {
    let inputURL: URL
    let summary: String
    let keyOrMode: String
    let tonic: String
    let mode: String
    let meter: String
    let tempoBPM: Double
    let confidence: Double
    let backend: String
    let escalated: Bool
    let escalationReason: String
    let earPrefilter: String
    let earAppliedPrefilter: String
    let chords: [String]
    let noteCount: Int
    let midiURL: URL?
    let musicXMLURL: URL?
    let abcURL: URL?
    let planURL: URL?
    let proposals: [TranscriptionProposal]

    var displayKeyAndMode: String {
        if !tonic.isEmpty && !mode.isEmpty {
            let prettyMode = mode.replacingOccurrences(of: "_", with: " ").capitalized
            return "\(tonic) \(prettyMode)"
        }
        return keyOrMode.isEmpty ? "Unknown Key" : keyOrMode
    }

    var confidencePercent: Int {
        Int((max(0.0, min(1.0, confidence)) * 100.0).rounded())
    }

    /// Decodes the JSON stdout emitted by `magenta-riff transcribe <file> --json`.
    static func parse(jsonData: Data, fallbackInputURL: URL) throws -> TranscriptionResult {
        guard let root = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            throw TranscriberError.invalidOutput("Expected a JSON object from magenta-riff.")
        }

        let plan = (root["plan"] as? [String: Any]) ?? root
        let outputs = (root["outputs"] as? [String: Any]) ?? [:]
        let symbolic = (plan["symbolic"] as? [String: Any]) ?? [:]

        let inputPath = (root["input"] as? String) ?? fallbackInputURL.path
        let summary = (plan["summary"] as? String) ?? ""
        let keyOrMode = (plan["key_or_mode"] as? String) ?? ""
        let tonic = (symbolic["tonic"] as? String) ?? ""
        let mode = (symbolic["mode"] as? String) ?? ""
        let meter = (plan["meter"] as? String) ?? (symbolic["meter"] as? String) ?? "4/4"
        let tempoBPM = (plan["tempo_bpm"] as? NSNumber)?.doubleValue ?? 0.0
        let confidence = (plan["confidence"] as? NSNumber)?.doubleValue ?? 0.0
        let backend = (plan["backend"] as? String) ?? "local"
        let escalated = (plan["escalated"] as? Bool) ?? false
        let escalationReason = (plan["escalation_reason"] as? String) ?? ""
        let earPrefilter = (symbolic["ear_prefilter"] as? String) ?? "auto"
        let earAppliedPrefilter = (symbolic["ear_applied_prefilter"] as? String) ?? earPrefilter
        let chords = (symbolic["chords"] as? [String]) ?? []
        let noteCount = (symbolic["note_count"] as? NSNumber)?.intValue ?? 0

        func resolveOutputURL(_ key: String, fallbackKey: String? = nil) -> URL? {
            if let path = outputs[key] as? String, !path.isEmpty {
                return URL(fileURLWithPath: path)
            }
            if let fallbackKey, let path = symbolic[fallbackKey] as? String, !path.isEmpty {
                return URL(fileURLWithPath: path)
            }
            return nil
        }

        var proposals: [TranscriptionProposal] = []
        if let rawProposals = plan["proposals"] as? [[String: Any]] {
            for (idx, item) in rawProposals.enumerated() {
                let name = (item["name"] as? String) ?? "Riff \(idx + 1)"
                let role = (item["role"] as? String) ?? "other"
                let prompt = (item["prompt"] as? String) ?? ""
                let rationale = (item["rationale"] as? String) ?? ""
                proposals.append(
                    TranscriptionProposal(
                        id: "\(idx)-\(name)",
                        name: name,
                        role: role,
                        prompt: prompt,
                        rationale: rationale
                    )
                )
            }
        }

        return TranscriptionResult(
            inputURL: URL(fileURLWithPath: inputPath),
            summary: summary,
            keyOrMode: keyOrMode,
            tonic: tonic,
            mode: mode,
            meter: meter,
            tempoBPM: tempoBPM,
            confidence: confidence,
            backend: backend,
            escalated: escalated,
            escalationReason: escalationReason,
            earPrefilter: earPrefilter,
            earAppliedPrefilter: earAppliedPrefilter,
            chords: chords,
            noteCount: noteCount,
            midiURL: resolveOutputURL("midi", fallbackKey: "midi_path"),
            musicXMLURL: resolveOutputURL("musicxml", fallbackKey: "musicxml_path"),
            abcURL: resolveOutputURL("abc", fallbackKey: "abc_path"),
            planURL: resolveOutputURL("plan"),
            proposals: proposals
        )
    }
}

enum TranscriberError: LocalizedError {
    case binaryNotFound
    case unsupportedFile(String)
    case processFailed(exitCode: Int32, detail: String)
    case invalidOutput(String)

    var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            return "magenta-riff CLI was not found. Install via Homebrew (`brew install --HEAD magenta-riff`) or run `make build-riff`."
        case .unsupportedFile(let name):
            return "Unsupported audio or video file: \(name). Drop a .m4a, .wav, .mp3, .aiff, .flac, or .mp4 recording."
        case .processFailed(let code, let detail):
            return "Transcription failed (exit \(code)): \(detail)"
        case .invalidOutput(let msg):
            return "Could not parse transcription output: \(msg)"
        }
    }
}

enum TranscribeBackendOption: String, CaseIterable, Identifiable, Sendable {
    case auto
    case local
    case gemini

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "Auto (Local + Gemini)"
        case .local: return "Local Only"
        case .gemini: return "Gemini Cloud"
        }
    }
}

enum TranscribePrefilterOption: String, CaseIterable, Identifiable, Sendable {
    case auto
    case hpss
    case none

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "Auto HPSS"
        case .hpss: return "Always HPSS"
        case .none: return "Raw"
        }
    }
}

// MARK: - Nonisolated subprocess cancellation bag

private final class TranscriberProcessBag: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?

    func set(_ proc: Process?) {
        lock.lock()
        let old = process
        process = proc
        lock.unlock()
        if let old, old.isRunning {
            old.terminate()
        }
    }

    func cancel() {
        set(nil)
    }

    deinit {
        cancel()
    }
}

// MARK: - VoiceMemoTranscriber (@Observable, @MainActor)

@Observable
@MainActor
final class VoiceMemoTranscriber {
    static let supportedExtensions: Set<String> = [
        "m4a", "wav", "mp3", "aif", "aiff", "flac", "ogg", "aac", "mp4", "mov"
    ]

    var backend: TranscribeBackendOption = .auto
    var prefilter: TranscribePrefilterOption = .auto
    var isTranscribing: Bool = false
    var activeFileName: String?
    var lastResult: TranscriptionResult?
    var errorMessage: String?

    @ObservationIgnored private let bag = TranscriberProcessBag()

    deinit {
        bag.cancel()
    }

    /// Checks whether a dropped or chosen URL has a supported audio/video extension.
    static func isSupportedAudioFile(_ url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }

    /// Resolves the `magenta-riff` binary inside the .app bundle, Homebrew, or sibling repo.
    static func locateRiffBinary(
        bundleExecutableDir: URL? = Bundle.main.executableURL?.deletingLastPathComponent(),
        extraSearchPaths: [String] = []
    ) -> String? {
        let fm = FileManager.default
        var candidates: [String] = []

        if let dir = bundleExecutableDir {
            // Canonical macOS bundle layout: Contents/Helpers/magenta-riff
            candidates.append(dir.appendingPathComponent("../Helpers/magenta-riff").standardized.path)
            candidates.append(dir.appendingPathComponent("magenta-riff").path)
            // Monorepo dev builds inside swift-player/.build/
            candidates.append(dir.appendingPathComponent("../../../../riff-cli/bin/magenta-riff").standardized.path)
            candidates.append(dir.appendingPathComponent("../../../riff-cli/bin/magenta-riff").standardized.path)
        }
        candidates.append(contentsOf: extraSearchPaths)
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/magenta-riff",
            "/usr/local/bin/magenta-riff",
            NSHomeDirectory() + "/projects/magenta-player/riff-cli/bin/magenta-riff"
        ])

        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                candidates.append(String(dir) + "/magenta-riff")
            }
        }

        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    /// Presents a native macOS file picker for Voice Memos and audio/video clips.
    func pickAndTranscribe() {
        let panel = NSOpenPanel()
        panel.title = "Select Voice Memo or Audio Recording"
        panel.message = "Choose an audio or video recording (.m4a, .wav, .mp3, .aiff, .mp4) to transcribe to MIDI & MusicXML."
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [
            .audio,
            .mpeg4Audio,
            .wav,
            .mp3,
            .aiff,
            .movie,
            .mpeg4Movie
        ]
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                self.transcribe(url: url)
            }
        }
    }

    func cancel() {
        bag.cancel()
        isTranscribing = false
        activeFileName = nil
    }

    func transcribe(url: URL) {
        guard Self.isSupportedAudioFile(url) else {
            errorMessage = TranscriberError.unsupportedFile(url.lastPathComponent).localizedDescription
            return
        }
        guard let binary = Self.locateRiffBinary() else {
            errorMessage = TranscriberError.binaryNotFound.localizedDescription
            return
        }

        errorMessage = nil
        isTranscribing = true
        activeFileName = url.lastPathComponent

        let sessionRoot = Self.defaultSessionOutputDirectory(for: url)
        let runConfig = TranscribeProcessConfig(
            binaryPath: binary,
            inputURL: url,
            outDir: sessionRoot,
            backend: backend.rawValue,
            prefilter: prefilter.rawValue
        )
        let processBag = bag

        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try await Self.runTranscribeProcess(config: runConfig, bag: processBag)
                }.value

                self.lastResult = result
                self.isTranscribing = false
                self.activeFileName = nil
            } catch {
                self.errorMessage = error.localizedDescription
                self.isTranscribing = false
                self.activeFileName = nil
            }
        }
    }

    private static func defaultSessionOutputDirectory(for inputURL: URL) -> URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let stem = inputURL.deletingPathExtension().lastPathComponent
        let sanitized = stem.replacingOccurrences(of: " ", with: "-")
        let folder = base
            .appendingPathComponent("Magenta", isDirectory: true)
            .appendingPathComponent("Transcriptions", isDirectory: true)
            .appendingPathComponent(sanitized, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private struct TranscribeProcessConfig: Sendable {
        let binaryPath: String
        let inputURL: URL
        let outDir: URL
        let backend: String
        let prefilter: String
    }

    private nonisolated static func runTranscribeProcess(
        config: TranscribeProcessConfig,
        bag: TranscriberProcessBag
    ) async throws -> TranscriptionResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: config.binaryPath)
        proc.arguments = [
            "transcribe",
            config.inputURL.path,
            "--out-dir", config.outDir.path,
            "--backend", config.backend,
            "--prefilter", config.prefilter,
            "--json"
        ]

        // Ensure Homebrew binaries (ffmpeg/ffprobe/uv) are discoverable when launched from Finder/Dock.
        var env = ProcessInfo.processInfo.environment
        let currentPath = env["PATH"] ?? "/usr/bin:/bin"
        let homebrewPaths = "/opt/homebrew/bin:/usr/local/bin:\(NSHomeDirectory())/.local/bin"
        if !currentPath.contains("/opt/homebrew/bin") {
            env["PATH"] = "\(homebrewPaths):\(currentPath)"
        }
        proc.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        bag.set(proc)
        defer { bag.set(nil) }

        // Drain stdout and stderr concurrently to avoid 64 KB pipe buffer deadlocks,
        // and await termination asynchronously via terminationHandler instead of waitUntilExit().
        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stderrHandle = stderrPipe.fileHandleForReading

        let output: ProcessOutput = try await withCheckedThrowingContinuation { continuation in
            let readGroup = DispatchGroup()
            let collector = PipeDataCollector()

            proc.terminationHandler = { finishedProcess in
                readGroup.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                    let (stdoutBytes, stderrBytes) = collector.snapshot()
                    continuation.resume(returning: ProcessOutput(
                        terminationStatus: finishedProcess.terminationStatus,
                        stdout: stdoutBytes,
                        stderr: stderrBytes
                    ))
                }
            }

            do {
                try proc.run()
            } catch {
                proc.terminationHandler = nil
                continuation.resume(throwing: error)
                return
            }

            readGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                collector.setStdout(stdoutHandle.readDataToEndOfFile())
                readGroup.leave()
            }

            readGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                collector.setStderr(stderrHandle.readDataToEndOfFile())
                readGroup.leave()
            }
        }

        guard output.terminationStatus == 0 else {
            let errText = String(data: output.stderr, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "Unknown error"
            throw TranscriberError.processFailed(exitCode: output.terminationStatus, detail: errText)
        }

        // Trim any non-JSON preamble before the top-level object.
        var payload = output.stdout
        if let startIdx = payload.firstIndex(of: UInt8(ascii: "{")) {
            payload = payload[startIdx...]
        }
        return try TranscriptionResult.parse(jsonData: payload, fallbackInputURL: config.inputURL)
    }
}

private struct ProcessOutput: Sendable {
    let terminationStatus: Int32
    let stdout: Data
    let stderr: Data
}

private final class PipeDataCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var stdoutData = Data()
    private var stderrData = Data()

    func setStdout(_ data: Data) {
        lock.lock()
        stdoutData = data
        lock.unlock()
    }

    func setStderr(_ data: Data) {
        lock.lock()
        stderrData = data
        lock.unlock()
    }

    func snapshot() -> (Data, Data) {
        lock.lock()
        defer { lock.unlock() }
        return (stdoutData, stderrData)
    }
}

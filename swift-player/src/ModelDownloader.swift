import Foundation
import Observation

// ModelDownloader.swift
// ====================
// Downloads MRT2 model weights and shared codec resources directly from
// HuggingFace, without any Python or `mrt` CLI dependency.

/// One remote file entry from the HF tree API.
struct HFFile: Decodable, Sendable {
    let path: String
    let size: Int64
}

@Observable
@MainActor
final class ModelDownloader: NSObject {
    var isDownloading = false
    var currentFileName = ""
    var overallProgress: Double = 0     // 0...1 across all queued files
    var statusMessage = ""
    var errorMessage: String?
    private(set) var hasResources = false
    private(set) var downloadedModels: Set<String> = []

    /// Called once, with the local path to the downloaded .mlxfn file.
    @ObservationIgnored var onComplete: ((String) -> Void)?

    @ObservationIgnored private let repo = "google/magenta-realtime-2"
    /// Pin to the MLX 0.32.1 export tag (matches magenta-realtime v3.0.0).
    @ObservationIgnored private let revision = "mrt2-2.1.0"
    @ObservationIgnored private var queue: [HFFile] = []
    @ObservationIgnored private var completedBytes: Int64 = 0
    @ObservationIgnored private var totalBytes: Int64 = 0
    @ObservationIgnored private var currentModel = ""

    @ObservationIgnored private lazy var session: URLSession = URLSession(
        configuration: .default, delegate: self, delegateQueue: nil
    )

    /// Guards `pendingDestination`/`pendingFileSize`/`lastProgressUpdateTime`,
    /// which are written on the main actor and read from the URLSession
    /// delegate queue in `didFinishDownloadingTo` (which must move the temp
    /// file synchronously before returning).
    @ObservationIgnored private let stateLock = NSLock()
    @ObservationIgnored private nonisolated(unsafe) var pendingDestination: URL?
    @ObservationIgnored private nonisolated(unsafe) var pendingFileSize: Int64 = 0
    @ObservationIgnored private nonisolated(unsafe) var lastProgressUpdateTime: CFAbsoluteTime = 0

    nonisolated static var magentaHome: URL {
        if let env = ProcessInfo.processInfo.environment["MAGENTA_HOME"], !env.isEmpty {
            return URL(fileURLWithPath: env)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents/Magenta/magenta-rt-v3")
    }

    nonisolated static let legacyV2Home = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Documents/Magenta/magenta-rt-v2")

    // MARK: - Existence checks

    nonisolated static func checkResourcesExist(in baseDir: URL = magentaHome) -> Bool {
        let base = baseDir.appendingPathComponent("resources")
        return FileManager.default.fileExists(
            atPath: base.appendingPathComponent("musiccoca/music_encoder.tflite").path)
            && FileManager.default.fileExists(
            atPath: base.appendingPathComponent("spectrostream/decoder.safetensors").path)
    }

    nonisolated static func checkModelExists(_ name: String) -> Bool {
        FileManager.default.fileExists(
            atPath: magentaHome.appendingPathComponent("models/\(name)/\(name).mlxfn").path)
    }

    func resourcesExist() -> Bool {
        Self.checkResourcesExist(in: Self.magentaHome)
            || Self.checkResourcesExist(in: Self.legacyV2Home)
    }

    func modelExists(_ name: String) -> Bool {
        Self.checkModelExists(name)
    }

    func refreshLocalStatus(modelIds: [String] = ["mrt2_small", "mrt2_base"]) async {
        let (resources, models) = await Task.detached(priority: .utility) { () -> (Bool, Set<String>) in
            let res = Self.checkResourcesExist(in: Self.magentaHome)
                || Self.checkResourcesExist(in: Self.legacyV2Home)
            var present = Set<String>()
            for id in modelIds where Self.checkModelExists(id) {
                present.insert(id)
            }
            return (res, present)
        }.value
        self.hasResources = resources
        self.downloadedModels = models
    }

    func modelPath(_ name: String) -> String {
        Self.magentaHome.appendingPathComponent("models/\(name)/\(name).mlxfn").path
    }

    // MARK: - Listing

    private nonisolated func listFiles(path: String) async throws -> [HFFile] {
        let url = URL(string: "https://huggingface.co/api/models/\(repo)/tree/\(revision)/\(path)")!
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw NSError(domain: "ModelDownloader", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to list \(path) on HuggingFace."
            ])
        }
        return try JSONDecoder().decode([HFFile].self, from: data)
    }

    // MARK: - Download orchestration

    /// Begin downloading `model` ("mrt2_small" or "mrt2_base"). If the shared
    /// resources (musiccoca, spectrostream) are not already present, they are
    /// queued first automatically.
    func startDownload(model: String) {
        guard !isDownloading else { return }
        isDownloading   = true
        errorMessage    = nil
        completedBytes  = 0
        overallProgress = 0
        currentModel    = model
        statusMessage   = "Fetching file list…"

        Task {
            do {
                var files: [HFFile] = []
                let hasRes = await Task.detached(priority: .utility) {
                    Self.checkResourcesExist(in: Self.magentaHome)
                        || Self.checkResourcesExist(in: Self.legacyV2Home)
                }.value
                if !hasRes {
                    async let musiccoca     = listFiles(path: "resources/musiccoca")
                    async let spectrostream = listFiles(path: "resources/spectrostream")
                    files += try await musiccoca
                    files += try await spectrostream
                }
                files += try await listFiles(path: "models/\(model)")

                self.totalBytes = files.reduce(0) { $0 + $1.size }
                self.queue = files
                self.downloadNext()
            } catch {
                self.statusMessage = "Failed to fetch file list"
                self.errorMessage  = error.localizedDescription
                self.isDownloading = false
            }
        }
    }

    func cancel() {
        stateLock.lock()
        pendingDestination = nil
        pendingFileSize = 0
        lastProgressUpdateTime = 0
        stateLock.unlock()

        session.invalidateAndCancel()
        isDownloading = false
        statusMessage = "Cancelled"
        session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    }

    private func downloadNext() {
        guard !queue.isEmpty else {
            statusMessage   = "Download complete"
            isDownloading   = false
            overallProgress = 1.0
            let completedModel = currentModel
            Task { await self.refreshLocalStatus() }
            onComplete?(modelPath(completedModel))
            return
        }

        let file = queue.removeFirst()
        let dest = Self.magentaHome.appendingPathComponent(file.path)
        currentFileName = (file.path as NSString).lastPathComponent
        statusMessage   = "Downloading \(currentFileName)…"

        stateLock.lock()
        pendingDestination = dest
        pendingFileSize    = file.size
        stateLock.unlock()

        let url = URL(string: "https://huggingface.co/\(repo)/resolve/\(revision)/\(file.path)")!
        session.downloadTask(with: url).resume()
    }
}

// MARK: - URLSessionDownloadDelegate

extension ModelDownloader: URLSessionDownloadDelegate {

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        stateLock.lock()
        let shouldUpdate = (now - lastProgressUpdateTime) >= 0.05
            || totalBytesWritten == totalBytesExpectedToWrite
        if shouldUpdate {
            lastProgressUpdateTime = now
        }
        stateLock.unlock()
        guard shouldUpdate else { return }

        Task { @MainActor in
            let done = self.completedBytes + totalBytesWritten
            self.overallProgress = self.totalBytes > 0 ? Double(done) / Double(self.totalBytes) : 0
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        stateLock.lock()
        let dest = pendingDestination
        let size = pendingFileSize
        stateLock.unlock()

        guard let dest else { return }

        do {
            try FileManager.default.createDirectory(
                at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.moveItem(at: location, to: dest)
        } catch {
            Task { @MainActor in
                self.errorMessage = "Failed to save \(dest.lastPathComponent): \(error.localizedDescription)"
                self.isDownloading = false
            }
            return
        }

        Task { @MainActor in
            self.completedBytes += size
            self.downloadNext()
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let error, (error as NSError).code != NSURLErrorCancelled else { return }
        Task { @MainActor in
            self.errorMessage  = error.localizedDescription
            self.isDownloading = false
        }
    }
}

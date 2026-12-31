import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Model file picker helper

@MainActor
enum ModelFilePicker {
    static func present(onSelect: @escaping @MainActor (String) -> Void) {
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
            let resolvedPath = resolveModelFile(from: url)
            Task { @MainActor in
                onSelect(resolvedPath)
            }
        }
    }

    private nonisolated static func resolveModelFile(from url: URL) -> String {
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
          hardware: "M2 Max / M3 Max / M4 Pro / M5 Max", modelBytes: 2_788_354_715)
]

private let resourcesBytes: Int64 = 1_375_741_343   // musiccoca + spectrostream, one-time

@MainActor
private let byteFormatter: ByteCountFormatter = {
    let f = ByteCountFormatter()
    f.countStyle = .file
    return f
}()

struct DownloadModelSheet: View {
    var downloader: ModelDownloader
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Text("Download Models from Hugging Face")
                .font(.title2).fontWeight(.bold)
                .padding(.top, 24)
            Text("Magenta RealTime 2 synthesis weights & Gemma 4 E4B Music Theory LoRA")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.bottom, 18)

            if downloader.isDownloading {
                downloadingView
            } else {
                modelList
            }

            if let err = downloader.errorMessage {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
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
        .frame(width: 460)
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
                .foregroundStyle(.secondary)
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

            Divider().padding(.vertical, 4)

            TheoryAdapterDownloadRow(
                repoID: ModelDownloader.defaultTheoryAdapterRepo,
                alreadyDownloaded: downloader.hasTheoryAdapter,
                onDownload: { downloader.startTheoryAdapterDownload() },
                onReveal: {
                    let dir = ModelDownloader.theoryAdapterCacheDir()
                    NSWorkspace.shared.activateFileViewerSelecting([dir])
                }
            )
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
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text("\(Int(downloader.overallProgress * 100))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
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
                            .foregroundStyle(.green)
                            .font(.caption)
                            .accessibilityLabel("Downloaded")
                    }
                }
                Text("\(model.params) · \(model.hardware)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(byteFormatter.string(fromByteCount: model.modelBytes))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(alreadyDownloaded ? "Load" : "Download") {
                alreadyDownloaded ? onLoad() : onDownload()
            }
            .buttonStyle(.bordered)
            .tint(alreadyDownloaded ? .green : .accentColor)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 12)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(.rect(cornerRadius: 8, style: .continuous))
    }
}

private struct TheoryAdapterDownloadRow: View {
    let repoID: String
    let alreadyDownloaded: Bool
    let onDownload: () -> Void
    let onReveal: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("Music Theory LoRA (Path A v4)")
                        .font(.body).fontWeight(.semibold)
                    if alreadyDownloaded {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.caption)
                            .accessibilityLabel("Cached")
                    }
                }
                Text("Gemma 4 E4B MLX · 12 modes, 4 meters · SHA-256 verified")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Text("21.3 MB")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Link(repoID, destination: URL(string: "https://huggingface.co/\(repoID)")!)
                        .font(.caption)
                }
            }
            Spacer()
            Button(alreadyDownloaded ? "Reveal" : "Download") {
                alreadyDownloaded ? onReveal() : onDownload()
            }
            .buttonStyle(.bordered)
            .tint(alreadyDownloaded ? .green : .accentColor)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 12)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(.rect(cornerRadius: 8, style: .continuous))
    }
}

// MARK: - About sheet

struct AboutView: View {
    let version: String
    let modelDescription: String
    @Environment(\.dismiss) private var dismiss

    @MainActor
    private static let cachedLogoImage: NSImage? = {
        if let img = NSImage(named: "about-logo") { return img }
        let dev = URL(fileURLWithPath: #filePath)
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
                        .clipShape(.rect(cornerRadius: 32, style: .continuous))
                        .shadow(radius: 12)
                        .accessibilityLabel("Magenta Player logo")
                } else {
                    Image(systemName: "waveform.circle.fill")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 80, height: 80)
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                }
            }
            .padding(.top, 32)
            .padding(.bottom, 20)

            Text("Magenta Player")
                .font(.title).fontWeight(.bold)
            Text("Version \(version)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.bottom, 12)

            Divider().padding(.horizontal, 40)

            VStack(spacing: 4) {
                Text("Loaded Model")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
